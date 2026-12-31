import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class CaptionController: ObservableObject {
    @Published private(set) var tracks = [String]()
    @Published private(set) var selected: Int?
    @Published private(set) var file: SubtitleFile?
    @Published private(set) var timeline: SubtitleTimeline?
    @Published private(set) var visible = ""
    @Published private(set) var importing = false
    @Published var error: String?

    private weak var player: AVPlayer?
    private weak var item: AVPlayerItem?
    private var group: AVMediaSelectionGroup?
    private var options = [AVMediaSelectionOption]()
    private var observer: Any?
    private var catalog: Catalog?
    private var id = ""

    func connect(player: AVPlayer, item: AVPlayerItem, id: String, catalog: Catalog?, language: String) async {
        disconnect()
        self.player = player
        self.item = item
        self.id = id
        self.catalog = catalog
        let embedded = try? await item.asset.loadMediaSelectionGroup(for: .legible)
        guard self.item === item, !Task.isCancelled else { return }
        if let embedded {
            group = embedded
            options = embedded.options.filter { $0.isPlayable }
            tracks = options.map {
                $0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) ? $0.displayName + " (forced only)" : $0.displayName
            }
            if language == "off" { choose(nil) }
            else if let index = index(for: language) { choose(index) }
            else { sync() }
        }
        do {
            if let saved = try catalog?.subtitle(id) {
                let parsed = try await Task.detached { try SubtitleTimeline(saved) }.value
                guard self.item === item, !Task.isCancelled else { return }
                file = saved
                timeline = parsed
                if saved.enabled && language.isEmpty { choose(nil) }
                startClock()
            }
        } catch {
            if self.item === item { self.error = "Could not restore the saved subtitles." }
        }
    }

    func index(for language: String) -> Int? {
        let tags = options.map { $0.extendedLanguageTag ?? $0.locale?.identifier ?? "" }
        let full = options.indices.map { options[$0].hasMediaCharacteristic(.containsOnlyForcedSubtitles) ? "" : tags[$0] }
        return PlaybackPolicy.match(language, in: full) ?? PlaybackPolicy.match(language, in: tags)
    }

    func choose(_ index: Int?) {
        guard let item, let group else { return }
        if let index {
            guard options.indices.contains(index) else { return }
            item.select(options[index], in: group)
        } else {
            item.select(nil, in: group)
        }
        sync()
    }

    func sync() {
        guard let item, let group else { return }
        let current = item.currentMediaSelection.selectedMediaOption(in: group)
        selected = options.firstIndex { $0 == current }
    }

    func load(_ source: URL) async {
        guard let item, let catalog, !importing else { return }
        importing = true
        error = nil
        defer { if self.item === item { importing = false } }
        do {
            let (candidate, parsed) = try await Task.detached(priority: .userInitiated) {
                let candidate = try SubtitleFile.read(source)
                return (candidate, try SubtitleTimeline(candidate))
            }.value
            guard !Task.isCancelled, self.item === item else { return }
            try catalog.attach(candidate, to: id)
            file = candidate
            timeline = parsed
            choose(nil)
            startClock()
        } catch {
            guard self.item === item else { return }
            self.error = (error as? SubtitleFile.Problem)?.errorDescription ?? "Could not open or save these subtitles."
        }
    }

    func adjust(delay: Double, enabled: Bool) {
        guard var updated = file, delay.isFinite else { return }
        updated.delay = min(30, max(-30, delay))
        updated.enabled = enabled
        do {
            try catalog?.adjustSubtitle(id, delay: updated.delay, enabled: enabled)
            file = updated
            refresh()
        } catch { self.error = "Could not save subtitle settings." }
    }

    func detach() {
        do {
            try catalog?.detachSubtitle(id)
            stopClock()
            file = nil
            timeline = nil
            visible = ""
        } catch { self.error = "Could not remove these subtitles." }
    }

    private func startClock() {
        guard let player, let item else { return }
        stopClock()
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.item === item else { return }
                self.refresh()
            }
        }
        refresh()
    }

    func refresh() {
        let text: String
        if let file, file.enabled, let player, let timeline {
            text = timeline.text(at: player.currentTime().seconds, delay: file.delay)
        } else { text = "" }
        if text != visible { visible = text }
    }

    private func stopClock() {
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
    }

    func disconnect() {
        stopClock()
        player = nil
        item = nil
        group = nil
        catalog = nil
        options = []
        tracks = []
        selected = nil
        visible = ""
        file = nil
        timeline = nil
        importing = false
        error = nil
    }
}

