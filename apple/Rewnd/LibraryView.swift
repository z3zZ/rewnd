import SwiftUI
import CoreImage

struct LibraryView: View {
    @EnvironmentObject private var store: SessionStore
    @EnvironmentObject private var recorder: Recorder
    var onExport: (Session) -> Void
    var onContinue: (Session) -> Void

    @EnvironmentObject private var camera: CameraController
    @State private var renaming: Session?
    @State private var renameText = ""
    @State private var deleting: Session?
    @State private var playing: IdentifiedURL?

    private let columns = [GridItem(.adaptive(minimum: 250, maximum: 380), spacing: 16)]

    var body: some View {
        Group {
            if store.sessions.isEmpty {
                VStack(spacing: 12) {
                    RewindMark(size: 40)
                    Text("No sessions yet").font(Theme.sans(18, semibold: true)).foregroundStyle(Theme.text)
                    Text("Hit record, work, and your timelapses land here.")
                        .font(Theme.sans(14)).foregroundStyle(Theme.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(store.sessions) { s in
                            SessionCard(session: s,
                                        isLive: recorder.session == s,
                                        canContinue: canContinue,
                                        onExport: { onExport(s) },
                                        onContinue: { onContinue(s) },
                                        onPlay: { playing = IdentifiedURL(url: $0) },
                                        onRename: { renameText = s.title; renaming = s },
                                        onDelete: { deleting = s })
                        }
                    }
                    .padding(20)
                }
            }
        }
        .onAppear { store.reload() }
        // The live session's shot count and its badge follow the recording as it starts and stops.
        .onChange(of: recorder.isRecording) { store.reload() }
        .sheet(item: $playing) { PlayerSheet(url: $0.url) }
        .alert("Rename session", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                renaming?.rename(renameText)
                renaming = nil
                store.reload()
            }
        }
        .confirmationDialog("Delete this session?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete frames and videos", role: .destructive) {
                if let s = deleting { store.delete(s) }
                deleting = nil
            }
        } message: {
            Text("This removes the raw frames and every video exported from them. It can't be undone.")
        }
    }
}

extension LibraryView {
    /// Carrying on needs a free recorder and a camera to open.
    var canContinue: Bool {
        !recorder.isRecording && camera.status != .noCamera && camera.status != .denied
    }
}

struct SessionCard: View {
    let session: Session
    var isLive = false
    var canContinue = true
    var onExport: () -> Void
    var onContinue: () -> Void = {}
    var onPlay: (URL) -> Void
    var onRename: () -> Void
    var onDelete: () -> Void

    @State private var thumb: CGImage?
    @State private var info: Info?

    struct Info {
        var frames: Int
        var duration: Double
        var videos: [URL]
        var bytes: Int64
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.black
                FrameImage(image: thumb)
                if isLive {
                    Text("● REC").font(Theme.mono(11, bold: true)).foregroundStyle(Theme.accent)
                        .padding(6).background(Capsule().fill(Color.black.opacity(0.7)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(8)
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture { if !isLive { onExport() } }

            VStack(alignment: .leading, spacing: 6) {
                Text(session.title).font(Theme.sans(15, semibold: true)).foregroundStyle(Theme.text).lineLimit(1)
                if let info {
                    Text("\(Fmt.short(info.duration)) · \(Fmt.shots(info.frames)) · \(Fmt.bytes(info.bytes))")
                        .font(Theme.mono(11)).foregroundStyle(Theme.muted)
                } else {
                    Text(" ").font(Theme.mono(11))
                }
                HStack(spacing: 8) {
                    Button("Export…", action: onExport).buttonStyle(PrimaryButtonStyle()).disabled(isLive)
                    if let v = info?.videos.first {
                        Button { onPlay(v) } label: { Image(systemName: "play.fill") }
                            .buttonStyle(SecondaryButtonStyle())
                            .help("Play the latest export")
                    }
                    Spacer()
                    Menu {
                        if let v = info?.videos.first {
                            ShareLink(item: v) { Label("Share latest video", systemImage: "square.and.arrow.up") }
                        }
                        #if os(macOS)
                        Button { Platform.reveal(session.url) } label: { Label("Show in Finder", systemImage: "folder") }
                        #endif
                        Button(action: onContinue) { Label("Continue recording", systemImage: "record.circle") }
                            .disabled(isLive || !canContinue)
                        // Not while it records: the recorder's copy of session.json is the live one.
                        Button(action: onRename) { Label("Rename", systemImage: "pencil") }
                            .disabled(isLive)
                        Divider()
                        Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
                            .disabled(isLive)
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 28, height: 28)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .foregroundStyle(Theme.muted)
                }
                .padding(.top, 4)
            }
            .padding(14)
        }
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.line))
        .task(id: "\(session.url.path) \(isLive)") { await load() }
    }

    private func load() async {
        let s = session
        let result: (CGImage?, Info) = await Task.detached(priority: .utility) {
            let frames = s.frames()
            var image: CGImage?
            // Middle of the session: more representative than the first shot of an empty desk.
            if !frames.isEmpty, let small = loadThumbnail(frames[frames.count / 2], maxPixel: 720) {
                var shape = s.export
                shape.aspect = Aspect.original.rawValue   // thumbnails show the whole shot
                image = Renderer.shared.image(CIImage(cgImage: small), look: s.look, export: shape,
                                              overlay: nil, elapsed: 0, wall: nil, maxShortSide: 360)
                    ?? small
            }
            return (image, Info(frames: frames.count, duration: s.recordedSeconds(), videos: s.videos(), bytes: s.sizeBytes()))
        }.value
        thumb = result.0
        info = result.1
    }
}
