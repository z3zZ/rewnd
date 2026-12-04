import SwiftUI
import CoreImage

/// Shape, length and overlays for one export, with a scrubbable preview of the real output.
struct ExportView: View {
    let session: Session
    let autoStart: Bool

    @Environment(\.dismiss) private var dismiss
    @StateObject private var job = ExportJob()
    @State private var look: Look
    @State private var overlay: Overlay
    @State private var export: ExportSettings
    @State private var overlaysOn = true
    @State private var frames: [URL] = []
    @State private var stamps: [Int: Double] = [:]
    @State private var scrub: Double = 0.5
    @State private var preview: CGImage?
    @State private var renderGen = 0
    @State private var playing: IdentifiedURL?
    @State private var photosMessage: String?

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var hSize
    private var wide: Bool { hSize == .regular }
    #else
    private let wide = true
    #endif

    init(session: Session, autoStart: Bool) {
        self.session = session
        self.autoStart = autoStart
        _look = State(initialValue: session.look)
        _overlay = State(initialValue: session.overlay)
        _export = State(initialValue: session.export)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if wide {
                HStack(spacing: 0) {
                    previewPane
                    Rectangle().fill(Theme.line).frame(width: 1)
                    ScrollView { controls }.frame(width: 340).background(Theme.surface)
                }
            } else {
                ScrollView {
                    previewPane.frame(height: 380)
                    controls
                }
            }
            footer
        }
        .background(Theme.bg)
        #if os(macOS)
        .frame(minWidth: 960, minHeight: 640)
        #endif
        .task {
            let s = session
            let loaded = await Task.detached { (s.frames(), s.timestamps()) }.value
            frames = loaded.0
            stamps = loaded.1
            renderPreview()
            if autoStart, !frames.isEmpty { startExport() }
        }
        .onChange(of: export) { renderPreview() }
        .onChange(of: overlay) { renderPreview() }
        .onChange(of: look) { renderPreview() }
        .onChange(of: overlaysOn) { renderPreview() }
        .onChange(of: scrub) { renderPreview() }
        .sheet(item: $playing) { PlayerSheet(url: $0.url) }
    }

    // MARK: header / footer

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Export").font(Theme.mono(15, bold: true)).foregroundStyle(Theme.text)
                Text(session.title).font(Theme.sans(13)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer()
            Button(job.state == .running ? "Hide" : "Close") { dismiss() }
                .buttonStyle(SecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Theme.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            switch job.state {
            case .idle:
                Text(Exporter.describe(frames: frames.count, export: export))
                    .font(Theme.mono(12)).foregroundStyle(Theme.muted)
                Spacer()
                Button("Export video") { startExport() }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(frames.isEmpty)
                    .keyboardShortcut(.defaultAction)
            case .running:
                ProgressView(value: job.progress).tint(Theme.accent)
                Text("\(Int(job.progress * 100))%").font(Theme.mono(12)).foregroundStyle(Theme.muted).frame(width: 44)
                Button("Cancel") { job.cancel() }.buttonStyle(SecondaryButtonStyle())
            case .done(let url):
                if wide {
                    doneLabel(url)
                    Spacer()
                    doneButtons(url)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        doneLabel(url)
                        HStack(spacing: 8) { doneButtons(url) }
                    }
                }
            case .failed(let msg):
                Label(msg, systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.sans(13)).foregroundStyle(Color.yellow).lineLimit(2)
                Spacer()
                Button("Try again") { startExport() }.buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    @ViewBuilder
    private func doneLabel(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Saved \(url.lastPathComponent)", systemImage: "checkmark.circle.fill")
                .font(Theme.sans(13)).foregroundStyle(Theme.text).lineLimit(1)
            if let m = photosMessage { Text(m).font(Theme.sans(12)).foregroundStyle(Theme.muted).lineLimit(1) }
        }
    }

    @ViewBuilder
    private func doneButtons(_ url: URL) -> some View {
        Button { playing = IdentifiedURL(url: url) } label: { Image(systemName: "play.fill") }
            .buttonStyle(SecondaryButtonStyle())
            .help("Play")
        #if os(macOS)
        Button("Show in Finder") { Platform.reveal(url) }.buttonStyle(SecondaryButtonStyle())
        #else
        Button("Save to Photos") { saveToPhotos(url) }.buttonStyle(SecondaryButtonStyle())
        #endif
        ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
            .buttonStyle(PrimaryButtonStyle())
        Button("Again") { job.reset() }.buttonStyle(SecondaryButtonStyle())
    }

    // MARK: preview

    private var previewPane: some View {
        VStack(spacing: 12) {
            ZStack {
                Color.black
                FrameImage(image: preview).padding(12)
                if frames.isEmpty { ProgressView().tint(Theme.accent) }
            }
            if frames.count > 1 {
                HStack(spacing: 10) {
                    Image(systemName: "film").foregroundStyle(Theme.muted)
                    Slider(value: $scrub, in: 0...1).tint(Theme.accent)
                    Text(scrubLabel).font(Theme.mono(11)).foregroundStyle(Theme.muted).frame(minWidth: 70, alignment: .trailing)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var scrubIndex: Int { frames.isEmpty ? 0 : Int((scrub * Double(frames.count - 1)).rounded()) }

    private var scrubLabel: String {
        guard !frames.isEmpty else { return "" }
        return "\(scrubIndex + 1) / \(frames.count)"
    }

    private func renderPreview() {
        guard !frames.isEmpty else { return }
        renderGen += 1
        let gen = renderGen
        let url = frames[scrubIndex]
        let firstURL = frames[0]
        let stamps = self.stamps
        let look = self.look, export = self.export, overlay = overlaysOn ? self.overlay : nil
        Task.detached(priority: .userInitiated) {
            guard let raw = Renderer.loadFrame(url) else { return }
            func t(_ u: URL) -> Double? { Session.frameIndex(u.lastPathComponent).flatMap { stamps[$0] } }
            let ts = t(url) ?? 0
            let t0 = t(firstURL) ?? ts
            let img = Renderer.shared.image(raw, look: look, export: export, overlay: overlay,
                                            elapsed: ts - t0, wall: Date(timeIntervalSince1970: ts), maxShortSide: 720)
            await MainActor.run { if gen == renderGen { preview = img } }
        }
    }

    // MARK: controls

    private var controls: some View {
        VStack(spacing: 0) {
            PanelSection(title: "Shape") {
                Picker("", selection: $export.aspect) {
                    ForEach(Aspect.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .labelsHidden().pickerStyle(.segmented)
                if export.aspectValue != .original {
                    Picker("", selection: $export.fit) {
                        Text("Crop to fill").tag("crop")
                        Text("Fit over blur").tag("blur")
                    }
                    .labelsHidden().pickerStyle(.segmented)
                    if export.fit == "crop" {
                        SliderRow(title: "Framing", value: $export.cropOffset, range: -1...1,
                                  format: { v in abs(v) < 0.02 ? "centre" : String(format: "%+.0f%%", v * 100) })
                    }
                }
                ToggleRow(title: "Mirror", isOn: $look.mirror)
            }

            PanelSection(title: "Length") {
                Picker("", selection: $export.lengthMode) {
                    Text("Fit to length").tag("target")
                    Text("Every frame").tag("fps")
                }
                .labelsHidden().pickerStyle(.segmented)
                if export.lengthMode == "target" {
                    Row(title: "Video length") {
                        Stepper(value: $export.targetSeconds, in: 5...600, step: 5) {
                            Text("\(Int(export.targetSeconds)) s").font(Theme.mono(13)).foregroundStyle(Theme.text)
                        }
                        .fixedSize()
                    }
                    HStack(spacing: 6) {
                        ForEach([15.0, 30, 60, 90], id: \.self) { v in
                            Button("\(Int(v)) s") { export.targetSeconds = v }
                                .buttonStyle(SecondaryButtonStyle())
                        }
                    }
                }
                Row(title: "Frame rate") {
                    Picker("", selection: $export.fps) {
                        Text("24").tag(24); Text("30").tag(30); Text("60").tag(60)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                SliderRow(title: "Hold last frame", value: $export.holdEnd, range: 0...4, step: 0.5,
                          format: { String(format: "%.1f s", $0) }, resetTo: 1.5)
            }

            PanelSection(title: "Overlays") {
                ToggleRow(title: "Show overlays", isOn: $overlaysOn)
                if overlaysOn {
                    ToggleRow(title: "Stopwatch", isOn: $overlay.timer)
                    ToggleRow(title: "Time of day", isOn: $overlay.clock)
                    ToggleRow(title: "rewnd tag", isOn: $overlay.watermark)
                    TextField("Caption", text: $overlay.text).textFieldStyle(.roundedBorder)
                }
            }

            PanelSection(title: "Quality") {
                Picker("", selection: $export.quality) {
                    Text("High").tag("high"); Text("Balanced").tag("balanced"); Text("Small file").tag("small")
                }
                .labelsHidden().pickerStyle(.segmented)
                Row(title: "Resolution") {
                    Picker("", selection: $export.size) {
                        Text("720p").tag(720); Text("1080p").tag(1080); Text("4K").tag(2160); Text("Source").tag(0)
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                }
            }
        }
        .disabled(job.state == .running)
    }

    // MARK: actions

    private func startExport() {
        photosMessage = nil
        job.run(session: session, look: look, export: export, overlay: overlaysOn ? overlay : nil)
    }

    #if os(iOS)
    private func saveToPhotos(_ url: URL) {
        Task {
            switch await PhotosSaver.save(url) {
            case .success: photosMessage = "Saved to Photos"
            case .failure(let e): photosMessage = e.localizedDescription
            }
        }
    }
    #endif
}
