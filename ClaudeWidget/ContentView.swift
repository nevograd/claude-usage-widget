import SwiftUI

// MARK: - Arc gauge

struct ArcProgress: View {
    let pct: Int
    let size: CGFloat
    let lineWidth: CGFloat
    /// Какая доля окна уже прошла (0…1): отметка на кольце для сравнения с расходом.
    var elapsed: Double? = nil

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.1), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(pct) / 100)
                .stroke(
                    LinearGradient(colors: [Color.usage(pct).opacity(0.6), Color.usage(pct)],
                                   startPoint: .leading, endPoint: .trailing),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.6), value: pct)
            if let e = elapsed {
                // Отметка «сколько времени окна прошло»: если дуга расхода
                // ушла дальше неё, лимит тратится быстрее равномерного темпа.
                Circle()
                    .trim(from: max(0, e - 0.006), to: min(1, e + 0.006))
                    .stroke(Color.primary.opacity(0.85),
                            style: StrokeStyle(lineWidth: lineWidth + 4, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: 1) {
                Text("\(pct)")
                    .font(.system(size: size * 0.28, weight: .heavy, design: .rounded))
                    .foregroundStyle(Color.usage(pct))
                Text("%")
                    .font(.system(size: size * 0.13, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Countdown + exact reset time

struct ResetLabel: View {
    let resetsAt: Date?
    let fontSize: CGFloat

    static func countdown(to d: Date?, now: Date) -> String {
        guard let d else { return "?" }
        let s = max(0, Int(d.timeIntervalSince(now)))
        if s == 0 { return "сейчас" }
        let h = s / 3600, m = (s % 3600) / 60
        return h > 0 ? "\(h)ч \(m)м" : "\(m)м"
    }

    static func exact(_ d: Date?, now: Date) -> String {
        guard let d else { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = Calendar.current.isDate(d, inSameDayAs: now) ? "HH:mm" : "d MMM, HH:mm"
        return f.string(from: d)
    }

    // Отсчёт зависит от текущего времени, а не только от `resetsAt`. Без
    // TimelineView SwiftUI не перерисовывает подпись, пока `resetsAt` прежний,
    // и отсчёт застывает на моменте последней перерисовки (бывало на часы).
    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = context.date
            let exact = Self.exact(resetsAt, now: now)
            VStack(spacing: 1) {
                HStack(spacing: 3) {
                    Image(systemName: "clock").font(.system(size: fontSize - 1))
                    Text("сброс \(Self.countdown(to: resetsAt, now: now))")
                        .font(.system(size: fontSize, design: .monospaced))
                }
                .foregroundStyle(.secondary)
                if !exact.isEmpty {
                    Text(exact).font(.system(size: fontSize - 1)).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - Gauge card

struct GaugeCard: View {
    let label: String
    let pct: Int
    let resetsAt: Date?
    /// Длина окна: 5 часов или 7 дней.
    let window: TimeInterval

    /// Доля окна, которая уже прошла, по времени сброса.
    private var elapsed: Double? {
        guard let r = resetsAt else { return nil }
        let left = r.timeIntervalSinceNow
        guard left > 0, left <= window else { return nil }
        return 1 - left / window
    }

    /// Насколько расход опережает равномерный темп, в процентных пунктах.
    private var ahead: Int? {
        guard let e = elapsed else { return nil }
        return pct - Int((e * 100).rounded())
    }

    var body: some View {
        VStack(spacing: 8) {
            ArcProgress(pct: pct, size: 84, lineWidth: 8, elapsed: elapsed)
            Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ResetLabel(resetsAt: resetsAt, fontSize: 9)
            if let a = ahead {
                Text(a > 5 ? "быстрее темпа на \(a)%" : a < -5 ? "запас \(-a)%" : "в темпе")
                    .font(.system(size: 9))
                    .foregroundStyle(a > 5 ? Color.usage(min(100, 75 + a)) : Color.secondary)
            }
        }
        .help(elapsed.map { "Прошло \(Int(($0 * 100).rounded()))% окна, израсходовано \(pct)%. Отметка на кольце показывает равномерный темп." } ?? "")
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
    }
}

// MARK: - Sparkline

struct Sparkline: Shape {
    let values: [Double]   // 0...100
    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard values.count > 1 else { return p }
        let maxV = max(values.max() ?? 1, 1)
        let stepX = rect.width / CGFloat(values.count - 1)
        for (i, v) in values.enumerated() {
            let x = rect.minX + CGFloat(i) * stepX
            let y = rect.maxY - (CGFloat(v) / CGFloat(maxV)) * rect.height
            if i == 0 { p.move(to: CGPoint(x: x, y: y)) }
            else      { p.addLine(to: CGPoint(x: x, y: y)) }
        }
        return p
    }
}

struct HistoryChart: View {
    let snapshots: [UsageSnapshot]

    private var recent: [UsageSnapshot] { Array(snapshots.suffix(60)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("История (5h)").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if let last = recent.last {
                    Text("\(last.fiveHour)%")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.usage(last.fiveHour))
                }
            }
            ZStack {
                Sparkline(values: recent.map { Double($0.fiveHour) })
                    .stroke(Color.usage(recent.last?.fiveHour ?? 0),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                Sparkline(values: recent.map { Double($0.weekly) })
                    .stroke(Color.white.opacity(0.25),
                            style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            .frame(height: 40)
            HStack {
                Image(systemName: "minus").font(.system(size: 7)).foregroundStyle(Color.usage(recent.last?.fiveHour ?? 0))
                Text("5h").font(.system(size: 8)).foregroundStyle(.tertiary)
                Image(systemName: "minus").font(.system(size: 7)).foregroundStyle(.white.opacity(0.25))
                Text("7d").font(.system(size: 8)).foregroundStyle(.tertiary)
                Spacer()
                Text("\(recent.count) точек").font(.system(size: 8)).foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
    }
}

// MARK: - Projection banner

struct ForecastBanner: View {
    let title: String
    let forecast: Forecast

    private static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: d)
    }

    /// Цвет по тому, сколько будет к сбросу.
    private var level: Int {
        forecast.runsOutBeforeReset ? 100 : min(100, forecast.percentAtReset ?? 0)
    }

    private var message: Text {
        let bold = Font.system(size: 10, weight: .bold, design: .monospaced)
        let limitAt = forecast.limitAt
        if forecast.runsOutBeforeReset {
            var t = Text("\(title): лимит кончится в ") + Text(Self.time(limitAt)).font(bold)
            if let r = forecast.resetsAt {
                t = t + Text(", за ") + Text(Projection.duration(r.timeIntervalSince(limitAt))).font(bold)
                    + Text(" до сброса")
            } else {
                t = t + Text(" (через ") + Text(Projection.duration(limitAt.timeIntervalSinceNow)).font(bold)
                    + Text(")")
            }
            return t
        }
        let atReset = forecast.percentAtReset ?? 0
        return Text("\(title): к сбросу будет ~") + Text("\(atReset)%").font(bold) + Text(", лимита хватит")
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: forecast.runsOutBeforeReset
                  ? "exclamationmark.circle.fill" : "gauge.with.dots.needle.67percent")
                .font(.system(size: 12))
                .foregroundStyle(Color.usage(level))
            message.font(.system(size: 10))
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.usage(level).opacity(0.12)))
        .help("Темп за последнее время: \(String(format: "%.1f", forecast.slopePerHour))% в час")
    }
}

// MARK: - Token formatting

func formatTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1_000     { return String(format: "%.0fK", Double(n) / 1_000) }
    return "\(n)"
}

// MARK: - Claude Code models (from local JSONL logs)

struct CodeModelsSection: View {
    let report: CostReport

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Модели Claude Code (30д)")
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(report.byModel) { m in
                HStack {
                    Text(m.id).font(.system(size: 10, weight: .medium))
                    Text("· \(m.tokens.messages) сообщ.")
                        .font(.system(size: 9)).foregroundStyle(.tertiary)
                    Spacer()
                    Text(formatTokens(m.tokens.total))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
    }
}

// MARK: - Extra usage

struct ExtraUsageSection: View {
    let extra: ExtraUsage

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Extra usage (месяц)").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if let p = extra.percent {
                    Text("\(p)%")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.usage(p))
                }
            }
            HStack {
                Text(extra.format(extra.usedCents)).font(.system(size: 11, weight: .medium))
                if let l = extra.limitCents {
                    Text("из \(extra.format(l))").font(.system(size: 10)).foregroundStyle(.secondary)
                } else {
                    Text("без лимита").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer()
                if let daily = extra.dailyBudgetCents {
                    Text("\(extra.format(daily))/день до конца месяца")
                        .font(.system(size: 9)).foregroundStyle(.tertiary)
                }
            }
            if let p = extra.percent {
                MeterBar(pct: min(100, p))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
    }
}

// MARK: - Model breakdown rows

struct ModelRows: View {
    let models: [ModelUsage]
    let weeklyResetsAt: Date?

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Лимит модели (7d)").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
            }
            ForEach(models) { m in
                VStack(spacing: 4) {
                    HStack {
                        Text(m.id).font(.system(size: 11, weight: .medium))
                        if let r = m.resetsAt, !sameReset(r) {
                            Text("сброс \(Self.fmt(r))").font(.system(size: 9)).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Text("\(m.pct)%")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.usage(m.pct))
                    }
                    MeterBar(pct: m.pct)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
    }

    /// Время сброса показываем, только если оно не совпадает с недельным.
    private func sameReset(_ d: Date) -> Bool {
        guard let w = weeklyResetsAt else { return false }
        return abs(d.timeIntervalSince(w)) < 3600
    }

    private static func fmt(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "d MMM, HH:mm"
        return f.string(from: d)
    }
}

// MARK: - Thin progress bar

struct MeterBar: View {
    let pct: Int

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(Color.usage(pct))
                    .frame(width: geo.size.width * CGFloat(min(max(pct, 0), 100)) / 100)
            }
        }
        .frame(height: 5)
        .animation(.easeOut(duration: 0.6), value: pct)
    }
}

// MARK: - Weekly usage by product

struct WeekBreakdown: View {
    let surfaces: [SurfaceUsage]

    /// Продукты с нулевым расходом не показываем.
    private var visible: [SurfaceUsage] { surfaces.filter { $0.share > 0 || $0.ofLimit > 0 } }

    static func color(_ key: String) -> Color {
        switch key {
        case "claude_code": return Color(red: 0.85, green: 0.47, blue: 0.34)
        case "cowork":      return Color(red: 0.62, green: 0.42, blue: 0.95)
        case "chat":        return Color(red: 0.22, green: 0.58, blue: 0.98)
        default:            return Color.gray
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Неделя по продуктам")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Text("доля · от лимита").font(.system(size: 8)).foregroundStyle(.tertiary)
            }
            // Полоса = весь недельный лимит; цветные куски — расход каждого продукта.
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(visible) { s in
                        Rectangle().fill(Self.color(s.id))
                            .frame(width: geo.size.width * CGFloat(min(max(s.ofLimit, 0), 100)) / 100)
                    }
                    Spacer(minLength: 0)
                }
                .background(Color.primary.opacity(0.1))
                .clipShape(Capsule())
            }
            .frame(height: 6)
            ForEach(visible) { s in
                HStack(spacing: 6) {
                    Circle().fill(Self.color(s.id)).frame(width: 7, height: 7)
                    Text(s.name).font(.system(size: 11, weight: .medium))
                    Spacer()
                    Text("\(s.share)%")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                    Text("\(s.ofLimit)% лимита")
                        .font(.system(size: 9, design: .monospaced)).foregroundStyle(.tertiary)
                        .frame(width: 64, alignment: .trailing)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
    }
}

// MARK: - Popover root

struct PopoverView: View {
    @ObservedObject var model: UsageModel
    @State private var showSettings = false
    @State private var overviewHeight: CGFloat = 0

    // Попап не должен быть выше экрана, иначе верх (кольца) обрезается.
    // ~120pt оставляем на шапку, футер, стрелку попапа и отступ от Dock.
    private var maxOverviewHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 900
        return max(300, screen - 120)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            Group {
                if showSettings {
                    SettingsView(model: model, settings: model.settings)
                } else {
                    ScrollView(.vertical) {
                        overview
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                overviewHeight = $0
                            }
                    }
                    .frame(height: overviewHeight > 0 ? min(overviewHeight, maxOverviewHeight) : nil)
                }
            }
            Divider().opacity(0.4)
            footer
        }
        .frame(width: 340)
        .background(
            ZStack {
                Rectangle().fill(.regularMaterial)
                Color.white.opacity(0.07)
            }
        )
    }

    // Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "chart.bar.fill")
                .foregroundStyle(LinearGradient(
                    colors: [Color(red: 0.54, green: 0.36, blue: 0.96),
                             Color(red: 0.85, green: 0.28, blue: 0.94)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .font(.system(size: 14, weight: .semibold))
            Text("Claude Usage").font(.system(size: 13, weight: .bold))
            Spacer()
            Button {
                Task { await model.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .rotationEffect(.degrees(model.isLoading ? 360 : 0))
                    .animation(model.isLoading
                               ? .linear(duration: 0.7).repeatForever(autoreverses: false)
                               : .default, value: model.isLoading)
                    .foregroundStyle(model.isLoading ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain).disabled(model.isLoading)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showSettings.toggle() }
            } label: {
                Image(systemName: showSettings ? "chart.pie.fill" : "gearshape.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(showSettings ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    // Overview

    @ViewBuilder
    private var overview: some View {
        if let err = model.entry.error {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle).foregroundStyle(.yellow)
                Text(err).font(.system(size: 11)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if model.backoffUntil > Date() {
                    Text("Следующий запрос в \(model.backoffUntil.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Button("Открыть настройки") {
                    withAnimation { showSettings = true }
                }
                .font(.system(size: 11))
            }
            .padding(24).frame(maxWidth: .infinity)
        } else if !model.entry.hasData && model.isLoading {
            VStack(spacing: 8) {
                ProgressView()
                Text("Загрузка…").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(40).frame(maxWidth: .infinity)
        } else {
            VStack(spacing: 10) {
                if let stale = model.staleError {
                    StaleBanner(message: stale, dataDate: model.entry.date,
                                retryAt: model.backoffUntil > Date() ? model.backoffUntil : nil)
                }
                HStack(spacing: 10) {
                    GaugeCard(label: "5h окно", pct: model.entry.fiveHour ?? 0,
                              resetsAt: model.entry.fiveHourResetsAt, window: 5 * 3600)
                    GaugeCard(label: "7d неделя", pct: model.entry.weekly ?? 0,
                              resetsAt: model.entry.weeklyResetsAt, window: 7 * 86400)
                }
                if let f = model.fiveHourForecast {
                    ForecastBanner(title: "5h", forecast: f)
                }
                // Неделю показываем, только когда есть повод: к сбросу будет 75 % и больше.
                if let w = model.weeklyForecast,
                   w.runsOutBeforeReset || (w.percentAtReset ?? 0) >= 75 {
                    ForecastBanner(title: "Неделя", forecast: w)
                }
                if !model.entry.models.isEmpty {
                    ModelRows(models: model.entry.models,
                              weeklyResetsAt: model.entry.weeklyResetsAt)
                }
                if let extra = model.entry.extra {
                    ExtraUsageSection(extra: extra)
                }
                if model.entry.surfaces.contains(where: { $0.share > 0 || $0.ofLimit > 0 }) {
                    WeekBreakdown(surfaces: model.entry.surfaces)
                }
                if !model.cost.byModel.isEmpty {
                    CodeModelsSection(report: model.cost)
                }
                if model.history.snapshots.count > 1 {
                    HistoryChart(snapshots: model.history.snapshots)
                }
            }
            .padding(12)
        }
    }

    // Footer

    private var footer: some View {
        HStack {
            if model.entry.date > .distantPast {
                HStack(spacing: 3) {
                    Image(systemName: "clock.fill").font(.system(size: 8))
                    Text(model.entry.date, style: .time)
                        .font(.system(size: 9, design: .monospaced))
                }
                .foregroundStyle(.tertiary)
            }
            Spacer()
            Button("Выйти") { NSApp.terminate(nil) }
                .font(.system(size: 11)).buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var settings: AppSettings
    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var token: String = ""
    @State private var tokenSaved = false
    @State private var exportMsg: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Refresh interval
            section("Обновление") {
                HStack {
                    Text("Интервал").font(.system(size: 11))
                    Spacer()
                    Stepper(value: $settings.refreshMinutes, in: 1...60) {
                        Text("\(settings.refreshMinutes) мин")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                    }
                }
            }

            // Notifications
            section("Уведомления") {
                Toggle(isOn: $settings.notificationsEnabled) {
                    Text("Предупреждать о лимите").font(.system(size: 11))
                }
                .toggleStyle(.switch).controlSize(.mini)

                if settings.notificationsEnabled {
                    HStack {
                        Text("Порог").font(.system(size: 11))
                        Slider(
                            value: Binding(
                                get: { Double(settings.notifyThreshold) },
                                set: { settings.notifyThreshold = Int($0) }),
                            in: 50...100, step: 5)
                        Text("\(settings.notifyThreshold)%")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .frame(width: 36, alignment: .trailing)
                    }
                }
            }

            // Appearance
            section("Внешний вид") {
                Toggle(isOn: $settings.coloredIcon) {
                    Text("Цветной процент в меню").font(.system(size: 11))
                }
                .toggleStyle(.switch).controlSize(.mini)
                Toggle(isOn: $settings.showWeeklyInMenu) {
                    Text("Недельный % в меню (в скобках)").font(.system(size: 11))
                }
                .toggleStyle(.switch).controlSize(.mini)
            }

            // Launch at login
            section("Система") {
                Toggle(isOn: $launchAtLogin) {
                    Text("Запускать при входе").font(.system(size: 11))
                }
                .toggleStyle(.switch).controlSize(.mini)
                .onChange(of: launchAtLogin) { _, newValue in
                    LoginItem.set(newValue)
                }
            }

            // Auto-renew session
            section("Авто-продление сессии") {
                Toggle(isOn: $settings.autoRenewSession) {
                    Text("Продлевать сессию автоматически").font(.system(size: 11))
                }
                .toggleStyle(.switch).controlSize(.mini)
                Text("По окончании 5-часового окна запускает минимальный запрос на Haiku, чтобы новое окно началось сразу, а не с первого запроса.")
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if SessionRenewer.claudePath() == nil {
                    Label("claude CLI не найден", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 9)).foregroundStyle(.orange)
                }
            }

            // Export
            section("Данные") {
                Button {
                    if let url = CostAnalyzer.exportCSV(model.cost) {
                        exportMsg = "→ \(url.lastPathComponent)"
                    } else {
                        exportMsg = "Ошибка экспорта"
                    }
                } label: {
                    Label("Экспорт в CSV", systemImage: "square.and.arrow.up")
                        .font(.system(size: 11))
                }
                .disabled(!model.cost.hasData)
                if let exportMsg {
                    Text(exportMsg).font(.system(size: 9, design: .monospaced)).foregroundStyle(.green)
                }
            }

            // Token
            section("OAuth токен (не обязателен)") {
                Text("Токен подтягивается автоматически из Keychain после «claude auth login». Заполни вручную только если автоматически не работает.")
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                SecureField("sk-ant-oat01-… (опционально)", text: $token)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10, design: .monospaced))
                HStack {
                    Button("Сохранить") {
                        var cfg = ConfigWriter.read()
                        cfg.oauthToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        ConfigWriter.write(cfg)
                        tokenSaved = true
                        Task { await model.refresh() }
                    }
                    .font(.system(size: 11)).disabled(token.isEmpty)
                    if tokenSaved {
                        Label("Сохранено", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 10)).foregroundStyle(.green)
                    }
                }
            }
        }
        .padding(14)
        .onAppear {
            token = ConfigWriter.read().oauthToken ?? ""
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String,
                                        @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
            content()
        }
    }
}

// MARK: - Stale data banner

/// Плашка над кольцами, когда обновить данные не удалось и показаны прежние.
struct StaleBanner: View {
    let message: String
    let dataDate: Date
    let retryAt: Date?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 2) {
                Text("Данные от \(dataDate.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: 11, weight: .semibold))
                Text(message.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let retryAt {
                    Text("Следующий запрос в \(retryAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color.yellow.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}
