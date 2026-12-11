import Foundation

// MARK: - Model names

enum ModelName {
    /// "claude-fable-5-2" → "Fable", "claude-3-5-sonnet-20241022" → "Sonnet",
    /// "opus" → "Opus": первое буквенное слово (кроме "claude"), без версий и дат.
    static func displayName(for model: String) -> String {
        let parts = model.lowercased().split(separator: "-")
        guard let family = parts.first(where: { $0 != "claude" && $0.allSatisfy(\.isLetter) })
        else { return model }
        return family.prefix(1).uppercased() + family.dropFirst()
    }

    /// Служебные записи Claude Code (например "<synthetic>") — не настоящая модель.
    static func isSynthetic(_ model: String) -> Bool { model.hasPrefix("<") }
}

// MARK: - Usage report DTOs

struct ModelTokens: Identifiable {
    let id: String              // "Opus" / "Sonnet" / "Haiku"
    let tokens: TokenStats
}

struct DayTokens: Identifiable {
    var id: Date { date }
    let date: Date
    let tokens: Int
}

struct ProjectTokens: Identifiable {
    let id: String              // project dir name (unique)
    let project: String         // human-readable project name
    let tokens: TokenStats
    let sessions: Int
    let lastActive: Date
}

struct Session: Identifiable {
    let id: String              // session uuid (filename)
    let project: String         // human-readable project name
    let projectDir: String      // raw ~/.claude/projects dir name
    let start: Date
    let end: Date
    let messages: Int
    let models: [String]        // distinct display names
    let tokens: TokenStats

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
    var isActive: Bool { end.timeIntervalSinceNow > -15 * 60 }
}

struct TokenStats {
    let input: Int          // fresh input (small due to caching)
    let output: Int         // generated tokens
    let cacheRead: Int      // read from cache (cheap)
    let cacheWrite: Int     // written to cache
    let messages: Int

    var total: Int { input + output + cacheRead + cacheWrite }
    // % of input that came from cache instead of being re-processed
    var cacheHitRate: Int {
        let reads = cacheRead + input
        guard reads > 0 else { return 0 }
        return Int(Double(cacheRead) / Double(reads) * 100)
    }

    static let empty = TokenStats(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, messages: 0)

    func adding(input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> TokenStats {
        TokenStats(input: self.input + input, output: self.output + output,
                   cacheRead: self.cacheRead + cacheRead, cacheWrite: self.cacheWrite + cacheWrite,
                   messages: self.messages + 1)
    }

    func merging(_ other: TokenStats) -> TokenStats {
        TokenStats(input: input + other.input, output: output + other.output,
                   cacheRead: cacheRead + other.cacheRead, cacheWrite: cacheWrite + other.cacheWrite,
                   messages: messages + other.messages)
    }
}

struct CostReport {
    let tokens30d: TokenStats
    let tokensToday: TokenStats
    let byModel: [ModelTokens]
    let daily: [DayTokens]      // last 30 days, ascending
    let projects: [ProjectTokens] // most tokens first
    let sessions: [Session]     // recent first
    let generatedAt: Date

    static let empty = CostReport(tokens30d: .empty, tokensToday: .empty,
                                  byModel: [], daily: [], projects: [], sessions: [],
                                  generatedAt: .distantPast)
    var hasData: Bool { tokens30d.total > 0 }
}

/// Decodes a Claude Code project dir name (e.g. "-Users-alice-Projects-my-app")
/// into a short readable label ("my-app"). Dashes inside names are kept.
func projectLabel(from dirName: String) -> String {
    if dirName.contains("-scratch-") { return "scratch" }
    let home = ConfigLocation.dir.deletingLastPathComponent().path
        .replacingOccurrences(of: "/", with: "-")
    var s = dirName
    if s.hasPrefix(home) { s.removeFirst(home.count) }
    s = String(s.drop(while: { $0 == "-" }))
    if dirName == home { return "~" }
    for parent in ["CloudeProjects-", "Projects-", "Developer-", "Downloads-", "Documents-", "Desktop-"]
        where s.hasPrefix(parent) {
        s.removeFirst(parent.count)
        break
    }
    return s.isEmpty ? "—" : s
}

// MARK: - Analyzer (parses ~/.claude/projects/**/*.jsonl)

enum CostAnalyzer {

