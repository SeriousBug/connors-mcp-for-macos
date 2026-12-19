import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Screenshots of apps' windows and the desktop. Adapted from Mersu's WindowCapture.
@MainActor
enum WindowCapture {
    /// The longest side models read well, so larger windows shrink to it.
    nonisolated private static let longestSide = 1568.0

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

    static func jpeg(
        of window: SCWindow, maxSide: Double = longestSide, quality: Double = 0.8
    ) async throws -> Data {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let scale = min(1, maxSide / max(window.frame.width, window.frame.height))
        configuration.width = max(1, Int(window.frame.width * scale))
        configuration.height = max(1, Int(window.frame.height * scale))
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: configuration)
        return try encodeJPEG(image, quality: quality)
    }

    /// A screenshot of the main display, with the real pointer hidden.
    static func mainDisplayJPEG(
        maxSide: Double = longestSide, quality: Double = 0.8
    ) async throws -> Data {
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
        let pixelWidth = Double(CGDisplayPixelsWide(mainID))
        let pixelHeight = Double(CGDisplayPixelsHigh(mainID))
        let scale = min(1, maxSide / max(pixelWidth, pixelHeight))
        configuration.width = max(1, Int(pixelWidth * scale))
        configuration.height = max(1, Int(pixelHeight * scale))
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: configuration)
        return try encodeJPEG(image, quality: quality)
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
