import Foundation
import AVFoundation
import CoreVideo
import RifeMetal

enum FrameInterpolator {

    /// Целевая частота кадров после достройки.
    struct Options {
        var targetFPS: Int
        var quality: RecordingSettings.Quality = .balanced
        /// Если задано — обрабатывается только начало видео этой длины, без звука (для предпросмотра).
        var previewSeconds: Double?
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
        stage: @escaping (String) -> Void = { _ in },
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

        try await renderVideo(
            asset: asset,
            destination: videoOnly,
            targetFPS: min(max(options.targetFPS, 1), 120),
            quality: options.quality,
            previewSeconds: options.previewSeconds,
            stage: stage,
            progress: { progress($0 * 0.94) }
        )

        try Task.checkCancellation()
        stage("Завершаю файл…")
        if options.previewSeconds != nil {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: videoOnly, to: destination)
            progress(1)
            return
        }

        stage("Сохраняю звук и видео…")
        try await muxAudio(
            video: videoOnly,
            original: asset,
            destination: destination
        )
        try Task.checkCancellation()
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

    // MARK: - RIFE обработка

    private static func renderVideo(
        asset: AVURLAsset,
        destination: URL,
        targetFPS: Int,
        quality: RecordingSettings.Quality,
        previewSeconds: Double?,
        stage: @escaping (String) -> Void,
        progress: @escaping (Double) -> Void
    ) async throws {

        let outputFPS = Double(targetFPS)
        let timescale = CMTimeScale(targetFPS * 1000)

        guard let track = try await asset.loadTracks(
            withMediaType: .video
        ).first else {
            throw Failure.noVideo
        }

        let transform = try await track.load(.preferredTransform)
        let sourceRate = try await track.load(.estimatedDataRate)
        let sourceRange = try await track.load(.timeRange)

        let duration = min(sourceRange.duration.seconds, previewSeconds ?? .infinity)
        guard duration.isFinite, duration > 0 else { throw Failure.noVideo }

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

        readerOutput.alwaysCopiesSampleData = false
        reader.add(readerOutput)

        if let previewSeconds {
            reader.timeRange = CMTimeRange(
                start: sourceRange.start,
                duration: CMTime(seconds: min(previewSeconds, duration), preferredTimescale: 600_000)
            )
        }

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

        var firstSourceTime: Double?
        var previousSourceTime: Double?

        var nextFrameIndex = 0
        var lastFrame: CVPixelBuffer?
        var lastProgressUpdate: Double = 0
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if let writer, writer.status == .writing { writer.cancelWriting() }
            // Preserve the interpolator until the last stream operation has finished.
            withExtendedLifetime(interpolator) {}
        }

        // Кадр номер index ровно в момент index / fps.
        func outputTime(_ index: Int) -> CMTime {
            CMTime(
                value: CMTimeValue(index) * 1000,
                timescale: timescale
            )
        }

