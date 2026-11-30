import Foundation
import AppKit

// MARK: - Home helper

private func homeDir() -> String {
    if let pw = getpwuid(getuid()) { return String(cString: pw.pointee.pw_dir) }
    return FileManager.default.homeDirectoryForCurrentUser.path
}

// MARK: - Keychain reader
// Reads the OAuth token that `claude auth login` stores automatically.
// Goes through /usr/bin/security instead of SecItemCopyMatching: Claude Code
// writes the entry with that tool, so it is already trusted and macOS shows no
// dialog. Direct access was tied to the app's ad-hoc signature, and every
// rebuild silently lost it.

enum KeychainReader {
    // Known service names Claude Code uses across versions
    // Known service name (confirmed from keychain on 2026-06-02)
    private static let primaryService = "Claude Code-credentials"
    private static let fallbackServices = ["claude.ai", "@anthropic-ai/claude-code"]

    /// Returns the OAuth access token from the system Keychain, or nil if not found.
    static func oauthToken() -> String? {
        // Try with the system username as account (most common)
        let username = NSUserName()
        if let t = readToken(service: primaryService, account: username) { return t }
        // Try without account constraint (catches different usernames)
        if let t = readToken(service: primaryService, account: nil) { return t }
        // Fallbacks
        for svc in fallbackServices {
            if let t = readToken(service: svc, account: nil) { return t }
        }
        return nil
    }

    /// Password of a generic Keychain item via `security find-generic-password -w`.
    private static func readSecret(service: String, account: String?) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        var args = ["find-generic-password", "-s", service]
        if let account { args += ["-a", account] }
        p.arguments = args + ["-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        var trimmed = data
        while let last = trimmed.last, last == 0x0A || last == 0x0D { trimmed.removeLast() }
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func readToken(service: String, account: String?) -> String? {
        guard let data = readSecret(service: service, account: account) else { return nil }

        // The stored value may be JSON or a raw token string.
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            // { "claudeAiOauth": { "accessToken": "sk-ant-oat01-..." } }
            if let oauth = json["claudeAiOauth"] as? [String: Any],
               let tok = oauth["accessToken"] as? String, !tok.isEmpty { return tok }
            // { "accessToken": "sk-ant-oat01-..." }
            if let tok = json["accessToken"] as? String, !tok.isEmpty { return tok }
            // { "oauthToken": "..." }
            if let tok = json["oauthToken"] as? String, !tok.isEmpty { return tok }
        }
        // Raw string token
        if let raw = String(data: data, encoding: .utf8),
           raw.hasPrefix("sk-ant-") { return raw }
        return nil
    }
}

// MARK: - Session renewal
// Starts a fresh 5-hour usage window the moment the previous one resets, by
// firing one minimal headless `claude` request on the cheapest model (Haiku).

enum SessionRenewer {
    static func claudePath() -> String? {
        let home = homeDir()
        let candidates = [
            home + "/.local/bin/claude",
            home + "/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            home + "/.npm-global/bin/claude",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Fires a minimal Haiku request. Returns false if claude CLI is missing.
    /// `completion` runs on a background thread when the process exits.
    @discardableResult
    static func renew(completion: ((Bool) -> Void)? = nil) -> Bool {
        guard let path = claudePath() else { completion?(false); return false }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        // tiny prompt + cheapest model + single turn => minimal cost
        p.arguments = ["-p", "Reply with exactly: ok", "--model", "haiku", "--max-turns", "1"]

        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", homeDir() + "/.local/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? ""]).joined(separator: ":")
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError  = FileHandle.nullDevice
        p.terminationHandler = { proc in completion?(proc.terminationStatus == 0) }

        do { try p.run() } catch { completion?(false); return false }
        return true
    }
}

// MARK: - Notifications
// NSUserNotification is deprecated but, unlike UNUserNotificationCenter, works
// reliably for an unsigned / ad-hoc bundle without crashing on launch.

enum Notifier {
    @available(macOS, deprecated: 11.0)
    static func send(title: String, body: String) {
        let n = NSUserNotification()
        n.title = title
        n.informativeText = body
        n.soundName = NSUserNotificationDefaultSoundName
        NSUserNotificationCenter.default.deliver(n)
    }
}

// MARK: - Launch at login (LaunchAgent)
// SMAppService requires a signed app; a LaunchAgent plist works for ad-hoc builds.

enum LoginItem {
    static let label = "dev.huan.ClaudeWidget"

    private static var plistURL: URL {
        let home: URL
        if let pw = getpwuid(getuid()) {
            home = URL(fileURLWithPath: String(cString: pw.pointee.pw_dir))
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
        }
        return home
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// Path to the running .app bundle (…/ClaudeWidget.app).
    private static var appPath: String {
        Bundle.main.bundlePath
    }

    @discardableResult
    static func set(_ enabled: Bool) -> Bool {
        let fm = FileManager.default
        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": ["/usr/bin/open", appPath],
                "RunAtLoad": true
            ]
            guard let data = try? PropertyListSerialization.data(
                fromPropertyList: plist, format: .xml, options: 0) else { return false }
            do {
                try data.write(to: plistURL)
                return true
            } catch { return false }
        } else {
            try? fm.removeItem(at: plistURL)
            return true
        }
    }
}
