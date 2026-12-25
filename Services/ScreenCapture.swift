import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import os.log

private nonisolated let logger = Logger(subsystem: "com.hellpad.app", category: "screen-capture")

nonisolated enum ScreenCapture {
    enum PermissionState: Equatable {
        case granted
        case denied
    }

    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func permissionState() -> PermissionState {
        hasPermission() ? .granted : .denied
    }

    static func ensurePermission(requestIfNeeded: Bool = true, openSystemSettingsIfDenied: Bool = false) -> Bool {
        if hasPermission() {
            return true
        }

        if requestIfNeeded {
            _ = requestPermission()
        }

        let granted = hasPermission()
        if !granted, openSystemSettingsIfDenied {
            openSystemSettings()
        }
        return granted
    }

    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    static func clampRectToImage(_ rect: CGRect, imageWidth: Int, imageHeight: Int) -> CGRect {
        let imageRect = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let standardized = rect.standardized.integral
        return imageRect.intersection(standardized)
    }

    /// the main display at native resolution. blocks, so never call it on the main thread.
    static func captureMainDisplayFull() -> CGImage? {
        if #available(macOS 14.0, *) {
            return captureWithScreenCaptureKit(displayID: CGMainDisplayID())
        }
        // macOS 13 has no SCScreenshotManager
        return CGDisplayCreateImage(CGMainDisplayID())
    }

    @available(macOS 14.0, *)
    private static func captureWithScreenCaptureKit(displayID: CGDirectDisplayID) -> CGImage? {
        final class Result: @unchecked Sendable { var image: CGImage? }  // read only after `done`
        let result = Result()
        let done = DispatchSemaphore(value: 0)

        Task.detached(priority: .userInitiated) {
            defer { done.signal() }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
                config.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
                config.showsCursor = false
                result.image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } catch {
                logger.error("Screen capture failed: \(error.localizedDescription)")
            }
        }

        guard done.wait(timeout: .now() + 5) == .success else {
            logger.error("Screen capture timed out")
            return nil
        }
        return result.image
    }

    static func cropClamped(image: CGImage, rect: CGRect) -> CGImage? {
        let clipped = clampRectToImage(rect, imageWidth: image.width, imageHeight: image.height)

        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
            return nil
        }

        return image.cropping(to: clipped)
    }
}
