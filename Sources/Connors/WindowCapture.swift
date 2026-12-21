import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Screenshots of apps' windows and the desktop. Adapted from Mersu's WindowCapture.
@MainActor
enum WindowCapture {

    static func windows(of pid: pid_t, includeAuxiliary: Bool = false) async throws -> [SCWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: false)
        return content.windows.filter { window in
            guard window.owningApplication?.processID == pid, window.windowLayer == 0,
                window.frame.width > 1, window.frame.height > 1
            else { return false }
            if includeAuxiliary { return true }
            // Hide untitled off-screen helper surfaces macOS creates for each app (menu-bar
            // strips and similar). On-screen untitled windows and titled windows on other
            // Spaces or minimized are real windows people may care about.
            return window.isOnScreen || !(window.title ?? "").isEmpty
        }
    }

    /// The window the agent named by title, or the app's largest one.
    static func pick(from windows: [SCWindow], title: String?) -> SCWindow? {
        if let title = title?.lowercased(), !title.isEmpty {
            return windows.first { $0.title?.lowercased().contains(title) == true }
        }
        let shown = windows.filter(\.isOnScreen)
        return (shown.isEmpty ? windows : shown).max {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }
    }

    /// A captured screenshot plus what the secret scan did to it.
    struct Capture {
        let jpeg: Data
        /// Agent-visible summary line when secrets were redacted, else nil.
        let redactionNote: String?
    }

    static func jpeg(
        of window: SCWindow, quality: Double = 0.8
    ) async throws -> Capture {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        // Capture at native display pixels (2x on Retina) and deliver that
        // full resolution: agents can downscale for their model if needed,
        // while OCR gets glyphs large enough to read opaque random tokens.
        let scale = max(1, CGFloat(filter.pointPixelScale))
        configuration.width = max(1, Int((window.frame.width * scale).rounded()))
        configuration.height = max(1, Int((window.frame.height * scale).rounded()))
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: configuration)
        return try await redactAndEncode(image, quality: quality)
    }

    /// A screenshot of the main display, with the real pointer hidden.
    static func mainDisplayJPEG(quality: Double = 0.8) async throws -> Capture {
        let content = try await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard
            let display =
                content.displays.first(where: { $0.displayID == mainID })
                ?? content.displays.first
        else {
            throw CaptureError.noDisplay
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        let scale = max(1, CGFloat(filter.pointPixelScale))
        configuration.width = max(1, Int((display.frame.width * scale).rounded()))
        configuration.height = max(1, Int((display.frame.height * scale).rounded()))
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: configuration)
        return try await redactAndEncode(image, quality: quality)
    }

    /// OCR-scans the capture, paints over any detected secrets, then encodes
    /// the (possibly redacted) image. Vision's request is synchronous and
    /// takes ~100 ms warm, so it runs off the main actor.
    private static func redactAndEncode(
        _ image: CGImage, quality: Double
    ) async throws -> Capture {
        let outcome = await Task.detached(priority: .userInitiated) {
            ScreenshotRedactor.redact(in: image)
        }.value
        return Capture(
            jpeg: try encodeJPEG(outcome.image, quality: quality),
            redactionNote: outcome.note)
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil)
        else {
            throw CaptureError.encoding
        }
        CGImageDestinationAddImage(
            destination, image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CaptureError.encoding }
        return data as Data
    }

    enum CaptureError: Error, LocalizedError {
        case encoding
        case noDisplay

        var errorDescription: String? {
            switch self {
            case .encoding: return "Could not encode the screenshot."
            case .noDisplay: return "No display was available to capture."
            }
        }
    }
}
