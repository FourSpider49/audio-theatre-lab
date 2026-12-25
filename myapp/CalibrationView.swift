import SwiftUI

/// Learns the person's range of motion: look straight, then turn left, right, tilt up and down.
/// From the nose's travel it derives the limits and a dead zone (see HeadCalibrationProfile), saves them, and
/// hands them to the tracker. The camera runs only while this screen is open.
@MainActor
final class CalibrationController: ObservableObject {
    enum Step: Int, CaseIterable { case center, left, right, up, down, finished }

    struct Extents: Equatable {
        var left = 0.0, right = 0.0          // degrees
        var up = 0.0, down = 0.0             // eye-distance units
    }

    @Published private(set) var step = Step.center
    @Published private(set) var progress = 0.0
    @Published private(set) var faceFound = false
    @Published private(set) var hint = "Looking for your face…"
    @Published private(set) var nose = CGPoint.zero            // for the map: x, y in -1...1 (right / down positive)
    @Published private(set) var extents = Extents()
    @Published private(set) var deadzoneDegrees = 1.5
    @Published private(set) var profile: HeadCalibrationProfile?

    private var tracker: HeadTracker?
    private var timer: Timer?
    private var lastTick = Date()

    // Centre step.
    private var windowYaw: [Double] = []
    private var windowVertical: [Double] = []
    private var hold = 0.0
    private var centerYaw = 0.0
    private var centerVertical = 0.0
    private var noise = 0.3
    private var verticalSmoothed: Double?

    // Direction steps.
    private var best = 0.0
    private var plateau = 0.0
    private var plateauTime = Date()
    private var lostSince: Date?

