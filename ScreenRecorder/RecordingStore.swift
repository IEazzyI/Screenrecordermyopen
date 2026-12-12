import Foundation
import Photos

struct Recording: Identifiable, Hashable {
    let url: URL
    let date: Date
    let size: Int64
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

/// Забирает готовые записи из общей папки расширения в Documents приложения
/// (они видны в приложении «Файлы») и управляет ими.
@MainActor
final class RecordingStore: ObservableObject {
    @Published private(set) var recordings: [Recording] = []
    @Published var message: String?

    private let fm = FileManager.default
    private var documents: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    func refresh() {
        importPending()
        load()
    }

    func delete(_ recording: Recording) {
        try? fm.removeItem(at: recording.url)
        load()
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

    // MARK: - Private

    private func importPending() {
        guard let pending = Shared.recordingsDirectory,
              let files = try? fm.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension.lowercased() == "mp4" {
            let destination = documents.appendingPathComponent(file.lastPathComponent)
            try? fm.moveItem(at: file, to: destination)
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
}
