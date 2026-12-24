import Foundation
import SwiftUI
import AppKit
import Darwin

// MARK: - Config location

enum ConfigLocation {
    static var dir: URL {
        let home: URL
        if let pw = getpwuid(getuid()) {
            home = URL(fileURLWithPath: String(cString: pw.pointee.pw_dir))
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
        }
        return home.appendingPathComponent(".claude", isDirectory: true)
    }
    static var config: URL  { dir.appendingPathComponent("claude-usage-widget.json") }
    static var history: URL { dir.appendingPathComponent("claude-usage-widget-history.json") }
}

// MARK: - API DTOs

struct UsageWindow: Codable {
    let utilization: Double
    let resets_at: String?
}

struct ClaudeUsageResponse: Codable {
    let five_hour: UsageWindow?
    let seven_day: UsageWindow?
    let seven_day_opus: UsageWindow?
    let seven_day_sonnet: UsageWindow?
    let seven_day_oauth_apps: UsageWindow?
}

struct WidgetConfig: Codable {
    var oauthToken: String?
}

// MARK: - Domain model

struct ModelUsage: Identifiable {
    let id: String       // "Fable", "Opus", ... (уникален в пределах списка)
    let pct: Int
    let resetsAt: Date?
}

/// Доля недельного расхода по продукту (Claude Code, Cowork, чаты…).
struct SurfaceUsage: Identifiable {
    let id: String       // ключ API: "claude_code", "chat", "cowork", "other"
    let name: String
    let share: Int       // % от всего расхода за неделю
    let ofLimit: Int     // % от недельного лимита
}

struct UsageEntry {
    let date: Date
    let fiveHour: Int?
    let fiveHourResetsAt: Date?
    let weekly: Int?
    let weeklyResetsAt: Date?
    let models: [ModelUsage]
    let surfaces: [SurfaceUsage]
    let error: String?
    /// Extra usage (оплата сверх подписки), если включено у аккаунта.
    var extra: ExtraUsage? = nil

    static let empty = UsageEntry(date: .distantPast, fiveHour: nil, fiveHourResetsAt: nil,
                                  weekly: nil, weeklyResetsAt: nil, models: [], surfaces: [],
                                  error: nil)

    var hasData: Bool { fiveHour != nil || weekly != nil }
}

/// `extra_usage` из ответа /usage. Суммы приходят в центах.
struct ExtraUsage {
    let usedCents: Double
    /// Месячный лимит; nil, если лимит не задан.
    let limitCents: Double?
    let currency: String?

    var percent: Int? {
        guard let l = limitCents, l > 0 else { return nil }
        return Int((usedCents / l * 100).rounded())
    }

    /// Остаток лимита, поделённый на оставшиеся дни месяца (включая сегодня).
    var dailyBudgetCents: Double? {
        guard let l = limitCents else { return nil }
        let cal = Calendar.current
        let now = Date()
        guard let range = cal.range(of: .day, in: .month, for: now) else { return nil }
        let daysLeft = range.count - cal.component(.day, from: now) + 1
        return max(0, l - usedCents) / Double(max(1, daysLeft))
    }

    func format(_ cents: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = currency ?? "USD"
        f.maximumFractionDigits = 2
        return f.string(from: NSNumber(value: cents / 100)) ?? String(format: "%.2f", cents / 100)
    }
}

// MARK: - History snapshot

struct UsageSnapshot: Codable, Identifiable {
    var id: Date { date }
    let date: Date
    let fiveHour: Int
    let weekly: Int
}

// MARK: - Date parsing helper

enum ISODate {
    private static let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    static func parse(_ s: String?) -> Date? {
        guard let s else { return nil }
        return frac.date(from: s) ?? plain.date(from: s)
    }
}

// MARK: - API

