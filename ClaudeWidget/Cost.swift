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

// MARK: - Log index (reads ~/.claude/projects/**/*.jsonl incrementally)

/// One model reply from a Claude Code log.
struct LogRecord: Sendable {
    let date: Date
    let model: String           // display name
    let input: Int
    let output: Int
    let cacheRead: Int
    let cacheWrite: Int
}

/// Keeps parsed records in memory and reads only what was appended to the logs
/// since the last call: they grow to gigabytes, and re-reading everything on
/// every refresh kept several CPU cores busy.
actor LogIndex {
    static let shared = LogIndex(root: ConfigLocation.dir.appendingPathComponent("projects", isDirectory: true))

    private struct FileState {
        var inode: UInt64
        var size: Int64
        var mtime: TimeInterval
        var offset: UInt64 = 0      // everything before it is parsed
        var tail = Data()           // last bytes before `offset`, to notice a rewritten file
        var records: [LogRecord] = []
    }

    private static let window = 30          // days
    private static let chunkSize = 4 << 20
    private static let tailSize = 64

    private let root: URL
    private var files: [String: FileState] = [:]
    private(set) var bytesRead: UInt64 = 0

    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(root: URL) { self.root = root }

    func report(now: Date = Date()) -> CostReport {
        guard let paths = try? FileManager.default.subpathsOfDirectory(atPath: root.path) else {
            return .empty
        }
        let cutoff = Calendar.current.date(byAdding: .day, value: -Self.window, to: now) ?? now

        var current: [String: FileState] = [:]
        var logs: [(path: String, records: [LogRecord])] = []
        for rel in paths where rel.hasSuffix(".jsonl") {
            guard let state = update(rel, cutoff: cutoff) else { continue }
            current[rel] = state
            logs.append((rel, state.records))
        }
        files = current     // deleted and outdated logs are dropped here
        return CostAnalyzer.report(logs, cutoff: cutoff, now: now)
    }

    /// Current state of one log, reading whatever was added to it.
    /// nil when the file is gone or was last written before `cutoff`.
    private func update(_ rel: String, cutoff: Date) -> FileState? {
        let path = root.appendingPathComponent(rel).path
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        let mtime = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9
        guard mtime >= cutoff.timeIntervalSince1970 else { return nil }

        let old = files[rel]
        if let old, old.inode == st.st_ino, old.size == st.st_size, old.mtime == mtime { return old }

        guard let fh = FileHandle(forReadingAtPath: path) else { return old }
        defer { try? fh.close() }

        var state = FileState(inode: st.st_ino, size: st.st_size, mtime: mtime)
        if let old, old.inode == st.st_ino, UInt64(st.st_size) >= old.offset, matchesTail(fh, old) {
            state.offset = old.offset
            state.tail = old.tail
            state.records = old.records.filter { $0.date >= cutoff }
        }
        do { try read(fh, into: &state, cutoff: cutoff) } catch { return old }
        return state
    }

    /// True when the already parsed part of the file still ends the same way.
    private func matchesTail(_ fh: FileHandle, _ old: FileState) -> Bool {
        guard !old.tail.isEmpty else { return true }
        guard (try? fh.seek(toOffset: old.offset - UInt64(old.tail.count))) != nil,
              let bytes = try? fh.read(upToCount: old.tail.count) else { return false }
        return bytes == old.tail
    }

    private func read(_ fh: FileHandle, into state: inout FileState, cutoff: Date) throws {
        try fh.seek(toOffset: state.offset)
        var buffer = Data()
        var atEnd = false
        while !atEnd {
            try autoreleasepool {
                if let chunk = try fh.read(upToCount: Self.chunkSize), !chunk.isEmpty {
                    bytesRead += UInt64(chunk.count)
                    buffer.append(chunk)
                } else {
                    atEnd = true
                }
                let used = parse(buffer, atEnd: atEnd, into: &state.records, cutoff: cutoff)
                guard used > 0 else { return }
                state.offset += UInt64(used)
                state.tail = Data((state.tail + buffer.prefix(used).suffix(Self.tailSize)).suffix(Self.tailSize))
                buffer = Data(buffer.dropFirst(used))
            }
        }
    }

    /// Parses complete lines and returns how many bytes they took. At the end of
    /// the file a last line without a newline counts too if it is complete JSON;
    /// otherwise it is still being written and will be read next time.
    private func parse(_ buffer: Data, atEnd: Bool, into records: inout [LogRecord], cutoff: Date) -> Int {
        buffer.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var start = 0
            while start < raw.count {
                let line = base + start
                let rest = raw.count - start
                if let nl = memchr(line, 0x0A, rest) {
                    let length = UnsafeRawPointer(nl) - line
                    if let obj = Self.usageObject(line, length), let r = record(obj, cutoff: cutoff) {
                        records.append(r)
                    }
                    start += length + 1
                } else {
                    if atEnd, let obj = Self.usageObject(line, rest) {
                        if let r = record(obj, cutoff: cutoff) { records.append(r) }
                        start = raw.count
                    }
                    break
                }
            }
            return start
        }
    }

    /// Decodes a line only if it mentions "usage": most of the log volume is tool
    /// output, and decoding it as JSON is what used to take minutes.
    private static func usageObject(_ line: UnsafeRawPointer, _ length: Int) -> [String: Any]? {
        let key: StaticString = "\"usage\""
        guard length > 0, memmem(line, length, key.utf8Start, key.utf8CodeUnitCount) != nil else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(bytes: line, count: length))) as? [String: Any]
    }

    private func record(_ obj: [String: Any], cutoff: Date) -> LogRecord? {
        guard let msg = obj["message"] as? [String: Any],
              let usage = msg["usage"] as? [String: Any],
              let model = msg["model"] as? String,
              !ModelName.isSynthetic(model),
              let ts = obj["timestamp"] as? String,
              let date = iso.date(from: ts) ?? isoPlain.date(from: ts),
              date >= cutoff
        else { return nil }
        return LogRecord(date: date, model: ModelName.displayName(for: model),
                         input:      (usage["input_tokens"] as? Int) ?? 0,
                         output:     (usage["output_tokens"] as? Int) ?? 0,
                         cacheRead:  (usage["cache_read_input_tokens"] as? Int) ?? 0,
                         cacheWrite: (usage["cache_creation_input_tokens"] as? Int) ?? 0)
    }
}

