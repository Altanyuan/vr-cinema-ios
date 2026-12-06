import Foundation

// MARK: - 探测结果模型

/// 一条探测到的媒体地址。blob: 等无法直接接管的也会列出（isPlayable = false），
/// 让用户知道页面确实在播视频、只是接管不了，而不是误以为没探测到。
struct DetectedVideo: Identifiable, Equatable {
    enum SourceKind: String {
        case pageVideo   // 页面 <video> 元素
        case network     // fetch / XHR / 资源请求
        case link        // 页面里的媒体直链 <a>
        case navigation  // 主框架直接导航到媒体文件

        var label: String {
            switch self {
            case .pageVideo: return "页面视频"
            case .network: return "网络请求"
            case .link: return "页面链接"
            case .navigation: return "直接打开"
            }
        }

        /// 同一 URL 多来源命中时保留更可信的来源。
        var priority: Int {
            switch self {
            case .pageVideo: return 0
            case .navigation: return 1
            case .link: return 2
            case .network: return 3
            }
        }
    }

    var urlString: String
    var format: String          // M3U8 / MP4 / MKV / TS / BLOB …
    var source: SourceKind
    var pageTitle: String
    var title: String           // 推断出的展示标题
    var isPlayable: Bool
    var isSegmentLike: Bool     // 疑似 HLS/DASH 分片
    var firstSeen: Date

    var id: String { urlString }
    var isHLS: Bool { format == "M3U8" }
    var isTS: Bool { format == "TS" }