enum ClaudeAPI {
    static func fetch() async -> Result<UsageEntry, FetchError> {
        // 1. Keychain (claude auth login) — автоматически, без конфига
        // 2. Ручной конфиг ~/.claude/claude-usage-widget.json
        // 3. Истёкший токен из Keychain — обновить через claude и повторить
        // Чтение Связки ключей может зависнуть на несколько секунд, поэтому не на главном потоке.
        let keychain = await Task.detached(priority: .utility) { KeychainReader.credentials() }.value

        var tokens: [String] = []
        // Истёкший токен не отправляем: запрос всё равно вернёт 401.
        if let c = keychain, !c.isExpired { tokens.append(c.token) }
        if let data = try? Data(contentsOf: ConfigLocation.config),
           let cfg  = try? JSONDecoder().decode(WidgetConfig.self, from: data),
           let tok = cfg.oauthToken, !tok.isEmpty,
           tok != keychain?.token { tokens.append(tok) }

        // Если ни один токен не сработал, показываем причину по первому
        // (из Связки ключей): она актуальнее ручного токена.
        var firstError: FetchError?
        for tok in tokens {
            switch await fetchOAuth(tok) {
            case .success(let e): return .success(e)
            case .failure(let f):
                // 429 относится ко всему аккаунту: другой токен не поможет.
                if f.retryAfter != nil { return .failure(f) }
                firstError = firstError ?? f
            }
        }

        if let c = keychain, c.isExpired {
            switch await TokenRefresher.shared.refresh(c) {
            case .refreshed(let fresh): return await fetchOAuth(fresh.token)
            case .loginExpired:         return .failure(.loginExpired(c.loginExpiresAt))
            case .noCLI:                return .failure(.expired(c.expiresAt, hint: "Запусти claude, он обновит токен."))
            case .failed(let retryAt):
                let time = retryAt.formatted(date: .omitted, time: .shortened)
                return .failure(.expired(c.expiresAt, hint: "Обновить его через claude не удалось, повтор после \(time).\nЕсли не поможет: «claude auth login»."))
            }
        }
        return .failure(firstError ?? FetchError(message: "Токен не найден.\nВойди через «claude auth login»\nили укажи токен в настройках."))
    }

    struct FetchError: Error {
        let message: String
        /// Задан только для HTTP 429: сколько ждать до следующего запроса.
        var retryAfter: TimeInterval? = nil

        static func http(_ code: Int, retryAfter: TimeInterval? = nil) -> FetchError {
            switch code {
            case 401, 403:
                return FetchError(message: "Токен не принят (HTTP \(code)).\nВойди заново: «claude auth login».")
            case 429:
                return FetchError(message: "Слишком частые запросы (HTTP 429).\nДанные обновятся позже.",
                                  retryAfter: retryAfter ?? 0)
            default:
                return FetchError(message: "API ответил HTTP \(code).")
            }
        }

        static func expired(_ date: Date?, hint: String) -> FetchError {
            FetchError(message: "Токен Claude Code истёк\(when(date)).\n\(hint)")
        }

        static func loginExpired(_ date: Date?) -> FetchError {
            FetchError(message: "Вход в Claude Code закончился\(when(date)).\nВойди заново: «claude auth login».")
        }

        private static func when(_ date: Date?) -> String {
            guard let date else { return "" }
            let f = DateFormatter()
            f.dateStyle = .short; f.timeStyle = .short
            return " (\(f.string(from: date)))"
        }
    }

    private static func fetchOAuth(_ token: String) async -> Result<UsageEntry, FetchError> {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage")
        else { return .failure(FetchError(message: "Неверный адрес API.")) }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json",  forHTTPHeaderField: "Accept")
        req.setValue("2023-06-01",        forHTTPHeaderField: "anthropic-version")
        req.setValue("oauth-2025-04-20",  forHTTPHeaderField: "anthropic-beta")
        return await perform(req)
    }

    private static func perform(_ req: URLRequest) async -> Result<UsageEntry, FetchError> {
        guard let (data, resp) = try? await URLSession.shared.data(for: req)
        else { return .failure(FetchError(message: "Нет связи с api.anthropic.com.")) }
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        guard code == 200 else {
            let retry = code == 429 ? retryAfter(http?.value(forHTTPHeaderField: "Retry-After")) : nil
            return .failure(.http(code, retryAfter: retry))
        }
        guard let e = parse(data)
        else { return .failure(FetchError(message: "Не удалось разобрать ответ API.")) }
        return .success(e)
    }

