import Foundation
import AVFoundation
import CoreVideo
import CoreImage
import RifeMetal

enum FrameInterpolator {

    /// Целевая частота кадров после достройки.
    struct Options {
        var targetFPS: Int
        /// Увеличить до этой короткой стороны (0 — не увеличивать).
        var upscaleShortSide: Int = 0
    }

    enum Failure: LocalizedError {
        case noVideo
        case reader(String)
        case writer(String)
        case export(String)
        case model(String)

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
            }
        }
    }

    static func process(
        source: URL,
        destination: URL,
        options: Options,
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
            .appendingPathComponent("rife-\(UUID().uuidString).mp4")

        defer {
            try? FileManager.default.removeItem(at: videoOnly)
        }

        // targetFPS == 0 — режим «только увеличение»: частота остаётся как у исходника, нейросеть не нужна.
        let useRife = options.targetFPS > 0
        var fps = options.targetFPS
        if !useRife {
            let nominal = try await asset.loadTracks(withMediaType: .video).first?
                .load(.nominalFrameRate) ?? 30
            fps = max(Int(nominal.rounded()), 1)
        }

        try await renderVideo(
            asset: asset,
            destination: videoOnly,
            targetFPS: fps,
            useRife: useRife,
            upscaleShortSide: options.upscaleShortSide,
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

        guard url.pathExtension.lowercased() != ext else {
            return url
        }

        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rife-source-\(UUID().uuidString).\(ext)"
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

    // MARK: - Увеличение

    private static func outputSize(width: Int, height: Int, upscaleShortSide: Int) -> (width: Int, height: Int) {
        let shortSide = min(width, height)
        guard upscaleShortSide > shortSide else { return (width, height) }
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        let scale = Double(upscaleShortSide) / Double(shortSide)
        return (even(Double(width) * scale), even(Double(height) * scale))
    }

    /// Lanczos + лёгкая резкость; результат кладётся в буфер из пула кодировщика.
    private static func upscale(
        _ buffer: CVPixelBuffer,
        to size: (width: Int, height: Int),
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        context: CIContext
    ) throws -> CVPixelBuffer {
        guard let pool = adaptor.pixelBufferPool else {
            throw Failure.writer("Нет пула буферов кодировщика.")
        }
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created) == kCVReturnSuccess,
              let output = created else {
            throw Failure.writer("Не удалось выделить буфер кадра.")
        }

        let source = CIImage(cvPixelBuffer: buffer)
        let scaleX = Double(size.width) / Double(CVPixelBufferGetWidth(buffer))
        let scaleY = Double(size.height) / Double(CVPixelBufferGetHeight(buffer))

        var image = source
        if let lanczos = CIFilter(name: "CILanczosScaleTransform") {
            lanczos.setValue(source, forKey: kCIInputImageKey)
            lanczos.setValue(scaleY, forKey: kCIInputScaleKey)
            lanczos.setValue(scaleX / scaleY, forKey: kCIInputAspectRatioKey)
            image = lanczos.outputImage ?? source
        }
        if let sharpen = CIFilter(name: "CISharpenLuminance") {
            sharpen.setValue(image, forKey: kCIInputImageKey)
            sharpen.setValue(0.4, forKey: kCIInputSharpnessKey)
            image = sharpen.outputImage ?? image
        }

        context.render(
            image.cropped(to: CGRect(x: 0, y: 0, width: size.width, height: size.height)),
            to: output
        )
        return output
    }

    // MARK: - RIFE обработка

    private static func renderVideo(
        asset: AVURLAsset,
        destination: URL,
        targetFPS: Int,
        useRife: Bool,
        upscaleShortSide: Int,
        progress: @escaping (Double) -> Void
    ) async throws {

        let outputFPS = Double(targetFPS)
        let ciContext = CIContext()
        var targetSize: (width: Int, height: Int) = (0, 0)
        var needsUpscale = false
        let timescale = CMTimeScale(targetFPS * 1000)

        guard let track = try await asset.loadTracks(
            withMediaType: .video
        ).first else {
            throw Failure.noVideo
        }

        let transform = try await track.load(.preferredTransform)
        let sourceRate = try await track.load(.estimatedDataRate)
        let sourceRange = try await track.load(.timeRange)

        let duration = max(sourceRange.duration.seconds, 0.001)

        let targetFrameCount = Int(
            ceil(duration * outputFPS)
        )

        let reader = try AVAssetReader(asset: asset)

        let readerOutput = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA
            ]
        )

        guard reader.canAdd(readerOutput) else {
            throw Failure.reader("Не удалось создать видеовыход.")
        }

        reader.add(readerOutput)

        try? FileManager.default.removeItem(at: destination)

        guard reader.startReading() else {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "Неизвестная ошибка."
            )
        }

        var writer: AVAssetWriter?
        var videoInput: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?

        var interpolator: RifeInterpolator?
        var stream: RifeStream?
        var previousFrame: CVPixelBuffer?

        var firstSourceTime: Double?
        var previousSourceTime: Double?

        var nextFrameIndex = 0
        var lastFrame: CVPixelBuffer?

        // Кадр номер index ровно в момент index / fps.
        func outputTime(_ index: Int) -> CMTime {
            CMTime(
                value: CMTimeValue(index) * 1000,
                timescale: timescale
            )
        }

        func append(
            _ rawBuffer: CVPixelBuffer,
            at time: CMTime
        ) async throws {

            guard let writer,
                  let videoInput,
                  let adaptor else {
                throw Failure.writer("Видеозапись не инициализирована.")
            }

            let buffer = needsUpscale
                ? try upscale(rawBuffer, to: targetSize, adaptor: adaptor, context: ciContext)
                : rawBuffer

            while !videoInput.isReadyForMoreMediaData {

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

            guard adaptor.append(
                buffer,
                withPresentationTime: time
            ) else {
                throw Failure.writer(
                    writer.error?.localizedDescription ?? "Не удалось добавить кадр."
                )
            }
        }

        while let sample = readerOutput.copyNextSampleBuffer() {

            if Task.isCancelled {
                throw CancellationError()
            }

            guard let frame = CMSampleBufferGetImageBuffer(sample) else {
                continue
            }

            let sampleTime =
                CMSampleBufferGetPresentationTimeStamp(sample).seconds

            lastFrame = frame

            // Первый кадр: создаём кодировщик и загружаем RIFE.
            if writer == nil {

                let sourceWidth = CVPixelBufferGetWidth(frame)
                let sourceHeight = CVPixelBufferGetHeight(frame)

                targetSize = outputSize(
                    width: sourceWidth,
                    height: sourceHeight,
                    upscaleShortSide: upscaleShortSide
                )
                needsUpscale = targetSize.width != sourceWidth || targetSize.height != sourceHeight
                let width = targetSize.width
                let height = targetSize.height

                let pixelRatio = Double(width * height) / Double(sourceWidth * sourceHeight)
                let bitrate = Int(
                    min(
                        max(Double(sourceRate) * 2 * pixelRatio, 8_000_000),
                        100_000_000
                    )
                )

                let newWriter = try AVAssetWriter(
                    url: destination,
                    fileType: .mp4
                )

                let input = AVAssetWriterInput(
                    mediaType: .video,
                    outputSettings: [
                        AVVideoCodecKey: AVVideoCodecType.hevc,
                        AVVideoWidthKey: width,
                        AVVideoHeightKey: height,
                        AVVideoCompressionPropertiesKey: [
                            AVVideoAverageBitRateKey: bitrate,
                            AVVideoExpectedSourceFrameRateKey: targetFPS,
                            AVVideoMaxKeyFrameIntervalKey: targetFPS
                        ]
                    ]
                )

                input.transform = transform
                input.mediaTimeScale = timescale

                let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: input,
                    sourcePixelBufferAttributes: [
                        kCVPixelBufferPixelFormatTypeKey as String:
                            kCVPixelFormatType_32BGRA,
                        kCVPixelBufferWidthKey as String: width,
                        kCVPixelBufferHeightKey as String: height,
                        kCVPixelBufferMetalCompatibilityKey as String: true,
                        kCVPixelBufferIOSurfacePropertiesKey as String:
                            [:] as [String: Any]
                    ]
                )

                guard newWriter.canAdd(input) else {
                    throw Failure.writer("Нельзя добавить видеодорожку.")
                }

                newWriter.add(input)

                guard newWriter.startWriting() else {
                    throw Failure.writer(
                        newWriter.error?.localizedDescription ?? "Ошибка запуска."
                    )
                }

                newWriter.startSession(atSourceTime: .zero)

                // Баланс качества и скорости.
                if useRife {
                    let rife = try RifeInterpolator(
                        configuration: .bundled(
                            qualityTier: .balanced
                        )
                    )

                    // Нейросеть работает в исходном размере, увеличение — на выходе.
                    let rifeStream = try rife.makeStream(
                        width: sourceWidth,
                        height: sourceHeight
                    )

                    // Первый push только заполняет кэш модели.
                    _ = try rifeStream.push(
                        frame,
                        timesteps: []
                    )

                    interpolator = rife
                    stream = rifeStream
                }

                writer = newWriter
                videoInput = input
                adaptor = pixelAdaptor

                firstSourceTime = sampleTime
                previousSourceTime = 0

                try await append(
                    frame,
                    at: outputTime(0)
                )

                nextFrameIndex = 1
                previousFrame = frame

                continue
            }

            guard let origin = firstSourceTime,
                  let previousTime = previousSourceTime else {
                continue
            }

            let currentTime = sampleTime - origin
            let gap = currentTime - previousTime

            guard gap > 0 else {
                continue
            }

            struct FrameTarget {
                let index: Int
                let timestep: Float?
                var usePrevious = false
            }

            var targets: [FrameTarget] = []
            var timesteps: [Float] = []

            // Собираем все временные точки между двумя исходными кадрами.
            while nextFrameIndex < targetFrameCount {

                let targetTime =
                    Double(nextFrameIndex) / outputFPS

                if targetTime > currentTime + 0.0000001 {
                    break
                }

                let fraction =
                    (targetTime - previousTime) / gap

                if fraction >= 0.99999 {

                    // При совпадении используем настоящий исходный кадр.
                    targets.append(
                        FrameTarget(
                            index: nextFrameIndex,
                            timestep: nil
                        )
                    )

                } else if fraction > 0 && !useRife {

                    // Без нейросети берём ближайший настоящий кадр.
                    targets.append(
                        FrameTarget(
                            index: nextFrameIndex,
                            timestep: nil,
                            usePrevious: fraction < 0.5
                        )
                    )

                } else if fraction > 0 {

                    let t = Float(fraction)

                    targets.append(
                        FrameTarget(
                            index: nextFrameIndex,
                            timestep: t
                        )
                    )

                    timesteps.append(t)
                }

                nextFrameIndex += 1
            }

            // RIFE вычисляет все необходимые промежуточные кадры.
            // Порядок результатов совпадает с порядком timesteps.
            let generated = try stream?.push(
                frame,
                timesteps: timesteps
            ) ?? []

            var generatedIndex = 0

            for target in targets {

                let outputFrame: CVPixelBuffer

                if target.timestep == nil {
                    outputFrame = target.usePrevious ? (previousFrame ?? frame) : frame
                } else {
                    guard generatedIndex < generated.count else {
                        throw Failure.model(
                            "Модель вернула недостаточно кадров."
                        )
                    }

                    outputFrame = generated[generatedIndex]
                    generatedIndex += 1
                }

                try await append(
                    outputFrame,
                    at: outputTime(target.index)
                )
            }

            previousSourceTime = currentTime
            previousFrame = frame

            progress(
                min(max(currentTime / duration, 0), 1)
            )
        }

        if reader.status == .failed {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "Ошибка чтения."
            )
        }

        guard let writer,
              let videoInput,
              let lastFrame else {
            throw Failure.noVideo
        }

        // Дозаполняем последние интервалы до конца исходной длительности.
        while nextFrameIndex < targetFrameCount {

            try await append(
                lastFrame,
                at: outputTime(nextFrameIndex)
            )

            nextFrameIndex += 1
        }

        progress(1)

        videoInput.markAsFinished()

        await writer.finishWriting()

        guard writer.status == .completed else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "Не удалось завершить видео."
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

        guard let videoTrack = try await videoAsset.loadTracks(
            withMediaType: .video
        ).first else {
            throw Failure.noVideo
        }

        guard let sourceVideoTrack = try await original.loadTracks(
            withMediaType: .video
        ).first else {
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

        compositionVideo.preferredTransform =
            try await videoTrack.load(.preferredTransform)

        let sourceStart = sourceVideoRange.start
        let sourceEnd = CMTimeRangeGetEnd(sourceVideoRange)

        for audioTrack in try await original.loadTracks(
            withMediaType: .audio
        ) {

            let audioRange = try await audioTrack.load(.timeRange)
            let audioEnd = CMTimeRangeGetEnd(audioRange)

            let overlapStart =
                CMTimeCompare(audioRange.start, sourceStart) > 0
                ? audioRange.start
                : sourceStart

            let overlapEnd =
                CMTimeCompare(audioEnd, sourceEnd) < 0
                ? audioEnd
                : sourceEnd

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
