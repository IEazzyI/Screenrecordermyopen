import Foundation
import AVFoundation
import CoreVideo
import CoreImage
import CoreGraphics
import Metal
import RifeMetal

enum FrameInterpolator {

    private static let outputFPS: Double = 120
    private static let outputTimescale: CMTimeScale = 600
    private static let upscaleFactor: CGFloat = 2.0

    enum Failure: LocalizedError {
        case noVideo
        case reader(String)
        case writer(String)
        case export(String)
        case model(String)
        case image(String)

        var errorDescription: String? {
            switch self {
            case .noVideo:
                return "В файле нет видеодорожки."
            case .reader(let message):
                return "Ошибка чтения видео: \(message)"
            case .writer(let message):
                return "Ошибка записи видео: \(message)"
            case .export(let message):
                return "Ошибка экспорта: \(message)"
            case .model(let message):
                return "Ошибка RIFE: \(message)"
            case .image(let message):
                return "Ошибка улучшения изображения: \(message)"
            }
        }
    }

    // Имя оставлено для совместимости с RecordingStore.
    static func interpolateTo60(
        source: URL,
        destination: URL,
        progress: @escaping (Double) -> Void
    ) async throws {

        let readable = readableURL(for: source)
        defer {
            if readable != source {
                try? FileManager.default.removeItem(at: readable)
            }
        }

        let asset = AVURLAsset(url: readable)
        let videoOnly = FileManager.default.temporaryDirectory
            .appendingPathComponent("rife-upscaled-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: videoOnly) }

        try await renderVideo(
            asset: asset,
            destination: videoOnly,
            progress: progress
        )

        try await muxAudio(
            video: videoOnly,
            original: asset,
            destination: destination
        )
    }

    // MARK: - Формат исходника

    private static func readableURL(for url: URL) -> URL {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return url
        }

        let head = (try? handle.read(upToCount: 12)) ?? Data()
        try? handle.close()

        let isMOV = head.count == 12
            && head.subdata(in: 4..<8) == Data("ftyp".utf8)
            && head.subdata(in: 8..<12) == Data("qt  ".utf8)

        let ext = isMOV ? "mov" : "mp4"
        guard url.pathExtension.lowercased() != ext else { return url }

        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent("rife-source-\(UUID().uuidString).\(ext)")

        do {
            try FileManager.default.createSymbolicLink(
                at: link,
                withDestinationURL: url
            )
            return link
        } catch {
            return url
        }
    }

    // MARK: - Увеличение и повышение резкости

    private static func upscale(
        _ source: CVPixelBuffer,
        context: CIContext
    ) throws -> CVPixelBuffer {

        let sourceWidth = CVPixelBufferGetWidth(source)
        let sourceHeight = CVPixelBufferGetHeight(source)
        let outputWidth = sourceWidth * Int(upscaleFactor)
        let outputHeight = sourceHeight * Int(upscaleFactor)

        var output: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outputWidth,
            kCVPixelBufferHeightKey as String: outputHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            outputWidth,
            outputHeight,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &output
        )

        guard status == kCVReturnSuccess, let output else {
            throw Failure.image("Не удалось выделить буфер \(outputWidth)×\(outputHeight).")
        }

        let scaled = CIImage(cvPixelBuffer: source)
            .transformed(by: CGAffineTransform(
                scaleX: upscaleFactor,
                y: upscaleFactor
            ))

        // Умеренная резкость: подчёркивает границы, не добавляя чрезмерных ореолов.
        let sharpened = scaled.applyingFilter(
            "CIUnsharpMask",
            parameters: [
                kCIInputRadiusKey: 1.4,
                kCIInputIntensityKey: 0.55
            ]
        )

        let bounds = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
        context.render(
            sharpened,
            to: output,
            bounds: bounds,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        return output
    }

    // MARK: - RIFE + 2x Upscale

    private static func renderVideo(
        asset: AVURLAsset,
        destination: URL,
        progress: @escaping (Double) -> Void
    ) async throws {

        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure.noVideo
        }