    /// `Retry-After`: число секунд или HTTP-дата.
    static func retryAfter(_ header: String?) -> TimeInterval? {
        guard let h = header?.trimmingCharacters(in: .whitespaces), !h.isEmpty else { return nil }
        if let secs = TimeInterval(h) { return max(0, secs) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let d = f.date(from: h) else { return nil }
        return max(0, d.timeIntervalSinceNow)
    }

    /// Разбор ответа /usage. Новые поля (`limits`, `seven_day_breakdown`) читаются
    /// без строгой схемы: если их формат поменяется, пропадут только эти блоки,
    /// а кольца 5h/7d продолжат работать.
    static func parse(_ data: Data) -> UsageEntry? {
        guard let usage = try? JSONDecoder().decode(ClaudeUsageResponse.self, from: data)
        else { return nil }
        let raw = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]

        var models = scopedLimits(raw["limits"])
        if models.isEmpty {
            // старый формат API: отдельные окна по моделям
            func add(_ name: String, _ w: UsageWindow?) {
                guard let w else { return }
                models.append(ModelUsage(id: name, pct: Int(w.utilization),
                                         resetsAt: ISODate.parse(w.resets_at)))
            }
            add("Opus",   usage.seven_day_opus)
            add("Sonnet", usage.seven_day_sonnet)
            add("Apps",   usage.seven_day_oauth_apps)
        }

        return UsageEntry(
            date: Date(),
            fiveHour:         usage.five_hour.map { Int($0.utilization) },
            fiveHourResetsAt: ISODate.parse(usage.five_hour?.resets_at),
            weekly:           usage.seven_day.map { Int($0.utilization) },
            weeklyResetsAt:   ISODate.parse(usage.seven_day?.resets_at),
            models: models,
            surfaces: surfaces(raw["seven_day_breakdown"]),
            error: nil,
            extra: extraUsage(raw["extra_usage"])
        )
    }

    private static func int(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber else { return nil }
        let d = n.doubleValue
        return d.isFinite ? Int(d.rounded()) : nil
    }

    /// `limits[]` с непустым `scope` — отдельные лимиты (сейчас недельный лимит модели).
    private static func scopedLimits(_ v: Any?) -> [ModelUsage] {
        guard let arr = v as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return arr.compactMap { l in
            guard let scope = l["scope"] as? [String: Any],
                  let pct = int(l["percent"]) else { return nil }
            let model = scope["model"] as? [String: Any]
            let surface = scope["surface"]
            let base = (model?["display_name"] as? String)
                ?? (model?["id"] as? String)
                ?? (surface as? String)
                ?? ((surface as? [String: Any])?["display_name"] as? String)
            guard let base, !base.isEmpty else { return nil }
            let name = (l["group"] as? String) == "session" ? "\(base) · 5h" : base
            guard seen.insert(name).inserted else { return nil }
            return ModelUsage(id: name, pct: pct, resetsAt: ISODate.parse(l["resets_at"] as? String))
        }
    }

    /// `extra_usage`: показываем, только если оплата сверх подписки включена.
    private static func extraUsage(_ v: Any?) -> ExtraUsage? {
        guard let d = v as? [String: Any],
              (d["is_enabled"] as? Bool) == true else { return nil }
        func num(_ k: String) -> Double? {
            guard let n = d[k] as? NSNumber, n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        return ExtraUsage(usedCents: num("used_credits") ?? 0,
                          limitCents: num("monthly_limit"),
                          currency: d["currency"] as? String)
    }

    /// `seven_day_breakdown.rows[]` — на что ушла неделя.
    private static func surfaces(_ v: Any?) -> [SurfaceUsage] {
        guard let rows = (v as? [String: Any])?["rows"] as? [[String: Any]] else { return [] }
        return rows.compactMap { r in
            guard let key = r["key"] as? String, let share = int(r["percent"]) else { return nil }
            let name: String
            switch key {
            case "claude_code": name = "Claude Code"
            case "chat":        name = "Чаты"
            case "cowork":      name = "Cowork"
            case "other":       name = "Другое"
            default:            name = (r["display_name"] as? String) ?? key
            }
            return SurfaceUsage(id: key, name: name, share: share,
                                ofLimit: int(r["percent_of_limit"]) ?? 0)
        }
    }
}

// MARK: - Menu bar title

enum MenuBarTitle {
    /// "8%" или "8% (34)": 5h крупно, неделя мелким шрифтом в скобках;
    /// цвета — по уровню каждого лимита. Устаревшие данные (обновить не удалось)
    /// показываются серым, чтобы старый процент не выглядел актуальным.
    static func make(_ e: UsageEntry, colored: Bool, showWeekly: Bool,
                     stale: Bool = false) -> NSAttributedString? {
        guard let five = e.fiveHour else { return nil }
        let main = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        let small = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        let s = NSMutableAttributedString()
        func part(_ text: String, _ font: NSFont, _ pct: Int?) {
            var a: [NSAttributedString.Key: Any] = [.font: font]
            if stale { a[.foregroundColor] = NSColor.secondaryLabelColor }
            else if colored, let pct { a[.foregroundColor] = NSColor(Color.usage(pct)) }
            s.append(NSAttributedString(string: text, attributes: a))
        }
        part("\(five)%", main, five)
        if showWeekly, let week = e.weekly {
            part(" (", small, nil)
            part("\(week)", small, week)
            part(")", small, nil)
        }
        return s
    }

