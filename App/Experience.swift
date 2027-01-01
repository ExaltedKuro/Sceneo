import SwiftUI
import Network
import AVFoundation

struct LaunchMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var visible = true
    @State private var animating = false
    var body: some View {
        if visible {
            ZStack {
                Cinema.ink.ignoresSafeArea()
                ZStack {
                    Image("Signature").resizable()
                    Image("Signature").resizable()
                        .mask(Circle().stroke(lineWidth: 19).padding(18))
                        .rotationEffect(.degrees(animating ? 0 : -88))
                    LinearGradient(colors: [.clear, Cinema.gold.opacity(0.65), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: 42).rotationEffect(.degrees(22))
                        .offset(x: animating ? 125 : -125).blendMode(.screen)
                }.frame(width: 168, height: 168).clipShape(Circle())
                    .scaleEffect(animating ? 1 : 0.88)
            }.allowsHitTesting(false).accessibilityHidden(true)
                .task {
                    if reduced { visible = false; return }
                    withAnimation(.easeOut(duration: 0.72)) { animating = true }
                    try? await Task.sleep(for: .milliseconds(710))
                    withAnimation(.easeOut(duration: 0.24)) { visible = false }
                }
        }
    }
}

// Opt-in instrumentation counts display callbacks, not decoded video frames.
struct FrameMeter: UIViewRepresentable {
    final class Meter: UILabel {
        var link: CADisplayLink?
        var start: CFTimeInterval = 0
        var frames = 0
        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard let window else { return }
            let driver = CADisplayLink(target: self, selector: #selector(sample(_:)))
            let maximum = Float(window.screen.maximumFramesPerSecond)
            driver.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maximum), maximum: maximum, preferred: maximum)
            driver.add(to: .main, forMode: .common)
            link = driver
        }
        func stop() { link?.invalidate(); link = nil; frames = 0; start = 0 }
        @objc func sample(_ link: CADisplayLink) {
            if start == 0 { start = link.timestamp; return }
            frames += 1
            let delta = link.timestamp - start
            if delta >= 1 {
                text = " \(Int((Double(frames) / delta).rounded())) Hz "
                frames = 0
                start = link.timestamp
            }
        }
    }
    func makeUIView(context: Context) -> Meter {
        let label = Meter()
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        label.textColor = .white
        label.textAlignment = .center
        return label
    }
    func updateUIView(_ uiView: Meter, context: Context) {}
    static func dismantleUIView(_ uiView: Meter, coordinator: ()) { uiView.stop() }
}

struct ExperienceOverlay: View {
    @AppStorage("frameMeter") private var meter = false
    var body: some View {
        ZStack(alignment: .topTrailing) {
            LaunchMark()
            if meter { FrameMeter().frame(width: 62, height: 21).allowsHitTesting(false) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .allowsHitTesting(false)
    }
}

final class PreviewNetwork: @unchecked Sendable {
    static let shared = PreviewNetwork()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var wifi = false
    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            self.wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "Sceneo.network"))
    }
    var permitted: Bool {
        guard UserDefaults.standard.bool(forKey: "wifiPreviews") else { return true }
        lock.lock()
        defer { lock.unlock() }
        return wifi
    }
}

@MainActor final class StreamStats: ObservableObject {
    static let shared = StreamStats()
    private(set) var bytes = 0
    private(set) var seconds = 0.0
    private(set) var rate = 0.0
    private(set) var stalls = 0
    func sample(_ size: Int, elapsed: TimeInterval) {
        guard size >= 32768, elapsed > 0 else { return }
        bytes += size
        seconds += elapsed
        let speed = Double(size) * 8 / elapsed / 1_000_000
        rate = rate == 0 ? speed : 0.8 * rate + 0.2 * speed
    }
    func stalled() { stalls += 1 }
    func reset() { bytes = 0; seconds = 0; rate = 0; stalls = 0 }
}

struct ResourcePanel: View {
    @EnvironmentObject private var downloads: OfflineStore
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var index: MediaIndex
    @AppStorage("wifiPreviews") private var wifi = false
    @AppStorage("previewWidth") private var quality = 720
    @AppStorage("frameMeter") private var meter = false
    @AppStorage("quietHaptics") private var quiet = false
    @AppStorage("adaptiveBuffer") private var adaptive = true
    @State private var usage = DiskUsage()
    @State private var measuring = false
    @State private var revision = 0
    @State private var removed: Int?
    @State private var stats = ""
    private func sample() {
        let data = StreamStats.shared
        stats = data.bytes == 0 ? "Play a network video to measure transfer speed." :
            String(format: "%.1f Mbps · %@ read · %d stalls", data.rate,
                   ByteCountFormatter.string(fromByteCount: Int64(data.bytes), countStyle: .file), data.stalls)
    }
    var body: some View {
        Form {
            Section("Storage") {
                LabeledContent("On device", value: usage.label(usage.movies))
                LabeledContent("Previews", value: usage.label(usage.art))
                LabeledContent("Folder listings", value: usage.label(usage.folders))
                LabeledContent("Available space", value: usage.label(usage.free))
                if measuring { ProgressView("Measuring…") }
                Button("Refresh storage") { revision += 1 }.disabled(measuring)
                Button("Remove obsolete previews") {
                    Task {
                        measuring = true
                        removed = await Stills.shared.clean(active: Set(library.movies.map(\.id)), confirmed: index.completeRows)
                        revision += 1
                    }
                }.disabled(index.running || measuring)
                if let removed { Text("\(removed) obsolete previews removed.") }
            }
            Section {
                Picker("Preview quality", selection: $quality) {
                    Text("Compact · 360 px wide").tag(360)
                    Text("Balanced · 720 px wide").tag(720)
                    Text("Detailed · 1080 px wide").tag(1080)
                }
                Toggle("Wi-Fi only for batch previews", isOn: $wifi)
            } footer: { Text("Quality applies to new images. Visible artwork, folder listings and playback may still use mobile data.") }
            Section("Downloads") { DownloadQueue() }
            Section {
                Toggle("Adaptive streaming buffer", isOn: $adaptive)
                Text(stats).monospacedDigit()
                Button("Reset measurements") { StreamStats.shared.reset(); sample() }
            } header: { Text("Streaming diagnostics") } footer: {
                Text("Recent read speed includes network latency. Stalls count native network playback interruptions this session.")
            }
            Section {
                Toggle("Show interface refresh rate", isOn: $meter)
                Toggle("Navigation haptics", isOn: Binding(get: { !quiet }, set: { quiet = !$0 }))
            } footer: { Text("The meter samples display callbacks, not video FPS. Leave it off to save power.") }
        }
        .navigationTitle("Performance & storage")
        .task(id: revision) {
            measuring = true
            let files = library.movies.map { library.url($0) }
            usage = await DiskUsage.measure(files)
            measuring = false
        }
        .task {
            while !Task.isCancelled {
                sample()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

struct DiskUsage {
    var movies: Int64 = 0, art: Int64 = 0, folders: Int64 = 0, free: Int64 = 0
    func label(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
    static func measure(_ files: [URL]) async -> DiskUsage {
        let fm = FileManager.default
        func bytes(_ file: URL) -> Int64 {
            Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        func size(_ folder: URL) -> Int64 {
            guard let walk = fm.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
            var total: Int64 = 0
            for case let url as URL in walk { total += bytes(url) }
            return total
        }
        let root = SharedFolder.base
        let free = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity) ?? 0
        return DiskUsage(movies: files.reduce(0) { $0 + bytes($1) }, art: size(root.appending(path: "Artwork")),
                         folders: size(FolderCache.base), free: Int64(free))
    }
}