        let transform = try await track.load(.preferredTransform)
        let sourceRate = try await track.load(.estimatedDataRate)
        let sourceRange = try await track.load(.timeRange)
        let duration = max(sourceRange.duration.seconds, 0.001)
        let targetFrameCount = Int(ceil(duration * outputFPS))

        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        )

        guard reader.canAdd(readerOutput) else {
            throw Failure.reader("Не удалось создать видеовыход.")
        }
        reader.add(readerOutput)

        try? FileManager.default.removeItem(at: destination)
        guard reader.startReading() else {
            throw Failure.reader(reader.error?.localizedDescription ?? "Неизвестная ошибка.")
        }

        guard let metalDevice = MTLCreateSystemDefaultDevice() else {
            throw Failure.image("Metal GPU недоступен на этом устройстве.")
        }

        let imageContext = CIContext(
            mtlDevice: metalDevice,
            options: [.cacheIntermediates: false]
        )

        var writer: AVAssetWriter?
        var videoInput: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        var interpolator: RifeInterpolator?
        var stream: RifeStream?

        var firstSourceTime: Double?
        var previousSourceTime: Double?
        var nextFrameIndex = 0
        var lastFrame: CVPixelBuffer?

        func outputTime(_ index: Int) -> CMTime {
            CMTime(value: CMTimeValue(index * 5), timescale: outputTimescale)
        }

        func append(_ buffer: CVPixelBuffer, at time: CMTime) async throws {
            guard let writer, let videoInput, let adaptor else {
                throw Failure.writer("Видеозапись не инициализирована.")
            }

            while !videoInput.isReadyForMoreMediaData {
                if Task.isCancelled { throw CancellationError() }
                if writer.status == .failed {
                    throw Failure.writer(writer.error?.localizedDescription ?? "Ошибка кодировщика.")
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }

            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw Failure.writer(writer.error?.localizedDescription ?? "Не удалось добавить кадр.")
            }
        }

        while let sample = readerOutput.copyNextSampleBuffer() {
            if Task.isCancelled { throw CancellationError() }

            guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
            let sampleTime = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            lastFrame = frame

            if writer == nil {
                let sourceWidth = CVPixelBufferGetWidth(frame)
                let sourceHeight = CVPixelBufferGetHeight(frame)
                let outputWidth = sourceWidth * Int(upscaleFactor)
                let outputHeight = sourceHeight * Int(upscaleFactor)

                let bitrate = Int(min(max(sourceRate * 4, 20_000_000), 100_000_000))
                let newWriter = try AVAssetWriter(url: destination, fileType: .mp4)

                let input = AVAssetWriterInput(
                    mediaType: .video,
                    outputSettings: [
                        AVVideoCodecKey: AVVideoCodecType.hevc,
                        AVVideoWidthKey: outputWidth,
                        AVVideoHeightKey: outputHeight,
                        AVVideoCompressionPropertiesKey: [
                            AVVideoAverageBitRateKey: bitrate,
                            AVVideoExpectedSourceFrameRateKey: 120,
                            AVVideoMaxKeyFrameIntervalKey: 120
                        ]
                    ]
                )

                input.transform = transform
                input.mediaTimeScale = outputTimescale

                let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: input,
                    sourcePixelBufferAttributes: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        kCVPixelBufferWidthKey as String: outputWidth,
                        kCVPixelBufferHeightKey as String: outputHeight,
                        kCVPixelBufferMetalCompatibilityKey as String: true,
                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]
                    ]
                )

                guard newWriter.canAdd(input) else {
                    throw Failure.writer("Нельзя добавить видеодорожку.")
                }
                newWriter.add(input)

                guard newWriter.startWriting() else {
                    throw Failure.writer(newWriter.error?.localizedDescription ?? "Ошибка запуска.")
                }
                newWriter.startSession(atSourceTime: .zero)

                let rife = try RifeInterpolator(
                    configuration: .bundled(qualityTier: .balanced)
                )
                let rifeStream = try rife.makeStream(width: sourceWidth, height: sourceHeight)
                _ = try rifeStream.push(frame, timesteps: [])

                writer = newWriter
                videoInput = input
                adaptor = pixelAdaptor
                interpolator = rife
                stream = rifeStream
                firstSourceTime = sampleTime
                previousSourceTime = 0

                try await append(
                    upscale(frame, context: imageContext),
                    at: outputTime(0)
                )
                nextFrameIndex = 1
                continue
            }

            guard let origin = firstSourceTime,
                  let previousTime = previousSourceTime,
                  let stream else { continue }

            let currentTime = sampleTime - origin
            let gap = currentTime - previousTime
            guard gap > 0 else { continue }

            struct FrameTarget {
                let index: Int
                let timestep: Float?
            }

            var targets: [FrameTarget] = []
            var timesteps: [Float] = []

            while nextFrameIndex < targetFrameCount {
                let targetTime = Double(nextFrameIndex) / outputFPS
                if targetTime > currentTime + 0.0000001 { break }

                let fraction = (targetTime - previousTime) / gap
                if fraction >= 0.99999 {
                    targets.append(FrameTarget(index: nextFrameIndex, timestep: nil))
                } else if fraction > 0 {
                    let t = Float(fraction)
                    targets.append(FrameTarget(index: nextFrameIndex, timestep: t))
                    timesteps.append(t)
                }
                nextFrameIndex += 1
            }

            let generated = try stream.push(frame, timesteps: timesteps)
            var generatedIndex = 0

            for target in targets {
                let outputFrame: CVPixelBuffer
                if target.timestep == nil {
                    outputFrame = frame
                } else {
                    guard generatedIndex < generated.count else {
                        throw Failure.model("Модель вернула недостаточно кадров.")
                    }
                    outputFrame = generated[generatedIndex]
                    generatedIndex += 1
                }

                let enlarged = try upscale(outputFrame, context: imageContext)
                try await append(enlarged, at: outputTime(target.index))
            }

            previousSourceTime = currentTime
            progress(min(max(currentTime / duration, 0), 1))
        }

        if reader.status == .failed {
            throw Failure.reader(reader.error?.localizedDescription ?? "Ошибка чтения.")
        }

        guard let writer, let videoInput, let lastFrame else {
            throw Failure.noVideo
        }

        while nextFrameIndex < targetFrameCount {
            let enlarged = try upscale(lastFrame, context: imageContext)
            try await append(enlarged, at: outputTime(nextFrameIndex))
            nextFrameIndex += 1
        }

        progress(1)
        videoInput.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed else {
            throw Failure.writer(writer.error?.localizedDescription ?? "Не удалось завершить видео.")
        }
    }

    // MARK: - Звук

    private static func muxAudio(
        video: URL,
        original: AVURLAsset,
        destination: URL
    ) async throws {

        let videoAsset = AVURLAsset(url: video)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw Failure.noVideo
        }
        guard let sourceVideoTrack = try await original.loadTracks(withMediaType: .video).first else {
            throw Failure.noVideo
        }

        let sourceVideoRange = try await sourceVideoTrack.load(.timeRange)
        let outputVideoRange = try await videoTrack.load(.timeRange)
        let composition = AVMutableComposition()

        guard let compositionVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw Failure.export("Не удалось создать видеодорожку.")
        }

        try compositionVideo.insertTimeRange(outputVideoRange, of: videoTrack, at: .zero)
        compositionVideo.preferredTransform = try await videoTrack.load(.preferredTransform)

        let sourceStart = sourceVideoRange.start
        let sourceEnd = CMTimeRangeGetEnd(sourceVideoRange)

        for audioTrack in try await original.loadTracks(withMediaType: .audio) {
            let audioRange = try await audioTrack.load(.timeRange)
            let audioEnd = CMTimeRangeGetEnd(audioRange)

            let overlapStart = CMTimeCompare(audioRange.start, sourceStart) > 0
                ? audioRange.start : sourceStart
            let overlapEnd = CMTimeCompare(audioEnd, sourceEnd) < 0
                ? audioEnd : sourceEnd

            guard CMTimeCompare(overlapEnd, overlapStart) > 0 else { continue }

            let clippedRange = CMTimeRange(
                start: overlapStart,
                duration: CMTimeSubtract(overlapEnd, overlapStart)
            )

            guard let compositionAudio = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { continue }

            try compositionAudio.insertTimeRange(
                clippedRange,
                of: audioTrack,
                at: CMTimeSubtract(overlapStart, sourceStart)
            )
        }

        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw Failure.export("Не удалось создать экспорт.")
        }

        try? FileManager.default.removeItem(at: destination)
        session.outputURL = destination
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously {
                continuation.resume()
            }
        }

        guard session.status == .completed else {
            throw Failure.export(session.error?.localizedDescription ?? "Ошибка экспорта.")
        }
    }
}
