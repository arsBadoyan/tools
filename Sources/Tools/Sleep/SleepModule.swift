import AppKit
import Combine
import ServiceManagement
import SwiftUI
import SleepKit

/// Lid-closed sleep control. The app only writes the config; the root service applies it with pmset.
@MainActor
final class SleepModule: NSObject, ToolModule {
    let id = "sleep"
    let title = "Сон"
    let symbol = "moon.zzz"

    private let model = SleepModel()
    private var refreshTimer: Timer?
    private var subscription: AnyCancellable?

    func start(shell: MenuBarShell) {
        model.registerServiceIfNeeded()
        subscription = model.$sleepDisabled.sink { [weak shell, id = self.id] disabled in
            shell?.setStatusSymbol(disabled == true ? "cup.and.saucer.fill" : nil, for: id)
        }
        model.refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.model.refresh() }
        }
    }

    func stop() { refreshTimer?.invalidate() }
    func willShow() { model.refresh() }
    func makePage() -> AnyView { AnyView(SleepView(model: model)) }
    func makeSettings() -> AnyView? { AnyView(SleepSettings(model: model)) }

    func quickMenuItems() -> [NSMenuItem] {
        model.refresh()
        let item = NSMenuItem(title: "Не засыпать с закрытой крышкой", action: #selector(toggleAwake), keyEquivalent: "")
        item.target = self
        item.state = model.desiredAwake ? .on : .off
        return [item]
    }

    @objc private func toggleAwake() { model.setAwake(!model.desiredAwake) }
}

@MainActor
final class SleepModel: ObservableObject {
    private let service = SMAppService.daemon(plistName: "app.local.Tools.SleepHelper.plist")
    @Published private(set) var config = SleepConfigStore.load()
    @Published private(set) var sleepDisabled: Bool?
    @Published private(set) var serviceStatus: SMAppService.Status = .notRegistered
    @Published var error: String?

    private var reading = false

    func refresh() {
        config = SleepConfigStore.load()
        serviceStatus = service.status
        // pmset is a subprocess: read it off the main thread so the popover and menu never wait on it.
        guard !reading else { return }
        reading = true
        Task {
            let disabled = await Task.detached(priority: .userInitiated) { PowerSettings.isSleepDisabled() }.value
            reading = false
            if disabled != sleepDisabled { sleepDisabled = disabled }
        }
    }

    func registerServiceIfNeeded() {
        if service.status == .notRegistered { try? service.register() }
    }

    var desiredAwake: Bool { SleepPolicy.shouldKeepAwake(config, at: Date()) }

    var manualActive: Bool { config.manual.map { $0.isActive(at: Date()) } ?? false }

    var statusLine: String {
        guard let sleepDisabled else { return "Не удалось прочитать настройки сна" }
        let now = Date()
        var line = sleepDisabled ? "Не засыпает" : "Обычный режим сна"
        if let until = currentUntil(at: now) { line += " до \(Self.format(until, now: now))" }
        let applied = SleepPolicy.shouldKeepAwake(config, at: now, leadMinutes: SleepPolicy.wakeLeadMinutes)
        if serviceStatus == .enabled, sleepDisabled != applied { line += " · применяю…" }
        return line
    }

    /// When the current state is scheduled to change by itself.
    private func currentUntil(at now: Date) -> Date? {
        if let manual = config.manual, manual.isActive(at: now) { return manual.until }
        return SleepPolicy.nextBoundary(config.schedule, after: now)
    }

    private static func format(_ date: Date, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm" : "d MMM HH:mm"
        return formatter.string(from: date)
    }

    // MARK: Changes

    func setAwake(_ keepAwake: Bool) {
        update { config, now in
            if config.schedule.enabled, keepAwake == SleepPolicy.isInsideWindow(config.schedule, at: now) {
                config.manual = nil // The schedule already wants this state.
            } else {
                config.manual = SleepPolicy.manualOverride(keepAwake: keepAwake, config: config, at: now)
            }
        }
    }

    func keepAwake(minutes: Int) {
        update { config, now in
            config.manual = SleepOverride(keepAwake: true, until: now.addingTimeInterval(TimeInterval(minutes * 60)))
        }
    }

    func clearManual() { update { config, _ in config.manual = nil } }

    func setSchedule(_ schedule: SleepSchedule) {
        update { config, _ in
            config.schedule = schedule
            config.manual = nil
        }
    }