    func start(tracker: HeadTracker) {
        self.tracker = tracker
        step = .center
        progress = 0
        extents = Extents()
        profile = nil
        windowYaw.removeAll()
        windowVertical.removeAll()
        hold = 0
        verticalSmoothed = nil
        resetDirection()
        lastTick = Date()
        tracker.start()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// "Next": accept what was measured so far for this direction (or a typical value if nothing was).
    func skipStep() {
        switch step {
        case .left, .right: advance(recording: best >= 10 ? best : 30)
        case .up, .down: advance(recording: best >= 0.05 ? best : 0.12)
        default: break
        }
    }

    // MARK: Per-frame logic

    private func tick() {
        guard let tracker, step != .finished else { return }
        let now = Date()
        let dt = min(now.timeIntervalSince(lastTick), 0.2)
        lastTick = now

        let sample = tracker.rawSample()
        faceFound = sample.hasFace && (ProcessInfo.processInfo.systemUptime - sample.time) < 0.5
        let yaw = tracker.smoothedYawDegrees()
        if faceFound {
            verticalSmoothed = verticalSmoothed.map { $0 * 0.7 + sample.vertical * 0.3 } ?? sample.vertical
        }
        let vertical = verticalSmoothed ?? 0

        switch step {
        case .center: tickCenter(yaw: yaw, vertical: vertical, dt: dt)
        case .left, .right, .up, .down: tickDirection(yaw: yaw, vertical: vertical, now: now)
        case .finished: break
        }

        if step == .center {
            nose = .zero
        } else {
            nose = CGPoint(x: max(-1, min(1, (yaw - centerYaw) / 45)),
                           y: max(-1, min(1, (vertical - centerVertical) / 0.2)))
        }
    }

    private func tickCenter(yaw: Double, vertical: Double, dt: Double) {
        guard faceFound else {
            hint = "Looking for your face…"
            hold = 0
            progress = 0
            windowYaw.removeAll()
            windowVertical.removeAll()
            return
        }
        windowYaw.append(yaw)
        windowVertical.append(vertical)
        if windowYaw.count > 30 { windowYaw.removeFirst(); windowVertical.removeFirst() }

        let steady = windowYaw.count >= 15 && spread(windowYaw) < 1.5 && spread(windowVertical) < 0.03
        if steady {
            hold += dt
            hint = "Hold still…"
        } else {
            hold = max(0, hold - dt * 2)
            hint = "Look straight at the screen and hold still"
        }
        progress = min(1, hold / 1.5)

        if hold >= 1.5 {
            centerYaw = windowYaw.reduce(0, +) / Double(windowYaw.count)
            centerVertical = windowVertical.reduce(0, +) / Double(windowVertical.count)
            noise = max(spread(windowYaw), 0.15)                 // how much the reading wobbles when you do not move
            resetDirection()
            step = .left
            progress = 0
        }
    }

    private func tickDirection(yaw: Double, vertical: Double, now: Date) {
        let value: Double
        let minimum: Double
        let target: Double
        let threshold: Double
        switch step {
        case .left:  value = -(yaw - centerYaw);               minimum = 10;   target = 30;   threshold = 0.5
        case .right: value = yaw - centerYaw;                  minimum = 10;   target = 30;   threshold = 0.5
        case .up:    value = -(vertical - centerVertical);     minimum = 0.05; target = 0.14; threshold = 0.008
        case .down:  value = vertical - centerVertical;        minimum = 0.05; target = 0.14; threshold = 0.008
        default: return
        }
        hint = instruction(for: step)

        guard faceFound else {                                    // the face often disappears at the very edge
            if lostSince == nil { lostSince = now }
            if best >= minimum, now.timeIntervalSince(lostSince ?? now) > 0.6 { advance(recording: best) }
            return
        }
        lostSince = nil

        best = max(best, value)
        if value > plateau + threshold {
            plateau = value
            plateauTime = now
        }
        progress = min(1, best / target)
        // Reached its limit: it has stopped growing for a second.
        if best >= minimum, now.timeIntervalSince(plateauTime) > 1.0 { advance(recording: best) }
    }

    private func advance(recording value: Double) {
        switch step {
        case .left: extents.left = value
        case .right: extents.right = value
        case .up: extents.up = value
        case .down: extents.down = value
        default: break
        }
        deadzoneDegrees = HeadCalibrationProfile.deadzone(noise: noise,
                                                          left: max(extents.left, 25), right: max(extents.right, 25))
        resetDirection()
        progress = 0
        let next = Step(rawValue: step.rawValue + 1) ?? .finished
        step = next
        if next == .finished { finish() }
    }

    private func finish() {
        let left = max(extents.left, 15)
        let right = max(extents.right, 15)
        let result = HeadCalibrationProfile(
            centerYawDegrees: centerYaw,
            centerVerticalRatio: centerVertical,
            leftLimitDegrees: left,
            rightLimitDegrees: right,
            upLimitRatio: max(extents.up, 0.05),
            downLimitRatio: max(extents.down, 0.05),
            noiseDegrees: noise,
            deadzoneDegrees: HeadCalibrationProfile.deadzone(noise: noise, left: left, right: right),
            createdAt: Date())
        profile = result
        deadzoneDegrees = result.deadzoneDegrees
        HeadCalibrationStore.save(result)
        tracker?.applyCalibration(result)
        hint = "All set"
        progress = 1
        stop()
    }

    private func resetDirection() {
        best = 0
        plateau = 0
        plateauTime = Date()
        lostSince = nil
    }

    private func instruction(for step: Step) -> String {
        switch step {
        case .left: return "Slowly turn your head to the left, as far as is comfortable"
        case .right: return "Now slowly turn your head to the right"
        case .up: return "Slowly tilt your head up"
        case .down: return "Finally, tilt your head down"
        default: return ""
        }
    }

    private func spread(_ values: [Double]) -> Double {
        guard values.count > 1 else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
    }
}

/// First-run set-up (also reachable from the Sound menu): face the camera, then move your head.
struct CalibrationView: View {
    @ObservedObject var model: PlayerModel
    @StateObject private var calibrator = CalibrationController()

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()

