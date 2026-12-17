import Foundation
import AVFoundation
import Photos
import UIKit

struct Recording: Identifiable, Hashable {
    let url: URL
    let date: Date
    let size: Int64
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

@MainActor
final class SettingsStore: ObservableObject {
    @Published var settings = RecordingSettings.load() {
        didSet { settings.save() }
    }
}

@MainActor
final class RecordingStore: ObservableObject {
    @Published private(set) var recordings: [Recording] = []
    @Published private(set) var progress: [URL: Double] = [:]
    @Published private(set) var status: [URL: String] = [:]
    @Published var message: String?

    private let fm = FileManager.default
    private var queue: [URL] = []
    private var pendingOptions: [URL: FrameInterpolator.Options] = [:]
    private var activeID: UUID?
    private var worker: Task<Void, Error>?
    private var previewWorker: Task<Void, Error>?
    private var inBackground = false
    private var documents: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    func refresh() {
        importPending()
        load()
        enqueuePending()
        processNext()
    }

    func enteredForeground() {
        inBackground = false
        refresh()
    }

    func enteredBackground() {
        inBackground = true
        // GPU work is paused by cancelling the current job and keeping its durable metadata.
        // On return the job restarts from the original file, not from an incomplete output.
        worker?.cancel()
        previewWorker?.cancel()
    }

    func delete(_ recording: Recording) {
        guard progress[recording.url] == nil, previewWorker == nil else {
            message = "Дождись завершения обработки."
            return
        }
        do {
            try fm.removeItem(at: recording.url)
            try? fm.removeItem(at: metaURL(for: recording.url))
            try? fm.removeItem(at: captureURL(for: recording.url))
            load()
        } catch { message = "Не удалось удалить видео: \(error.localizedDescription)" }
    }

    func importVideo(_ source: URL, fps: Int) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let ext = Self.videoExtension(source)
        let destination = documents.appendingPathComponent("Imported-\(stamp)-\(UUID().uuidString.prefix(6)).\(ext)")
        do { try fm.moveItem(at: source, to: destination) }
        catch {
            message = "Не удалось добавить видео: \(error.localizedDescription)"
            return
        }
        load()
        run(destination, fps: fps)
    }

    func run(_ recording: Recording, fps: Int) { run(recording.url, fps: fps) }

    private func run(_ url: URL, fps: Int) {
        guard SubscriptionStore.shared.allowsProcessing else {
            message = "Обработка кадров доступна по подписке (\(SubscriptionConfig.priceText))."
            return
        }
        guard progress[url] == nil else { return }
        let options = FrameInterpolator.Options(targetFPS: fps, quality: RecordingSettings.load().quality)
        do {
            let meta = RecordingMeta(targetFPS: fps, quality: options.quality)
            try JSONEncoder().encode(meta).write(to: metaURL(for: url), options: .atomic)
            enqueue(url, options: options)
        } catch { message = "Не удалось сохранить задание: \(error.localizedDescription)" }
    }