    /// Runs on a background thread; pure function, safe to call off the main actor.
    static func analyze() -> CostReport {
        let projects = ConfigLocation.dir.appendingPathComponent("projects", isDirectory: true)
        let fm = FileManager.default
        guard let files = try? fm.subpathsOfDirectory(atPath: projects.path) else {
            return .empty
        }

        let cal = Calendar.current
        let now = Date()
        let cutoff = cal.date(byAdding: .day, value: -30, to: now) ?? now
        let todayStart = cal.startOfDay(for: now)

        // accumulators
        var byModel: [String: TokenStats] = [:]
        var byDay: [Date: Int] = [:]
        var tokens30d = TokenStats.empty
        var tokensToday = TokenStats.empty
        var sessions: [Session] = []
        var seenTimestamps = Set<String>()   // deduplication

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        for rel in files where rel.hasSuffix(".jsonl") {
            let url = projects.appendingPathComponent(rel)
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }

            // per-session (per-file) accumulators
            var sMsgs = 0
            var sStart: Date?, sEnd: Date?
            var sModels: [String] = []
            var sTokens = TokenStats.empty

            content.enumerateLines { line, _ in
                guard !line.isEmpty,
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let msg = obj["message"] as? [String: Any],
                      let usage = msg["usage"] as? [String: Any],
                      let model = msg["model"] as? String,
                      !ModelName.isSynthetic(model)
                else { return }

                // timestamp — parse and deduplicate
                guard let ts = obj["timestamp"] as? String,
                      !seenTimestamps.contains(ts),
                      let date = iso.date(from: ts) ?? isoPlain.date(from: ts),
                      date >= cutoff
                else { return }
                seenTimestamps.insert(ts)

                let inp    = (usage["input_tokens"] as? Int) ?? 0
                let out    = (usage["output_tokens"] as? Int) ?? 0
                let cWrite = (usage["cache_creation_input_tokens"] as? Int) ?? 0
                let cRead  = (usage["cache_read_input_tokens"] as? Int) ?? 0

                let key = ModelName.displayName(for: model)
                byModel[key] = (byModel[key] ?? .empty)
                    .adding(input: inp, output: out, cacheRead: cRead, cacheWrite: cWrite)

                let day = cal.startOfDay(for: date)
                byDay[day, default: 0] += inp + out + cRead + cWrite
                tokens30d = tokens30d.adding(input: inp, output: out, cacheRead: cRead, cacheWrite: cWrite)
                if day == todayStart {
                    tokensToday = tokensToday.adding(input: inp, output: out, cacheRead: cRead, cacheWrite: cWrite)
                }

                // session-level
                sMsgs += 1
                sTokens = sTokens.adding(input: inp, output: out, cacheRead: cRead, cacheWrite: cWrite)
                if sStart == nil || date < sStart! { sStart = date }
                if sEnd == nil   || date > sEnd!   { sEnd = date }
                if !sModels.contains(key) { sModels.append(key) }
            }

            if sMsgs > 0, let start = sStart, let end = sEnd {
                let dir = (rel as NSString).deletingLastPathComponent
                let uuid = (rel as NSString).lastPathComponent
                    .replacingOccurrences(of: ".jsonl", with: "")
                sessions.append(Session(
                    id: uuid,
                    project: projectLabel(from: dir.isEmpty ? uuid : dir),
                    projectDir: dir.isEmpty ? uuid : dir,
                    start: start, end: end, messages: sMsgs,
                    models: sModels, tokens: sTokens))
            }
        }

        sessions.sort { $0.end > $1.end }

        let models = byModel
            .map { ModelTokens(id: $0.key, tokens: $0.value) }
            .sorted { $0.tokens.total > $1.tokens.total }

        let daily = byDay
            .map { DayTokens(date: $0.key, tokens: $0.value) }
            .sorted { $0.date < $1.date }

        // group by project dir (labels can collide), show the label
        let byProject = Dictionary(grouping: sessions, by: \.projectDir)
            .map { dir, group in
                ProjectTokens(
                    id: dir,
                    project: group[0].project,
                    tokens: group.reduce(TokenStats.empty) { $0.merging($1.tokens) },
                    sessions: group.count,
                    lastActive: group.map(\.end).max() ?? .distantPast)
            }
            .sorted { $0.tokens.total > $1.tokens.total }

        return CostReport(tokens30d: tokens30d, tokensToday: tokensToday,
                          byModel: models, daily: daily, projects: byProject,
                          sessions: sessions, generatedAt: now)
    }

