import SwiftUI

// MARK: - Arc gauge

struct ArcProgress: View {
    let pct: Int
    let size: CGFloat
    let lineWidth: CGFloat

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

    var body: some View {
        VStack(spacing: 8) {
            ArcProgress(pct: pct, size: 84, lineWidth: 8)
            Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ResetLabel(resetsAt: resetsAt, fontSize: 9)
        }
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

struct ProjectionBanner: View {
    let text: String
    let pct: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: 12))
                .foregroundStyle(Color.usage(pct))
            Text("При текущем темпе лимит через ")
                .font(.system(size: 10)) +
            Text(text)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
            Spacer()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.usage(pct).opacity(0.12)))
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

// Состояние экранов хранится в ObservableObject, а не в @State: в SDK 27 @State
// это макрос, а его плагина в Command Line Tools нет, и сборка без Xcode падает.
@MainActor
private final class PopoverState: ObservableObject {
    @Published var showSettings = false
    @Published var overviewHeight: CGFloat = 0
}

struct PopoverView: View {
    @ObservedObject var model: UsageModel
    @StateObject private var ui = PopoverState()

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
                if ui.showSettings {
                    SettingsView(model: model, settings: model.settings)
                } else {
                    ScrollView(.vertical) {
                        overview
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                ui.overviewHeight = $0
                            }
                    }
                    .frame(height: ui.overviewHeight > 0 ? min(ui.overviewHeight, maxOverviewHeight) : nil)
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
                withAnimation(.easeInOut(duration: 0.2)) { ui.showSettings.toggle() }
            } label: {
                Image(systemName: ui.showSettings ? "chart.pie.fill" : "gearshape.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ui.showSettings ? Color.accentColor : Color.secondary)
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
                    withAnimation { ui.showSettings = true }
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
                              resetsAt: model.entry.fiveHourResetsAt)
                    GaugeCard(label: "7d неделя", pct: model.entry.weekly ?? 0,
                              resetsAt: model.entry.weeklyResetsAt)
                }
                if let proj = model.projection {
                    ProjectionBanner(text: proj, pct: model.entry.fiveHour ?? 0)
                }
                if !model.entry.models.isEmpty {
                    ModelRows(models: model.entry.models,
                              weeklyResetsAt: model.entry.weeklyResetsAt)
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

@MainActor
private final class SettingsForm: ObservableObject {
    @Published var launchAtLogin = LoginItem.isEnabled
    @Published var token = ""
    @Published var tokenSaved = false
    @Published var exportMsg: String?
}

struct SettingsView: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var settings: AppSettings
    @StateObject private var form = SettingsForm()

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
                Toggle(isOn: $form.launchAtLogin) {
                    Text("Запускать при входе").font(.system(size: 11))
                }
                .toggleStyle(.switch).controlSize(.mini)
                .onChange(of: form.launchAtLogin) { _, newValue in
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
                        form.exportMsg = "→ \(url.lastPathComponent)"
                    } else {
                        form.exportMsg = "Ошибка экспорта"
                    }
                } label: {
                    Label("Экспорт в CSV", systemImage: "square.and.arrow.up")
                        .font(.system(size: 11))
                }
                .disabled(!model.cost.hasData)
                if let exportMsg = form.exportMsg {
                    Text(exportMsg).font(.system(size: 9, design: .monospaced)).foregroundStyle(.green)
                }
            }

            // Token
            section("OAuth токен (не обязателен)") {
                Text("Токен подтягивается автоматически из Keychain после «claude auth login». Заполни вручную только если автоматически не работает.")
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                SecureField("sk-ant-oat01-… (опционально)", text: $form.token)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10, design: .monospaced))
                HStack {
                    Button("Сохранить") {
                        var cfg = ConfigWriter.read()
                        cfg.oauthToken = form.token.trimmingCharacters(in: .whitespacesAndNewlines)
                        ConfigWriter.write(cfg)
                        form.tokenSaved = true
                        Task { await model.refresh() }
                    }
                    .font(.system(size: 11)).disabled(form.token.isEmpty)
                    if form.tokenSaved {
                        Label("Сохранено", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 10)).foregroundStyle(.green)
                    }
                }
            }
        }
        .padding(14)
        .onAppear {
            form.token = ConfigWriter.read().oauthToken ?? ""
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