            VStack(spacing: 22) {
                HStack {
                    Spacer()
                    Button("Skip") { calibrator.stop(); model.skipCalibration() }
                        .disabled(calibrator.step == .finished)
                }

                VStack(spacing: 8) {
                    Text("Set Up Head Tracking").font(.largeTitle.bold())
                    Text("The camera learns how far you can turn your head, so small movements are ignored and the full range feels natural. It only runs while you use Spatial mode.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520)
                }

                HStack(spacing: 28) {
                    cameraCircle
                    NoseMap(nose: calibrator.nose, extents: calibrator.extents, deadzoneDegrees: calibrator.deadzoneDegrees)
                        .frame(width: 250, height: 250)
                }

                stepDots

                VStack(spacing: 6) {
                    Text(calibrator.hint)
                        .font(.headline)
                        .foregroundStyle(calibrator.step == .finished ? Color.green : Color.primary)
                    if let profile = calibrator.profile {
                        Text(profile.summary).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 52)

                Spacer(minLength: 0)

                HStack(spacing: 12) {
                    if calibrator.step != .finished && calibrator.step != .center {
                        Button("Next") { calibrator.skipStep() }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                    }
                    Button("Done") { model.completeCalibration(calibrator.profile) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(calibrator.step != .finished)
                }
            }
            .padding(28)
        }
        .onAppear { calibrator.start(tracker: model.tracker) }
        .onDisappear { calibrator.stop() }
    }

    private var cameraCircle: some View {
        ZStack {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
                let snapshot = model.tracker.currentSnapshot()
                ZStack {
                    CameraPreview(layer: model.tracker.capture.previewLayer)
                    WireframeCanvas(snapshot: snapshot, lineColor: .white)
                }
                .aspectRatio(snapshot.imageAspect, contentMode: .fill)
                .frame(width: 250, height: 250)
                .clipShape(Circle())
            }
            .frame(width: 250, height: 250)

            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 6).frame(width: 274, height: 274)
            Circle()
                .trim(from: 0, to: calibrator.progress)
                .stroke(calibrator.step == .finished ? Color.green : Color.accentColor,
                        style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 274, height: 274)
                .animation(.linear(duration: 0.1), value: calibrator.progress)

            if let arrow = arrowSymbol {
                Image(systemName: arrow)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(radius: 6)
                    .offset(arrowOffset)
            }
            if calibrator.step == .finished {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.green)
                    .background(Circle().fill(Color(uiColor: .systemBackground)))
            }
        }
    }

    private var arrowSymbol: String? {
        switch calibrator.step {
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        default: return nil
        }
    }

    private var arrowOffset: CGSize {
        switch calibrator.step {
        case .left: return CGSize(width: -95, height: 0)
        case .right: return CGSize(width: 95, height: 0)
        case .up: return CGSize(width: 0, height: -95)
        case .down: return CGSize(width: 0, height: 95)
        default: return .zero
        }
    }

    private var stepDots: some View {
        HStack(spacing: 8) {
            ForEach(Array(CalibrationController.Step.allCases.dropLast()), id: \.rawValue) { s in
                Circle()
                    .fill(s.rawValue <= calibrator.step.rawValue ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 8, height: 8)
            }
        }
    }
}

/// Where the nose is inside the range it has covered, with the dead zone drawn in the middle.
private struct NoseMap: View {
    let nose: CGPoint
    let extents: CalibrationController.Extents
    let deadzoneDegrees: Double

    var body: some View {
        Canvas { context, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let scaleX = size.width / 2 * 0.9           // points for a normalised x of 1 (= 45 degrees)
            let scaleY = size.height / 2 * 0.9          // points for a normalised y of 1 (= 0.2 eye distances)

            let frame = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 18)
            context.fill(frame, with: .color(Color.secondary.opacity(0.10)))
            context.stroke(frame, with: .color(Color.secondary.opacity(0.35)), lineWidth: 1)

            var cross = Path()
            cross.move(to: CGPoint(x: 0, y: c.y)); cross.addLine(to: CGPoint(x: size.width, y: c.y))
            cross.move(to: CGPoint(x: c.x, y: 0)); cross.addLine(to: CGPoint(x: c.x, y: size.height))
            context.stroke(cross, with: .color(Color.secondary.opacity(0.25)), lineWidth: 1)

            // Area the nose has covered so far.
            let left = extents.left / 45 * scaleX, right = extents.right / 45 * scaleX
            let up = extents.up / 0.2 * scaleY, down = extents.down / 0.2 * scaleY
            if left + right + up + down > 0 {
                let area = CGRect(x: c.x - left, y: c.y - up, width: left + right, height: up + down)
                context.fill(Path(roundedRect: area, cornerRadius: 10), with: .color(Color.accentColor.opacity(0.18)))
                context.stroke(Path(roundedRect: area, cornerRadius: 10), with: .color(Color.accentColor.opacity(0.7)), lineWidth: 1.5)
            }

            // Dead zone: the nose can move inside this and nothing happens.
            let dzX = deadzoneDegrees / 45 * scaleX
            let dzY = deadzoneDegrees / 45 * scaleY
            let zone = Path(ellipseIn: CGRect(x: c.x - dzX, y: c.y - dzY, width: dzX * 2, height: dzY * 2))
            context.fill(zone, with: .color(Color.orange.opacity(0.25)))
            context.stroke(zone, with: .color(Color.orange), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))

            // The nose.
            let p = CGPoint(x: c.x + nose.x * scaleX, y: c.y + nose.y * scaleY)
            context.fill(Path(ellipseIn: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14)), with: .color(.primary))
        }
    }
}
