import SwiftUI
import CoreTransferable

/// Видео, выбранное в системном выборе «Фото». Копируется во временную папку приложения.
struct PickedVideo: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let ext = received.file.pathExtension.lowercased()
            let safeExt = ["mp4", "mov", "m4v"].contains(ext) ? ext : "mov"
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked-\(UUID().uuidString).\(safeExt)")
            try FileManager.default.copyItem(at: received.file, to: destination)
            return PickedVideo(url: destination)
        }
    }
}
