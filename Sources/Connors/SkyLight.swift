import AppKit
import ApplicationServices

/// Private window server calls that deliver input to an app that is not in front.
/// Events posted to a process carry no window, so AppKit drops scrolls and clicks, and
/// an app that is not active has no key window to take keys and run shortcuts. These
/// address events to a window, and make the app believe it is active while the user's
/// app stays in front. Ported from Mersu's SkyLight.
enum SkyLight {
    struct Window {
        var id: CGWindowID
        /// In screen coordinates with the origin at the top left, like the events' locations.
        var frame: CGRect
    }

    private typealias PostEventRecord = @convention(c) (
        UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>
    ) -> CGError
    private typealias GetProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> OSStatus
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private typealias GetWindow = @convention(c) (
        AXUIElement, UnsafeMutablePointer<CGWindowID>
    ) -> AXError

    private static let postEventRecord: PostEventRecord? = symbol(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        "SLPSPostEventRecordTo")
    private static let getProcessForPID: GetProcessForPID? = symbol(
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
        "GetProcessForPID")
    private static let setWindowLocation: SetWindowLocation? = symbol(
        "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
        "CGEventSetWindowLocation")
    private static let getWindow: GetWindow? = symbol(
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
        "_AXUIElementGetWindow")

    /// The event field AppKit reads `NSEvent.windowNumber` from.
    private static let windowNumberField = CGEventField(rawValue: 51)!

    static func window(of element: AXUIElement) -> Window? {
        var id: CGWindowID = 0
        guard let getWindow, getWindow(element, &id) == .success, id != 0,
            let frame = AccessibilityTree.frame(of: element)
        else { return nil }
        return Window(id: id, frame: frame)
    }

    /// Makes AppKit hand the event to the window, at the event's location in it.
    static func address(_ event: CGEvent, to window: Window) {
        event.setIntegerValueField(windowNumberField, value: Int64(window.id))
        let location = event.location
        setWindowLocation?(
            event,
            CGPoint(
                x: location.x - window.frame.minX, y: location.y - window.frame.minY))
    }

    /// Tells the app it became active and makes the window its key window. The window
    /// server keeps the user's app in front and sends it the real keyboard.
    static func focus(pid: pid_t, window: CGWindowID) {
        post(appKitDefined: .applicationActivated, pid: pid, window: window)
        // A mouse down and up with no location, which AppKit takes as a click that makes
        // the window key.
        for type: UInt8 in [1, 2] {
            var record = record(window: window)
            record[0x08] = type
            record[0x3a] = 0x10
            for index in 0x20..<0x30 { record[index] = 0xff }
            post(record, pid: pid)
        }
    }

    static func unfocus(pid: pid_t, window: CGWindowID) {
        post(appKitDefined: .applicationDeactivated, pid: pid, window: window)
    }

    private static func post(
        appKitDefined subtype: NSEvent.EventSubtype, pid: pid_t, window: CGWindowID
    ) {
        var record = record(window: window)
        record[0x08] = UInt8(NSEvent.EventType.appKitDefined.rawValue)
        record[0x8a] = UInt8(subtype.rawValue)
        post(record, pid: pid)
    }

    private static func record(window: CGWindowID) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: 0xf8)
        record[0x04] = 0xf8
        withUnsafeBytes(of: window.littleEndian) { record.replaceSubrange(0x3c..<0x40, with: $0) }
        return record
    }

    private static func post(_ record: [UInt8], pid: pid_t) {
        guard let postEventRecord, let getProcessForPID else { return }
        var psn = (UInt32(0), UInt32(0))
        guard withUnsafeMutableBytes(of: &psn, { getProcessForPID(pid, $0.baseAddress!) }) == noErr
        else { return }
        var record = record
        _ = withUnsafeMutableBytes(of: &psn) { psn in
            record.withUnsafeMutableBufferPointer { postEventRecord(psn.baseAddress!, $0.baseAddress!) }
        }
    }

    private static func symbol<T>(_ library: String, _ name: String) -> T? {
        guard let handle = dlopen(library, RTLD_LAZY), let pointer = dlsym(handle, name) else {
            return nil
        }
        return unsafeBitCast(pointer, to: T.self)
    }
}
