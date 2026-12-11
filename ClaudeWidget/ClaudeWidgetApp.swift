import SwiftUI
import AppKit
import Combine

@main
struct ClaudeWidgetApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    let model = UsageModel()
    private var cancellables = Set<AnyCancellable>()
    private var timer: Timer?
    private var renewTimer: Timer?
    private var scheduledReset: Date?          // reset time we've armed renewal for
    private var lastNotifiedBucket: Int = -1   // throttle repeated alerts

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "chart.bar.fill",
                                accessibilityDescription: "Claude Usage")
            btn.action = #selector(toggle(_:))
            btn.target = self
        }

        let hc = NSHostingController(rootView: PopoverView(model: model))
        hc.sizingOptions = [.preferredContentSize]   // popover grows to fit content
        popover = NSPopover()
        popover.contentSize = NSSize(width: 340, height: 420)
        popover.behavior = .transient
        popover.contentViewController = hc

        // React to fresh data
        model.onUpdate = { [weak self] entry in self?.handleUpdate(entry) }

        // Re-schedule timer whenever the interval setting changes
        model.settings.$refreshMinutes
            .sink { [weak self] mins in self?.scheduleTimer(minutes: mins) }
            .store(in: &cancellables)

        // Перерисовать заголовок в меню при смене настроек вида.
        // @Published шлёт событие ДО записи значения, поэтому receive(on:) —
        // к моменту перерисовки в settings уже новое значение.
        model.settings.$coloredIcon.map { _ in () }
            .merge(with: model.settings.$showWeeklyInMenu.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updateButton(self?.model.entry ?? .empty) }
            .store(in: &cancellables)

        // (Re)arm or cancel session renewal when the toggle changes
        model.settings.$autoRenewSession
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled { self.scheduleRenewal(for: self.model.entry) }
                else { self.renewTimer?.invalidate(); self.scheduledReset = nil }
            }
            .store(in: &cancellables)

        // Во сне Mac таймер не срабатывает: после пробуждения данные устаревшие.
        // Сеть поднимается не сразу, поэтому обновляемся с небольшой задержкой.
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    await self?.model.refresh()
                }
            }
            .store(in: &cancellables)

        scheduleTimer(minutes: model.settings.refreshMinutes)
        Task { await model.refresh() }
    }

    // MARK: Timer

    private func scheduleTimer(minutes: Int) {
        timer?.invalidate()
        let interval = TimeInterval(max(1, minutes) * 60)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.model.refresh() }
        }
    }

    // MARK: Data update -> icon + notifications

    private func handleUpdate(_ entry: UsageEntry) {
        updateButton(entry)
        checkNotification(entry)
        if model.settings.autoRenewSession { scheduleRenewal(for: entry) }
    }

    // MARK: Session auto-renewal

    private func scheduleRenewal(for entry: UsageEntry) {
        guard model.settings.autoRenewSession,
              let reset = entry.fiveHourResetsAt else { return }

        // Fire shortly after the window resets so the new window starts immediately.
        let fireAt = reset.addingTimeInterval(20)

        // Already past (e.g. launched after a reset) — renew now, once.
        if fireAt <= Date() {
            if scheduledReset != reset { scheduledReset = reset; runRenewal() }
            return
        }
        // Avoid re-arming for the same reset on every refresh.
        guard scheduledReset != reset else { return }
        scheduledReset = reset

        renewTimer?.invalidate()
        let delay = fireAt.timeIntervalSinceNow
        renewTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.runRenewal() }
        }
    }

    private func runRenewal() {
        let started = SessionRenewer.renew { [weak self] ok in
            Task { @MainActor in
                if ok {
                    Notifier.send(title: "Сессия продлена",
                                  body: "Запущено новое 5-часовое окно.")
                }
                // give the API a moment to register the new window
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                await self?.model.refresh()
            }
        }
        if !started {
            Notifier.send(title: "Не удалось продлить сессию",
                          body: "claude CLI не найден. Установи Claude Code.")
        }
    }

    private func updateButton(_ entry: UsageEntry) {
        guard let btn = statusItem.button else { return }
        btn.toolTip = MenuBarTitle.tooltip(entry, staleError: model.staleError)
        guard let title = MenuBarTitle.make(entry,
                                            colored: model.settings.coloredIcon,
                                            showWeekly: model.settings.showWeeklyInMenu,
                                            stale: model.staleError != nil) else {
            btn.attributedTitle = NSAttributedString(string: "")
            btn.title = ""
            btn.image = NSImage(systemSymbolName: "chart.bar.fill",
                                accessibilityDescription: "Claude Usage")
            return
        }
        btn.image = nil
        btn.attributedTitle = title
    }

    private func checkNotification(_ entry: UsageEntry) {
        guard model.settings.notificationsEnabled,
              let pct = entry.fiveHour else { return }
        let threshold = model.settings.notifyThreshold
        // bucket so we alert once per crossing, reset when it drops below
        if pct >= threshold {
            if lastNotifiedBucket < threshold {
                Notifier.send(title: "Claude Usage \(pct)%",
                              body: "5-часовое окно превысило \(threshold)%.")
            }
            lastNotifiedBucket = pct
        } else {
            lastNotifiedBucket = -1
        }
    }

    // MARK: Popover toggle

    @objc func toggle(_ sender: AnyObject?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            // Не чаще раза в минуту: попап часто открывают подряд.
            Task { await model.refresh(minInterval: 60) }
        }
    }
}
