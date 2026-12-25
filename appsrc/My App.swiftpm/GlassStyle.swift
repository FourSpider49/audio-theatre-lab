import SwiftUI

/// Dark gradient with slow, blurred colour blobs behind everything: what the glass picks up.
struct GlassBackground: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                LinearGradient(colors: [Color(red: 0.03, green: 0.04, blue: 0.10),
                                        Color(red: 0.08, green: 0.05, blue: 0.18)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                GlassBlob(color: Color(red: 0.22, green: 0.42, blue: 1.00),
                          x: sin(t / 11) * 0.30 - 0.20, y: cos(t / 13) * 0.25 - 0.25, size: 460)
                GlassBlob(color: Color(red: 0.72, green: 0.30, blue: 0.96),
                          x: cos(t / 9) * 0.30 + 0.25, y: sin(t / 10) * 0.25 + 0.05, size: 420)
                GlassBlob(color: Color(red: 0.08, green: 0.78, blue: 0.74),
                          x: sin(t / 14 + 2) * 0.25, y: cos(t / 12 + 1) * 0.20 + 0.38, size: 380)
            }
        }
        .ignoresSafeArea()
    }
}

private struct GlassBlob: View {
    let color: Color
    let x: Double
    let y: Double
    let size: CGFloat

    var body: some View {
        GeometryReader { geo in
            Circle()
                .fill(color.opacity(0.5))
                .frame(width: size, height: size)
                .blur(radius: 90)
                .position(x: geo.size.width * (0.5 + x), y: geo.size.height * (0.5 + y))
        }
    }
}

extension View {
    /// Liquid Glass on iOS 26 and later; a frosted material with a light edge before that.
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat = 28) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.materialGlass(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        #else
        self.materialGlass(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        #endif
    }

    @ViewBuilder
    func glassCircle() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Circle())
        } else {
            self.materialGlass(Circle())
        }
        #else
        self.materialGlass(Circle())
        #endif
    }

    @ViewBuilder
    func glassCapsule(selected: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let glass: Glass = selected ? Glass.regular.tint(Color.white.opacity(0.28)).interactive()
                                        : Glass.regular.interactive()
            self.glassEffect(glass, in: Capsule())
        } else {
            self.materialGlass(Capsule()).overlay(Capsule().fill(Color.white.opacity(selected ? 0.18 : 0)))
        }
        #else
        self.materialGlass(Capsule()).overlay(Capsule().fill(Color.white.opacity(selected ? 0.18 : 0)))
        #endif
    }

    func materialGlass<S: InsettableShape>(_ shape: S) -> some View {
        self
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(0.40), Color.white.opacity(0.06)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 1))
            .shadow(color: Color.black.opacity(0.25), radius: 16, y: 8)
    }
}

/// Round glass button with an SF Symbol.
struct GlassIconButton: View {
    let systemName: String
    var size: CGFloat = 56
    var dimmed = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(Color.white.opacity(dimmed ? 0.45 : 1))
                .frame(width: size, height: size)
                .glassCircle()
        }
        .buttonStyle(.plain)
    }
}
