import Foundation
import AVFoundation

enum VideoDiagnostics {
    static func inspect(url: URL, capture: CaptureDiagnostics?) async throws -> String {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw FrameInterpolator.Failure.noVideo
        }
        let range = try await track.load(.timeRange)
        let duration = range.duration.seconds
        let size = try await track.load(.naturalSize)
        let rate = try await track.load(.estimatedDataRate)
        let nominal = try await track.load(.nominalFrameRate)
        // Compressed samples: count frames without decoding to full-size pixel buffers.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw FrameInterpolator.Failure.reader("Нет доступа к видеодорожке.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? FrameInterpolator.Failure.reader("Не удалось прочитать кадры.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var count = 0
        while let samples = output.copyNextSampleBuffer() {
            count += CMSampleBufferGetNumSamples(samples)
            if Task.isCancelled { throw CancellationError() }
        }
        guard reader.status == .completed else { throw reader.error ?? FrameInterpolator.Failure.reader("Не удалось посчитать кадры.") }
        let fps = duration.isFinite && duration > 0 ? Double(count) / duration : 0
        var lines = [
            "Размер: \(Int(abs(size.width))) × \(Int(abs(size.height)))",
            String(format: "Средний FPS: %.2f · заявленный: %.2f", fps, nominal),
            "Кадров в файле: \(count)",
            String(format: "Битрейт видео: ≈ %.2f Мбит/с", Double(rate) / 1_000_000),
            String(format: "Длительность видео: %.3f с", duration)
        ]
        let audio = try await asset.loadTracks(withMediaType: .audio)
        lines.append("Аудиодорожек: \(audio.count)")
        for (i, audioTrack) in audio.enumerated() {
            let a = try await audioTrack.load(.timeRange)
            let offset = CMTimeSubtract(a.start, range.start).seconds
            let endDelta = CMTimeSubtract(CMTimeRangeGetEnd(a), CMTimeRangeGetEnd(range)).seconds
            lines.append(String(format: "Звук %d: старт %+.3f с · конец %+.3f с", i + 1, offset, endDelta))
        }
        if let c = capture {
            lines += ["Запрос: \(c.requestedFPS) FPS · \(c.codec)",
                      String(format: "Целевой битрейт: %.1f Мбит/с", Double(c.requestedBitrate) / 1_000_000),
                      "ReplayKit: \(c.received) · записано \(c.written)",
                      "Ограничитель FPS: \(c.pacedOut) · перегрузка: \(c.busyDrops)",
                      "Ошибки видеокадров: \(c.appendFailures) · пропуски аудио: \(c.audioDrops)"]
        } else {
            lines.append("Статистика захвата недоступна (импорт или запись без App Group).")
        }
        return lines.joined(separator: "\n")
    }
}