    /// 列表里的一行说明：格式 + 来源 + 特殊标注。
    var detailLabel: String {
        var parts = [format, source.label]
        if !isPlayable { parts.append("页面内嵌流，无法直接接管") }
        if isTS && isPlayable { parts.append("TS 直链，也可能是分片") }
        if isHLS { parts.append("HLS 主清单") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - URL 分类（与注入脚本里的 JS 逻辑保持一致，Swift 侧再校验一遍）

enum VideoURLClassifier {
    static let mediaExtensions: Set<String> = [
        "m3u8", "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "rmvb", "rm",
        "ts", "webm", "m4s", "3gp", "mpg", "mpeg", "ogv", "f4v", "asf", "vob"
    ]

    struct Result {
        var format: String
        var isPlayable: Bool
        var isSegmentLike: Bool
    }

    /// 判断一个 URL（可带响应 Content-Type）是不是媒体地址；不是则返回 nil。
    /// 只认 http/https（blob: 单独标注为不可接管）；data:/javascript: 等一律拒绝。
    static func classify(urlString: String, contentType: String = "") -> Result? {
        let lower = urlString.lowercased()
        if lower.hasPrefix("blob:") {
            return Result(format: "BLOB", isPlayable: false, isSegmentLike: false)
        }
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }

        let path = lower.split(separator: "?").first.map(String.init) ?? lower
        let cleanPath = path.split(separator: "#").first.map(String.init) ?? path
        let ext = (cleanPath as NSString).pathExtension

        if mediaExtensions.contains(ext) {
            return Result(format: ext.uppercased(),
                          isPlayable: true,
                          isSegmentLike: isSegmentLike(path: cleanPath, ext: ext))
        }
        // 扩展名藏在 query 里，如 /play?file=movie.m3u8&token=…
        for candidate in ["m3u8", "mp4", "mkv", "mov", "m4v", "webm", "flv", "ts"] {
            if lower.contains(".\(candidate)?") || lower.contains(".\(candidate)&")
                || lower.contains(".\(candidate)#") || lower.hasSuffix(".\(candidate)") {
                return Result(format: candidate.uppercased(),
                              isPlayable: true,
                              isSegmentLike: isSegmentLike(path: lower, ext: candidate))
            }
        }
        // 无扩展名靠 Content-Type 识别（很多站点走 /video?id=123 这种地址）。
        let ct = contentType.lowercased()
        if ct.contains("mpegurl") {
            return Result(format: "M3U8", isPlayable: true, isSegmentLike: false)
        }
        if ct.hasPrefix("video/") {
            let subtype = ct.dropFirst("video/".count).split(separator: ";").first.map(String.init) ?? ""
            switch subtype {
            case "mp4", "x-m4v": return Result(format: "MP4", isPlayable: true, isSegmentLike: false)
            case "quicktime": return Result(format: "MOV", isPlayable: true, isSegmentLike: false)
            case "webm": return Result(format: "WEBM", isPlayable: true, isSegmentLike: false)
            case "mp2t":
                return Result(format: "TS", isPlayable: true,
                              isSegmentLike: isSegmentLike(path: cleanPath, ext: "ts"))
            case "x-matroska": return Result(format: "MKV", isPlayable: true, isSegmentLike: false)
            case "x-flv": return Result(format: "FLV", isPlayable: true, isSegmentLike: false)
            case "x-msvideo": return Result(format: "AVI", isPlayable: true, isSegmentLike: false)
            case "x-ms-wmv", "x-ms-asf": return Result(format: "WMV", isPlayable: true, isSegmentLike: false)
            default:
                guard !subtype.isEmpty else { return nil }
                return Result(format: subtype.uppercased(), isPlayable: true, isSegmentLike: false)
            }
        }
        return nil
    }

    /// .ts/.m4s 里哪些像分片：seg-001.ts、chunk_12.ts、纯数字名、/segments/ 路径等。
    /// m4s 基本只作 DASH 分片出现，一律按分片处理。直链 .ts（如录播文件）不误伤。
    static func isSegmentLike(path: String, ext: String) -> Bool {
        if ext == "m4s" { return true }
        guard ext == "ts" else { return false }
        let name = (path as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        if !stem.isEmpty && stem.allSatisfy({ $0.isNumber }) { return true }
        let markers = ["seg", "segment", "chunk", "fragment", "frag", "part", "piece", "dash", "hls"]
        for marker in markers {
            if stem.hasPrefix(marker) {
                let rest = stem.dropFirst(marker.count).drop(while: { $0 == "-" || $0 == "_" })
                if rest.first?.isNumber == true { return true }
            }
            for separator in ["-", "_"] {
                if let range = stem.range(of: "\(separator)\(marker)\(separator)"),
                   stem[range.upperBound...].first?.isNumber == true {
                    return true
                }
                if let range = stem.range(of: "\(separator)\(marker)"),
                   stem[range.upperBound...].first?.isNumber == true {
                    return true
                }
            }
        }
        if path.contains("/segments/") || path.contains("/chunks/") || path.contains("/fragments/") {
            return true
        }
        return false
    }

    /// URL 路径本身是不是媒体文件（只看路径扩展名，不看 query）。
    /// 主框架导航拦截只用这个判断，避免误伤 ?file=movie.mp4 的普通网页。
    static func isDirectMediaFileURL(_ urlString: String) -> Bool {
        let lower = urlString.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        let path = lower.split(separator: "?").first.map(String.init) ?? lower
        let cleanPath = path.split(separator: "#").first.map(String.init) ?? path
        return mediaExtensions.contains((cleanPath as NSString).pathExtension)
    }

    /// 展示标题：优先文件名（去掉通用名），其次页面标题，最后域名。
    static func inferredTitle(urlString: String, pageTitle: String) -> String {
        let genericStems: Set<String> = [
            "index", "playlist", "master", "main", "video", "stream", "play",
            "manifest", "live", "output", "file", "media", "watch", "embed"
        ]
        if let url = URL(string: urlString) {
            let stem = url.deletingPathExtension().lastPathComponent
                .removingPercentEncoding ?? url.deletingPathExtension().lastPathComponent
            let cleaned = stem.replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .trimmingCharacters(in: .whitespaces)
            let isGeneric = genericStems.contains(stem.lowercased())
                || stem.allSatisfy({ $0.isNumber })
                || cleaned.count < 2
            if !isGeneric {
                return String(cleaned.prefix(80))
            }
            let title = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return String(title.prefix(80)) }
            if let host = url.host { return host }
            return cleaned.isEmpty ? "网页视频" : cleaned
        }
        let title = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "网页视频" : String(title.prefix(80))
    }
}

// MARK: - 注入脚本

/// documentStart 注入（主框架 + iframe 都注入），只做探测与回传，不改页面行为：
/// - 扫 <video>（src/currentSrc/<source>）、媒体直链 <a>、performance 资源记录
/// - MutationObserver 跟新增的 video / src 变化；play/loadedmetadata 事件补抓
/// - hook fetch / XMLHttpRequest，按 URL 扩展名与响应 Content-Type 识别媒体请求
/// - 分片（seg-001.ts 等）不逐条回传，只发一次 segmentHint，避免刷屏
/// - blob:/MSE 只发标记，Swift 侧如实标注「无法直接接管」
/// 回传走 WKScriptMessageHandler "vrSniffer"，Swift 侧再做类型/长度/scheme 校验。
enum SnifferScript {
    static let handlerName = "vrSniffer"

    static let source = #"""
    (function () {
      // __SNIFFER_LOGIC_START__
      var MEDIA_EXTS = ['m3u8','mp4','mov','m4v','mkv','avi','wmv','flv','rmvb','rm','ts','webm','m4s','3gp','mpg','mpeg','ogv','f4v','asf','vob'];
      function isSegmentLike(path, ext) {
        if (ext === 'm4s') return true;
        if (ext !== 'ts') return false;
        var name = path.split('/').pop() || '';
        var stem = name.replace(/\.[^.]*$/, '');
        if (/^\d+$/.test(stem)) return true;
        if (/^(seg|segment|chunk|fragment|frag|part|piece|dash|hls)[-_]?\d+/.test(stem)) return true;
        if (/[-_](seg|segment|chunk|fragment|frag|part)[-_]?\d+/.test(stem)) return true;
        if (path.indexOf('/segments/') >= 0 || path.indexOf('/chunks/') >= 0 || path.indexOf('/fragments/') >= 0) return true;
        return false;
      }
      function classifyMediaURL(url, contentType) {
        var lower = String(url || '').toLowerCase();
        var path = lower.split('?')[0].split('#')[0];
        var m = path.match(/\.([a-z0-9]{2,5})$/);
        var ext = m ? m[1] : '';
        if (MEDIA_EXTS.indexOf(ext) >= 0) {
          return { ext: ext, segmentLike: isSegmentLike(path, ext) };
        }
        var queryExts = ['m3u8','mp4','mkv','mov','m4v','webm','flv','ts'];
        for (var i = 0; i < queryExts.length; i++) {
          var e = queryExts[i];
          if (lower.indexOf('.' + e + '?') >= 0 || lower.indexOf('.' + e + '&') >= 0 ||
              lower.indexOf('.' + e + '#') >= 0 || lower.slice(-(e.length + 1)) === '.' + e) {
            return { ext: e, segmentLike: isSegmentLike(lower, e) };
          }
        }
        var ct = String(contentType || '').toLowerCase();
        if (ct.indexOf('mpegurl') >= 0) return { ext: 'm3u8', segmentLike: false };
        if (ct.indexOf('video/') === 0) {
          var sub = ct.slice(6).split(';')[0].trim();
          if (sub === 'mp2t') return { ext: 'ts', segmentLike: isSegmentLike(path, 'ts') };
          if (sub) return { ext: sub, segmentLike: false };
        }
        return null;
      }
      // __SNIFFER_LOGIC_END__

      if (window.__vrSnifferInstalled) {
        if (window.__vrSnifferScan) window.__vrSnifferScan(true);
        return;
      }
      window.__vrSnifferInstalled = true;

      var MAX_REPORTS = 120;
      var seen = Object.create(null);
      var sent = 0;
      var segmentHintSent = false;
      var mseHintSent = false;

      function post(payload) {
        try { window.webkit.messageHandlers.vrSniffer.postMessage(payload); } catch (e) {}
      }

      function report(rawUrl, source, contentType, force) {
        if (!rawUrl || typeof rawUrl !== 'string') return;
        var url;
        try { url = new URL(rawUrl, location.href).href; } catch (e) { return; }
        if (url.length > 4096) return;
        var lower = url.toLowerCase();
        if (lower.indexOf('blob:') === 0) {
          if (!seen['__blob__'] || force) {
            seen['__blob__'] = 1;
            post({ type: 'media', url: url, source: 'pageVideo', contentType: '',
                   pageTitle: document.title || '', frameURL: location.href });
          }
          return;
        }
        if (lower.indexOf('http://') !== 0 && lower.indexOf('https://') !== 0) return;
        var cls = classifyMediaURL(url, contentType || '');
        if (!cls) return;
        if (cls.segmentLike) {
          if (!segmentHintSent) {
            segmentHintSent = true;
            post({ type: 'segmentHint', url: url, source: 'network', contentType: '',
                   pageTitle: document.title || '', frameURL: location.href });
          }
          return;
        }
        if (seen[url] && !force) return;
        seen[url] = 1;
        if (sent >= MAX_REPORTS && !force) return;
        sent++;
        post({ type: 'media', url: url, source: source, contentType: contentType || '',
               pageTitle: document.title || '', frameURL: location.href });
      }

      function hookVideo(v) {
        if (!v || v.__vrHooked) return;
        v.__vrHooked = true;
        ['play', 'loadedmetadata', 'canplay', 'emptied'].forEach(function (ev) {
          v.addEventListener(ev, function () {
            report(v.currentSrc || v.src, 'pageVideo', '');
            if (v.src && v.src !== v.currentSrc) report(v.src, 'pageVideo', '');
          }, true);
        });
      }

      function scanVideos(force) {
        var vids = document.querySelectorAll('video');
        for (var i = 0; i < vids.length; i++) {
          var v = vids[i];
          hookVideo(v);
          report(v.currentSrc || v.src, 'pageVideo', '', force);
          if (v.src && v.src !== v.currentSrc) report(v.src, 'pageVideo', '', force);
          var sources = v.querySelectorAll('source');
          for (var j = 0; j < sources.length; j++) {
            report(sources[j].src, 'pageVideo', '', force);
          }
        }
      }

      function scanLinks(force) {
        var links = document.querySelectorAll('a[href]');
        var limit = Math.min(links.length, 300);
        for (var i = 0; i < limit; i++) {
          report(links[i].href, 'link', '', force);
        }
      }

      function scanPerformance(force) {
        try {
          var entries = performance.getEntriesByType('resource');
          for (var i = 0; i < entries.length; i++) {
            report(entries[i].name, 'network', '', force);
          }
        } catch (e) {}
      }

      function scanAll(force) {
        try { scanVideos(force); } catch (e) {}
        try { scanLinks(force); } catch (e) {}
        try { scanPerformance(force); } catch (e) {}
      }
      window.__vrSnifferScan = scanAll;
      window.__vrSnifferReset = function () {
        seen = Object.create(null);
        sent = 0;
        segmentHintSent = false;
        mseHintSent = false;
        scanAll(true);
      };

      // fetch：先按 URL 报一次，响应回来再按 Content-Type 补报（无扩展名地址靠这个）。
      var origFetch = window.fetch;
      if (origFetch) {
        window.fetch = function (input, init) {
          var u = '';
          try { u = (typeof input === 'string') ? input : ((input && input.url) || ''); } catch (e) {}
          report(u, 'network', '');
          var p = origFetch.apply(this, arguments);
          try {
            p.then(function (resp) {
              try {
                var ct = (resp.headers && resp.headers.get) ? resp.headers.get('content-type') : '';
                if (ct) report(resp.url || u, 'network', ct);
              } catch (e) {}
            }, function () {});
          } catch (e) {}
          return p;
        };
      }

      // XMLHttpRequest：同上。
      var XHR = window.XMLHttpRequest;
      if (XHR && XHR.prototype) {
        var origOpen = XHR.prototype.open;
        var origSend = XHR.prototype.send;
        XHR.prototype.open = function (method, url) {
          try { this.__vrURL = url; } catch (e) {}
          return origOpen.apply(this, arguments);
        };
        XHR.prototype.send = function () {
          var self = this;
          try {
            report(self.__vrURL, 'network', '');
            self.addEventListener('load', function () {
              try {
                var ct = self.getResponseHeader('content-type');
                if (ct) report(self.responseURL || self.__vrURL, 'network', ct);
              } catch (e) {}
            });
          } catch (e) {}
          return origSend.apply(this, arguments);
        };
      }

      // MSE 播放（主流平台常用）：blob 地址接管不了，只发标记让界面如实说明。
      try {
        var origCreateObjectURL = URL.createObjectURL;
        if (origCreateObjectURL && window.MediaSource) {
          URL.createObjectURL = function (obj) {
            try {
              if (obj instanceof window.MediaSource && !mseHintSent) {
                mseHintSent = true;
                post({ type: 'mse', url: '', source: 'pageVideo', contentType: '',
                       pageTitle: document.title || '', frameURL: location.href });
              }
            } catch (e) {}
            return origCreateObjectURL.apply(this, arguments);
          };
        }
      } catch (e) {}

      // DOM 变化：新增 video / src 被换掉时补扫（节流 300ms）。
      var scanTimer = null;
      function scheduleScan() {
        if (scanTimer) return;
        scanTimer = setTimeout(function () { scanTimer = null; scanAll(false); }, 300);
      }
      try {
        var observer = new MutationObserver(function (mutations) {
          for (var i = 0; i < mutations.length; i++) {
            var mu = mutations[i];
            if (mu.type === 'attributes') { scheduleScan(); return; }
            for (var j = 0; j < mu.addedNodes.length; j++) {
              var node = mu.addedNodes[j];
              if (node && node.nodeType === 1 &&
                  (node.tagName === 'VIDEO' || node.tagName === 'SOURCE' ||
                   (node.querySelector && node.querySelector('video')))) {
                scheduleScan();
                return;
              }
            }
          }
        });
        var startObserving = function () {
          if (document.documentElement) {
            observer.observe(document.documentElement, {
              childList: true, subtree: true, attributes: true, attributeFilter: ['src']
            });
          }
        };
        if (document.documentElement) startObserving();
        else document.addEventListener('DOMContentLoaded', startObserving);
      } catch (e) {}

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', function () { scanAll(false); });
      } else {
        scanAll(false);
      }
      // 迟加载的播放器 / SPA 切页后靠轮询补抓；间隔 3 秒，开销可忽略。
      setInterval(function () { scanAll(false); }, 3000);
    })();
    """#
}