    private func update(_ change: (inout SleepConfig, Date) -> Void) {
        let now = Date()
        var updated = SleepConfigStore.load()
        change(&updated, now)
        updated = SleepPolicy.normalized(updated, at: now)
        do {
            try SleepConfigStore.save(updated)
            config = updated
            error = nil
        } catch {
            self.error = "Не удалось сохранить настройки сна: \(error.localizedDescription)"
        }
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refresh() }
    }

    func installService() {
        do { try service.register() } catch {
            self.error = "Не удалось включить службу сна: \(error.localizedDescription)"
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        refresh()
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

private struct SleepView: View {
    @ObservedObject var model: SleepModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: model.sleepDisabled == true ? "cup.and.saucer.fill" : "moon.zzz")
                    .font(.system(size: 22))
                    .frame(width: 40, height: 40)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                Text(model.statusLine).font(.system(size: 13, weight: .medium))
                Spacer(minLength: 0)
            }

            if model.serviceStatus != .enabled {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Служба сна не включена — переключатели сохраняются, но не применяются.")
                    Button(model.serviceStatus == .requiresApproval ? "Разрешить в Объектах входа…" : "Включить службу…") {
                        model.serviceStatus == .requiresApproval ? model.openLoginItems() : model.installService()
                    }
                }
                .font(.caption)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            Toggle("Не засыпать с закрытой крышкой", isOn: Binding(get: { model.desiredAwake }, set: model.setAwake))
                .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 6) {
                Text("Не засыпать на").font(.caption).foregroundStyle(.secondary)
                HStack {
                    ForEach([30, 60, 120, 240], id: \.self) { minutes in
                        Button(minutes < 60 ? "\(minutes) мин" : "\(minutes / 60) ч") { model.keepAwake(minutes: minutes) }
                    }
                    Spacer(minLength: 0)
                }
                if model.manualActive, model.config.schedule.enabled || model.config.manual?.until != nil {
                    Button(model.config.schedule.enabled ? "Вернуться к расписанию" : "Отменить таймер") { model.clearManual() }
                        .buttonStyle(.link)
                }
            }

            Divider()

            ScheduleEditor(schedule: model.config.schedule, save: model.setSchedule)
        }
        .padding(16)
        .frame(width: 340)
    }
}

/// Edits a local copy so dragging a time picker does not rewrite the config on every step.
private struct ScheduleEditor: View {
    let schedule: SleepSchedule
    let save: (SleepSchedule) -> Void
    @State private var enabled = false
    @State private var from = Date()
    @State private var to = Date()
    @State private var weekdays = SleepSchedule.everyDay

    /// Monday first, as on a Russian calendar; values are `Calendar` weekdays.
    private static let days: [(weekday: Int, label: String)] = [
        (2, "Пн"), (3, "Вт"), (4, "Ср"), (5, "Чт"), (6, "Пт"), (7, "Сб"), (1, "Вс"),
    ]

    private var edited: SleepSchedule {
        SleepSchedule(enabled: enabled, awakeFrom: Self.clock(from), awakeTo: Self.clock(to), weekdays: weekdays)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Не засыпать по расписанию", isOn: $enabled).toggleStyle(.switch)
            HStack(spacing: 8) {
                Text("с")
                DatePicker("", selection: $from, displayedComponents: .hourAndMinute).labelsHidden()
                Text("до")
                DatePicker("", selection: $to, displayedComponents: .hourAndMinute).labelsHidden()
                Spacer(minLength: 0)
            }
            .disabled(!enabled)
            HStack(spacing: 4) {
                ForEach(Self.days, id: \.weekday) { day in
                    Toggle(day.label, isOn: Binding(
                        get: { weekdays.contains(day.weekday) },
                        set: { on in if on { weekdays.insert(day.weekday) } else { weekdays.remove(day.weekday) } }))
                        .toggleStyle(.button)
                }
                Spacer(minLength: 0)
                Menu("Дни") {
                    Button("Каждый день") { weekdays = SleepSchedule.everyDay }
                    Button("Будни") { weekdays = SleepSchedule.workdays }
                    Button("Выходные") { weekdays = [1, 7] }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .controlSize(.small)
            .disabled(!enabled)
            if enabled, weekdays.isEmpty {
                Text("Не выбран ни один день — расписание не сработает.").font(.caption).foregroundStyle(.orange)
            }
            if edited != schedule {
                HStack {
                    Spacer()
                    Button("Отменить") { load(schedule) }
                    Button("Сохранить") { save(edited) }.keyboardShortcut(.defaultAction)
                }
            }
            Text("Вне окна и в невыбранные дни Mac спит как обычно и сам просыпается к началу окна. Ночное окно относится к дню, в который начинается. Время — по часам этого Mac.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { load(schedule) }
        .onChange(of: schedule) { _, newValue in load(newValue) }
    }

    private func load(_ schedule: SleepSchedule) {
        enabled = schedule.enabled
        from = Self.date(schedule.awakeFrom)
        to = Self.date(schedule.awakeTo)
        weekdays = schedule.weekdays
    }

    private static func date(_ time: ClockTime) -> Date {
        Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: Date()) ?? Date()
    }

    private static func clock(_ date: Date) -> ClockTime {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return ClockTime(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
    }
}

private struct SleepSettings: View {
    @ObservedObject var model: SleepModel

    var body: some View {
        LabeledContent("Служба сна") {
            switch model.serviceStatus {
            case .enabled:
                Text("Включена").foregroundStyle(.secondary)
            case .requiresApproval:
                Button("Разрешить в Объектах входа…") { model.openLoginItems() }
            default:
                Button("Включить…") { model.installService() }
            }
        }
        Text("Фоновая служба с правами администратора: переключает режим сна через pmset и будит Mac по расписанию. Нужна и для ручного переключателя, и для таймера, и для расписания.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let error = model.error {
            Text(error).font(.caption).foregroundStyle(.red)
        }
    }
}
