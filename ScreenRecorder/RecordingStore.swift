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
/// (они видны в приложении «Файлы»), достраивает кадры до 60 FPS и управляет файлами.
@MainActor
final class RecordingStore: ObservableObject {
    @Published private(set) var recordings: [Recording] = []
    /// Прогресс достройки кадров по файлам (0...1).
    @Published private(set) var progress: [URL: Double] = [:]
    @Published var message: String?

    private let fm = FileManager.default
    private var queue: [URL] = []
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

    /// Добавляет видео (например, выбранное из «Фото») в список и ставит его на достройку до 60 FPS.
    func importVideo(_ source: URL) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = documents.appendingPathComponent("Imported-\(stamp).mp4")
        do {
            try fm.moveItem(at: source, to: destination)
            let meta = RecordingMeta(fps: 30, interpolateTo60: true)
            try JSONEncoder().encode(meta).write(to: metaURL(for: destination), options: .atomic)
        } catch {
            message = "Не удалось добавить видео: \(error.localizedDescription)"
            return
        }
        refresh()
    }

    /// Ручной запуск достройки до 60 FPS.
    func interpolate(_ recording: Recording) {
        enqueue(recording.url)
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
                  meta.interpolateTo60 else { continue }
            enqueue(recording.url)
        }
    }

    private func enqueue(_ url: URL) {
        guard progress[url] == nil else { return }
        queue.append(url)
        progress[url] = 0
        processNext()
    }

    private func processNext() {
        guard !isProcessing, let url = queue.first else { return }
        isProcessing = true

        // Даём системе чуть времени, если пользователь свернёт приложение.
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask {
            UIApplication.shared.endBackgroundTask(background)
        }

        Task {
            let temp = fm.temporaryDirectory.appendingPathComponent("out-\(UUID().uuidString).mp4")
            do {
                try? fm.removeItem(at: temp)
                try await Task.detached(priority: .userInitiated) {
                    try await FrameInterpolator.interpolateTo60(source: url, destination: temp) { value in
                        Task { @MainActor in self.progress[url] = value }
                    }
                }.value
                _ = try fm.replaceItemAt(url, withItemAt: temp)
            } catch {
                try? fm.removeItem(at: temp)
                message = "Не удалось достроить кадры: \(error.localizedDescription)"
            }
            // В любом случае убираем метку, чтобы не пытаться снова при каждом запуске.
            try? fm.removeItem(at: metaURL(for: url))

            progress[url] = nil
            queue.removeFirst()
            isProcessing = false
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            load()
            processNext()
        }
    }
}
