import SwiftUI

struct HistoryView: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var playing: PlayingContext?
    @State private var showClearConfirm = false

    var body: some View {
        NavigationStack {
            Group {
                if store.history.isEmpty {
                    ContentUnavailableView(
                        "暂无播放历史",
                        systemImage: "clock.arrow.circlepath",
                        description: Text("播放过的视频会出现在这里，可一键断点续播。")
                    )
                } else {
                    List {
                        ForEach(store.history) { record in
                            Button {
                                playing = PlayingContext(items: [record.item], index: 0)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(record.item.title)
                                            .lineLimit(1)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Text(record.item.sourceLabel)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    ProgressView(value: record.progress)
                                    HStack {
                                        Text("\(formatTime(record.position)) / \(formatTime(record.duration))")
                                        Spacer()
                                        Text(record.updatedAt, style: .date)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 4)
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    store.removeHistory(record)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("播放历史")
            .toolbar {
                if !store.history.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("清空", role: .destructive) {
                            showClearConfirm = true
                        }
                    }
                }
            }
            .confirmationDialog("清空全部播放历史？", isPresented: $showClearConfirm) {
                Button("清空", role: .destructive) {
                    store.clearHistory()
                }
                Button("取消", role: .cancel) {}
            }
            .fullScreenCover(item: $playing) { context in
                PlayerView(items: context.items, startIndex: context.index, store: store)
            }
        }
    }
}
