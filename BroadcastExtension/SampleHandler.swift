import ReplayKit
import AVFoundation
import Photos
import VideoToolbox

/// Расширение записи экрана: получает кадры и звук от системы и пишет их в MP4.
/// Если есть общая папка App Group, файл кладётся туда; иначе сохраняется прямо в «Фото».
/// Лимит памяти расширения ~50 МБ, поэтому пишем потоком на диск.
final class SampleHandler: RPBroadcastSampleHandler {

    /// Система показывает только NSError с локализованным описанием, поэтому ошибки отдаём так.
    private static func failure(_ message: String) -> NSError {
        NSError(domain: "ScreenRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private var savesToPhotos = false
    private var settings = RecordingSettings()

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var appAudioInput: AVAssetWriterInput?
    private var micInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var sessionStart: CMTime?
    private var pacer = FramePacer(fps: 60)
    private var diagnostics = CaptureDiagnostics(requestedFPS: 60)
    private var stopped = false
    private var tempURL: URL?
    private var finalURL: URL?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        stopped = false
        settings = RecordingSettings.load()
        settings.fps = min(60, max(15, settings.fps))
        pacer = FramePacer(fps: settings.fps)
        diagnostics = CaptureDiagnostics(requestedFPS: settings.fps)
        let name = "Recording-\(Self.timestamp())-\(UUID().uuidString.prefix(6)).mp4"

        if let temp = Shared.tempDirectory, let finalDir = Shared.recordingsDirectory {
            tempURL = temp.appendingPathComponent(name)
            finalURL = finalDir.appendingPathComponent(name)
            return
        }

        // Общей папки нет (сертификат без App Groups): сохраняем в «Фото».
        savesToPhotos = true
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            let answered = DispatchSemaphore(value: 0)
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
                status = newStatus
                answered.signal()
            }
            _ = answered.wait(timeout: .now() + 20)
        }
        guard status == .authorized || status == .limited else {
            failCapture("Нет доступа к «Фото» (статус \(status.rawValue)). Открой Настройки → Screen Recorder → Фото и разреши добавление, затем начни запись снова.")
            return
        }
        tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard !stopped, CMSampleBufferDataIsReady(sampleBuffer) else { return }

