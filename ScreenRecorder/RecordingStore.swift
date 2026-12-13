import Foundation
import Photos
import UIKit

struct Recording: Identifiable, Hashable {
    let url: URL
    let date: Date
    let size: Int64
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

/// Настройки записи: хранятся в общей папке, чтобы их видело расширение.
@MainActor
final class SettingsStore: ObservableObject {
    @Published var settings = RecordingSettings.load() {
        didSet { settings.save() }
    }
}

/// Забирает готовые записи из общей папки расширения в Documents приложения
/// (они видны в приложении «Файлы»), достраивает кадры до выбранного FPS и управляет файлами.
@MainActor
final class RecordingStore: ObservableObject {
    @Published private(set) var recordings: [Recording] = []
    /// Прогресс достройки кадров по файлам (0...1).
    @Published private(set) var progress: [URL: Double] = [:]
    @Published var message: String?

    private let fm = FileManager.default
    private var queue: [URL] = []
    private var pendingOptions: [URL: FrameInterpolator.Options] = [:]
    private var isProcessing = false
    private var documents: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    func refresh() {
        importPending()
        load()
        enqueuePending()
    }

    func delete(_ recording: Recording) {
        try? fm.removeItem(at: recording.url)
        try? fm.removeItem(at: metaURL(for: recording.url))
        load()
    }

    /// Отдельная задача обработки: либо достройка кадров, либо увеличение картинки.
    enum Job {
        case frames(Int)
        case upscale(Int)

        var options: FrameInterpolator.Options {
            switch self {
            case .frames(let fps): return .init(targetFPS: fps, upscaleShortSide: 0)
            case .upscale(let side): return .init(targetFPS: 0, upscaleShortSide: side)
            }
        }
    }

    /// Добавляет видео (например, выбранное из «Фото») в список и запускает обработку.
    func importVideo(_ source: URL, job: Job) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = documents.appendingPathComponent("Imported-\(stamp).mp4")
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            message = "Не удалось добавить видео: \(error.localizedDescription)"
            return
        }
        load()
        run(destination, job: job)
    }

    /// Ручной запуск обработки выбранной записи.
    func run(_ recording: Recording, job: Job) {
        run(recording.url, job: job)
    }

    private func run(_ url: URL, job: Job) {
        enqueue(url, options: job.options)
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
        } catch {
            message = "Не удалось сохранить: \(error.localizedDescription)"
        }
    }

    // MARK: - Импорт

    private func importPending() {
        guard let pending = Shared.recordingsDirectory,
              let files = try? fm.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension.lowercased() == "mp4" {
            let destination = documents.appendingPathComponent(file.lastPathComponent)
            try? fm.moveItem(at: file, to: destination)

            let meta = metaURL(for: file)
            if fm.fileExists(atPath: meta.path) {
                try? fm.moveItem(at: meta, to: metaURL(for: destination))
            }
        }
    }

    private func load() {
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let files = (try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: keys)) ?? []
        recordings = files
            .filter { $0.pathExtension.lowercased() == "mp4" }
            .compactMap { url -> Recording? in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return Recording(
                    url: url,
                    date: values?.creationDate ?? .distantPast,
                    size: Int64(values?.fileSize ?? 0)
                )
            }
            .sorted { $0.date > $1.date }
    }

    // MARK: - Достройка кадров

    private func metaURL(for video: URL) -> URL {
        video.deletingPathExtension().appendingPathExtension("json")
    }

    private func enqueuePending() {
        for recording in recordings {
            guard let data = try? Data(contentsOf: metaURL(for: recording.url)),
                  let meta = try? JSONDecoder().decode(RecordingMeta.self, from: data),
                  meta.targetFPS > 0 else { continue }
            enqueue(
                recording.url,
                options: .init(targetFPS: meta.targetFPS, upscaleShortSide: meta.upscaleShortSide)
            )
        }
    }

    private func enqueue(_ url: URL, options: FrameInterpolator.Options) {
        guard progress[url] == nil else { return }
        queue.append(url)
        pendingOptions[url] = options
        progress[url] = 0
        processNext()
    }

    private func processNext() {
        guard !isProcessing, let url = queue.first else { return }
        let options = pendingOptions[url] ?? .init(targetFPS: 120)
        isProcessing = true

        // Даём системе чуть времени, если пользователь свернёт приложение.
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask {
            UIApplication.shared.endBackgroundTask(background)
        }

        // Пока идёт обработка, не даём экрану погаснуть: в фоне iOS запрещает видеокарте работать.
        UIApplication.shared.isIdleTimerDisabled = true

        Task {
            var interrupted = false
            let temp = fm.temporaryDirectory.appendingPathComponent("out-\(UUID().uuidString).mp4")
            do {
                try? fm.removeItem(at: temp)
                try await Task.detached(priority: .userInitiated) {
                    try await FrameInterpolator.process(source: url, destination: temp, options: options) { value in
                        Task { @MainActor in self.progress[url] = value }
                    }
                }.value
                _ = try fm.replaceItemAt(url, withItemAt: temp)
            } catch {
                try? fm.removeItem(at: temp)
                if UIApplication.shared.applicationState != .active {
                    // Приложение свернули: обработка прервана, продолжим при возвращении.
                    interrupted = true
                } else {
                    message = "Не удалось обработать видео: \(error.localizedDescription)"
                }
            }
            if !interrupted {
                try? fm.removeItem(at: metaURL(for: url))
            }
            UIApplication.shared.isIdleTimerDisabled = false

            progress[url] = nil
            queue.removeFirst()
            pendingOptions[url] = nil
            isProcessing = false
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            load()
            processNext()
        }
    }
}
