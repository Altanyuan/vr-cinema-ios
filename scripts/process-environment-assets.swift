#!/usr/bin/env swift
// 把 Poly Haven 8K tonemapped JPG（8192×4096）降采样为
// 6144×3072、JPEG 质量 0.88 的环境 skybox，并剥离源图元数据。
// 由 scripts/fetch-environment-assets.sh 在 CI（macos-15）调用；
// 只用系统 ImageIO，不依赖第三方工具。
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(
        Data("usage: process-environment-assets.swift <input.jpg> <output.jpg>\n".utf8))
    exit(2)
}

let inputURL = URL(fileURLWithPath: arguments[1])
let outputURL = URL(fileURLWithPath: arguments[2])

guard let source = CGImageSourceCreateWithURL(inputURL as CFURL, nil) else {
    FileHandle.standardError.write(Data("cannot open \(inputURL.path)\n".utf8))
    exit(1)
}

let thumbnailOptions: [CFString: Any] = [
    kCGImageSourceCreateThumbnailFromImageAlways: true,
    kCGImageSourceCreateThumbnailWithTransform: false,
    kCGImageSourceThumbnailMaxPixelSize: 6144,
    kCGImageSourceShouldCacheImmediately: true
]
guard let image = CGImageSourceCreateThumbnailAtIndex(
    source, 0, thumbnailOptions as CFDictionary) else {
    FileHandle.standardError.write(Data("cannot decode \(inputURL.path)\n".utf8))
    exit(1)
}
guard image.width == 6144, image.height == 3072 else {
    FileHandle.standardError.write(
        Data("unexpected size \(image.width)x\(image.height), want 6144x3072\n".utf8))
    exit(1)
}

guard let destination = CGImageDestinationCreateWithURL(
    outputURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
    FileHandle.standardError.write(Data("cannot create \(outputURL.path)\n".utf8))
    exit(1)
}
let properties: [CFString: Any] = [
    kCGImageDestinationLossyCompressionQuality: 0.88
]
CGImageDestinationAddImage(destination, image, properties as CFDictionary)
guard CGImageDestinationFinalize(destination) else {
    FileHandle.standardError.write(Data("cannot write \(outputURL.path)\n".utf8))
    exit(1)
}
print("processed \(outputURL.lastPathComponent): 6144x3072 JPEG q0.88")