    func saveToPhotos(_ recording: Recording) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            message = "Нет доступа к «Фото». Разреши его в Настройках."
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: recording.url)
            }
            message = "Сохранено в «Фото»"
        } catch { message = "Не удалось сохранить: \(error.localizedDescription)" }
    }

    private static func videoExtension(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        return ["mp4", "mov", "m4v"].contains(ext) ? ext : "mov"
    }

    private func importPending() {
        guard let pending = Shared.recordingsDirectory,
              let files = try? fm.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension.lowercased() == "mp4" {
            let destination = documents.appendingPathComponent(file.lastPathComponent)
            do {
                // Move metadata before video, but roll it back if importing the video fails.
                var moved: [(URL, URL)] = []
                do {
                    for (from, to) in [(metaURL(for: file), metaURL(for: destination)),
                                       (captureURL(for: file), captureURL(for: destination))] where fm.fileExists(atPath: from.path) {
                        try fm.moveItem(at: from, to: to)
                        moved.append((from, to))
                    }
                    try fm.moveItem(at: file, to: destination)
                } catch {
                    for (from, to) in moved.reversed() { try? fm.moveItem(at: to, to: from) }
                    throw error
                }
            } catch { message = "Не удалось импортировать запись: \(error.localizedDescription)" }
        }
    }

    private func load() {
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let files = (try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: keys)) ?? []
        recordings = files.filter { ["mp4", "mov", "m4v"].contains($0.pathExtension.lowercased()) }
            .map { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return Recording(url: url, date: values?.creationDate ?? .distantPast,
                                 size: Int64(values?.fileSize ?? 0))
            }.sorted { $0.date > $1.date }
    }

    private func metaURL(for video: URL) -> URL {
        video.deletingPathExtension().appendingPathExtension("json")
    }
    private func captureURL(for video: URL) -> URL {
        video.deletingPathExtension().appendingPathExtension("capture.json")
    }

    private func enqueuePending() {
        for recording in recordings {
            guard let data = try? Data(contentsOf: metaURL(for: recording.url)),
                  let meta = try? JSONDecoder().decode(RecordingMeta.self, from: data),
                  meta.targetFPS > 0 else { continue }
            enqueue(recording.url, options: .init(targetFPS: meta.targetFPS,
                                                   quality: meta.quality ?? RecordingSettings.load().quality))
        }
    }

    private func enqueue(_ url: URL, options: FrameInterpolator.Options) {
        guard SubscriptionStore.shared.allowsProcessing, progress[url] == nil else { return }
        queue.append(url)
        pendingOptions[url] = options
        progress[url] = 0
        status[url] = "В очереди…"
        processNext()
    }

    private func processNext() {
        guard !inBackground, UIApplication.shared.applicationState == .active,
              activeID == nil, previewWorker == nil,
              let url = queue.first, let options = pendingOptions[url] else { return }
        let id = UUID()
        activeID = id
        status[url] = "Подготавливаю видео…"
        UIApplication.shared.isIdleTimerDisabled = true
        let started = Date()
        let temp = fm.temporaryDirectory.appendingPathComponent("out-\(UUID().uuidString).mp4")
        // Hold the task handle so backgrounding can actually cancel it.
        let job = Task.detached(priority: .userInitiated) { [weak self] in
            try await FrameInterpolator.process(source: url, destination: temp, options: options, stage: { stage in
                Task { @MainActor in
                    guard let self, self.activeID == id else { return }
                    self.status[url] = stage
                }
            }) { value in
                Task { @MainActor in
                    guard let self, self.activeID == id else { return }
                    guard value >= (self.progress[url] ?? 0) else { return }
                    self.progress[url] = value
                    if value < 0.94 {
                        let elapsed = Date().timeIntervalSince(started)
                        var text = String(format: "Обрабатываю… %.1f%%", value * 100 / 0.94)
                        if value > 0.01 {
                            let left = Int(min(86400, elapsed * (0.94 - value) / value))
                            text += left >= 60 ? " · осталось ~\(left / 60) мин" : " · осталось ~\(max(left, 1)) с"
                        }
                        self.status[url] = text
                    }
                }
            }
        }
        worker = job
        Task {
            var retry = false
            defer {
                try? fm.removeItem(at: temp)
                if !retry { try? fm.removeItem(at: metaURL(for: url)) }
                UIApplication.shared.isIdleTimerDisabled = false
                progress[url] = nil
                status[url] = nil
                queue.removeAll { $0 == url }
                pendingOptions[url] = nil
                activeID = nil
                worker = nil
                load()
                if retry, !inBackground { enqueuePending() }
                processNext()
            }
            do {
                try await job.value
                if job.isCancelled { throw CancellationError() }
                let output = documents.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-\(options.targetFPS)FPS-\(UUID().uuidString.prefix(6)).mp4")
                // Keep the original, so generation can always be retried without quality loss.
                try fm.moveItem(at: temp, to: output)
                let duration = (try? await AVURLAsset(url: output).load(.duration).seconds) ?? 0
                let frames = duration * Double(options.targetFPS)
                if frames.isFinite, frames > 0 {
                    UserDefaults.standard.set(Date().timeIntervalSince(started) / frames, forKey: "proc.secPerFrame.\(options.quality.rawValue)")
                }
            } catch {
                if job.isCancelled || error is CancellationError || inBackground {
                    retry = true
                } else { message = "Не удалось обработать видео: \(error.localizedDescription). Оригинал сохранён." }
            }
        }
    }

    func estimate(for recording: Recording, fps: Int) async -> (seconds: Double?, bytes: Int64) {
        let duration = (try? await AVURLAsset(url: recording.url).load(.duration).seconds) ?? 0
        let quality = RecordingSettings.load().quality.rawValue
        let perFrame = UserDefaults.standard.double(forKey: "proc.secPerFrame.\(quality)")
        let seconds: Double? = (perFrame > 0 && duration.isFinite && duration > 0) ? duration * Double(fps) * perFrame : nil
        return (seconds, recording.size * 2)
    }

    func preview(_ recording: Recording, fps: Int, seconds: Double = 3) async throws -> URL {
        guard !inBackground, activeID == nil, previewWorker == nil else {
            throw FrameInterpolator.Failure.model("Дождись окончания текущей обработки.")
        }
        let output = fm.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString).mp4")
        let options = FrameInterpolator.Options(targetFPS: fps, quality: RecordingSettings.load().quality,
                                                previewSeconds: seconds)
        let job = Task.detached(priority: .userInitiated) {
            try await FrameInterpolator.process(source: recording.url, destination: output, options: options) { _ in }
        }
        previewWorker = job
        defer { previewWorker = nil; processNext() }
        do {
            try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            try Task.checkCancellation()
            return output
        } catch {
            try? fm.removeItem(at: output)
            throw error
        }
    }

    func diagnostics(for recording: Recording) async throws -> String {
        let stats = (try? Data(contentsOf: captureURL(for: recording.url))).flatMap {
            try? JSONDecoder().decode(CaptureDiagnostics.self, from: $0)
        }
        return try await Task.detached(priority: .utility) {
            try await VideoDiagnostics.inspect(url: recording.url, capture: stats)
        }.value
    }
}
