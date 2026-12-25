import SwiftUI

/// Listening mode, presets, the space around you, and head tracking.
struct SoundView: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        Form {
            Section("Listening Mode") {
                Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    ForEach(PlaybackMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Preset", selection: Binding(get: { model.selectedPreset }, set: { model.select($0) })) {
                    ForEach(Preset.all) { Text($0.name).tag($0) }
                }
            }

            Section("Space") {
                SliderRow(title: "Distance",
                          value: Binding(get: { model.distance }, set: { model.setDistance($0) }),
                          range: 1.2...3.0, format: "%.1f", unit: " m")
                SliderRow(title: model.mode == .spatial ? "Stage Width" : "Width",
                          value: Binding(get: { model.activeWidth }, set: { model.setWidth($0) }),
                          range: 0...60, format: "%.0f", unit: "°")
                SliderRow(title: "Room",
                          value: Binding(get: { model.roomAmount }, set: { model.setRoomAmount($0) }),
                          range: 0...1, format: "%.2f", unit: "")
                Toggle("Room Reflections", isOn: Binding(get: { model.roomEnabled }, set: { model.setRoom($0) }))
            }
            .disabled(model.mode == .stereo)

            Section {
                if let profile = model.calibrationProfile {
                    LabeledContent("Range of Motion", value: profile.summary)
                } else {
                    Text("Not calibrated").foregroundStyle(.secondary)
                }
                Button("Calibrate…", systemImage: "faceid") { model.openCalibration() }
                Button("Recenter", systemImage: "scope") { model.recenter() }
                Toggle("Invert Direction", isOn: Binding(get: { model.invertHead }, set: { model.setInvert($0) }))
                if model.mode == .spatial || model.activeCheck == .spatial {
                    TrackingWindow(tracker: model.tracker).frame(maxWidth: .infinity)
                }
            } header: {
                Text("Head Tracking")
            } footer: {
                Text("The camera only runs in Spatial mode and while calibrating.")
            }
        }
        .navigationTitle("Sound")
    }
}

private struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String
    let unit: String

    var body: some View {
        HStack(spacing: 12) {
            Text(title).frame(width: 110, alignment: .leading)
            Slider(value: $value, in: range)
            Text(String(format: format, value) + unit)
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .trailing)
        }
    }
}
