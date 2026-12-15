import SwiftUI
import AVKit

/// A titled group of controls in the settings column.
struct PanelSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title.uppercased())
                .font(Theme.mono(11, bold: true))
                .tracking(1.2)
                .foregroundStyle(Theme.muted)
            content
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

struct Row<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack {
            Text(title).font(Theme.sans(14)).foregroundStyle(Theme.text)
            Spacer(minLength: 12)
            trailing
        }
    }
}

struct ToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var body: some View {
        Toggle(isOn: $isOn) { Text(title).font(Theme.sans(14)).foregroundStyle(Theme.text) }
            .toggleStyle(.switch)
            .tint(Theme.accent)
    }
}

struct SliderRow: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double? = nil
    var format: (Double) -> String = { String(format: "%+.0f", $0) }
    var resetTo: Double? = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(Theme.sans(14)).foregroundStyle(Theme.text)
                Spacer()
                Text(format(value)).font(Theme.mono(12)).foregroundStyle(Theme.muted)
                if let r = resetTo, value != r {
                    Button { value = r } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.muted)
                        .help("Reset")
                }
            }
            if let step {
                Slider(value: $value, in: range, step: step)
            } else {
                Slider(value: $value, in: range)
            }
        }
        .tint(Theme.accent)
    }
}

struct PositionMenu: View {
    @Binding var position: String
    var body: some View {
        Picker("", selection: $position) {
            ForEach(OverlayPosition.allCases) { Text($0.label).tag($0.rawValue) }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }
}

/// A colour well bound to a "#RRGGBB" string.
struct HexColorPicker: View {
    let title: String
    @Binding var hex: String

    var body: some View {
        ColorPicker(selection: Binding(
            get: { Color(cgColor: cgColor(hex: hex)) },
            set: { hex = Self.hex(from: $0) ?? hex }
        ), supportsOpacity: false) {
            Text(title).font(Theme.sans(14)).foregroundStyle(Theme.text)
        }
    }

    static func hex(from color: Color) -> String? {
        let resolved = color.resolve(in: EnvironmentValues())
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let c = resolved.cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
              let comps = c.components, comps.count >= 3 else { return nil }
        func byte(_ v: CGFloat) -> Int { Int((v.clamped(to: 0...1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(comps[0]), byte(comps[1]), byte(comps[2]))
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.sans(14, semibold: true))
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(Capsule().fill(Theme.accent.opacity(configuration.isPressed ? 0.75 : 1)))
            .foregroundStyle(Color.white)
            .modifier(DimWhenDisabled())
    }
}

/// A button that can't be pressed has to look it, most of all one that is waiting out a countdown.
struct DimWhenDisabled: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    func body(content: Content) -> some View { content.opacity(isEnabled ? 1 : 0.4) }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.sans(14, semibold: true))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Capsule().fill(Theme.raised.opacity(configuration.isPressed ? 0.6 : 1)))
            .overlay(Capsule().stroke(Theme.line))
            .foregroundStyle(Theme.text)
            .modifier(DimWhenDisabled())
    }
}

/// Plays an exported video.
struct PlayerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(url.lastPathComponent).font(Theme.mono(13)).foregroundStyle(Theme.muted).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(SecondaryButtonStyle())
            }
            .padding(12)
            VideoPlayer(player: player)
                .background(Color.black)
        }
        .background(Theme.bg)
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 520)
        #endif
        .onAppear {
            let p = AVPlayer(url: url)
            player = p
            p.play()
        }
        .onDisappear { player?.pause() }
    }
}

struct IdentifiedURL: Identifiable {
    let url: URL
    var id: URL { url }
}

/// Raw camera frame drawn edge to edge in its box.
struct FrameImage: View {
    let image: CGImage?
    var body: some View {
        if let image {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.medium)
                .scaledToFit()
        } else {
            Color.clear
        }
    }
}
