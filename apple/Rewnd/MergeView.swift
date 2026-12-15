import SwiftUI

/// Runs one merge off the main actor: progress, cancel, result. The task holds the job until the
/// copy has really finished, so closing the sheet can't cut it short.
@MainActor
final class MergeJob: ObservableObject {
    enum State { case idle, running, done(Session, [String]), failed(String) }

    @Published private(set) var state: State = .idle
    @Published private(set) var progress: Double = 0
    private let cancelFlag = CancelFlag()

    var isRunning: Bool { if case .running = state { return true } else { return false } }

    func run(_ sessions: [Session], root: URL, title: String) {
        guard !isRunning else { return }
        state = .running
        progress = 0
        cancelFlag.set(false)
        let flag = cancelFlag
        Task.detached(priority: .userInitiated) {
            do {
                let result = try Merge.merge(sessions, root: root, title: title,
                                             progress: { done, total in
                                                 let p = Double(done) / Double(max(1, total))
                                                 Task { @MainActor in self.progress = p }
                                             },
                                             isCancelled: { flag.get() })
                await MainActor.run { self.state = .done(result.session, result.notes) }
            } catch MergeError.cancelled {
                await MainActor.run { self.state = .idle }
            } catch {
                await MainActor.run { self.state = .failed(error.localizedDescription) }
            }
        }
    }

    func cancel() { cancelFlag.set(true) }
    func reset() { if !isRunning { state = .idle } }
}

/// Review, working, done: join two or more sessions into one new session. The merge copies, so the
/// originals are untouched until the last screen asks about them, and keeping them is the default.
struct MergeView: View {
    let sessions: [Session]

    @EnvironmentObject private var store: SessionStore
    @EnvironmentObject private var recorder: Recorder
    @Environment(\.dismiss) private var dismiss
    @StateObject private var job = MergeJob()
    @State private var plan: Merge.Plan?
    @State private var planError: String?
    @State private var title = ""
    @State private var wait = 3                 // seconds before the destructive button wakes up
    @State private var removing = false
    @State private var outcome: Outcome?

