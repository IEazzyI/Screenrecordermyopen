import SwiftUI
import AVKit
import PhotosUI

// MARK: - Стекло

private struct GlassCard: ViewModifier {
    var radius: CGFloat = 26

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            content
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.55), .white.opacity(0.08)],
                                startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        }
    }
}

private extension View {
    func glass(radius: CGFloat = 26) -> some View { modifier(GlassCard(radius: radius)) }
}

/// Живой фон: размытые цветные пятна медленно плывут.
private struct AnimatedBackground: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            GeometryReader { proxy in
                let w = proxy.size.width, h = proxy.size.height
                ZStack {
                    LinearGradient(
                        colors: [Color(red: 0.07, green: 0.08, blue: 0.10), Color(red: 0.14, green: 0.15, blue: 0.18)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                    blob(Color(red: 1, green: 0.15, blue: 0.2), size: w * 0.9, x: w * (0.25 + 0.15 * sin(t / 5)), y: h * (0.2 + 0.08 * cos(t / 4)))
                    blob(Color(red: 0.55, green: 0.57, blue: 0.62), size: w * 1.0, x: w * (0.8 + 0.12 * cos(t / 6)), y: h * (0.55 + 0.1 * sin(t / 5)))
                    blob(Color(red: 0.6, green: 0.08, blue: 0.12), size: w * 0.8, x: w * (0.3 + 0.2 * sin(t / 7 + 1)), y: h * (0.9 + 0.05 * cos(t / 3)))
                }
                .frame(width: w, height: h)
            }
        }
        .ignoresSafeArea()
    }

    private func blob(_ color: Color, size: CGFloat, x: CGFloat, y: CGFloat) -> some View {
        Circle()
            .fill(color.opacity(0.38))
            .frame(width: size, height: size)
            .blur(radius: 80)
            .position(x: x, y: y)
    }
}

// MARK: - Экран

struct ContentView: View {
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var settingsStore: SettingsStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var trigger = PickerTrigger()
    @State private var selected: Recording?
    @State private var pickedItem: PhotosPickerItem?
    @State private var request: JobRequest?
    @State private var promoCode = ""
    @ObservedObject private var subscription = SubscriptionStore.shared
    @Environment(\.openURL) private var openURL
    @State private var photoFPS: Int?
    @State private var pulse = false

    private var settings: Binding<RecordingSettings> { $settingsStore.settings }

