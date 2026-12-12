import AppKit
import AVFoundation
import CoreVideo

enum FixtureError: Error { case invalidArguments, bitmap, encoder, pixelBuffer, append, encoderTimeout }

let arguments = Array(CommandLine.arguments.dropFirst())
guard let outputPath = arguments.first, arguments.count == 1 || arguments.dropFirst() == ["--p0-deep-smoke"] else { throw FixtureError.invalidArguments }
let deepSmoke = arguments.count == 2
let directory = URL(fileURLWithPath: outputPath, isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

func image(_ name: String, side: Int, color: UInt8) throws {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32),
        let bytes = bitmap.bitmapData else { throw FixtureError.bitmap }
    for index in 0..<(side * side) {
        let x = index % side, y = index / side
        bytes[index * 4] = color
        bytes[index * 4 + 1] = x < y ? 45 : 140
        bytes[index * 4 + 2] = 180
        bytes[index * 4 + 3] = 255
    }
    guard let png = bitmap.representation(using: .png, properties: [:]) else { throw FixtureError.bitmap }
    try png.write(to: directory.appendingPathComponent(name + ".png"), options: .withoutOverwriting)
}

func video(_ name: String, seconds: Int, color: UInt8) async throws {
    let url = directory.appendingPathComponent(name + ".mov")
    let width = 160, height = 96
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width, AVVideoHeightKey: height])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    guard writer.canAdd(input) else { throw FixtureError.encoder }
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? FixtureError.encoder }
    writer.startSession(atSourceTime: .zero)
    for frame in 0..<seconds {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? FixtureError.encoder }
            guard ContinuousClock.now < deadline else { throw FixtureError.encoderTimeout }
            try await Task.sleep(for: .milliseconds(2))
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer else { throw FixtureError.pixelBuffer }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let address = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height { for x in 0..<width {
                let pixel = address.advanced(by: y * stride + x * 4)
                pixel[0] = color; pixel[1] = x < (frame % width) ? 80 : 140; pixel[2] = 125; pixel[3] = 255
            } }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 1)) else { throw writer.error ?? FixtureError.append }
    }
    writer.endSession(atSourceTime: CMTime(value: Int64(seconds), timescale: 1))
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? FixtureError.encoder }
}

if deepSmoke {
    // Distinct media with matching dimensions / duration exercises the real
    // video queues without depending on Photos accepting identical imports.
    for (index, name) in ["deep-left", "deep-right"].enumerated() {
        try image(name, side: 96, color: UInt8(50 + index * 50))
        try await video(name, seconds: 150, color: UInt8(50 + index * 50))
    }
    print("Generated two synthetic photo/video pairs for the P0 PhotoKit simulator smoke")
} else {
    for (index, name) in ["baseline", "cold-import", "warm-import"].enumerated() {
        try image(name, side: 64 + index * 16, color: UInt8(50 + index * 50))
        // Greater than 100 MiB by the native estimated-video-size classification,
        // while the actual tiny synthetic file is safe and quick to import.
        try await video(name, seconds: 150 + index * 10, color: UInt8(50 + index * 50))
    }
    print("Generated three synthetic photo/video pairs in \(directory.path)")
}
