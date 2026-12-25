import SwiftUI

/// Presets and the live sound controls. In Spatial mode it also shows the head-tracking window.
struct SoundControlsView: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Sound").font(.headline)

            presets

            VStack(spacing: 10) {
                SliderRow(title: "Distance",
                          value: Binding(get: { model.distance }, set: { model.setDistance($0) }),
                          range: 1.2...3.0, format: "%.1f", unit: " m")
                SliderRow(title: "Width",
                          value: Binding(get: { model.activeWidth }, set: { model.setWidth($0) }),
                          range: 0...60, format: "%.0f", unit: "°")
                SliderRow(title: "Room",
                          value: Binding(get: { model.roomAmount }, set: { model.setRoomAmount($0) }),
                          range: 0...1, format: "%.2f", unit: "")
            }

            Toggle("Room reflections", isOn: Binding(get: { model.roomEnabled }, set: { model.setRoom($0) }))
                .font(.subheadline)
                .tint(Color.white.opacity(0.55))

            if model.mode == .spatial || model.activeCheck == .spatial { spatialSection }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }

    private var presets: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Preset.all) { preset in
                    Button { model.select(preset) } label: {
                        Text(preset.name)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassCapsule(selected: preset == model.selectedPreset)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var spatialSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Button { model.recenter() } label: {
                    Label("Recenter", systemImage: "scope")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassCapsule()
                }
                .buttonStyle(.plain)

                Button { model.openCalibration() } label: {
                    Label("Calibrate", systemImage: "faceid")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassCapsule()
                }
                .buttonStyle(.plain)

                Toggle("Invert", isOn: Binding(get: { model.invertHead }, set: { model.setInvert($0) }))
                    .toggleStyle(.button)
                    .tint(Color.white.opacity(0.55))
            }
            TrackingWindow(tracker: model.tracker)
                .frame(maxWidth: .infinity)
        }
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
            Text(title).font(.subheadline).frame(width: 74, alignment: .leading)
            Slider(value: $value, in: range).tint(.white)
            Text(String(format: format, value) + unit)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .trailing)
        }
    }
}
