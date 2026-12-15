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
    @State private var pos = 0                    // index into `frames` of the shot on screen
    @State private var edit = FrameEdit()
    @State private var savedEdit = FrameEdit()    // what session.json holds
    @State private var numbers: [Int?] = []       // the number in each frame's file name
    @State private var mask: [Bool] = []          // kept? for each of `frames`
    @State private var cutFrom: Int?              // "Cut from here" was pressed at this frame number
    @State private var recorded: Double = 0
    @State private var previewRemoved = false
    @FocusState private var previewFocused: Bool
    @State private var cutText = ""               // the typed "remove shots" field (Mac)
    @State private var cutError: String?
    @FocusState private var cutFieldFocused: Bool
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
            let loaded = await Task.detached { () -> ([URL], [Int: Double], FrameEdit, Double) in
                s.refresh()   // a trim saved through another Session object, or by the desktop app
                return (s.frames(), s.timestamps(), s.edit, s.recordedSeconds())
            }.value
            frames = loaded.0
            numbers = frames.map { Session.frameIndex($0.lastPathComponent) }
            stamps = loaded.1
            edit = loaded.2
            savedEdit = loaded.2
            recorded = loaded.3
            mask = edit.keptMask(numbers)
            // Start in the middle of what's kept, like the library's thumbnail.
            let kept = mask.indices.filter { mask[$0] }
            pos = kept.isEmpty ? frames.count / 2 : kept[kept.count / 2]
            previewFocused = true
            renderPreview()
            if autoStart, keptCount > 0 { startExport() }
        }
        .onChange(of: edit) {
            mask = edit.keptMask(numbers)
            cutText = FrameEdit.formatRanges(edit.cuts)
            cutError = nil
            renderPreview()
        }
        .onChange(of: pos) { renderPreview() }
        .onDisappear { saveEdit() }
        .onChange(of: export) { renderPreview() }
        .onChange(of: overlay) { renderPreview() }
        .onChange(of: look) { renderPreview() }
        .onChange(of: overlaysOn) { renderPreview() }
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
                if !frames.isEmpty, keptCount == 0 {
                    Text("Every shot is removed. Restore some to export.")
                        .font(Theme.sans(12)).foregroundStyle(Color.yellow)
                } else {
                    Text(Exporter.describe(frames: keptCount, export: export))
                        .font(Theme.mono(12)).foregroundStyle(Theme.muted)
                }
                Spacer()
                Button("Export video") { startExport() }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(keptCount == 0)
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
                // A removed shot stays on disk and can be looked at; it just isn't in the video.
                FrameImage(image: preview).padding(12).opacity(previewRemoved ? 0.35 : 1)
                if previewRemoved {
                    Text("removed").font(Theme.mono(12, bold: true)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(Color.black.opacity(0.75)))
                        .overlay(Capsule().stroke(Theme.line))
                }
                if frames.isEmpty { ProgressView().tint(Theme.accent) }
            }
            .contentShape(Rectangle())
            .onTapGesture { previewFocused = true }
            if frames.count > 1 {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "film").foregroundStyle(Theme.muted)
                        // One step is one shot, so a cut lands on the shot that's showing.
                        Slider(value: Binding(get: { Double(scrubIndex) }, set: { pos = Int($0.rounded()) }),
                               in: 0...Double(frames.count - 1), step: 1)
                            .tint(Theme.accent)
                        Text(scrubLabel).font(Theme.mono(11)).foregroundStyle(Theme.muted).frame(minWidth: 70, alignment: .trailing)
                    }
                    TrimStrip(mask: mask, pos: scrubIndex, startIndex: trimStartIndex, endIndex: trimEndIndex,
                              onSeek: { pos = $0 }, onStart: { setStart(index: $0) }, onEnd: { setEnd(index: $0) })
                        .padding(.leading, 28).padding(.trailing, 80)   // lines up with the slider's track
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .focusable()
        .focused($previewFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .onKeyPress(characters: .letters) { press in
            switch press.characters.lowercased() {
            case "i": startHere()
            case "o": endHere()
            case "x": cutHere()
            default: return .ignored
            }
            return .handled
        }
        #endif
    }

    private var scrubIndex: Int { frames.isEmpty ? 0 : pos.clamped(to: 0...(frames.count - 1)) }

    private var scrubLabel: String {
        guard !frames.isEmpty else { return "" }
        return "\(scrubIndex + 1) / \(frames.count)"
    }

    // MARK: trim and cut

    private var keptCount: Int { mask.reduce(0) { $0 + ($1 ? 1 : 0) } }
    private var currentNumber: Int? { numbers.indices.contains(scrubIndex) ? numbers[scrubIndex] : nil }

    /// Where the trim handles sit: the first and last shots the trim (not the cuts) lets through.
    private var trimStartIndex: Int {
        guard let start = edit.start else { return 0 }
        return numbers.firstIndex { ($0 ?? 0) >= start } ?? max(0, frames.count - 1)
    }
    private var trimEndIndex: Int {
        guard let end = edit.end else { return max(0, frames.count - 1) }
        return numbers.lastIndex { ($0 ?? .max) <= end } ?? 0
    }

    private func step(_ by: Int) {
        guard !frames.isEmpty else { return }
        pos = (scrubIndex + by).clamped(to: 0...(frames.count - 1))
    }

    /// The first shot means "from the first", stored as no trim, so later shots aren't left out by a number.
    private func setStart(index i: Int) {
        guard frames.indices.contains(i) else { return }
        pos = i
        if i == 0 { edit = edit.withStart(nil) } else if let n = numbers[i] { edit = edit.withStart(n) }
    }

    private func setEnd(index i: Int) {
        guard frames.indices.contains(i) else { return }
        pos = i
        if i == frames.count - 1 { edit = edit.withEnd(nil) } else if let n = numbers[i] { edit = edit.withEnd(n) }
    }

    private func startHere() { setStart(index: scrubIndex) }
    private func endHere() { setEnd(index: scrubIndex) }

    /// First press marks one side of the cut, the second press the other. Either order works.
    private func cutHere() {
        guard let n = currentNumber else { return }
        if let from = cutFrom {
            edit = edit.withCut(from, n)
            cutFrom = nil
        } else {
            cutFrom = n
        }
    }

    /// Only writes when the trim or cuts changed, and only the "edit" key.
    private func saveEdit() {
        guard edit != savedEdit else { return }
        if (try? session.updateMeta(["edit": edit.json])) != nil { savedEdit = edit }
    }

    private var editSection: some View {
        PanelSection(title: "Trim and cut") {
            Text(frames.isEmpty ? " " : "Keeping \(keptCount) of \(Fmt.shots(frames.count)) · recorded \(Fmt.short(recorded))")
                .font(Theme.mono(11)).foregroundStyle(Theme.muted)
            HStack(spacing: 8) {
                Button("Start here", action: startHere).buttonStyle(SecondaryButtonStyle()).help("Start the video at this shot (I)")
                Button("End here", action: endHere).buttonStyle(SecondaryButtonStyle()).help("End the video at this shot (O)")
            }
            if let from = cutFrom {
                HStack(spacing: 8) {
                    Button("Cut to here", action: cutHere).buttonStyle(PrimaryButtonStyle())
                    Button("Cancel") { cutFrom = nil }.buttonStyle(SecondaryButtonStyle())
                }
                Text("Cutting from shot \(from). Move to the other end of the stretch.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.muted)
            } else {
                Button("Cut from here", action: cutHere).buttonStyle(SecondaryButtonStyle())
                    .help("Mark a stretch to leave out (X)")
            }
            if let start = edit.start {
                editRow("Starts at \(start)") { edit = edit.withStart(nil) }
            }
            if let end = edit.end {
                editRow("Ends at \(end)") { edit = edit.withEnd(nil) }
            }
            ForEach(Array(edit.cuts.enumerated()), id: \.offset) { i, c in
                editRow(c.count == 1 ? "Cut \(c.lowerBound)" : "Cut \(c.lowerBound) to \(c.upperBound)") {
                    edit = edit.withoutCut(i)
                }
            }
            #if os(macOS)
            TextField("Remove shots: 120-180, 400", text: $cutText).textFieldStyle(.roundedBorder)
                .focused($cutFieldFocused)
                .onSubmit(applyTyped)
                .onChange(of: cutFieldFocused) { if !cutFieldFocused { applyTyped() } }
                .help("Type the shots to leave out, then press Return. 950- runs to the end.")
            if let cutError {
                Text(cutError).font(Theme.sans(12)).foregroundStyle(Theme.accent)
            }
            #endif
            if !edit.isEmpty {
                Button("Restore all shots") { edit = FrameEdit(); cutFrom = nil }.buttonStyle(SecondaryButtonStyle())
            }
            Text(Platform.isMac ? "Nothing is deleted. Keys: I start, O end, X cut, ← → step."
                                : "Nothing is deleted. Removed shots stay in the session.")
                .font(Theme.sans(12)).foregroundStyle(Theme.muted)
        }
    }

    /// The typed field replaces the whole list of cuts. Text it can't read changes nothing.
    private func applyTyped() {
        do {
            let cuts = try FrameEdit.parseRanges(cutText, last: numbers.compactMap { $0 }.max())
            cutError = nil
            edit = edit.withCuts(cuts)
            cutText = FrameEdit.formatRanges(edit.cuts)
        } catch {
            cutError = error.localizedDescription
        }
    }

    private func editRow(_ text: String, remove: @escaping () -> Void) -> some View {
        HStack {
            Text(text).font(Theme.mono(12)).foregroundStyle(Theme.text)
            Spacer()
            Button(action: remove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(Theme.muted).accessibilityLabel("Remove: \(text)")
        }
    }

    private func renderPreview() {
        guard !frames.isEmpty else { return }
        renderGen += 1
        let gen = renderGen
        let url = frames[scrubIndex]
        // The stopwatch counts from the first kept shot, as the export does.
        let firstURL = mask.firstIndex(of: true).map { frames[$0] } ?? frames[0]
        previewRemoved = mask.indices.contains(scrubIndex) && !mask[scrubIndex]
        let stamps = self.stamps
        let look = self.look, export = self.export, overlay = overlaysOn ? self.overlay : nil
        Task.detached(priority: .userInitiated) {
            guard let raw = Renderer.loadFrame(url) else { return }
            func t(_ u: URL) -> Double? { Session.frameIndex(u.lastPathComponent).flatMap { stamps[$0] } }
            let ts = t(url) ?? 0
            let t0 = t(firstURL) ?? ts
            let img = Renderer.shared.image(raw, look: look, export: export, overlay: overlay,
                                            elapsed: max(0, ts - t0), wall: Date(timeIntervalSince1970: ts), maxShortSide: 720)
            await MainActor.run { if gen == renderGen { preview = img } }
        }
    }

    // MARK: controls

    private var controls: some View {
        VStack(spacing: 0) {
            if frames.count > 1 { editSection }

            PanelSection(title: "Picture") {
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
        saveEdit()   // the exporter reads the trim from session.json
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

/// The whole session as a strip: kept stretches lit, removed ones dark, a line for the shot on
/// screen, and a handle at each end of the trim to drag. Tapping or dragging elsewhere scrubs.
struct TrimStrip: View {
    let mask: [Bool]
    let pos: Int
    let startIndex: Int
    let endIndex: Int
    var onSeek: (Int) -> Void
    var onStart: (Int) -> Void
    var onEnd: (Int) -> Void

    private let grip: CGFloat = Platform.isMac ? 22 : 44   // a finger needs the full 44 points

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width), n = max(1, mask.count)
            let x = { (i: Int) -> CGFloat in w * CGFloat(i) / CGFloat(n) }
            let index = { (px: CGFloat) -> Int in Int((px / w * CGFloat(n)).rounded(.down)).clamped(to: 0...(n - 1)) }
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4), with: .color(Theme.raised))
                    for run in FrameEdit.runs(mask, value: true) {
                        let r = CGRect(x: x(run.lowerBound), y: 0, width: max(1, x(run.upperBound + 1) - x(run.lowerBound)), height: size.height)
                        ctx.fill(Path(r), with: .color(Theme.accent.opacity(0.55)))
                    }
                    let px = x(pos) + w / CGFloat(n) / 2
                    ctx.fill(Path(CGRect(x: px - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("strip")).onChanged { onSeek(index($0.location.x)) })

                handle.position(x: x(startIndex), y: geo.size.height / 2)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("strip")).onChanged { onStart(index($0.location.x)) })
                    .accessibilityLabel("Trim start")
                handle.position(x: x(endIndex + 1), y: geo.size.height / 2)
                    // The end handle sits after its shot, so a touch belongs to the shot left of it.
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("strip")).onChanged { onEnd(index($0.location.x - w / CGFloat(n) / 2)) })
                    .accessibilityLabel("Trim end")
            }
            .coordinateSpace(name: "strip")
        }
        .frame(height: 30)
    }

    private var handle: some View {
        RoundedRectangle(cornerRadius: 3).fill(Theme.text)
            .frame(width: 6, height: 38)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.black.opacity(0.6)))
            .frame(width: grip, height: 44)
            .contentShape(Rectangle())
    }
}
