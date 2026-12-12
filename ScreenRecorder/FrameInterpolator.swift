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
    private static let upscaleFactor = 2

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
                return "Ошибка апскейла: \(message)"
            }
        }
    }

    // Имя метода сохранено для совместимости с RecordingStore.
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

        let upscaledURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("upscaled-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: upscaledURL)
        }

        // ЭТАП 1. Сначала полностью увеличиваем разрешение.
        try await upscaleVideo(
            asset: asset,
            destination: upscaledURL,
            progress: { value in progress(value * 0.5) }
        )

        // ЭТАП 2. Только после завершения этапа 1 запускаем RIFE.
        let upscaledAsset = AVURLAsset(url: upscaledURL)
        let interpolatedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("interpolated-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: interpolatedURL)
        }

        try await interpolateVideo(
            asset: upscaledAsset,
            destination: interpolatedURL,
            progress: { value in progress(0.5 + value * 0.45) }
        )

        // Звук добавляем один раз, после обоих этапов.
        try await muxAudio(
            video: interpolatedURL,
            original: asset,
            destination: destination
        )

        progress(1)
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

        let requiredExtension = isMOV ? "mov" : "mp4"
        guard url.pathExtension.lowercased() != requiredExtension else {
            return url
        }

        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "source-\(UUID().uuidString).\(requiredExtension)"
            )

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

    // MARK: - Общие функции записи

    private static func waitUntilReady(
        writer: AVAssetWriter,
        input: AVAssetWriterInput
    ) async throws {
        while !input.isReadyForMoreMediaData {
            if Task.isCancelled {
                throw CancellationError()
            }

            if writer.status == .failed {
                throw Failure.writer(
                    writer.error?.localizedDescription ?? "Ошибка кодировщика."
                )
            }

            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private static func makePixelBuffer(
        pool: CVPixelBufferPool?
    ) throws -> CVPixelBuffer {
        guard let pool else {
            throw Failure.image("Не создан пул видеобуферов.")
        }

        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault,
            pool,
            &buffer
        )

        guard status == kCVReturnSuccess, let buffer else {
            throw Failure.image(
                "Не удалось получить буфер из пула. Код: \(status)."
            )
        }

        return buffer
    }

    private static func makeWriter(
        destination: URL,
        width: Int,
        height: Int,
        bitrate: Int,
        transform: CGAffineTransform
    ) throws -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor) {

        try? FileManager.default.removeItem(at: destination)

        let writer = try AVAssetWriter(url: destination, fileType: .mp4)

        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoExpectedSourceFrameRateKey: 120,
                    AVVideoMaxKeyFrameIntervalKey: 120
                ]
            ]
        )

        input.transform = transform
        input.mediaTimeScale = outputTimescale

        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: attributes
        )

        guard writer.canAdd(input) else {
            throw Failure.writer("Нельзя добавить видеодорожку.")
        }

        writer.add(input)

        guard writer.startWriting() else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "Не удалось запустить запись."
            )
        }

        writer.startSession(atSourceTime: .zero)
        return (writer, input, adaptor)
    }

    // MARK: - ЭТАП 1: апскейл 2x + резкость

    private static func upscaleVideo(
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

        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        )

        guard reader.canAdd(readerOutput) else {
            throw Failure.reader("Не удалось создать видеовыход для апскейла.")
        }

        reader.add(readerOutput)

        guard reader.startReading() else {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "Не удалось начать чтение."
            )
        }

        guard let metalDevice = MTLCreateSystemDefaultDevice() else {
            throw Failure.image("Metal GPU недоступен.")
        }

        let ciContext = CIContext(
            mtlDevice: metalDevice,
            options: [.cacheIntermediates: false]
        )

        var writer: AVAssetWriter?
        var input: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        var origin: Double?
        var frameNumber = 0

        while let sample = readerOutput.copyNextSampleBuffer() {
            if Task.isCancelled {
                throw CancellationError()
            }

            guard let sourceBuffer = CMSampleBufferGetImageBuffer(sample) else {
                continue
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if origin == nil {
                origin = pts

                let sourceWidth = CVPixelBufferGetWidth(sourceBuffer)
                let sourceHeight = CVPixelBufferGetHeight(sourceBuffer)
                let width = sourceWidth * upscaleFactor
                let height = sourceHeight * upscaleFactor
                let bitrate = Int(
                    min(max(sourceRate * 4, 16_000_000), 80_000_000)
                )

                let output = try makeWriter(
                    destination: destination,
                    width: width,
                    height: height,
                    bitrate: bitrate,
                    transform: transform
                )

                writer = output.0
                input = output.1
                adaptor = output.2
            }

            guard let writer, let input, let adaptor, let origin else {
                throw Failure.writer("Не удалось инициализировать апскейл.")
            }

            try await waitUntilReady(writer: writer, input: input)

            let sourceWidth = CVPixelBufferGetWidth(sourceBuffer)
            let sourceHeight = CVPixelBufferGetHeight(sourceBuffer)
            let width = sourceWidth * upscaleFactor
            let height = sourceHeight * upscaleFactor

            let poolBuffer = try makePixelBuffer(pool: adaptor.pixelBufferPool)

            let scaled = CIImage(cvPixelBuffer: sourceBuffer)
                .transformed(by: CGAffineTransform(
                    scaleX: CGFloat(upscaleFactor),
                    y: CGFloat(upscaleFactor)
                ))

            let sharpened = scaled.applyingFilter(
                "CIUnsharpMask",
                parameters: [
                    kCIInputRadiusKey: 1.2,
                    kCIInputIntensityKey: 0.45
                ]
            )

            ciContext.render(
                sharpened,
                to: poolBuffer,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )

            let relativeTime = max(0, pts - origin)
            let presentationTime = CMTime(
                seconds: relativeTime,
                preferredTimescale: outputTimescale
            )

            guard adaptor.append(poolBuffer, withPresentationTime: presentationTime) else {
                throw Failure.writer(
                    writer.error?.localizedDescription ?? "Не удалось записать увеличенный кадр."
                )
            }

            frameNumber += 1
            if frameNumber % 12 == 0 {
                progress(min(max(relativeTime / duration, 0), 1))
            }
        }

        if reader.status == .failed {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "Ошибка чтения при апскейле."
            )
        }

        guard let writer, let input else {
            throw Failure.noVideo
        }

        input.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "Не удалось завершить апскейл."
            )
        }

        progress(1)
    }

    // MARK: - ЭТАП 2: RIFE до 120 FPS

    private static func interpolateVideo(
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
            throw Failure.reader("Не удалось создать видеовыход для RIFE.")
        }

        reader.add(readerOutput)

        guard reader.startReading() else {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "Не удалось начать чтение для RIFE."
            )
        }

        var writer: AVAssetWriter?
        var input: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        var rife: RifeInterpolator?
        var stream: RifeStream?

        var firstPTS: Double?
        var previousTime: Double?
        var nextIndex = 0
        var lastFrame: CVPixelBuffer?

        func outputTime(_ index: Int) -> CMTime {
            CMTime(
                value: CMTimeValue(index * 5),
                timescale: outputTimescale
            )
        }

        while let sample = readerOutput.copyNextSampleBuffer() {
            if Task.isCancelled {
                throw CancellationError()
            }

            guard let frame = CMSampleBufferGetImageBuffer(sample) else {
                continue
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            lastFrame = frame

            if writer == nil {
                let width = CVPixelBufferGetWidth(frame)
                let height = CVPixelBufferGetHeight(frame)
                let bitrate = Int(
                    min(max(sourceRate * 2, 16_000_000), 80_000_000)
                )

                let output = try makeWriter(
                    destination: destination,
                    width: width,
                    height: height,
                    bitrate: bitrate,
                    transform: transform
                )

                let model = try RifeInterpolator(
                    configuration: .bundled(qualityTier: .balanced)
                )
                let rifeStream = try model.makeStream(width: width, height: height)
                _ = try rifeStream.push(frame, timesteps: [])

                writer = output.0
                input = output.1
                adaptor = output.2
                rife = model
                stream = rifeStream
                firstPTS = pts
                previousTime = 0

                try await appendRifeFrame(
                    frame,
                    index: 0,
                    writer: output.0,
                    input: output.1,
                    adaptor: output.2
                )

                nextIndex = 1
                continue
            }

            guard let writer, let input, let adaptor,
                  let origin = firstPTS,
                  let previous = previousTime,
                  let stream else {
                continue
            }

            let current = pts - origin
            let interval = current - previous
            guard interval > 0 else {
                continue
            }

            struct Target {
                let index: Int
                let needsGeneratedFrame: Bool
            }

            var targets: [Target] = []
            var timesteps: [Float] = []

            while nextIndex < targetFrameCount {
                let targetTime = Double(nextIndex) / outputFPS
                if targetTime > current + 0.0000001 {
                    break
                }

                let fraction = (targetTime - previous) / interval

                if fraction >= 0.99999 {
                    targets.append(Target(index: nextIndex, needsGeneratedFrame: false))
                } else if fraction > 0 {
                    targets.append(Target(index: nextIndex, needsGeneratedFrame: true))
                    timesteps.append(Float(fraction))
                }

                nextIndex += 1
            }

            let generated = try stream.push(frame, timesteps: timesteps)
            var generatedIndex = 0

            for target in targets {
                let outputFrame: CVPixelBuffer

                if target.needsGeneratedFrame {
                    guard generatedIndex < generated.count else {
                        throw Failure.model("RIFE вернул недостаточно промежуточных кадров.")
                    }
                    outputFrame = generated[generatedIndex]
                    generatedIndex += 1
                } else {
                    outputFrame = frame
                }

                try await appendRifeFrame(
                    outputFrame,
                    index: target.index,
                    writer: writer,
                    input: input,
                    adaptor: adaptor
                )
            }

            previousTime = current
            progress(min(max(current / duration, 0), 1))
        }

        if reader.status == .failed {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "Ошибка чтения на этапе RIFE."
            )
        }

        guard let writer, let input, let adaptor, let lastFrame else {
            throw Failure.noVideo
        }

        while nextIndex < targetFrameCount {
            try await appendRifeFrame(
                lastFrame,
                index: nextIndex,
                writer: writer,
                input: input,
                adaptor: adaptor
            )
            nextIndex += 1
        }

        input.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "Не удалось завершить RIFE."
            )
        }

        progress(1)
    }

    private static func appendRifeFrame(
        _ frame: CVPixelBuffer,
        index: Int,
        writer: AVAssetWriter,
        input: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) async throws {

        try await waitUntilReady(writer: writer, input: input)

        let output = try makePixelBuffer(pool: adaptor.pixelBufferPool)
        let width = CVPixelBufferGetWidth(frame)
        let height = CVPixelBufferGetHeight(frame)

        CVPixelBufferLockBaseAddress(frame, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])

        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        }

        guard let sourceBase = CVPixelBufferGetBaseAddress(frame),
              let destinationBase = CVPixelBufferGetBaseAddress(output) else {
            throw Failure.image("Не удалось получить адрес видеобуфера.")
        }

        let sourceBytesPerRow = CVPixelBufferGetBytesPerRow(frame)
        let destinationBytesPerRow = CVPixelBufferGetBytesPerRow(output)
        let bytesToCopy = min(sourceBytesPerRow, destinationBytesPerRow)

        for row in 0..<height {
            memcpy(
                destinationBase.advanced(by: row * destinationBytesPerRow),
                sourceBase.advanced(by: row * sourceBytesPerRow),
                bytesToCopy
            )
        }

        guard adaptor.append(output, withPresentationTime: CMTime(
            value: CMTimeValue(index * 5),
            timescale: outputTimescale
        )) else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "Не удалось записать кадр RIFE."
            )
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

        try compositionVideo.insertTimeRange(
            outputVideoRange,
            of: videoTrack,
            at: .zero
        )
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

            guard CMTimeCompare(overlapEnd, overlapStart) > 0 else {
                continue
            }

            let clippedRange = CMTimeRange(
                start: overlapStart,
                duration: CMTimeSubtract(overlapEnd, overlapStart)
            )

            guard let compositionAudio = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                continue
            }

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

        await withCheckedContinuation {
            (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously {
                continuation.resume()
            }
        }

        guard session.status == .completed else {
            throw Failure.export(
                session.error?.localizedDescription ?? "Ошибка экспорта."
            )
        }
    }
}