    /// Escapes a CSV field that may contain commas, quotes or newlines.
    private static func csvField(_ s: String) -> String {
        guard s.contains(",") || s.contains("\"") || s.contains("\n") else { return s }
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// CSV export of token usage; returns the file URL written to ~/Downloads.
    static func exportCSV(_ report: CostReport) -> URL? {
        var rows = ["# Claude Usage Export — \(DateFormatter.localizedString(from: report.generatedAt, dateStyle: .medium, timeStyle: .short))"]
        rows.append("")
        rows.append("# Tokens (30 days)")
        rows.append("Type,Tokens")
        rows.append("Output,\(report.tokens30d.output)")
        rows.append("Cache Read,\(report.tokens30d.cacheRead)")
        rows.append("Cache Write,\(report.tokens30d.cacheWrite)")
        rows.append("Input (fresh),\(report.tokens30d.input)")
        rows.append("Cache Hit Rate,\(report.tokens30d.cacheHitRate)%")
        rows.append("")
        rows.append("Date,Tokens")
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        for d in report.daily {
            rows.append("\(f.string(from: d.date)),\(d.tokens)")
        }
        rows.append("")
        rows.append("Model,Messages,Input,Output,Cache Read,Cache Write,Total Tokens")
        for m in report.byModel {
            let t = m.tokens
            rows.append("\(m.id),\(t.messages),\(t.input),\(t.output),\(t.cacheRead),\(t.cacheWrite),\(t.total)")
        }

        let ts = DateFormatter()
        ts.locale = Locale(identifier: "en_US_POSIX")
        ts.dateFormat = "yyyy-MM-dd HH:mm"

        rows.append("")
        rows.append("Project,Sessions,Messages,Input,Output,Cache Read,Cache Write,Total Tokens,Last Active")
        for p in report.projects {
            let t = p.tokens
            rows.append("\(csvField(p.project)),\(p.sessions),\(t.messages),\(t.input),\(t.output),\(t.cacheRead),\(t.cacheWrite),\(t.total),\(ts.string(from: p.lastActive))")
        }

        rows.append("")
        rows.append("Session Project,Start,End,Duration min,Messages,Models,Input,Output,Cache Read,Cache Write,Total Tokens")
        for s in report.sessions {
            let mins = Int(s.duration / 60)
            let models = s.models.joined(separator: " ")
            let t = s.tokens
            rows.append("\(csvField(s.project)),\(ts.string(from: s.start)),\(ts.string(from: s.end)),\(mins),\(s.messages),\(csvField(models)),\(t.input),\(t.output),\(t.cacheRead),\(t.cacheWrite),\(t.total)")
        }

        let csv = rows.joined(separator: "\n")

        let home: URL
        if let pw = getpwuid(getuid()) {
            home = URL(fileURLWithPath: String(cString: pw.pointee.pw_dir))
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
        }
        let url = home.appendingPathComponent("Downloads/claude-usage-\(Int(Date().timeIntervalSince1970)).csv")
        do { try csv.write(to: url, atomically: true, encoding: .utf8); return url }
        catch { return nil }
    }
}

// MARK: - Burn-rate projection (from in-app history snapshots)

/// Прогноз по одному окну лимита (5h или 7d) при текущем темпе.
struct Forecast {
    /// Последний замер и его время.
    let current: Int
    let measuredAt: Date
    /// Темп расхода, % в час.
    let slopePerHour: Double
    /// Время сброса окна, если известно.
    let resetsAt: Date?

    /// Когда при этом темпе будет 100 %.
    var limitAt: Date {
        measuredAt.addingTimeInterval(Double(100 - current) / slopePerHour * 3600)
    }
    /// Сколько процентов будет к сбросу (может быть больше 100).
    var percentAtReset: Int? {
        guard let r = resetsAt else { return nil }
        let hours = max(0, r.timeIntervalSince(measuredAt)) / 3600
        return Int((Double(current) + slopePerHour * hours).rounded())
    }
    /// Лимит закончится раньше сброса (или сброс неизвестен).
    var runsOutBeforeReset: Bool {
        guard let r = resetsAt else { return true }
        return limitAt < r
    }
}

enum Projection {
    enum Window {
        case fiveHour, weekly
        /// За какой отрезок истории считается темп.
        var lookback: TimeInterval { self == .fiveHour ? 2 * 3600 : 24 * 3600 }
        /// Минимальный отрезок, по которому темпу можно верить.
        var minSpan: TimeInterval { self == .fiveHour ? 72 : 2 * 3600 }
        /// Темп ниже этого (% в час) считаем «расхода нет».
        var minSlope: Double { self == .fiveHour ? 0.5 : 0.05 }
    }

    /// Прогноз для окна по истории замеров. nil, если расход не растёт или данных мало.
    static func forecast(_ snapshots: [UsageSnapshot], window: Window, resetsAt: Date?) -> Forecast? {
        func value(_ s: UsageSnapshot) -> Int { window == .fiveHour ? s.fiveHour : s.weekly }
        guard let current = snapshots.last, value(current) < 100 else { return nil }

        // Точки после последнего сброса (падения значения) в пределах lookback.
        let since = current.date.addingTimeInterval(-window.lookback)
        var recent = snapshots.filter { $0.date >= since }
        if let lastDropIdx = recent.indices.dropFirst().last(where: {
            value(recent[$0]) < value(recent[$0 - 1]) - 2
        }) {
            recent = Array(recent[lastDropIdx...])
        }
        guard recent.count >= 2,
              let first = recent.first, let last = recent.last else { return nil }

        let dt = last.date.timeIntervalSince(first.date)
        guard dt >= window.minSpan else { return nil }
        let slope = Double(value(last) - value(first)) / (dt / 3600)   // %/час
        guard slope > window.minSlope else { return nil }

        guard slope.isFinite else { return nil }
        return Forecast(current: value(last), measuredAt: last.date,
                        slopePerHour: slope, resetsAt: resetsAt)
    }

    /// «1ч 20м», «45м», «2д 3ч».
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)д \(h)ч" }
        return h > 0 ? "\(h)ч \(m)м" : "\(m)м"
    }
}
