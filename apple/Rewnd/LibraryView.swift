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
    @State private var deleteFailed: String?      // title of a session that wouldn't go
    @State private var playing: IdentifiedURL?
    @State private var selecting = false          // picking sessions to merge
    @State private var picked: [URL] = []
    @State private var merging: MergeTarget?

    struct MergeTarget: Identifiable {
        let id = UUID()
        let sessions: [Session]
    }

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
                    if store.sessions.count > 1 { mergeBar.padding(.horizontal, 20).padding(.top, 14) }
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(store.sessions) { s in
                            SessionCard(session: s,
                                        isLive: recorder.session == s,
                                        canContinue: canContinue,
                                        picking: selecting,
                                        isPicked: picked.contains(s.url),
                                        onPick: { toggle(s) },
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
        .sheet(item: $merging, onDismiss: {
            selecting = false
            picked = []
            store.reload()
        }) { t in
            MergeView(sessions: t.sessions)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
        .alert("Rename session", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                renaming?.rename(renameText)
                renaming = nil
                store.reload()
            }
        }
        .confirmationDialog(Session.canTrash ? "Move this session to the Trash?" : "Delete this session?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button(Session.canTrash ? "Move to Trash" : "Delete frames and videos", role: .destructive) {
                if let s = deleting, !store.delete(s) { deleteFailed = s.title }
                deleting = nil
            }
        } message: {
            Text(Session.canTrash
                 ? "The raw frames and every video exported from them go to the Trash. You can put them back from there."
                 : "This removes the raw frames and every video exported from them. It can't be undone.")
        }
        .alert("Couldn't remove it", isPresented: Binding(get: { deleteFailed != nil }, set: { if !$0 { deleteFailed = nil } })) {
            Button("OK", role: .cancel) { deleteFailed = nil }
        } message: {
            Text(Session.canTrash ? "“\(deleteFailed ?? "")” couldn't be moved to the Trash, so it's still in your library."
                                  : "“\(deleteFailed ?? "")” couldn't be deleted, so it's still in your library.")
        }
    }
}

extension LibraryView {
    /// One quiet button until it's pressed, then what to do and how far along the picking is.
    var mergeBar: some View {
        HStack(spacing: 10) {
            if selecting {
                Text(picked.count < 2 ? "Pick two or more sessions to merge" : "\(picked.count) picked")
                    .font(Theme.sans(13)).foregroundStyle(Theme.muted)
                Spacer()
                Button("Cancel") { selecting = false; picked = [] }.buttonStyle(SecondaryButtonStyle())
                Button("Review") {
                    let chosen = store.sessions.filter { picked.contains($0.url) }
                    if chosen.count > 1 { merging = MergeTarget(sessions: chosen) }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(picked.count < 2)
            } else {
                Spacer()
                Button("Merge sessions…") { selecting = true }.buttonStyle(SecondaryButtonStyle())
            }
        }
    }

    func toggle(_ s: Session) {
        if let i = picked.firstIndex(of: s.url) { picked.remove(at: i) } else { picked.append(s.url) }
    }

    /// Carrying on needs a free recorder and a camera to open.
    var canContinue: Bool {
        !recorder.isRecording && camera.status != .noCamera && camera.status != .denied
    }
}

struct SessionCard: View {
    let session: Session
    var isLive = false
    var canContinue = true
    var picking = false
    var isPicked = false
    var onPick: () -> Void = {}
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
            .overlay(alignment: .topTrailing) {
                if picking, pickable {
                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 24)).foregroundStyle(isPicked ? Theme.accent : Theme.text)
                        .background(Circle().fill(Color.black.opacity(0.6)))
                        .padding(10)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if picking { if pickable { onPick() } } else if !isLive { onExport() }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(session.title).font(Theme.sans(15, semibold: true)).foregroundStyle(Theme.text).lineLimit(1)
                if let info {
                    Text("\(Fmt.short(info.duration)) · \(Fmt.shots(info.frames)) · \(Fmt.bytes(info.bytes))")
                        .font(Theme.mono(11)).foregroundStyle(Theme.muted)
                } else {
                    Text(" ").font(Theme.mono(11))
                }
                if picking {
                    // A session that's recording is still growing, and an empty one adds nothing.
                    Button(action: { if pickable { onPick() } }) {
                        Text(pickable ? (isPicked ? "Picked" : Platform.isMac ? "Click to pick" : "Tap to pick")
                                      : (isLive ? "Recording, so it can't be merged" : "No shots, so it can't be merged"))
                            .font(Theme.sans(13)).foregroundStyle(isPicked ? Theme.accent : Theme.muted)
                            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).padding(.top, 4)
                } else {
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
            }
            .padding(14)
        }
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(isPicked && picking ? Theme.accent : Theme.line, lineWidth: isPicked && picking ? 2 : 1))
        .opacity(picking && !pickable ? 0.5 : 1)
        .task(id: "\(session.url.path) \(isLive)") { await load() }
    }

    private var pickable: Bool { !isLive && (info?.frames ?? 0) > 0 }

    private func load() async {
        let s = session
        let result: (CGImage?, Info) = await Task.detached(priority: .utility) {
            s.refresh()   // the store's copy can be older than session.json (a part added, an edit saved)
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
