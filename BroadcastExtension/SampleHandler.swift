import ReplayKit
import AVFoundation

/// Расширение записи экрана: получает кадры и звук от системы и пишет их в MP4
/// в общую папку App Group. Лимит памяти расширения ~50 МБ, поэтому пишем потоком на диск.
final class SampleHandler: RPBroadcastSampleHandler {

    private enum SampleError: LocalizedError {
        case noContainer
        var errorDescription: String? { Shared.diagnostics }
    }

    private var settings = RecordingSettings()

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var appAudioInput: AVAssetWriterInput?
    private var micInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var lastVideoPTS: CMTime?
    private var tempURL: URL?
    private var finalURL: URL?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        guard let temp = Shared.tempDirectory, let finalDir = Shared.recordingsDirectory else {
            finishBroadcastWithError(SampleError.noContainer)
            return
        }
        settings = RecordingSettings.load()
        let name = "Recording-\(Self.timestamp()).mp4"
        tempURL = temp.appendingPathComponent(name)
        finalURL = finalDir.appendingPathComponent(name)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        switch sampleBufferType {
        case .video:
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

            // Ограничение частоты кадров: пропускаем кадры, пришедшие слишком рано.
            if let last = lastVideoPTS {
                let minInterval = 0.85 / Double(max(settings.fps, 1))
                if CMTimeGetSeconds(CMTimeSubtract(pts, last)) < minInterval { return }
            }

            if writer == nil, !setUpWriter(from: sampleBuffer) { return }
            guard let writer, writer.status == .writing else { return }
            if !sessionStarted {
                writer.startSession(atSourceTime: pts)
                sessionStarted = true
            }
            if let input = videoInput, input.isReadyForMoreMediaData {
                input.append(sampleBuffer)
                lastVideoPTS = pts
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
        guard let writer, let tempURL, let finalURL else { return }

        videoInput?.markAsFinished()
        appAudioInput?.markAsFinished()
        micInput?.markAsFinished()

        if writer.status == .writing {
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
        }

        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: tempURL)
            return
        }

        // Сначала метаданные, потом сам файл: приложение ищет только .mp4.
        let meta = RecordingMeta(fps: settings.fps, interpolateTo60: settings.interpolateTo60 && settings.fps < 60)
        let metaURL = finalURL.deletingPathExtension().appendingPathExtension("json")
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: metaURL, options: .atomic)
        }
        try? FileManager.default.moveItem(at: tempURL, to: finalURL)
    }

    // MARK: - Writer

    private func setUpWriter(from sampleBuffer: CMSampleBuffer) -> Bool {
        guard let tempURL, let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return false }
        let dims = CMVideoFormatDescriptionGetDimensions(format)
        let (width, height) = Self.outputSize(sourceWidth: Int(dims.width), sourceHeight: Int(dims.height),
                                              shortSide: settings.resolution.shortSide)

        guard let writer = try? AVAssetWriter(url: tempURL, fileType: .mp4) else { return false }

        let bitrate = settings.bitrateMbps > 0 ? settings.bitrateMbps * 1_000_000 : width * height * 3

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: settings.fps
            ]
        ])
        video.expectsMediaDataInRealTime = true

        let appAudio = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.audioSettings(channels: 2))
        appAudio.expectsMediaDataInRealTime = true

        let mic = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.audioSettings(channels: 1))
        mic.expectsMediaDataInRealTime = true

        for input in [video, appAudio, mic] where writer.canAdd(input) {
            writer.add(input)
        }

        guard writer.startWriting() else { return false }

        self.writer = writer
        self.videoInput = video
        self.appAudioInput = appAudio
        self.micInput = mic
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
        guard sessionStarted, writer?.status == .writing,
              let input, input.isReadyForMoreMediaData else { return }
        input.append(sampleBuffer)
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
