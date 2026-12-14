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
    /// Подпись о ходе обработки: стадия, процент и оставшееся время.
    @Published private(set) var status: [URL: String] = [:]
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

    /// Добавляет видео (например, выбранное из «Фото») в список и запускает обработку.
    func importVideo(_ source: URL, fps: Int) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = documents.appendingPathComponent("Imported-\(stamp).mp4")
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            message = "Не удалось добавить видео: \(error.localizedDescription)"
            return
        }
        load()
        run(destination, fps: fps)
    }

    /// Ручной запуск обработки выбранной записи.
    func run(_ recording: Recording, fps: Int) {
        run(recording.url, fps: fps)
    }

    private func run(_ url: URL, fps: Int) {
        guard SubscriptionStore.shared.allowsProcessing else {
            message = "Обработка кадров доступна по подписке (\(SubscriptionConfig.priceText))."
            return
        }
        enqueue(url, options: .init(targetFPS: fps, quality: RecordingSettings.load().quality))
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
                options: .init(targetFPS: meta.targetFPS)
            )
        }
    }

    private func enqueue(_ url: URL, options: FrameInterpolator.Options) {
        // Без подписки метка остаётся, и обработка начнётся сама после оплаты.
        guard SubscriptionStore.shared.allowsProcessing else { return }
        guard progress[url] == nil else { return }
        queue.append(url)
        pendingOptions[url] = options
        progress[url] = 0
        status[url] = "Загружаю нейросеть…"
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

        let started = Date()

        Task {
            let sourceDuration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            var interrupted = false
            let temp = fm.temporaryDirectory.appendingPathComponent("out-\(UUID().uuidString).mp4")
            do {
                try? fm.removeItem(at: temp)
                try await Task.detached(priority: .userInitiated) {
                    try await FrameInterpolator.process(source: url, destination: temp, options: options) { value in
                        Task { @MainActor in
                            self.progress[url] = value
                            let elapsed = Date().timeIntervalSince(started)
                            var text = String(format: "Обрабатываю… %.1f%%", value * 100)
                            if value > 0.003 {
                                let left = Int(elapsed * (1 - value) / value)
                                text += left >= 60 ? " · осталось ~\(left / 60) мин" : " · осталось ~\(max(left, 1)) с"
                            }
                            self.status[url] = text
                        }
                    }
                }.value
                _ = try fm.replaceItemAt(url, withItemAt: temp)
                // Запоминаем скорость устройства для оценки времени.
                let frames = sourceDuration * Double(options.targetFPS)
                if frames > 0 {
                    UserDefaults.standard.set(Date().timeIntervalSince(started) / frames, forKey: "proc.secPerFrame")
                }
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
            status[url] = nil
            queue.removeFirst()
            pendingOptions[url] = nil
            isProcessing = false
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            load()
            processNext()
        }
    }

    /// Примерное время и размер результата для записи.
    func estimate(for recording: Recording, fps: Int) async -> (seconds: Double?, bytes: Int64) {
        let asset = AVURLAsset(url: recording.url)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let perFrame = UserDefaults.standard.double(forKey: "proc.secPerFrame")
        let seconds: Double? = (perFrame > 0 && duration > 0) ? duration * Double(fps) * perFrame : nil
        // Битрейт результата — примерно вдвое выше исходного (так в обработчике).
        return (seconds, recording.size * 2)
    }

    /// Короткий пример обработки (первые секунды) для сравнения «до/после». Не расходует подписку.
    func preview(_ recording: Recording, fps: Int, seconds: Double = 3) async throws -> URL {
        let output = fm.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString).mp4")
        let options = FrameInterpolator.Options(
            targetFPS: fps,
            quality: RecordingSettings.load().quality,
            previewSeconds: seconds
        )
        try await Task.detached(priority: .userInitiated) {
            try await FrameInterpolator.process(source: recording.url, destination: output, options: options) { _ in }
        }.value
        return output
    }
}
