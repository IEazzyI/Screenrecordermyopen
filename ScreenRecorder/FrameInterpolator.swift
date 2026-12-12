import AVFoundation
import CoreImage

/// Достройка кадров 30 → 60 FPS: между двумя соседними кадрами вставляется их смесь 50/50.
/// Работает на любом iPhone. Это не оптический поток, поэтому на быстром движении возможен лёгкий «призрак».
enum FrameInterpolator {

    enum Failure: LocalizedError {
        case noVideo
        case reader(String)
        case writer(String)
        case export(String)

        var errorDescription: String? {
            switch self {
            case .noVideo: return "В файле нет видеодорожки."
            case .reader(let m): return "Не удалось прочитать видео: \(m)"
            case .writer(let m): return "Не удалось записать видео: \(m)"
            case .export(let m): return "Не удалось собрать файл со звуком: \(m)"
            }
        }
    }

    /// Создаёт в `destination` копию записи, где между кадрами с интервалом ~1/30 с добавлены промежуточные.
    static func interpolateTo60(source: URL, destination: URL, progress: @escaping (Double) -> Void) async throws {
        let readable = readableURL(for: source)
        defer { if readable != source { try? FileManager.default.removeItem(at: readable) } }

        let asset = AVURLAsset(url: readable)
        // AVFoundation определяет формат по расширению, поэтому промежуточный файл обязан быть .mp4.
        let videoOnly = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: videoOnly) }

        try await renderVideo(asset: asset, to: videoOnly, progress: progress)
        try await mux(video: videoOnly, audioFrom: asset, to: destination)
    }

    /// Если расширение файла не совпадает с настоящим контейнером (видео из «Фото» — .mov, а названо .mp4),
    /// AVFoundation не откроет его («Cannot Open»). Тогда читаем через ссылку с правильным расширением.
    private static func readableURL(for url: URL) -> URL {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return url }
        let head = (try? handle.read(upToCount: 12)) ?? Data()
        try? handle.close()

        let isQuickTime = head.count == 12
            && head.subdata(in: 4..<8) == Data("ftyp".utf8)
            && head.subdata(in: 8..<12) == Data("qt  ".utf8)
        let ext = isQuickTime ? "mov" : "mp4"
        guard url.pathExtension.lowercased() != ext else { return url }

        let link = FileManager.default.temporaryDirectory.appendingPathComponent("src-\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
            return link
        } catch {
            return url
        }
    }

    // MARK: - Видео

    private static func renderVideo(asset: AVURLAsset, to url: URL, progress: @escaping (Double) -> Void) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let sourceRate = try await track.load(.estimatedDataRate)
        let duration = max(try await asset.load(.duration).seconds, 0.001)

        let width = Int(size.width), height = Int(size.height)
        // Кадров станет почти вдвое больше, поэтому битрейт тоже повышаем.
        let bitrate = Int(min(max(sourceRate * 1.5, 4_000_000), 60_000_000))

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.reader("нельзя добавить выход чтения") }
        reader.add(output)

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: 60
            ]
        ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw Failure.writer("нельзя добавить вход записи") }
        writer.add(input)

        guard reader.startReading() else { throw Failure.reader(reader.error?.localizedDescription ?? "?") }
        guard writer.startWriting() else { throw Failure.writer(writer.error?.localizedDescription ?? "?") }

        let context = CIContext()
        var started = false
        var previous: (buffer: CVPixelBuffer, time: CMTime)?

        func append(_ buffer: CVPixelBuffer, at time: CMTime) async throws {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw Failure.writer(writer.error?.localizedDescription ?? "?") }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw Failure.writer(writer.error?.localizedDescription ?? "?")
            }
        }

        while reader.status == .reading, let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample)

            if !started {
                writer.startSession(atSourceTime: time)
                started = true
            }

            if let previous {
                let gap = CMTimeGetSeconds(CMTimeSubtract(time, previous.time))
                // Вставляем кадр только там, где интервал близок к 30 FPS (а не пауза статичного экрана).
                if gap >= 0.022, gap <= 0.055,
                   let blended = blend(previous.buffer, buffer, adaptor: adaptor, context: context) {
                    let mid = CMTimeAdd(previous.time, CMTime(seconds: gap / 2, preferredTimescale: 90_000))
                    try await append(blended, at: mid)
                }
            }

            try await append(buffer, at: time)
            previous = (buffer, time)
            progress(min(time.seconds / duration, 1))
        }

        if reader.status == .failed { throw Failure.reader(reader.error?.localizedDescription ?? "?") }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure.writer(writer.error?.localizedDescription ?? "?") }
    }

    private static func blend(_ a: CVPixelBuffer, _ b: CVPixelBuffer,
                              adaptor: AVAssetWriterInputPixelBufferAdaptor, context: CIContext) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return nil }

        guard let filter = CIFilter(name: "CIDissolveTransition") else { return nil }
        filter.setValue(CIImage(cvPixelBuffer: a), forKey: kCIInputImageKey)
        filter.setValue(CIImage(cvPixelBuffer: b), forKey: kCIInputTargetImageKey)
        filter.setValue(0.5, forKey: kCIInputTimeKey)
        guard let image = filter.outputImage else { return nil }

        context.render(image, to: out)
        return out
    }

    // MARK: - Звук

    /// Собирает итоговый MP4: новое видео + звуковые дорожки исходного файла без перекодирования.
    private static func mux(video: URL, audioFrom original: AVURLAsset, to destination: URL) async throws {
        let videoAsset = AVURLAsset(url: video)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }

        let composition = AVMutableComposition()
        let videoRange = try await videoTrack.load(.timeRange)
        guard let compVideo = composition.addMutableTrack(withMediaType: .video,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure.export("нет видеодорожки композиции")
        }
        try compVideo.insertTimeRange(videoRange, of: videoTrack, at: videoRange.start)
        compVideo.preferredTransform = try await videoTrack.load(.preferredTransform)

        for audioTrack in try await original.loadTracks(withMediaType: .audio) {
            let range = try await audioTrack.load(.timeRange)
            guard let compAudio = composition.addMutableTrack(withMediaType: .audio,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            try? compAudio.insertTimeRange(range, of: audioTrack, at: range.start)
        }

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure.export("не удалось создать экспорт")
        }
        try? FileManager.default.removeItem(at: destination)
        session.outputURL = destination
        session.outputFileType = .mp4

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { continuation.resume() }
        }
        guard session.status == .completed else {
            throw Failure.export(session.error?.localizedDescription ?? "?")
        }
    }
}
