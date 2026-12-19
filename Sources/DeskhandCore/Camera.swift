import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Pictures of a single window, taken only when the planner asks for one.
enum Camera {
    struct Shot {
        let image: CGImage
        /// Where the window is on screen, in points.
        let frame: CGRect

        func data(_ type: UTType) -> Data? {
            let d = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(d, type.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            return CGImageDestinationFinalize(dest) ? d as Data : nil
        }
    }

    static func shoot(_ snap: Snapshot) async throws -> Shot {
        guard CGPreflightScreenCaptureAccess() else { throw HandError("screenshots need the Screen Recording permission") }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let mine = content.windows.filter { $0.owningApplication?.processID == snap.pid && $0.frame.width > 60 && $0.windowLayer == 0 }
        let want = AX.frame(snap.window)
        guard let w = mine.min(by: { distance($0.frame, want) < distance($1.frame, want) }) else { throw HandError("no window to photograph") }
        let config = SCStreamConfiguration()
        let scale = min(2, 1280 / max(w.frame.width, w.frame.height))
        config.width = Int(w.frame.width * scale); config.height = Int(w.frame.height * scale)
        config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        return Shot(image: try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: config), frame: w.frame)
    }

    private static func distance(_ a: CGRect, _ b: CGRect?) -> CGFloat {
        guard let b else { return 0 }
        return abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
    }
}
