import AppKit
import SwiftUI

enum Theme {
    static let ink = Color(red: 0.10, green: 0.10, blue: 0.12)
    static let quiet = Color(red: 0.36, green: 0.37, blue: 0.40)
    static let canvas = Color(red: 0.965, green: 0.965, blue: 0.975)
    static let well = Color(red: 0.91, green: 0.915, blue: 0.93)
    static let accent = Color(red: 0.85, green: 0.31, blue: 0.24)
    static let accentSoft = Color(red: 0.98, green: 0.91, blue: 0.88)
    static let link = Color(red: 0.26, green: 0.30, blue: 0.78)
    static let success = Color(red: 0.17, green: 0.56, blue: 0.38)

    static var appIcon: NSImage {
        let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { _ in
            NSColor(red: 0.85, green: 0.31, blue: 0.24, alpha: 1).setFill()
            NSBezierPath(roundedRect: CGRect(x: 7, y: 7, width: 50, height: 50), xRadius: 14, yRadius: 14).fill()
            NSColor.white.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 4
            path.move(to: CGPoint(x: 23, y: 24))
            path.line(to: CGPoint(x: 41, y: 24))
            path.move(to: CGPoint(x: 23, y: 34))
            path.line(to: CGPoint(x: 41, y: 34))
            path.move(to: CGPoint(x: 23, y: 44))
            path.line(to: CGPoint(x: 35, y: 44))
            path.stroke()
            return true
        }
        return image
    }
}

struct BrandName: View {
    var size: CGFloat = 19

    var body: some View {
        HStack(spacing: 0) {
            Text("moda").foregroundStyle(Theme.ink)
            Text("Paste").foregroundStyle(Theme.accent)
        }
        .font(.system(size: size, weight: .semibold, design: .rounded))
        .accessibilityElement(children: .combine)
    }
}

struct Keycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(Theme.quiet)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(.white.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.well, lineWidth: 1))
    }
}
