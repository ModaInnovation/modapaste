import AppKit
import SwiftUI

typealias ViewState<Value> = SwiftUI.State<Value>

enum Theme {
    static let tint = Color(red: 0x51 / 255, green: 0x5A / 255, blue: 0xDD / 255)
    static let ink = Color(red: 0x25 / 255, green: 0x29 / 255, blue: 0x39 / 255)
    static let quiet = Color(red: 0.36, green: 0.38, blue: 0.43)
    static let canvas = Color(red: 0.977, green: 0.979, blue: 0.985)
    static let well = Color.black.opacity(0.045)
    static let line = Color.black.opacity(0.09)
    static let warning = Color(red: 0.70, green: 0.36, blue: 0.04)
    static let success = Color(red: 0.05, green: 0.48, blue: 0.33)
    static let appIcon: NSImage = NSImage(named: "modaPaste") ?? NSApp.applicationIconImage

    // 菜单栏使用透明镂空，系统根据桌面背景为轮廓着色。
    static let menuBarIcon: NSImage = {
        let image = NSImage(size: CGSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let board = NSBezierPath()
            board.lineWidth = 2
            board.lineCapStyle = .round
            board.move(to: CGPoint(x: 3.25, y: 4))
            board.curve(to: CGPoint(x: 2, y: 6.5), controlPoint1: CGPoint(x: 2.4, y: 4.5), controlPoint2: CGPoint(x: 2, y: 5.3))
            board.line(to: CGPoint(x: 2, y: 13))
            board.curve(to: CGPoint(x: 5.5, y: 16.5), controlPoint1: CGPoint(x: 2, y: 15.5), controlPoint2: CGPoint(x: 3, y: 16.5))
            board.line(to: CGPoint(x: 9.5, y: 16.5))
            board.move(to: CGPoint(x: 16, y: 10))
            board.line(to: CGPoint(x: 16, y: 6.5))
            board.curve(to: CGPoint(x: 14.75, y: 4), controlPoint1: CGPoint(x: 16, y: 5.3), controlPoint2: CGPoint(x: 15.6, y: 4.5))
            board.stroke()
            NSBezierPath(roundedRect: CGRect(x: 5.5, y: 0.5, width: 7, height: 4), xRadius: 2, yRadius: 2).fill()
            NSBezierPath(ovalIn: CGRect(x: 12.5, y: 12.5, width: 5, height: 5)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}

struct BrandName: View {
    let size: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: "moda").foregroundStyle(Theme.ink)
            Text(verbatim: "Paste").foregroundStyle(Theme.tint)
        }
        .font(.custom("Outfit-Thin_SemiBold", size: size))
        .fixedSize()
        .accessibilityElement(children: .ignore).accessibilityLabel("modaPaste")
    }
}

struct ActionStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium)).lineLimit(1).fixedSize()
            .padding(.horizontal, 15).frame(height: 31)
            .foregroundStyle(prominent ? Color.white : Theme.ink)
            .background(prominent ? Theme.tint : Color.white, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.line, lineWidth: 0.6))
            .overlay(Capsule().fill(Color.black.opacity(configuration.isPressed ? 0.11 : hovered ? 0.04 : 0)))
            .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed && !reducedMotion ? 0.975 : 1)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = $0 }
            .animation(reducedMotion ? nil : .easeOut(duration: 0.13), value: configuration.isPressed)
    }
}

struct Brand: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(nsImage: Theme.appIcon).resizable().frame(width: 34, height: 34)
                .shadow(color: Theme.ink.opacity(0.1), radius: 2, y: 1).accessibilityHidden(true)
            BrandName(size: 19)
        }
    }
}

struct IconAction: View {
    let title: String
    let symbol: String
    var active = false
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(active ? Theme.tint : hovered ? Theme.ink : Theme.quiet)
                .frame(width: 28, height: 28)
                .background(hovered ? Theme.well : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title).onHover { hovered = $0 }
    }
}

struct Segment: View {
    let title: String
    let symbol: String
    let selected: Bool
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).accessibilityHidden(true)
                Text(title).lineLimit(1)
            }
            .font(.system(size: 13, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? Theme.tint : Theme.quiet)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background {
                if selected {
                    Capsule().fill(.white).shadow(color: .black.opacity(0.09), radius: 2, y: 1)
                } else if hovered {
                    Capsule().fill(.white.opacity(0.55))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct KeyCap: View {
    let text: String
    var compact = false

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: compact ? 11 : 15, weight: .medium, design: .rounded))
            .foregroundStyle(Theme.ink)
            .lineLimit(1).padding(.horizontal, compact ? 4 : 8)
            .frame(minWidth: compact ? 19 : 33, minHeight: compact ? 18 : 31)
            .background(.white, in: RoundedRectangle(cornerRadius: compact ? 5 : 7))
            .overlay(RoundedRectangle(cornerRadius: compact ? 5 : 7)
                .strokeBorder(Color.black.opacity(0.13), lineWidth: 0.7))
            .shadow(color: .black.opacity(compact ? 0.04 : 0.10), radius: compact ? 0.5 : 1, y: compact ? 0.5 : 1.5)
    }
}