    var body: some View {
        ZStack {
            AnimatedBackground()

            ScrollView {
                VStack(spacing: 18) {
                    header
                    recordButton
                    settingsCard
                    subscriptionCard
                    frameRateCard
                    recordingsSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .animation(.spring(response: 0.5, dampingFraction: 0.82), value: store.recordings)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(item: $request) { req in
            PickRecordingSheet(fps: req.fps, pickedItem: $pickedItem) { photoFPS = req.fps }
                .environmentObject(store)
        }
        .sheet(item: $selected) { recording in
            PlayerSheet(recording: recording).environmentObject(store)
        }
        .alert("", isPresented: Binding(
            get: { store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
        .onAppear {
            Task { await subscription.refresh() }
            store.refresh()
            if !Shared.hasGroup {
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in }
            }
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) { pulse = true }
        }
        .onChange(of: pickedItem) { item in
            guard let item else { return }
            Task {
                if let video = try? await item.loadTransferable(type: PickedVideo.self) {
                    store.importVideo(video.url, fps: photoFPS ?? settingsStore.settings.interpolationFPS)
                } else {
                    store.message = "Не удалось загрузить видео из «Фото»."
                }
                pickedItem = nil
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Task {
                    await subscription.refresh()
                    store.enteredForeground()
                }
            } else if phase == .background {
                store.enteredBackground()
            }
        }
    }

    // MARK: Части

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Visual")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                Text("Screen Recorder")
                    .font(.system(size: 20, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
        }
        .padding(.top, 8)
    }

    private var recordButton: some View {
        Button {
            trigger.fire()
        } label: {
            VStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Color.red.opacity(0.25))
                        .frame(width: 120, height: 120)
                        .scaleEffect(pulse ? 1.18 : 0.94)
                    Circle()
                        .fill(LinearGradient(colors: [Color(red: 1, green: 0.35, blue: 0.4), .red],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: 84, height: 84)
                        .shadow(color: .red.opacity(0.6), radius: 18)
                    Image(systemName: "record.circle")
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Text("Начать запись экрана")
                    .font(.headline)
                Text("Выбери «Visual Screen Recorder» и нажми «Начать трансляцию». Остановить можно красной полоской в статус-баре.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.horizontal, 12)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .glass(radius: 32)
        }
        .buttonStyle(PressStyle())
        .background(BroadcastPickerHost(trigger: trigger).frame(width: 1, height: 1).allowsHitTesting(false))
    }

    private var settingsCard: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(RecordingSettings.presets) { preset in
                        Button(preset.title) {
                            withAnimation { settingsStore.settings.apply(preset) }
                        }
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.white.opacity(0.12), in: Capsule())
                    }
                }
                .padding(14)
            }
            divider
            row("Разрешение", icon: "rectangle.dashed") {
                Picker("", selection: settings.resolution) {
                    ForEach(RecordingSettings.Resolution.allCases) { Text($0.title).tag($0) }
                }
            }
            divider
            row("Битрейт", icon: "speedometer") {
                Picker("", selection: settings.bitrateMbps) {
                    ForEach(RecordingSettings.bitrateOptions, id: \.self) { value in
                        Text(value == 0 ? "Авто" : "\(value) Мбит/с").tag(value)
                    }
                }
            }
            divider
            HStack {
                Label("Кодек HEVC (лучше качество)", systemImage: "sparkles.tv")
                Spacer()
                Toggle("", isOn: settings.useHEVC).labelsHidden()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            divider
            row("Частота записи", icon: "gauge.with.dots.needle.67percent") {
                Picker("", selection: settings.fps) {
                    ForEach(RecordingSettings.fpsOptions, id: \.self) { Text("\($0) FPS").tag($0) }
                }
            }
            divider
            Text("Настройки применяются к следующей записи. Система записывает не больше 60 кадров/с.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .padding(14)
        }
        .glass()
    }

    private var divider: some View {
        Divider().overlay(Color.white.opacity(0.12)).padding(.leading, 14)
    }

    private func row<P: View>(_ title: String, icon: String, @ViewBuilder picker: () -> P) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            picker().pickerStyle(.menu).tint(.white)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func processButton(_ title: String, fps: Int) -> some View {
        Button {
            request = JobRequest(fps: fps)
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Color.red.opacity(0.85), in: Capsule())
                .foregroundStyle(.white)
        }
        .buttonStyle(PressStyle())
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }

    private var subscriptionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Подписка", systemImage: "star.circle")
                    .font(.headline)
                Spacer()
                Text(subscription.allowsProcessing ? (subscription.active ? "Активна" : "Бесплатно") : "Не активна")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(subscription.allowsProcessing ? .green : .red)
            }
            if subscription.active, let expires = subscription.expires {
                Text("Действует до \(expires.formatted(date: .long, time: .omitted))" + (subscription.autoRenew ? ", продлится автоматически." : "."))
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                if subscription.autoRenew {
                    Button("Отключить автопродление") {
                        Task { await subscription.cancelAutoRenew() }
                    }
                    .font(.footnote)
                }
            } else if SubscriptionConfig.isEnforced {
                Text("Обработка кадров (Frame rate gen) — \(SubscriptionConfig.priceText). Запись экрана бесплатна.")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                Button {
                    Task {
                        if let url = await subscription.startPayment() { openURL(url) }
                    }
                } label: {
                    Text(subscription.busy ? "Открываю…" : "Оформить подписку")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.red.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(PressStyle())
                .disabled(subscription.busy)
                if subscription.trialAvailable {
                    Button("Попробовать 3 дня бесплатно") {
                        Task { await subscription.startTrial() }
                    }
                    .font(.footnote.weight(.semibold))
                    .disabled(subscription.busy)
                }
                HStack {
                    TextField("Промокод", text: $promoCode)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .padding(10)
                        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    Button("Применить") {
                        let code = promoCode
                        promoCode = ""
                        Task { await subscription.redeem(code) }
                    }
                    .font(.footnote.weight(.semibold))
                    .disabled(promoCode.trimmingCharacters(in: .whitespaces).isEmpty || subscription.busy)
                }
            } else {
                Text("Подписка пока не подключена: все функции доступны.")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glass()
        .alert("Подписка", isPresented: Binding(
            get: { subscription.error != nil },
            set: { if !$0 { subscription.error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(subscription.error ?? "")
        }
    }

    private var frameRateCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Frame rate gen", icon: "wand.and.stars") {
                Picker("", selection: settings.interpolationFPS) {
                    ForEach(RecordingSettings.interpolationFPSOptions, id: \.self) { Text("\($0) FPS").tag($0) }
                }
            }
            divider
            row("Качество", icon: "dial.medium") {
                Picker("", selection: settings.quality) {
                    ForEach(RecordingSettings.Quality.allCases) { Text($0.title).tag($0) }
                }
            }
            Text("Достраивает кадры до выбранной частоты. После записи это происходит само, а здесь можно запустить для любого видео. Скорость обработки зависит от вашего устройства. При сворачивании обработка приостанавливается; при возвращении задание запускается заново. Оригинал сохраняется.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .padding(14)
            processButton("Обработать кадры", fps: settingsStore.settings.interpolationFPS)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
    }

    private var recordingsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Записи")
                .font(.title3.bold())
                .padding(.leading, 4)
            if store.recordings.isEmpty {
                Text("Пока пусто")
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .glass()
            }
            ForEach(store.recordings) { recording in
                recordingCard(recording)
                    .transition(.scale.combined(with: .opacity))
            }
        }
    }

    private func recordingCard(_ recording: Recording) -> some View {
        let value = store.progress[recording.url]
        return Button { selected = recording } label: {
            HStack(spacing: 12) {
                Thumbnail(url: recording.url)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(recording.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let value {
                        ProgressView(value: value).tint(.red)
                        Text(store.status[recording.url] ?? "Обрабатываю…")
                            .font(.caption).foregroundStyle(.white.opacity(0.6))
                    } else {
                        Text("\(recording.date.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: recording.size, countStyle: .file))")
                            .font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.white.opacity(0.4))
            }
            .padding(12)
            .glass(radius: 22)
        }
        .buttonStyle(PressStyle())
        .disabled(value != nil)
        .contextMenu {
            Button { store.run(recording, fps: settingsStore.settings.interpolationFPS) } label: {
                Label("Достроить кадры", systemImage: "wand.and.stars")
            }
            Button(role: .destructive) { store.delete(recording) } label: {
                Label("Удалить", systemImage: "trash")
            }
        }
    }
}

private struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

private struct Thumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.white.opacity(0.1)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "play.rectangle").foregroundStyle(.white.opacity(0.5))
            }
        }
        .task(id: url) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            if let cg = try? generator.copyCGImage(at: .zero, actualTime: nil) {
                image = UIImage(cgImage: cg)
            }
        }
    }
}