    static func tooltip(_ e: UsageEntry, staleError: String? = nil) -> String {
        var parts: [String] = []
        if let f = e.fiveHour { parts.append("5 ч: \(f)%") }
        if let w = e.weekly { parts.append("неделя: \(w)%") }
        var text = parts.isEmpty ? "Claude Usage" : "Claude Usage — " + parts.joined(separator: ", ")
        if let staleError {
            let reason = staleError.split(separator: "\n").first.map(String.init) ?? staleError
            text += "\nДанные от \(e.date.formatted(date: .omitted, time: .shortened)): \(reason)"
        }
        return text
    }
}

// MARK: - History store

@MainActor
final class UsageHistory: ObservableObject {
    @Published private(set) var snapshots: [UsageSnapshot] = []
    private let maxCount = 576   // ~48h at 5-min cadence

    init() { load() }

    func record(_ e: UsageEntry) {
        guard let f = e.fiveHour, let w = e.weekly else { return }
        // throttle: skip if last snapshot is < 60s old
        if let last = snapshots.last, e.date.timeIntervalSince(last.date) < 60 { return }
        snapshots.append(UsageSnapshot(date: e.date, fiveHour: f, weekly: w))
        if snapshots.count > maxCount { snapshots.removeFirst(snapshots.count - maxCount) }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: ConfigLocation.history),
              let arr = try? JSONDecoder().decode([UsageSnapshot].self, from: data)
        else { return }
        snapshots = arr
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(snapshots) else { return }
        try? data.write(to: ConfigLocation.history)
    }
}

// MARK: - Settings

@MainActor
final class AppSettings: ObservableObject {
    private let d = UserDefaults.standard

    @Published var refreshMinutes: Int {
        didSet { d.set(refreshMinutes, forKey: "refreshMinutes") }
    }
    @Published var notificationsEnabled: Bool {
        didSet { d.set(notificationsEnabled, forKey: "notificationsEnabled") }
    }
    @Published var notifyThreshold: Int {
        didSet { d.set(notifyThreshold, forKey: "notifyThreshold") }
    }
    @Published var coloredIcon: Bool {
        didSet { d.set(coloredIcon, forKey: "coloredIcon") }
    }
    @Published var autoRenewSession: Bool {
        didSet { d.set(autoRenewSession, forKey: "autoRenewSession") }
    }
    @Published var showWeeklyInMenu: Bool {
        didSet { d.set(showWeeklyInMenu, forKey: "showWeeklyInMenu") }
    }

    init() {
        if d.object(forKey: "refreshMinutes") == nil { d.set(5, forKey: "refreshMinutes") }
        if d.object(forKey: "notifyThreshold") == nil { d.set(80, forKey: "notifyThreshold") }
        if d.object(forKey: "coloredIcon") == nil { d.set(true, forKey: "coloredIcon") }
        if d.object(forKey: "showWeeklyInMenu") == nil { d.set(false, forKey: "showWeeklyInMenu") }
        refreshMinutes       = d.integer(forKey: "refreshMinutes")
        notificationsEnabled = d.bool(forKey: "notificationsEnabled")
        notifyThreshold      = d.integer(forKey: "notifyThreshold")
        coloredIcon          = d.bool(forKey: "coloredIcon")
        autoRenewSession     = d.bool(forKey: "autoRenewSession")
        showWeeklyInMenu     = d.bool(forKey: "showWeeklyInMenu")
    }
}

