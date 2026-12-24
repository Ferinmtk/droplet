import SwiftUI
import UIKit

/// The Droplet look (design/SPEC.md): purple water, true black in dark mode, pebbles.
extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    /// one colour in light mode, another in dark
    init(light: UInt32, dark: UInt32) {
        self.init(UIColor { t in
            let v = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
}

enum Palette {
    static let bg = Color(light: 0xFDFCFF, dark: 0x000000)
    static let glow1 = Color(light: 0xEDE5FF, dark: 0x2B1661)
    static let glow2 = Color(light: 0xFAE8F6, dark: 0x1A0F33)
    static let card = Color(light: 0xFFFFFF, dark: 0x111013)
    static let line = Color(light: 0xECE7F9, dark: 0x1F1D25)
    static let border = Color(light: 0xDFD7F7, dark: 0x2A2733)
    static let text = Color(light: 0x1D1832, dark: 0xF6F4FA)
    static let text2 = Color(light: 0x6A6385, dark: 0xA6A2B3)
    static let text3 = Color(light: 0x48405F, dark: 0xCFCBDA)
    /// filled buttons, switches, progress, the connected dot: always with white on it
    static let primary = Color(hex: 0x7C3AED)
    static let purpleText = Color(light: 0x6B45DF, dark: 0xB497FF)
    static let icon = Color(light: 0x7656E8, dark: 0xB497FF)
    static let chipText = Color(light: 0x4A33A8, dark: 0xB497FF)
    static let sent = Color(light: 0x4A33A8, dark: 0x5B21B6)
    static let pebble = Color(light: 0xECE5FF, dark: 0x22173F)
    static let pebbleIcon = Color(light: 0x4A33A8, dark: 0xD9CCFF)
    static let pebbleOff = Color(light: 0xF1EEF7, dark: 0x1A1820)
    static let iconOff = Color(hex: 0x8D87A3)
    static let filePebble = Color(light: 0xF2EDFF, dark: 0x22173F)
    static let warn = Color(light: 0xC2431E, dark: 0xFF8A6B)
    static let pausedBg = Color(light: 0xFFF3E6, dark: 0x2A1708)
    static let pausedText = Color(light: 0x7A320A, dark: 0xFFB27A)
    static let teal = Color(.sRGB, red: 18 / 255, green: 184 / 255, blue: 166 / 255)
    static let cameraTop = Color(hex: 0x2A1F5C)
    static let cameraBottom = Color(hex: 0x0F0A22)
}

enum Typeface {
    /// Bricolage Grotesque 800, for headings
    static func heading(_ size: CGFloat) -> Font { .custom("BricolageGrotesque-ExtraBold", size: size, relativeTo: .title) }

    /// Plus Jakarta Sans
    static func body(_ size: CGFloat = 15, _ weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .semibold: name = "PlusJakartaSans-SemiBold"
        case .bold: name = "PlusJakartaSans-Bold"
        case .heavy, .black: name = "PlusJakartaSans-ExtraBold"
        default: name = "PlusJakartaSans-Regular"
        }
        return .custom(name, size: size, relativeTo: .body)
    }
}

/// The pebble: `border-radius: 46% 54% 50% 50% / 60% 60% 40% 40%`, for icon tiles, action
/// buttons and the code digits.
struct Pebble: Shape {
    var top: CGFloat = 0.6

    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height
        // horizontal radii: top-left, top-right, bottom-right, bottom-left
        let hx = [0.46, 0.54, 0.50, 0.50].map { $0 * w }
        // vertical radii
        let vy = [top, top, 1 - top, 1 - top].map { $0 * h }
        var p = Path()
        p.move(to: CGPoint(x: r.minX + hx[0], y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - hx[1], y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + vy[1]), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - vy[2]))
        p.addQuadCurve(to: CGPoint(x: r.maxX - hx[2], y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + hx[3], y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - vy[3]), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + vy[0]))
        p.addQuadCurve(to: CGPoint(x: r.minX + hx[0], y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.closeSubpath()
        return p
    }
}

