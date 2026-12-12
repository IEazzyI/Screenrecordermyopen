
import AVFoundation
import CoreImage
import CoreVideo

/// Приводит видео к временной сетке 120 FPS.
/// Промежуточные кадры создаются смешиванием соседних кадров.
enum FrameInterpolator {

    private static let holdThreshold = 0.35
    private static let outputFPS = 120.0
    private static let outputTimescale: CMTimeScale = 120

    enum Failure: LocalizedError {
        case noVideo
        case reader(String)
        case writer(String)
        case export(String)

        var errorDescription: String? {
            switch self {
            case .noVideo:
                return "В файле нет видеодорожки."
            case .reader(let message):
                return "Не удалось прочитать видео: \(message)"
            case .writer(let message):
                return "Не удалось записать видео: \(message)"
            case .export(let message):
                return "Не удалось собрать файл со звуком: \(message)"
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
            .appendingPathComponent("video-\(UUID().uuidString).mp4")

        defer {
            try? FileManager.default.removeItem(at: videoOnly)
        }

        try await renderVideo(
            asset: asset,
            to: videoOnly,
            progress: progress
        )

        try await mux(
            video: videoOnly,
            audioFrom: asset,
            to: destination
        )
    }

    // MARK: - Определение формата

    private static func readableURL(for url: URL) -> URL {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return url
        }

        let head = (try? handle.read(upToCount: 12)) ?? Data()
        try? handle.close()

        let isQuickTime = head.count == 12
            && head.subdata(in: 4..<8) == Data("ftyp".utf8)
            && head.subdata(in: 8..<12) == Data("qt  ".utf8)

        let ext = isQuickTime ? "mov" : "mp4"

        guard url.pathExtension.lowercased() != ext else {
            return url
        }

        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent("src-\(UUID().uuidString).\(ext)")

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

    // MARK: - Видео

    private static func renderVideo(
        asset: AVURLAsset,
        to url: URL,
        progress: @escaping (Double) -> Void
    ) async throws {

        guard let track = try await asset.loadTracks(
            withMediaType: .video
        ).first else {
            throw Failure.noVideo
        }

        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let sourceRate = try await track.load(.estimatedDataRate)
        let sourceTimeRange = try await track.load(.timeRange)

        let duration = max(
            try await asset.load(.duration).seconds,
            0.001
        )

        let width = max(2, Int(abs(size.width)))
        let height = max(2, Int(abs(size.height)))

        let bitrate = Int(
            min(max(sourceRate * 2, 8_000_000), 80_000_000)
        )

        let reader = try AVAssetReader(asset: asset)

        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA
            ]
        )

        guard reader.canAdd(output) else {
            throw Failure.reader("нельзя добавить выход чтения")
        }

