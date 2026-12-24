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

    /// OAuth token from the Keychain plus its expiry, when Claude Code stores one.
    struct Credentials: Sendable {
        let token: String
        let expiresAt: Date?
        /// End of the sign-in itself: after it only `claude auth login` helps.
        var loginExpiresAt: Date? = nil
        var isExpired: Bool { expiresAt.map { $0 < Date() } ?? false }
        var isLoginExpired: Bool { loginExpiresAt.map { $0 < Date() } ?? false }
    }

    /// Returns the OAuth access token from the system Keychain, or nil if not found.
    static func oauthToken() -> String? { credentials()?.token }

    /// Token and expiry from the Keychain, or nil if not found.
    /// Blocks for up to `timeout` seconds per lookup: call it off the main thread.
    static func credentials() -> Credentials? {
        // After a timed-out `security` call the Keychain is likely locked or
        // waiting for a password; skip it for a while instead of hanging again.
        if let until = cooldown.value, until > Date() { return nil }
        // Try with the system username as account (most common)
        let username = NSUserName()
        if let c = readCredentials(service: primaryService, account: username) { return c }
        // Try without account constraint (catches different usernames)
        if let c = readCredentials(service: primaryService, account: nil) { return c }
        // Fallbacks
        for svc in fallbackServices {
            if let c = readCredentials(service: svc, account: nil) { return c }
        }
        return nil
    }

    private static let timeout: TimeInterval = 5
    private static let cooldownAfterTimeout: TimeInterval = 5 * 60
    private static let cooldown = Locked<Date?>(nil)

    /// Password of a generic Keychain item via `security find-generic-password -w`.
    /// Gives up after `timeout` seconds: a locked Keychain can block `security`.
    private static func readSecret(service: String, account: String?) -> Data? {
        // Checked per lookup: credentials() tries several items, and after one
        // timeout the rest would hang just the same.
        if let until = cooldown.value, until > Date() { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        var args = ["find-generic-password", "-s", service]
        if let account { args += ["-a", account] }
        p.arguments = args + ["-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return nil }

        // Read in the background so a full pipe cannot block the process.
        let output = Locked(Data())
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            output.value = out.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            cooldown.value = Date().addingTimeInterval(cooldownAfterTimeout)
            return nil
        }
        _ = readDone.wait(timeout: .now() + 1)
        guard p.terminationStatus == 0 else { return nil }
        var trimmed = output.value
        while let last = trimmed.last, last == 0x0A || last == 0x0D { trimmed.removeLast() }
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func readCredentials(service: String, account: String?) -> Credentials? {
        guard let data = readSecret(service: service, account: account) else { return nil }

        // The stored value may be JSON or a raw token string.
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            // { "claudeAiOauth": { "accessToken": "sk-ant-oat01-...", "expiresAt": 1765000000000 } }
            if let oauth = json["claudeAiOauth"] as? [String: Any],
               let tok = oauth["accessToken"] as? String, !tok.isEmpty {
                return Credentials(token: tok, expiresAt: expiry(oauth["expiresAt"]),
                                   loginExpiresAt: expiry(oauth["refreshTokenExpiresAt"]))
            }
            // { "accessToken": "sk-ant-oat01-..." }
            if let tok = json["accessToken"] as? String, !tok.isEmpty {
                return Credentials(token: tok, expiresAt: expiry(json["expiresAt"]))
            }
            // { "oauthToken": "..." }
            if let tok = json["oauthToken"] as? String, !tok.isEmpty {
                return Credentials(token: tok, expiresAt: nil)
            }
        }
        // Raw string token
        if let raw = String(data: data, encoding: .utf8),
           raw.hasPrefix("sk-ant-") { return Credentials(token: raw, expiresAt: nil) }
        return nil
    }

    /// `expiresAt` is stored in milliseconds since 1970; seconds are accepted too.
    private static func expiry(_ v: Any?) -> Date? {
        guard let n = v as? NSNumber else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d > 0 else { return nil }
        return Date(timeIntervalSince1970: d > 1e11 ? d / 1000 : d)
    }
}

// MARK: - Thread-safe box

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value
    init(_ value: Value) { _value = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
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
    /// `completion` runs exactly once, on a background thread, when the process
    /// exits; a process still running after `timeout` seconds is killed.
    @discardableResult
    static func renew(path: String? = claudePath(), timeout: TimeInterval = 90,
                      completion: ((Bool) -> Void)? = nil) -> Bool {
        guard let path else { completion?(false); return false }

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

        let queue = DispatchQueue.global(qos: .utility)
        queue.asyncAfter(deadline: .now() + timeout) {
            guard p.isRunning else { return }
            p.terminate()
            queue.asyncAfter(deadline: .now() + 5) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
        return true
    }
}

// MARK: - Token refresh
// The access token lives about 8 hours. Claude Code renews it in the Keychain
// only when the `claude` CLI runs; the desktop app does not touch that entry.
// So when the token has expired, the widget runs the CLI itself.

actor TokenRefresher {
    static let shared = TokenRefresher()

    enum Outcome {
        case refreshed(KeychainReader.Credentials)
        /// The sign-in is over: `claude` cannot renew the token any more.
        case loginExpired
        case noCLI
        case failed(retryAt: Date)
    }

    private let hasCLI: @Sendable () -> Bool
    private let runCLI: @Sendable () async -> Void
    private let read: @Sendable () async -> KeychainReader.Credentials?
    private var failures = 0
    private var nextAttempt: Date = .distantPast

    init(hasCLI: @escaping @Sendable () -> Bool = { SessionRenewer.claudePath() != nil },
         runCLI: @escaping @Sendable () async -> Void = {
             await withCheckedContinuation { c in
                 SessionRenewer.renew { _ in c.resume() }
             }
         },
         read: @escaping @Sendable () async -> KeychainReader.Credentials? = {
             await Task.detached(priority: .utility) { KeychainReader.credentials() }.value
         }) {
        self.hasCLI = hasCLI
        self.runCLI = runCLI
        self.read = read
    }

    /// Runs `claude` once and re-reads the Keychain. After a failure waits
    /// 5, 10, 20… minutes (60 at most) before running it again.
    func refresh(_ expired: KeychainReader.Credentials, now: Date = Date()) async -> Outcome {
        if expired.isLoginExpired { return .loginExpired }
        guard hasCLI() else { return .noCLI }
        guard now >= nextAttempt else { return .failed(retryAt: nextAttempt) }

        await runCLI()
        // The Keychain decides, not the exit code: with the usage limit reached
        // `claude` fails, but it has already renewed the token by then.
        if let fresh = await read(), !fresh.isExpired {
            failures = 0
            nextAttempt = .distantPast
            return .refreshed(fresh)
        }
        failures += 1
        nextAttempt = now.addingTimeInterval(min(60, 5 * pow(2, Double(failures - 1))) * 60)
        return .failed(retryAt: nextAttempt)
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