/// The soft glow at the top of every screen.
struct Backdrop: View {
    var body: some View {
        ZStack {
            Palette.bg
            RadialGradient(colors: [Palette.glow1, Palette.glow1.opacity(0)], center: UnitPoint(x: 0.15, y: -0.1), startRadius: 0, endRadius: 420)
            RadialGradient(colors: [Palette.glow2, Palette.glow2.opacity(0)], center: UnitPoint(x: 1, y: 0), startRadius: 0, endRadius: 320)
        }
        .ignoresSafeArea()
    }
}

/// An icon on its pebble.
struct PebbleIcon: View {
    var symbol: String
    var size: CGFloat = 48
    var off = false
    var fill: Color? = nil

    var body: some View {
        ZStack {
            Pebble().fill(fill ?? (off ? Palette.pebbleOff : Palette.pebble))
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .medium))
                .foregroundStyle(off ? Palette.iconOff : Palette.pebbleIcon)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The main button: deep violet, white text, 56 tall, a pill.
struct PrimaryButtonStyle: ButtonStyle {
    var height: CGFloat = 56
    var size: CGFloat = 16
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typeface.body(size, .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .frame(maxWidth: height >= 56 ? .infinity : nil, minHeight: height)
            .background(Capsule().fill(Palette.primary.opacity(enabled ? 1 : 0.45)))
            .shadow(color: Color(hex: 0x9B7BF7).opacity(0.35), radius: 9, y: 6)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.timingCurve(0.2, 0, 0, 1, duration: 0.12), value: configuration.isPressed)
    }
}

/// A chip: white pill with a light edge and purple text.
struct ChipButtonStyle: ButtonStyle {
    var tint: Color = Palette.chipText
    var height: CGFloat = 44
    var wide = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typeface.body(13, .bold))
            .foregroundStyle(tint.opacity(enabled ? 1 : 0.4))
            .padding(.horizontal, 14)
            .frame(maxWidth: wide ? .infinity : nil, minHeight: height)
            .background(Capsule().fill(Palette.card))
            .overlay(Capsule().strokeBorder(Palette.border, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// A card: white (near black in dark mode), rounded 28, a soft edge.
struct CardModifier: ViewModifier {
    var radius: CGFloat = 28
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Palette.card))
            .shadow(color: Palette.border.opacity(0.9), radius: 0, y: 1)
            .shadow(color: Color(.sRGB, red: 60 / 255, green: 40 / 255, blue: 140 / 255).opacity(0.05), radius: 12, y: 8)
    }
}

extension View {
    func card(radius: CGFloat = 28, padding: CGFloat = 16) -> some View { modifier(CardModifier(radius: radius, padding: padding)) }
}

/// The connected dot: breathes slowly (still with Reduce Motion).
struct StatusDot: View {
    var color: Color
    var breathing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var big = false

    var body: some View {
        Circle().fill(color)
            .frame(width: 8, height: 8)
            .scaleEffect(big ? 1.25 : 1)
            .opacity(big ? 0.7 : 1)
            .onAppear {
                guard breathing, !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) { big = true }
            }
    }
}

/// Rings spreading out while something is being looked for (pairing).
struct Ripples: View {
    var color: Color
    var period: Double = 3
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Circle().strokeBorder(color.opacity(0.3), lineWidth: 2)
        } else {
            TimelineView(.animation) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                ZStack {
                    ForEach(0..<3) { i in
                        let phase = (t / period + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                        Circle()
                            .strokeBorder(color, lineWidth: 2)
                            .scaleEffect(0.35 + 0.65 * phase)
                            .opacity(1 - phase)
                    }
                }
            }
        }
    }
}

enum Haptics {
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}

enum Format {
    static func size(_ n: Int64) -> String {
        let d = Double(n)
        if n < 1024 { return "\(n) B" }
        if d < 1024 * 1024 { return String(format: "%.0f KB", d / 1024) }
        if d < 1024 * 1024 * 1024 { return String(format: "%.1f MB", d / 1024 / 1024) }
        return String(format: "%.2f GB", d / 1024 / 1024 / 1024)
    }

    static func time(_ ts: Double) -> String {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f.string(from: Date(timeIntervalSince1970: ts))
    }

    static func eta(_ s: Double) -> String {
        if s < 60 { return "\(max(1, Int(s.rounded()))) s left" }
        if s < 3600 { return "\(Int((s / 60).rounded())) min left" }
        return "\(Int(s / 3600)) h \(Int(s.truncatingRemainder(dividingBy: 3600) / 60)) min left"
    }
}