        switch sampleBufferType {
        case .video:
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

            diagnostics.received += 1
            guard pacer.shouldAccept(pts.seconds) else {
                diagnostics.pacedOut += 1
                return
            }
            if writer == nil, !setUpWriter(from: sampleBuffer) {
                failCapture("Не удалось запустить кодировщик. Попробуй другое разрешение или кодек.")
                return
            }
            guard let writer, writer.status == .writing else {
                failCapture(writer?.error?.localizedDescription ?? "Кодировщик остановился.")
                return
            }
            if !sessionStarted {
                writer.startSession(atSourceTime: pts)
                sessionStart = pts
                sessionStarted = true
            }
            guard let input = videoInput, input.isReadyForMoreMediaData else {
                diagnostics.busyDrops += 1
                return
            }
            if input.append(sampleBuffer) {
                diagnostics.written += 1
                if diagnostics.firstPTS == nil { diagnostics.firstPTS = pts.seconds }
                diagnostics.lastPTS = pts.seconds
            } else {
                diagnostics.appendFailures += 1
                if writer.status == .failed {
                    failCapture(writer.error?.localizedDescription ?? "Не удалось записать кадр.")
                }
            }
        case .audioApp:
            appendAudio(sampleBuffer, to: appAudioInput)
        case .audioMic:
            appendAudio(sampleBuffer, to: micInput)
        @unknown default:
            break
        }
    }

    override func broadcastFinished() {
        guard let writer, let tempURL else { return }

        if writer.status == .writing {
            videoInput?.markAsFinished()
            appAudioInput?.markAsFinished()
            micInput?.markAsFinished()
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            guard done.wait(timeout: .now() + 20) == .success else {
                writer.cancelWriting()
                return
            }
        }

        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: tempURL)
            return
        }

        if savesToPhotos {
            let saved = DispatchSemaphore(value: 0)
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: tempURL)
            }, completionHandler: { success, error in
                if success { try? FileManager.default.removeItem(at: tempURL) }
                else { NSLog("VSR Фото: %@", error?.localizedDescription ?? "unknown") }
                saved.signal()
            })
            _ = saved.wait(timeout: .now() + 25)
            return
        }

        guard let finalURL else { return }

        // Сначала метаданные, потом сам файл: приложение ищет только .mp4.
        let meta = RecordingMeta(targetFPS: settings.interpolationFPS, quality: settings.quality)
        let statsURL = finalURL.deletingPathExtension().appendingPathExtension("capture.json")
        if let data = try? JSONEncoder().encode(diagnostics) {
            try? data.write(to: statsURL, options: .atomic)
        }
        let metaURL = finalURL.deletingPathExtension().appendingPathExtension("json")
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: metaURL, options: .atomic)
        }
        do { try FileManager.default.moveItem(at: tempURL, to: finalURL) }
        catch { NSLog("VSR move: %@", error.localizedDescription) }
    }

    // MARK: - Writer

    private func setUpWriter(from sampleBuffer: CMSampleBuffer) -> Bool {
        guard let tempURL, let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return false }
        let dims = CMVideoFormatDescriptionGetDimensions(format)
        let (width, height) = Self.outputSize(sourceWidth: Int(dims.width), sourceHeight: Int(dims.height),
                                              shortSide: settings.resolution.shortSide)

        guard let writer = try? AVAssetWriter(url: tempURL, fileType: .mp4) else { return false }

        // Авто-битрейт зависит от числа пикселей и частоты кадров: в быстрых сценах
        // низкого битрейта не хватает, и картинка «мылится».
        let bitsPerPixel = settings.useHEVC ? 0.18 : 0.24
        let autoBitrate = min(max(Int(Double(width * height) * Double(settings.fps) * bitsPerPixel), 4_000_000), 100_000_000)
        let bitrate = settings.bitrateMbps > 0 ? min(settings.bitrateMbps, 100) * 1_000_000 : autoBitrate
        diagnostics.requestedBitrate = bitrate
        diagnostics.codec = settings.useHEVC ? "HEVC" : "H.264"

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: settings.fps,
            // Ограничение GOP и по кадрам, и по времени для VFR.
            AVVideoMaxKeyFrameIntervalKey: settings.fps * 2,
            AVVideoMaxKeyFrameIntervalDurationKey: 2.0,
            // Без B-кадров кодировщик не копит задержку и не роняет кадры.
            AVVideoAllowFrameReorderingKey: false
        ]
        if settings.useHEVC {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String
        } else {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            compression[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC
        }

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: settings.useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoCompressionPropertiesKey: compression
        ])
        video.expectsMediaDataInRealTime = true

        let appAudio = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.audioSettings(channels: 2))
        appAudio.expectsMediaDataInRealTime = true

        let mic = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.audioSettings(channels: 1))
        mic.expectsMediaDataInRealTime = true

        guard writer.canAdd(video) else { return false }
        writer.add(video)
        if writer.canAdd(appAudio) { writer.add(appAudio); self.appAudioInput = appAudio }
        if writer.canAdd(mic) { writer.add(mic); self.micInput = mic }
        guard writer.startWriting() else { return false }
        self.writer = writer
        self.videoInput = video
        return true
    }

    /// Масштабирует кадр так, чтобы короткая сторона стала равна `shortSide` (не увеличивая), стороны чётные.
    private static func outputSize(sourceWidth: Int, sourceHeight: Int, shortSide: Int?) -> (Int, Int) {
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        guard let shortSide, shortSide < min(sourceWidth, sourceHeight) else {
            return (even(Double(sourceWidth)), even(Double(sourceHeight)))
        }
        let scale = Double(shortSide) / Double(min(sourceWidth, sourceHeight))
        return (even(Double(sourceWidth) * scale), even(Double(sourceHeight) * scale))
    }

    private func appendAudio(_ sampleBuffer: CMSampleBuffer, to input: AVAssetWriterInput?) {
        guard sessionStarted, writer?.status == .writing, let sessionStart,
              CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), sessionStart) >= 0,
              let input, input.isReadyForMoreMediaData else {
            diagnostics.audioDrops += 1
            return
        }
        if !input.append(sampleBuffer) { diagnostics.audioDrops += 1 }
    }

    private func failCapture(_ message: String) {
        guard !stopped else { return }
        stopped = true
        finishBroadcastWithError(Self.failure(message))
    }

    private static func audioSettings(channels: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 128_000
        ]
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }
}
