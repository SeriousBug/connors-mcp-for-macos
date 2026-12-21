import AppKit
import CoreGraphics

/// Conversions between AppKit's bottom-left global coordinates and the top-left
/// global coordinates used by Accessibility, CGEvent, and the window server.
enum ScreenGeometry {
    static func id(of screen: NSScreen) -> CGDirectDisplayID {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            ?? 0
    }

    static var primaryHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
    }

    /// The screen's rectangle in Accessibility coordinates (origin top-left of the main display).
    static func area(of screen: NSScreen) -> CGRect {
        let main = primaryHeight
        return CGRect(
            x: screen.frame.minX, y: main - screen.frame.maxY, width: screen.frame.width,
            height: screen.frame.height)
    }

    static func screen(containing cgPoint: CGPoint) -> NSScreen {
        NSScreen.screens.first { area(of: $0).contains(cgPoint) } ?? NSScreen.main
            ?? NSScreen.screens.first!
    }

    static func screen(containingCocoaPoint point: CGPoint) -> NSScreen {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
            ?? NSScreen.screens.first!
    }

    /// The current mouse location in Accessibility coordinates.
    static var mouseCGPoint: CGPoint {
        CGEvent(source: nil)?.location ?? CGPoint(x: 0, y: 0)
    }

    /// Converts a top-left global point into a point local to the screen's overlay view
    /// (whose origin is the top-left of `screen`).
    static func localPoint(fromCG point: CGPoint, on screen: NSScreen) -> CGPoint {
        let area = area(of: screen)
        return CGPoint(x: point.x - area.minX, y: point.y - area.minY)
    }

    /// Converts a top-left global rect into a rect local to the screen's overlay view.
    static func localRect(fromCG rect: CGRect, on screen: NSScreen) -> CGRect {
        let area = area(of: screen)
        return rect.offsetBy(dx: -area.minX, dy: -area.minY)
    }

    /// Converts a top-left global rect into AppKit's bottom-left window coordinates.
    static func windowRect(fromCGRect rect: CGRect, size: CGSize) -> CGRect {
        let main = primaryHeight
        let cocoaY = main - rect.maxY
        return CGRect(x: rect.minX, y: cocoaY, width: rect.width, height: rect.height)
            .intersection(CGRect(origin: .zero, size: size))
    }

    /// On-screen, layer-0 window frames for an app, in top-left global coordinates.
    static func onScreenWindowFrames(pid: pid_t) -> [CGRect] {
        onScreenWindows(pid: pid).map(\.frame)
    }

    /// On-screen, layer-0 windows for an app, identified and framed in top-left coordinates.
    static func onScreenWindows(pid: pid_t) -> [SkyLight.Window] {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            ?? []
        return list.compactMap { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                info[kCGWindowLayer as String] as? Int == 0,
                (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                let id = info[kCGWindowNumber as String] as? CGWindowID,
                let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({
                    CGRect(dictionaryRepresentation: $0 as CFDictionary)
                }),
                bounds.width > 1, bounds.height > 1
            else { return nil }
            return SkyLight.Window(id: id, frame: bounds)
        }
    }
}
