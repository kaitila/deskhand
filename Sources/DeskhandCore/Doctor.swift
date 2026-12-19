import ApplicationServices
import CoreGraphics
import Foundation

public enum Screen {
    public static var isLocked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }
}

public enum Doctor {
    public static func report() -> [(String, Bool, String)] {
        let cache = ProcessInfo.processInfo.environment["HF_HOME"].map { $0 + "/hub" } ?? FileManager.default.homeDirectoryForCurrentUser.path + "/.cache/huggingface/hub"
        return [
            ("Accessibility permission", AXIsProcessTrusted(), "needed to read and press controls: System Settings > Privacy & Security > Accessibility"),
            ("Screen Recording permission", CGPreflightScreenCaptureAccess(), "optional, for apps that hide their controls"),
            ("Claude Code", Tools.find("claude") != nil, "install it, then run `claude` once and sign in"),
            ("uv", Tools.find("uv") != nil, "optional, runs the local model: brew install uv"),
            ("Local model", FileManager.default.fileExists(atPath: cache + "/models--LiquidAI--d1-2B-MLX-4bit/snapshots"), "optional: deskhand setup"),
        ]
    }
}