// MARK: - Observable usage model

@MainActor
final class UsageModel: ObservableObject {
    @Published var entry: UsageEntry = .empty
    @Published var isLoading = false
    @Published var cost: CostReport = .empty

    let history = UsageHistory()
    let settings = AppSettings()

    /// Called after every refresh; AppDelegate hooks notifications here.
    var onUpdate: ((UsageEntry) -> Void)?

    /// Прогнозы по истории замеров: 5-часовое окно и неделя.
    var fiveHourForecast: Forecast? {
        Projection.forecast(history.snapshots, window: .fiveHour, resetsAt: entry.fiveHourResetsAt)
    }
    var weeklyForecast: Forecast? {
        Projection.forecast(history.snapshots, window: .weekly, resetsAt: entry.weeklyResetsAt)
    }

    /// Ошибка последнего запроса, когда на экране остались прежние данные.
    @Published var staleError: String?
    /// Раньше этого момента API не опрашивается (после HTTP 429).
    @Published private(set) var backoffUntil: Date = .distantPast
    private var rateLimitStreak = 0
    private var lastAttempt: Date = .distantPast

    /// - Parameter minInterval: не обращаться к API, если прошлый запрос был
    ///   меньше стольких секунд назад (для открытия попапа).
    func refresh(minInterval: TimeInterval = 0) async {
        if isLoading { return }
        let now = Date()
        if now < backoffUntil { return }
        if now.timeIntervalSince(lastAttempt) < minInterval { return }
        lastAttempt = now
        isLoading = true
        let result = await ClaudeAPI.fetch()
        switch result {
        case .success(let e):
            entry = e
            staleError = nil
            rateLimitStreak = 0
            backoffUntil = .distantPast
            history.record(e)
        case .failure(let f):
            if let retry = f.retryAfter {
                // Ждём не меньше Retry-After и удваиваем паузу при повторных 429:
                // 1, 2, 4… минуты, но не больше 30.
                rateLimitStreak += 1
                let backoff = min(30 * 60, 60 * pow(2, Double(rateLimitStreak - 1)))
                backoffUntil = Date().addingTimeInterval(max(retry, backoff))
            }
            if entry.hasData {
                // Прежние данные остаются на экране, ошибка показывается рядом.
                staleError = f.message
            } else {
                entry = UsageEntry(date: Date(), fiveHour: nil, fiveHourResetsAt: nil,
                                   weekly: nil, weeklyResetsAt: nil, models: [], surfaces: [],
                                   error: f.message)
            }
        }
        isLoading = false
        onUpdate?(entry)
        await analyzeCost()
    }

    private var isAnalyzing = false

    /// Один разбор за раз: пропущенные изменения подхватит следующее обновление.
    func analyzeCost() async {
        if isAnalyzing { return }
        isAnalyzing = true
        defer { isAnalyzing = false }
        cost = await Task.detached(priority: .utility) {
            await LogIndex.shared.report()
        }.value
    }
}

// MARK: - Config writing (settings token field)

enum ConfigWriter {
    static func read() -> WidgetConfig {
        guard let data = try? Data(contentsOf: ConfigLocation.config),
              let cfg  = try? JSONDecoder().decode(WidgetConfig.self, from: data)
        else { return WidgetConfig(oauthToken: nil) }
        return cfg
    }
    static func write(_ cfg: WidgetConfig) {
        try? FileManager.default.createDirectory(at: ConfigLocation.dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        guard let data = try? enc.encode(cfg) else { return }
        try? data.write(to: ConfigLocation.config)
    }
}

// MARK: - Colors

extension Color {
    static func usage(_ pct: Int) -> Color {
        switch pct {
        case 0..<50:  return Color(red: 0.19, green: 0.82, blue: 0.35)
        case 50..<75: return Color(red: 1.0,  green: 0.84, blue: 0.04)
        case 75..<90: return Color(red: 1.0,  green: 0.62, blue: 0.04)
        default:      return Color(red: 1.0,  green: 0.23, blue: 0.19)
        }
    }
}