struct CaptionOverlay: View {
    @ObservedObject var captions: CaptionController
    @AppStorage("captionSize") var size = 20.0
    @AppStorage("captionTop") var top = false
    @AppStorage("captionYellow") var yellow = false

    var body: some View {
        if !captions.visible.isEmpty {
            Text(verbatim: captions.visible)
                .font(.system(size: size, weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(yellow ? Color.yellow : Color.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 5))
                .padding(.horizontal, 12).padding(.vertical, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: top || captions.selected != nil ? .top : .bottom)
                .allowsHitTesting(false)
        }
    }
}

struct CaptionSettings: View {
    @ObservedObject var captions: CaptionController
    let session: FullPlayback
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var query = ""
    @State private var removing = false
    @AppStorage("captionSize") private var size = 20.0
    @AppStorage("captionTop") private var top = false
    @AppStorage("captionYellow") private var yellow = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Embedded") {
                    if captions.tracks.isEmpty { Text("No selectable embedded tracks") }
                    else {
                        Button { captions.choose(nil) } label: {
                            row("Off", selected: captions.selected == nil)
                        }
                        ForEach(captions.tracks.indices, id: \.self) { index in
                            Button { captions.choose(index) } label: {
                                row(captions.tracks[index], selected: captions.selected == index)
                            }
                        }
                    }
                }
                Section {
                    Button(captions.file == nil ? "Add subtitle file" : "Replace subtitle file") { picking = true }
                        .disabled(captions.importing)
                    if captions.importing { ProgressView("Reading subtitles…") }
                    if let error = captions.error { Text(error).foregroundStyle(.red) }
                    if let file = captions.file { external(file) }
                } header: { Text("External") } footer: {
                    Text("SRT, VTT, ASS and SSA up to 4 MB. Sceneo saves one plain-text copy per video. Select an embedded track too for two languages.")
                }
                if let file = captions.file, let timeline = captions.timeline {
                    Section("Find a line") {
                        TextField("Search subtitle text", text: $query)
                        if !query.isEmpty {
                            let matches = timeline.cues.filter { $0.text.localizedStandardContains(query) }
                            if matches.isEmpty { Text("No matching lines") }
                            ForEach(matches.prefix(100)) { cue in
                                Button {
                                    captions.adjust(delay: file.delay, enabled: true)
                                    Task { await session.seek(cue.start + file.delay) }
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(verbatim: cue.text)
                                        Text(Duration.seconds(max(0, cue.start + file.delay)).formatted(.time(pattern: .hourMinuteSecond)))
                                            .font(.caption.monospacedDigit())
                                    }
                                }
                            }
                            if matches.count > 100 { Text("Showing the first 100 matches") }
                        }
                    }
                }
            }
            .navigationTitle("Subtitles")
            .toolbar { Button("Done") { dismiss() } }
            .fileImporter(isPresented: $picking, allowedContentTypes: SubtitleFile.extensions.map {
                UTType(filenameExtension: $0) ?? .data
            }) { result in
                switch result {
                case .success(let url): Task { await captions.load(url) }
                case .failure: captions.error = "Could not access the selected file."
                }
            }
        }
    }

    private func row(_ name: String, selected: Bool) -> some View {
        HStack {
            Text(verbatim: name)
            Spacer()
            if selected { Image(systemName: "checkmark") }
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func external(_ file: SubtitleFile) -> some View {
        Toggle(file.name, isOn: Binding(get: { file.enabled }, set: {
            captions.adjust(delay: file.delay, enabled: $0)
        }))
        Stepper(value: Binding(get: { file.delay }, set: {
            captions.adjust(delay: $0, enabled: file.enabled)
        }), in: -30...30, step: 0.1) {
            Text("Delay: \(file.delay, specifier: "%.1f") s")
        }
        Button("Reset timing") { captions.adjust(delay: 0, enabled: file.enabled) }
        Stepper("Text size: \(Int(size))", value: $size, in: 12...40, step: 2)
        Toggle("Yellow text", isOn: $yellow)
        if captions.selected == nil { Toggle("Show at top", isOn: $top) }
        else { Text("External text appears above embedded subtitles.") }
        Button("Remove subtitle copy", role: .destructive) { removing = true }
            .confirmationDialog("Remove the saved subtitle copy?", isPresented: $removing) {
                Button("Remove copy", role: .destructive) { captions.detach() }
                Button("Cancel", role: .cancel) {}
            }
    }
}