private struct PlayerSheet: View {
    let recording: Recording
    @EnvironmentObject private var store: RecordingStore
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var diagnostic: String?
    @State private var checking = false

    var body: some View {
        NavigationStack {
            VStack {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView()
                }
                Button(checking ? "Проверяю видео…" : "Диагностика FPS и битрейта") {
                    checking = true
                    Task {
                        defer { checking = false }
                        do { diagnostic = try await store.diagnostics(for: recording) }
                        catch { diagnostic = error.localizedDescription }
                    }
                }
                .disabled(checking)
                .padding(.vertical, 8)
                if let diagnostic {
                    ScrollView {
                        Text(diagnostic).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }
                    .frame(maxHeight: 230)
                }
            }
            .navigationTitle(recording.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { dismiss() }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    ShareLink(item: recording.url)
                    Spacer()
                    Button {
                        Task { await store.saveToPhotos(recording) }
                    } label: {
                        Label("В «Фото»", systemImage: "square.and.arrow.down")
                    }
                    Spacer()
                    Button(role: .destructive) {
                        store.delete(recording)
                        dismiss()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
        }
        .onAppear { player = AVPlayer(url: recording.url) }
        .onDisappear { player?.pause() }
    }
}

private struct JobRequest: Identifiable {
    let id = UUID()
    let fps: Int
}

/// Выбор видео для обработки: из списка записей или из «Фото».
private struct PickRecordingSheet: View {
    let fps: Int
    @Binding var pickedItem: PhotosPickerItem?
    let onPhotos: () -> Void
    @EnvironmentObject private var store: RecordingStore
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<URL> = []
    @State private var estimates: [URL: String] = [:]
    @State private var previewing: Recording?