    struct Outcome {
        var removed: Int
        var kept: [(Session, String)]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch job.state {
                    case .idle: review
                    case .running: working
                    case .done(let merged, let notes): done(merged, notes)
                    case .failed(let message): failed(message)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            footer
        }
        .background(Theme.bg)
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 480)
        #endif
        .interactiveDismissDisabled(job.isRunning || removing)
        .task {
            let picked = sessions, root = store.root
            do {
                plan = try await Task.detached { try Merge.plan(picked, root: root) }.value
            } catch {
                planError = error.localizedDescription
            }
        }
    }

    private var header: some View {
        HStack {
            Text("Merge sessions").font(Theme.mono(15, bold: true)).foregroundStyle(Theme.text)
            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Theme.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    // MARK: review

    @ViewBuilder
    private var review: some View {
        if let plan {
            Text("These become one new session, in this order. The originals are copied, not changed.")
                .font(Theme.sans(14)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(Array(plan.rows.enumerated()), id: \.offset) { i, row in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(i + 1)").font(Theme.mono(12, bold: true)).foregroundStyle(Theme.accent).frame(width: 18, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.title).font(Theme.sans(14, semibold: true)).foregroundStyle(Theme.text).lineLimit(1)
                            Text(describe(row)).font(Theme.mono(11)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 9)
                    if i < plan.rows.count - 1 { Rectangle().fill(Theme.line).frame(height: 1) }
                }
            }
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))

            Text(totals(plan)).font(Theme.mono(12)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            if plan.videos > 0 {
                Text("Exported videos aren't copied. \(videos(plan.videos)) in these sessions \(plan.videos == 1 ? "stays" : "stay") with the originals.")
                    .font(Theme.sans(13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(plan.warnings, id: \.self) { w in
                Label(w, systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.sans(13)).foregroundStyle(Color.yellow).fixedSize(horizontal: false, vertical: true)
            }
            TextField("Name for the merged session (optional)", text: $title).textFieldStyle(.roundedBorder)
        } else if let planError {
            Label(planError, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.sans(14)).foregroundStyle(Color.yellow).fixedSize(horizontal: false, vertical: true)
        } else {
            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 40)
        }
    }

    private func describe(_ row: Merge.Row) -> String {
        var parts = [Fmt.shots(row.frames)]
        if let a = row.first { parts.append(Fmt.sessionTitle.string(from: Date(timeIntervalSince1970: a))) }
        parts.append(Fmt.bytes(row.size))
        return parts.joined(separator: " · ")
    }

    private func totals(_ plan: Merge.Plan) -> String {
        var s = "\(Fmt.shots(plan.frames)) in all. The copy needs \(Fmt.bytes(plan.bytesNeeded))"
        if let free = plan.free { s += " and \(Fmt.bytes(free)) is free" }
        return s + "."
    }

    private func videos(_ n: Int) -> String { "\(n) video\(n == 1 ? "" : "s")" }

    // MARK: working

    private var working: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Copying shots into the new session…").font(Theme.sans(14)).foregroundStyle(Theme.text)
            ProgressView(value: job.progress).tint(Theme.accent)
            Text("\(Int(job.progress * 100))%").font(Theme.mono(12)).foregroundStyle(Theme.muted)
            Text("Cancelling removes only the unfinished copy.").font(Theme.sans(13)).foregroundStyle(Theme.muted)
        }
    }

    // MARK: done

    @ViewBuilder
    private func done(_ merged: Session, _ notes: [String]) -> some View {
        Label("Merged \(Fmt.shots(plan?.frames ?? 0)) into \(merged.title)", systemImage: "checkmark.circle.fill")
            .font(Theme.sans(15, semibold: true)).foregroundStyle(Theme.text)
        ForEach(notes, id: \.self) { n in
            Text(n).font(Theme.sans(13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        if let outcome {
            if outcome.removed > 0 {
                Text(Session.canTrash
                     ? "Moved \(originals(outcome.removed)) to the Trash. You can put \(outcome.removed == 1 ? "it" : "them") back from there."
                     : "Deleted \(originals(outcome.removed)).")
                    .font(Theme.sans(14)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(outcome.kept.enumerated()), id: \.offset) { _, k in
                Label("\(k.0.title) was left in place: \(k.1).", systemImage: "info.circle")
                    .font(Theme.sans(13)).foregroundStyle(Color.yellow).fixedSize(horizontal: false, vertical: true)
            }
        } else if removing {
            ProgressView().tint(Theme.accent)
        } else {
            Text("What about the originals?").font(Theme.sans(14, semibold: true)).foregroundStyle(Theme.text)
            Text(originalsNote).font(Theme.sans(13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func originals(_ n: Int) -> String { "\(n) original\(n == 1 ? "" : "s")" }

    private var originalsNote: String {
        let n = plan?.videos ?? 0
        let goes = n > 0 ? " \(videos(n).capitalizedFirst) exported from them \(n == 1 ? "goes" : "go") too, because videos aren't copied." : ""
        return Session.canTrash
            ? "Every shot is in the new session. Keep the originals, or move them to the Trash, where they can be put back.\(goes)"
            : "Every shot is in the new session. Keep the originals, or delete them. Deleting can't be undone.\(goes)"
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.sans(14)).foregroundStyle(Color.yellow).fixedSize(horizontal: false, vertical: true)
            Text("Nothing was changed. The unfinished copy was removed.").font(Theme.sans(13)).foregroundStyle(Theme.muted)
        }
    }

    // MARK: footer

    private var footer: some View {
        HStack(spacing: 12) {
            switch job.state {
            case .idle:
                Button("Cancel") { dismiss() }.buttonStyle(SecondaryButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Merge") {
                    if let plan { job.run(plan.rows.map(\.session), root: store.root, title: title) }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(plan == nil || plan?.enoughSpace == false)
            case .running:
                Spacer()
                Button("Cancel") { job.cancel() }.buttonStyle(SecondaryButtonStyle())
            case .done(let merged, _):
                if outcome != nil {
                    Spacer()
                    Button("Done") { finish() }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                } else {
                    // Not the default and not on Escape, and asleep for three seconds: removing the
                    // originals has to be a deliberate press, never a reflex.
                    Button(wait > 0 ? "\(removeLabel) (\(wait))" : removeLabel) { remove(after: merged) }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(wait > 0 || removing)
                        .task {
                            while wait > 0 {
                                try? await Task.sleep(for: .seconds(1))
                                if Task.isCancelled { return }
                                wait -= 1
                            }
                        }
                    Spacer()
                    Button("Keep the originals") { finish() }
                        .buttonStyle(PrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .disabled(removing)
                    Button("") { finish() }.keyboardShortcut(.cancelAction).hidden().frame(width: 0, height: 0)   // Escape keeps them
                }
            case .failed:
                Button("Close") { dismiss() }.buttonStyle(SecondaryButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Try again") { job.reset() }.buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private var removeLabel: String { Session.canTrash ? "Move originals to Trash" : "Delete originals" }

    /// Checks each original again first: one that is recording, or has gained shots since the
    /// merge, holds frames the merged session doesn't, so it stays where it is.
    private func remove(after merged: Session) {
        guard let plan, !removing else { return }
        removing = true
        let live = recorder.session
        let sources = plan.rows.map(\.session)
        Task {
            let result: Outcome = await Task.detached {
                let check = Merge.stillSafeToRemove(merged: merged, sessions: sources, isLive: { $0 == live })
                let gone = Merge.removeOriginals(check.ok)
                return Outcome(removed: gone.removed.count, kept: check.keep + gone.notRemoved)
            }.value
            outcome = result
            removing = false
            store.reload()
        }
    }

    private func finish() { dismiss() }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
