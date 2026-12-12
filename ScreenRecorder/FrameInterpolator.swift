import AVFoundation
import CoreImage

/// Приводит запись к ровным 60 FPS при любой исходной частоте (20, 24, 30 или переменной, с микрофризами).
///
/// Для каждого момента сетки 1/60 с берутся два ближайших исходных кадра (до и после) и смешиваются
/// пропорционально положению момента между ними. Это не оптический поток, поэтому на быстром движении
/// возможен лёгкий «призрак». Очень длинные паузы (статичный экран) не смешиваются, кадр просто держится.
enum FrameInterpolator {

    /// Паузы длиннее этого значения (сек) считаем статикой и не смешиваем, а повторяем кадр.
    private static let holdThreshold = 0.35
    private static let outputFPS = 60.0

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

    /// Создаёт в `destination` копию записи с ровными 60 FPS.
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
        // Кадров станет больше, поэтому битрейт тоже повышаем.
        let bitrate = Int(min(max(sourceRate * 2, 6_000_000), 60_000_000))

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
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
        let step = 1.0 / outputFPS
        var startTime = CMTime.zero      // время первого кадра
        var origin = 0.0                 // то же в секундах
        var index = 0                    // номер следующего выходного кадра
        var previous: (buffer: CVPixelBuffer, time: Double)?

        func outputTime(_ i: Int) -> CMTime {
            CMTimeAdd(startTime, CMTime(value: CMTimeValue(i) * 1000, timescale: 60_000))
        }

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
            let sampleTime = CMSampleBufferGetPresentationTimeStamp(sample)
            let time = sampleTime.seconds

            // Первый кадр: от него отсчитывается ровная сетка 60 FPS.
            guard let prev = previous else {
                startTime = sampleTime
                origin = time
                writer.startSession(atSourceTime: sampleTime)
                try await append(buffer, at: outputTime(0))
                index = 1
                previous = (buffer, time)
                continue
            }

            let gap = time - prev.time
            guard gap > 0 else { continue }   // повтор метки времени

            // Заполняем все моменты сетки между предыдущим и текущим исходными кадрами.
            while origin + Double(index) * step <= time + 1e-9 {
                let moment = origin + Double(index) * step
                let frame: CVPixelBuffer
                if gap > holdThreshold {
                    // Длинная пауза: не выдумываем движение, держим предыдущий кадр.
                    frame = moment >= time - 1e-9 ? buffer : prev.buffer
                } else {
                    let weight = (moment - prev.time) / gap
                    if weight <= 0.02 {
                        frame = prev.buffer
                    } else if weight >= 0.98 {
                        frame = buffer
                    } else if let blended = blend(prev.buffer, buffer, weight: weight, adaptor: adaptor, context: context) {
                        frame = blended
                    } else {
                        frame = weight < 0.5 ? prev.buffer : buffer
                    }
                }
                try await append(frame, at: outputTime(index))
                index += 1
            }

            previous = (buffer, time)
            progress(min((time - origin) / duration, 1))
        }

        if reader.status == .failed { throw Failure.reader(reader.error?.localizedDescription ?? "?") }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure.writer(writer.error?.localizedDescription ?? "?") }
    }

    /// Смесь двух кадров: weight = 0 — только `a`, weight = 1 — только `b`.
    private static func blend(_ a: CVPixelBuffer, _ b: CVPixelBuffer, weight: Double,
                              adaptor: AVAssetWriterInputPixelBufferAdaptor, context: CIContext) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return nil }

        guard let filter = CIFilter(name: "CIDissolveTransition") else { return nil }
        filter.setValue(CIImage(cvPixelBuffer: a), forKey: kCIInputImageKey)
        filter.setValue(CIImage(cvPixelBuffer: b), forKey: kCIInputTargetImageKey)
        filter.setValue(weight, forKey: kCIInputTimeKey)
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