// MARK: - Analyzer (totals over parsed logs, CSV export)

enum CostAnalyzer {

    /// Totals over `logs` (path relative to ~/.claude/projects + its records).
    static func report(_ logs: [(path: String, records: [LogRecord])], cutoff: Date, now: Date) -> CostReport {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)

        // accumulators
        var byModel: [String: TokenStats] = [:]
        var byDay: [Date: Int] = [:]
        var tokens30d = TokenStats.empty
        var tokensToday = TokenStats.empty
        var sessions: [Session] = []
        var seen = Set<Date>()      // deduplication: resumed sessions repeat old lines

        for (rel, records) in logs {
            // per-session (per-file) accumulators
            var sMsgs = 0
            var sStart: Date?, sEnd: Date?
            var sModels: [String] = []
            var sTokens = TokenStats.empty

            for r in records where r.date >= cutoff && seen.insert(r.date).inserted {
                func add(_ t: TokenStats) -> TokenStats {
                    t.adding(input: r.input, output: r.output, cacheRead: r.cacheRead, cacheWrite: r.cacheWrite)
                }
                byModel[r.model] = add(byModel[r.model] ?? .empty)
                let day = cal.startOfDay(for: r.date)
                byDay[day, default: 0] += r.input + r.output + r.cacheRead + r.cacheWrite
                tokens30d = add(tokens30d)
                if day == todayStart { tokensToday = add(tokensToday) }

                // session-level
                sMsgs += 1
                sTokens = add(sTokens)
                if sStart == nil || r.date < sStart! { sStart = r.date }
                if sEnd == nil   || r.date > sEnd!   { sEnd = r.date }
                if !sModels.contains(r.model) { sModels.append(r.model) }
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
