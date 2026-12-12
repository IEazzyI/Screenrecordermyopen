import SwiftUI
import AVKit
import PhotosUI

struct ContentView: View {
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var settingsStore: SettingsStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var trigger = PickerTrigger()
    @State private var selected: Recording?
    @State private var pickedItem: PhotosPickerItem?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        trigger.fire()
                    } label: {
                        Label("Начать запись экрана", systemImage: "record.circle")
                            .font(.headline)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .background(BroadcastPickerHost(trigger: trigger).frame(width: 1, height: 1).allowsHitTesting(false))
                } footer: {
                    Text("Выбери «Screen Recorder», при желании включи микрофон и нажми «Начать трансляцию». Остановить запись можно красной полоской в статус-баре или в Пункте управления.")
                }

                Section {
                    Picker("Разрешение", selection: $settingsStore.settings.resolution) {
                        ForEach(RecordingSettings.Resolution.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Битрейт", selection: $settingsStore.settings.bitrateMbps) {
                        ForEach(RecordingSettings.bitrateOptions, id: \.self) { value in
                            Text(value == 0 ? "Авто" : "\(value) Мбит/с").tag(value)
                        }
                    }
                    Picker("Частота кадров", selection: $settingsStore.settings.fps) {
                        ForEach(RecordingSettings.fpsOptions, id: \.self) { Text("\($0) FPS").tag($0) }
                    }
                    Toggle("Достроить до 60 FPS после записи", isOn: $settingsStore.settings.interpolateTo60)
                } header: {
                    Text("Настройки записи")
                } footer: {
                    Text("Применяются к следующей записи. Достройка приводит видео к ровным 60 FPS при любой исходной частоте (20, 24, 30 или рваной, с микрофризами): между кадрами добавляется их смесь, поэтому на быстром движении возможен лёгкий «призрак». Качество не станет выше настоящих 60 FPS.")
                }

                if !Shared.hasGroup {
                    Section {
                        Text(Shared.diagnostics)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                        PhotosPicker(selection: $pickedItem, matching: .videos) {
                            Label("Достроить видео из «Фото» до 60 FPS", systemImage: "wand.and.stars")
                        }
                    }
                }

                Section("Записи") {
                    if store.recordings.isEmpty {
                        Text("Пока пусто")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.recordings) { recording in
                        Button { selected = recording } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(recording.name).foregroundStyle(.primary)
                                if let value = store.progress[recording.url] {
                                    ProgressView(value: value)
                                    Text("Достраиваю до 60 FPS… \(Int(value * 100))%")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("\(recording.date.formatted(date: .abbreviated, time: .shortened)) · \(Self.sizeText(recording.size))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(store.progress[recording.url] != nil)
                        .contextMenu {
                            Button {
                                store.interpolate(recording)
                            } label: {
                                Label("Достроить до 60 FPS", systemImage: "wand.and.stars")
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) { store.delete(recording) } label: {
                                Label("Удалить", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Screen Recorder")
            .sheet(item: $selected) { recording in
                PlayerSheet(recording: recording)
                    .environmentObject(store)
            }
            .alert("", isPresented: Binding(
                get: { store.message != nil },
                set: { if !$0 { store.message = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.message ?? "")
            }
        }
        .onAppear {
            store.refresh()
            // Без общей папки расширение пишет прямо в «Фото», поэтому просим доступ заранее.
            if !Shared.hasGroup {
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in }
            }
        }
        .onChange(of: pickedItem) { item in
            guard let item else { return }
            Task {
                if let video = try? await item.loadTransferable(type: PickedVideo.self) {
                    store.importVideo(video.url)
                } else {
                    store.message = "Не удалось загрузить видео из «Фото»."
                }
                pickedItem = nil
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { store.refresh() }
        }
    }

    private static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct PlayerSheet: View {
    let recording: Recording
    @EnvironmentObject private var store: RecordingStore
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            VStack {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView()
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
