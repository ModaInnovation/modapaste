import AppKit
import ModaDesign
import SwiftUI

typealias ViewState<Value> = SwiftUI.State<Value>

enum PasteAssets {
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
