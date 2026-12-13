
import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct RecordingSettings: Codable, Equatable {
    enum Resolution: String, Codable, CaseIterable, Identifiable {
        case original
        case p2160
        case p1440
        case p1080
        case p900
        case p720
        case p540
        case p480
        case p360

        var id: String { rawValue }

        var shortSide: Int? {
            switch self {
            case .original: return nil
            case .p2160: return 2160
            case .p1440: return 1440
            case .p1080: return 1080
            case .p900: return 900
            case .p720: return 720
            case .p540: return 540
            case .p480: return 480
            case .p360: return 360
            }
        }

        var title: String {
            switch self {
            case .original: return "Оригинал"
            case .p2160: return "2160p · 4K"
            case .p1440: return "1440p · 2K"
            case .p1080: return "1080p · Full HD"
            case .p900: return "900p"
            case .p720: return "720p · HD"
            case .p540: return "540p"
            case .p480: return "480p"
            case .p360: return "360p"
            }
        }
    }

    static let fpsOptions = [
        15, 23, 24, 25, 30, 35, 40, 45,
        50, 55, 60, 70, 80, 90, 100, 120
    ]

    static let bitrateOptions = [
        0, 2, 4, 6, 8, 10, 12, 16,
        20, 25, 30, 40, 50, 60, 80, 100
    ]

    var resolution: Resolution = .original
    var bitrateMbps: Int = 0
    var fps: Int = 60
    var interpolateTo60: Bool = false

    private static let pasteboardName =
        "com.ieazzyi.screenrecorder.settings"

    static func load() -> RecordingSettings {
        var data: Data?

        if let url = Shared.settingsURL {
            data = try? Data(contentsOf: url)
        }

        #if canImport(UIKit)
        if data == nil {
            data = UIPasteboard(
                name: name: UIPasteboard.Name(Self.pasteboardName),
                create: false
            )?.string?.data(using: .utf8)
        }
        #endif

        guard let data,
              let settings = try? JSONDecoder().decode(
                RecordingSettings.self,
                from: data
              ) else {
            return RecordingSettings()
        }

        return settings
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else {
            return
        }

        if let url = Shared.settingsURL {
            try? data.write(to: url, options: .atomic)
        }

        #if canImport(UIKit)
        if Shared.settingsURL == nil,
           let text = String(data: data, encoding: .utf8) {
            UIPasteboard(
                name: UIPasteboard.Name(Self.pasteboardName),
                create: true
            )?.string = text
        }
        #endif
    }
}

struct RecordingMeta: Codable {
    var fps: Int
    var interpolateTo60: Bool
}
