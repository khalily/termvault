import AppKit
import SwiftUI

public struct VisualEffectView: NSViewRepresentable {
    public let material: NSVisualEffectView.Material
    public let blendingMode: NSVisualEffectView.BlendingMode

    public init(
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    ) {
        self.material = material
        self.blendingMode = blendingMode
    }

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

public struct TOTPRingView: View {
    public let remainingSeconds: Int
    public let period: Int

    public init(remainingSeconds: Int, period: Int) {
        self.remainingSeconds = remainingSeconds
        self.period = max(1, period)
    }

    public var body: some View {
        let progress = Double(remainingSeconds) / Double(period)
        let ringColor: Color = remainingSeconds <= 5 ? .red : (remainingSeconds <= 10 ? .orange : .accentColor)
        ZStack {
            Circle()
                .stroke(ringColor.opacity(0.2), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0, min(1, progress)))
                .stroke(ringColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(remainingSeconds)")
                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                .foregroundStyle(ringColor)
        }
        .frame(width: 22, height: 22)
    }
}

public enum PasswordGenerator {
    public static func generate(length: Int = 24, includeSymbols: Bool = true) -> String {
        let lower = Array("abcdefghijkmnopqrstuvwxyz")
        let upper = Array("ABCDEFGHJKLMNPQRSTUVWXYZ")
        let digits = Array("23456789")
        let symbols = Array("!@#$%^&*()-_=+[]{}")
        var pool = lower + upper + digits
        if includeSymbols { pool += symbols }

        var chars: [Character] = []
        chars.reserveCapacity(length)
        chars.append(lower[Int.random(in: 0..<lower.count)])
        chars.append(upper[Int.random(in: 0..<upper.count)])
        chars.append(digits[Int.random(in: 0..<digits.count)])
        if includeSymbols {
            chars.append(symbols[Int.random(in: 0..<symbols.count)])
        }
        while chars.count < length {
            chars.append(pool[Int.random(in: 0..<pool.count)])
        }
        chars.shuffle()
        return String(chars)
    }

    public static func strengthScore(_ password: String) -> (score: Double, label: String, color: Color) {
        if password.isEmpty { return (0, "未填写", .secondary) }
        var points = min(40, password.count * 2)
        if password.rangeOfCharacter(from: .lowercaseLetters) != nil { points += 15 }
        if password.rangeOfCharacter(from: .uppercaseLetters) != nil { points += 15 }
        if password.rangeOfCharacter(from: .decimalDigits) != nil { points += 15 }
        if password.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) != nil { points += 15 }
        let ratio = min(1.0, Double(points) / 100.0)
        switch points {
        case 85...: return (ratio, "极强", .green)
        case 65..<85: return (ratio, "强", .blue)
        case 45..<65: return (ratio, "中等", .orange)
        default: return (ratio, "偏弱", .red)
        }
    }
}
