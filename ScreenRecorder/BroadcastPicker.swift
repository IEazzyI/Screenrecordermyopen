import SwiftUI
import ReplayKit

/// Системное окно запуска записи (то же, что в Пункте управления) нельзя открыть напрямую,
/// поэтому прячем настоящий RPSystemBroadcastPickerView и нажимаем его кнопку из своей.
final class PickerTrigger {
    fileprivate weak var picker: RPSystemBroadcastPickerView?

    func fire() {
        picker?.subviews
            .compactMap { $0 as? UIButton }
            .first?
            .sendActions(for: .touchUpInside)
    }
}

struct BroadcastPickerHost: UIViewRepresentable {
    let trigger: PickerTrigger

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        picker.preferredExtension = Shared.extensionBundleID
        picker.showsMicrophoneButton = true
        trigger.picker = picker
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
