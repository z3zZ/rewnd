import SwiftUI

/// Camera, look, framing, overlays and session options. Everything previews live.
struct SettingsPanel: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var camera: CameraController
    @EnvironmentObject private var recorder: Recorder
    @EnvironmentObject private var store: SessionStore

    private let intervals: [Double] = [1, 2, 3, 5, 10, 15, 22, 30, 40, 60, 120]

    var body: some View {
        VStack(spacing: 0) {
            cameraSection
            lookSection
            frameSection
            overlaySection
            sessionSection
        }
    }

    // MARK: camera

    private var cameraSection: some View {
        PanelSection(title: "Camera") {
            if !camera.cameras.isEmpty {
                Picker(selection: Binding(
                    get: { camera.current?.id ?? "" },
                    set: { id in
                        settings.prefs.cameraID = id
                        camera.select(id)
                    })) {
                    ForEach(camera.cameras) { Text($0.name).tag($0.id) }
                } label: {
                    Text("Camera").font(Theme.sans(14)).foregroundStyle(Theme.text)
                }
                .pickerStyle(.menu)
                .disabled(recorder.isRecording)
            }

            Row(title: "Shot every") {
                Picker("", selection: $settings.prefs.interval) {
                    ForEach(intervalOptions, id: \.self) { Text(Fmt.short($0)).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(recorder.isRecording)
            }

            if camera.canLock {
                ToggleRow(title: "Lock focus & exposure", isOn: $settings.prefs.lockCamera)
                    .onChange(of: settings.prefs.lockCamera) { camera.setLocked(settings.prefs.lockCamera) }
                Text("Stops the shot pulsing in and out of focus or brightness. Set it once the picture looks right.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.muted)
            }

            if let range = camera.exposureBiasRange, !settings.prefs.lockCamera {
                SliderRow(title: "Exposure", value: $settings.prefs.exposureBias,
                          range: Double(range.lowerBound)...Double(range.upperBound), step: 0.1,
                          format: { String(format: "%+.1f stops", $0) })
                    .onChange(of: settings.prefs.exposureBias) { camera.setExposureBias(settings.prefs.exposureBias) }
                Text("Turn it down if screens or windows blow out to white.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.muted)
            }
        }
    }

    private var intervalOptions: [Double] {
        var opts = intervals
        if !opts.contains(settings.prefs.interval) { opts.append(settings.prefs.interval); opts.sort() }
        return opts
    }

    // MARK: look

    private var lookSection: some View {
        PanelSection(title: "Look") {
            ToggleRow(title: "Mirror", isOn: $settings.prefs.look.mirror)
            ToggleRow(title: "Upside down", isOn: $settings.prefs.look.flip)
            #if os(macOS)
            // A webcam can be mounted sideways. An iPhone or iPad turns the picture itself.
            Row(title: "Rotate") {
                Picker("", selection: $settings.prefs.look.rotate) {
                    Text("0°").tag(0); Text("90°").tag(90); Text("180°").tag(180); Text("270°").tag(270)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            #endif
            SliderRow(title: "Brightness", value: $settings.prefs.look.brightness, range: -100...100, step: 1)
            SliderRow(title: "Contrast", value: $settings.prefs.look.contrast, range: -100...100, step: 1)
            SliderRow(title: "Saturation", value: $settings.prefs.look.saturation, range: -100...100, step: 1)
            SliderRow(title: "Warmth", value: $settings.prefs.look.warmth, range: -100...100, step: 1)
        }
    }

    // MARK: frame

    private var frameSection: some View {
        PanelSection(title: "Frame") {
            Picker("", selection: $settings.prefs.export.aspect) {
                ForEach(Aspect.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            if settings.prefs.export.aspectValue != .original {
                Picker("", selection: $settings.prefs.export.fit) {
                    Text("Crop to fill").tag("crop")
                    Text("Fit over blur").tag("blur")
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                if settings.prefs.export.fit == "crop" {
                    SliderRow(title: "Framing", value: $settings.prefs.export.cropOffset, range: -1...1,
                              format: { v in abs(v) < 0.02 ? "centre" : String(format: "%+.0f%%", v * 100) })
                }
            }
        }
    }

    // MARK: overlays

    private var overlaySection: some View {
        PanelSection(title: "Overlays") {
            HStack {
                ToggleRow(title: "Stopwatch", isOn: $settings.prefs.overlay.timer)
                if settings.prefs.overlay.timer { PositionMenu(position: $settings.prefs.overlay.timerPosition) }
            }
            HStack {
                ToggleRow(title: "Time of day", isOn: $settings.prefs.overlay.clock)
                if settings.prefs.overlay.clock { PositionMenu(position: $settings.prefs.overlay.clockPosition) }
            }
            HStack {
                ToggleRow(title: "rewnd tag", isOn: $settings.prefs.overlay.watermark)
                if settings.prefs.overlay.watermark { PositionMenu(position: $settings.prefs.overlay.watermarkPosition) }
            }
            HStack {
                TextField("Caption", text: $settings.prefs.overlay.text)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.sans(14))
                if !settings.prefs.overlay.text.isEmpty { PositionMenu(position: $settings.prefs.overlay.textPosition) }
            }
            SliderRow(title: "Size", value: $settings.prefs.overlay.scale, range: 0.6...2,
                      format: { String(format: "%.0f%%", $0 * 100) }, resetTo: 1)
            HexColorPicker(title: "Dots & icons", hex: $settings.prefs.overlay.accent)
            HexColorPicker(title: "Text", hex: $settings.prefs.overlay.textColor)
        }
    }

    // MARK: session

    private var sessionSection: some View {
        PanelSection(title: "Session") {
            ToggleRow(title: Platform.isMac ? "Keep Mac awake" : "Keep screen on", isOn: $settings.prefs.keepAwake)
            ToggleRow(title: "Export when I stop", isOn: $settings.prefs.autoExport)
            Row(title: "Stop after") {
                Picker("", selection: $settings.prefs.autoStopMinutes) {
                    Text("Never").tag(0)
                    ForEach([1, 2, 3, 4, 6, 8], id: \.self) { Text("\($0) h").tag($0 * 60) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            #if os(macOS)
            HStack {
                Text("Saved to Movies › rewnd").font(Theme.sans(12)).foregroundStyle(Theme.muted)
                Spacer()
                Button("Show") { Platform.reveal(store.root) }.buttonStyle(SecondaryButtonStyle())
            }
            #else
            Text("Sessions are in the Files app under On My iPhone › rewnd.")
                .font(Theme.sans(12)).foregroundStyle(Theme.muted)
            #endif
        }
    }
}