        func append(
            _ buffer: CVPixelBuffer,
            at time: CMTime
        ) async throws {

            guard let writer,
                  let videoInput,
                  let adaptor else {
                throw Failure.writer("Видеозапись не инициализирована.")
            }

            let startWaiting = ProcessInfo.processInfo.systemUptime
            try Task.checkCancellation()
            while !videoInput.isReadyForMoreMediaData {
                try Task.checkCancellation()
                if ProcessInfo.processInfo.systemUptime - startWaiting > 30 {
                    throw Failure.writer("Кодировщик не принимает кадры более 30 секунд.")
                }
                if writer.status != .writing {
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

            guard sampleTime.isFinite else { continue }

            // Первый кадр: создаём кодировщик и загружаем RIFE.
            if writer == nil {

                let width = CVPixelBufferGetWidth(frame)
                let height = CVPixelBufferGetHeight(frame)

                let rate = sourceRate.isFinite ? Double(sourceRate) : 0
                let bitrate = Int(min(max(max(rate * 1.5, Double(width * height) * outputFPS * 0.12), 8_000_000), 120_000_000))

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
                            AVVideoMaxKeyFrameIntervalKey: targetFPS * 2,
                            AVVideoAllowFrameReorderingKey: false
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
                writer = newWriter
                videoInput = input
                adaptor = pixelAdaptor
                stage("Загружаю нейросеть RIFE…")
                try Task.checkCancellation()

                // Баланс качества и скорости.
                let rife: RifeInterpolator
                switch quality {
                case .fast:
                    rife = try RifeInterpolator(configuration: .bundled(qualityTier: .fast))
                case .balanced:
                    rife = try RifeInterpolator(configuration: .bundled(qualityTier: .balanced))
                case .best:
                    rife = try RifeInterpolator(configuration: .bundled(qualityTier: .hq))
                }

                let rifeStream = try rife.makeStream(
                    width: width,
                    height: height
                )

                // Первый push только заполняет кэш модели.
                _ = try autoreleasepool { try rifeStream.push(frame, timesteps: []) }
                try Task.checkCancellation()
                interpolator = rife
                stream = rifeStream

                let sourceStart = sourceRange.start.seconds
                firstSourceTime = sourceStart.isFinite ? sourceStart : sampleTime
                previousSourceTime = max(0, sampleTime - (firstSourceTime ?? sampleTime))
                lastFrame = frame
                stage("Генерирую кадры…")
                repeat {
                    try await append(frame, at: outputTime(nextFrameIndex))
                    nextFrameIndex += 1
                } while nextFrameIndex < targetFrameCount && Double(nextFrameIndex) / outputFPS <= (previousSourceTime ?? 0)

                continue
            }

            guard let origin = firstSourceTime,
                  let previousTime = previousSourceTime,
                  let previousFrame = lastFrame,
                  let stream else { continue }

            let currentTime = sampleTime - origin
            let gap = currentTime - previousTime
            guard gap > 0 else { continue }

            // Long gaps are held, not expanded into huge GPU batches. For normal gaps,
            // cap the generated surfaces (~112 MiB at most, independent of input duration).
            // The stream advances once per source frame even if there are no targets.
            let upperIndex = min(targetFrameCount - 1, Int(floor((min(currentTime, duration) + 0.0000001) * outputFPS)))
            if gap > 0.30 {
                _ = try autoreleasepool { try stream.push(frame, timesteps: []) }
                while nextFrameIndex <= upperIndex {
                    let atCurrent = abs(Double(nextFrameIndex) / outputFPS - currentTime) < 0.000001
                    try await append(atCurrent ? frame : previousFrame, at: outputTime(nextFrameIndex))
                    nextFrameIndex += 1
                }
            } else {
                let indices = nextFrameIndex <= upperIndex ? Array(nextFrameIndex...upperIndex) : []
                let fractions = indices.map { min(max((Double($0) / outputFPS - previousTime) / gap, 0), 1) }
                let needed = fractions.enumerated().filter { $0.element > 0.00001 && $0.element < 0.99999 }
                let frameBytes = max(CVPixelBufferGetBytesPerRow(frame) * CVPixelBufferGetHeight(frame), 1)
                let cap = max(1, min(8, (112 * 1024 * 1024) / frameBytes))
                let selected = interpolationIndices(count: needed.count, limit: cap)
                let times = selected.map { Float(needed[$0].element) }
                let generated = try autoreleasepool { try stream.push(frame, timesteps: times) }
                guard generated.count == times.count else {
                    throw Failure.model("Модель вернула неверное число кадров.")
                }
                for (offset, index) in indices.enumerated() {
                    let fraction = fractions[offset]
                    var nearestFrame = fraction < 0.5 ? previousFrame : frame
                    var nearestDistance = min(fraction, 1 - fraction)
                    for (position, time) in times.enumerated() {
                        let distance = abs(fraction - Double(time))
                        if distance < nearestDistance {
                            nearestDistance = distance
                            nearestFrame = generated[position]
                        }
                    }
                    try await append(nearestFrame, at: outputTime(index))
                    nextFrameIndex = index + 1
                }
            }
            previousSourceTime = currentTime
            lastFrame = frame
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastProgressUpdate >= 0.15 {
                lastProgressUpdate = now
                progress(min(max(currentTime / duration, 0), 1))
            }
        }

        try Task.checkCancellation()
        if reader.status != .completed {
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
        stage("Завершаю видеодорожку…")
        try Task.checkCancellation()
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 600_000))
        videoInput.markAsFinished()
        await withTaskCancellationHandler(operation: {
            await writer.finishWriting()
        }, onCancel: { writer.cancelWriting() })
        try Task.checkCancellation()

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
        let sourceEnd = CMTimeMinimum(CMTimeRangeGetEnd(sourceVideoRange), CMTimeAdd(sourceStart, outputVideoRange.duration))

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

        try Task.checkCancellation()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { continuation.resume() }
            }
        }, onCancel: { session.cancelExport() })
        try Task.checkCancellation()

        guard session.status == .completed else {
            throw Failure.export(
                session.error?.localizedDescription ?? "Ошибка экспорта."
            )
        }
    }
}