        reader.add(output)

        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(
            url: url,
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
                    AVVideoExpectedSourceFrameRateKey: 120,
                    AVVideoMaxKeyFrameIntervalKey: 120
                ]
            ]
        )

        input.transform = transform

        // ВАЖНО: временная шкала дорожки должна поддерживать 120 FPS.
        input.mediaTimeScale = outputTimescale

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )

        guard writer.canAdd(input) else {
            throw Failure.writer("нельзя добавить вход записи")
        }

        writer.add(input)

        guard reader.startReading() else {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "неизвестная ошибка"
            )
        }

        guard writer.startWriting() else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "неизвестная ошибка"
            )
        }

        let context = CIContext()

        let step = 1.0 / outputFPS

        // Выходная временная шкала начинается с нуля.
        let origin = sourceTimeRange.start.seconds
        let targetFrameCount = Int(ceil(duration * outputFPS))

        var index = 0

        var previous: (buffer: CVPixelBuffer, time: Double)?

        func outputTime(_ frameIndex: Int) -> CMTime {
            CMTime(
                value: CMTimeValue(frameIndex),
                timescale: outputTimescale
            )
        }

        func append(
            _ buffer: CVPixelBuffer,
            at time: CMTime
        ) async throws {

            while !input.isReadyForMoreMediaData {

                if writer.status == .failed {
                    throw Failure.writer(
                        writer.error?.localizedDescription ?? "ошибка записи"
                    )
                }

                if reader.status == .failed {
                    throw Failure.reader(
                        reader.error?.localizedDescription ?? "ошибка чтения"
                    )
                }

                try await Task.sleep(nanoseconds: 2_000_000)
            }

            guard adaptor.append(
                buffer,
                withPresentationTime: time
            ) else {
                throw Failure.writer(
                    writer.error?.localizedDescription ?? "ошибка добавления кадра"
                )
            }
        }

        while reader.status == .reading,
              let sample = output.copyNextSampleBuffer() {

            guard let buffer = CMSampleBufferGetImageBuffer(sample) else {
                continue
            }

            let sampleTime =
                CMSampleBufferGetPresentationTimeStamp(sample)

            let time = sampleTime.seconds

            guard let previousFrame = previous else {

                writer.startSession(atSourceTime: .zero)

                try await append(
                    buffer,
                    at: outputTime(0)
                )

                index = 1
                previous = (buffer, time)

                continue
            }

            let gap = time - previousFrame.time

            guard gap > 0 else {
                continue
            }

            // Создаём кадры на равномерной сетке 1/120 секунды.
            while index < targetFrameCount {
                let moment = origin + Double(index) * step

                if moment > time + 0.0000001 {
                    break
                }

                let weight = min(
                    max((moment - previousFrame.time) / gap, 0),
                    1
                )

                let frame: CVPixelBuffer

                if gap > holdThreshold {
                    frame = weight >= 0.98
                        ? buffer
                        : previousFrame.buffer

                } else if weight <= 0.02 {
                    frame = previousFrame.buffer

                } else if weight >= 0.98 {
                    frame = buffer

                } else if let blended = blend(
                    previousFrame.buffer,
                    buffer,
                    weight: weight,
                    adaptor: adaptor,
                    context: context
                ) {
                    frame = blended

                } else {
                    frame = weight < 0.5
                        ? previousFrame.buffer
                        : buffer
                }

                try await append(
                    frame,
                    at: outputTime(index)
                )

                index += 1
            }

            previous = (buffer, time)

            progress(
                min(max((time - origin) / duration, 0), 1)
            )
        }

        if reader.status == .failed {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "ошибка чтения"
            )
        }

        guard let lastFrame = previous?.buffer else {
            throw Failure.noVideo
        }

        // Заполняем оставшиеся интервалы последним кадром.
        // Длительность не должна увеличиваться в несколько раз.
        while index < targetFrameCount {
            try await append(
                lastFrame,
                at: outputTime(index)
            )
            index += 1
        }

        progress(1)

        input.markAsFinished()

        await writer.finishWriting()

        guard writer.status == .completed else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "ошибка завершения записи"
            )
        }
    }

    // MARK: - Смешивание кадров

    private static func blend(
        _ a: CVPixelBuffer,
        _ b: CVPixelBuffer,
        weight: Double,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        context: CIContext
    ) -> CVPixelBuffer? {

        guard let pool = adaptor.pixelBufferPool else {
            return nil
        }

        var out: CVPixelBuffer?

        guard CVPixelBufferPoolCreatePixelBuffer(
            nil,
            pool,
            &out
        ) == kCVReturnSuccess, let out else {
            return nil
        }

        guard let filter = CIFilter(
            name: "CIDissolveTransition"
        ) else {
            return nil
        }

        filter.setValue(
            CIImage(cvPixelBuffer: a),
            forKey: kCIInputImageKey
        )

        filter.setValue(
            CIImage(cvPixelBuffer: b),
            forKey: kCIInputTargetImageKey
        )

        filter.setValue(
            weight,
            forKey: kCIInputTimeKey
        )

        guard let image = filter.outputImage else {
            return nil
        }

        context.render(image, to: out)

        return out
    }

    // MARK: - Звук

    private static func mux(
        video: URL,
        audioFrom original: AVURLAsset,
        to destination: URL
    ) async throws {

        let videoAsset = AVURLAsset(url: video)

        guard let videoTrack = try await videoAsset.loadTracks(
            withMediaType: .video
        ).first else {
            throw Failure.noVideo
        }

        let composition = AVMutableComposition()

        let videoRange = try await videoTrack.load(.timeRange)

        guard let compVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw Failure.export(
                "нет видеодорожки композиции"
            )
        }

        try compVideo.insertTimeRange(
            videoRange,
            of: videoTrack,
            at: .zero
        )

        compVideo.preferredTransform =
            try await videoTrack.load(.preferredTransform)

        for audioTrack in try await original.loadTracks(
            withMediaType: .audio
        ) {

            let range = try await audioTrack.load(.timeRange)

            guard let compAudio = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                continue
            }

            let destinationTime = CMTimeSubtract(
                range.start,
                try await original.load(.duration).isValid
                    ? range.start
                    : .zero
            )

            try? compAudio.insertTimeRange(
                range,
                of: audioTrack,
                at: destinationTime
            )
        }

        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw Failure.export(
                "не удалось создать экспорт"
            )
        }

        try? FileManager.default.removeItem(at: destination)

        session.outputURL = destination
        session.outputFileType = .mp4

        await withCheckedContinuation {
            (continuation: CheckedContinuation<Void, Never>) in

            session.exportAsynchronously {
                continuation.resume()
            }
        }

        guard session.status == .completed else {
            throw Failure.export(
                session.error?.localizedDescription ?? "ошибка экспорта"
            )
        }
    }
}