    private var title: String { "Кадры до \(fps) FPS" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    PhotosPicker(selection: $pickedItem, matching: .videos) {
                        Label("Выбрать из «Фото»", systemImage: "photo.on.rectangle.angled")
                    }
                    .simultaneousGesture(TapGesture().onEnded { onPhotos() })
                }
                Section("Записи (можно выбрать несколько; свайп влево — предпросмотр до/после)") {
                    if store.recordings.isEmpty {
                        Text("Пока пусто").foregroundStyle(.secondary)
                    }
                    ForEach(store.recordings) { recording in
                        Button {
                            if selection.contains(recording.url) {
                                selection.remove(recording.url)
                            } else {
                                selection.insert(recording.url)
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(recording.name)
                                    if let text = estimates[recording.url] {
                                        Text(text).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: selection.contains(recording.url) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selection.contains(recording.url) ? .red : .secondary)
                            }
                        }
                        .disabled(store.progress[recording.url] != nil)
                        .swipeActions {
                            Button { previewing = recording } label: {
                                Label("До/после", systemImage: "rectangle.split.2x1")
                            }
                            .tint(.red)
                        }
                        .task {
                            let e = await store.estimate(for: recording, fps: fps)
                            let size = ByteCountFormatter.string(fromByteCount: e.bytes, countStyle: .file)
                            let time = e.seconds.map { "~\(Self.format($0))" } ?? "время: после первой обработки"
                            estimates[recording.url] = "\(time) · размер ≈ \(size)"
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !selection.isEmpty {
                    Button {
                        for recording in store.recordings where selection.contains(recording.url) {
                            store.run(recording, fps: fps)
                        }
                        dismiss()
                    } label: {
                        Text("Запустить (\(selection.count))")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.red, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .padding()
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $previewing) { recording in
                BeforeAfterSheet(recording: recording, fps: fps).environmentObject(store)
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { dismiss() }
                }
            }
            .onChange(of: pickedItem) { item in
                if item != nil { dismiss() }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private static func format(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return total >= 60 ? "\(total / 60) мин \(total % 60) с" : "\(max(total, 1)) с"
    }
}

/// Сравнение: первые 3 секунды записи без обработки и после достройки.
private struct BeforeAfterSheet: View {
    let recording: Recording
    let fps: Int
    @EnvironmentObject private var store: RecordingStore
    @Environment(\.dismiss) private var dismiss
    @State private var before: AVPlayer?
    @State private var after: AVPlayer?
    @State private var failure: String?
    @State private var observers: [NSObjectProtocol] = []
    @State private var previewURL: URL?

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let before, let after {
                    HStack(spacing: 8) {
                        pane("До", before)
                        pane("После · \(fps) FPS", after)
                    }
                    .padding(.horizontal, 8)
                } else if let failure {
                    Text(failure).foregroundStyle(.red).padding()
                } else {
                    ProgressView("Готовлю пример (3 с)…")
                }
                Text("Сравни плавность: показаны первые секунды записи.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("До / после")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
        .task { await prepare() }
        .onDisappear {
            before?.pause(); after?.pause()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            if let previewURL { try? FileManager.default.removeItem(at: previewURL) }
        }
    }

    private func pane(_ title: String, _ player: AVPlayer) -> some View {
        VStack {
            Text(title).font(.caption.weight(.semibold))
            VideoPlayer(player: player)
                .frame(maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func prepare() async {
        do {
            let url = try await store.preview(recording, fps: fps)
            if Task.isCancelled { try? FileManager.default.removeItem(at: url); return }
            previewURL = url
            let a = AVPlayer(url: recording.url)
            let b = AVPlayer(url: url)
            a.currentItem?.forwardPlaybackEndTime = CMTime(seconds: 3, preferredTimescale: 600)
            for player in [a, b] {
                guard let item = player.currentItem else { continue }
                let token = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
                ) { _ in
                    // Оба ролика перезапускаются вместе.
                    a.seek(to: .zero); b.seek(to: .zero)
                    a.play(); b.play()
                }
                observers.append(token)
            }
            before = a; after = b
            a.play(); b.play()
        } catch {
            failure = "Не удалось сделать пример: \(error.localizedDescription)"
        }
    }
}
