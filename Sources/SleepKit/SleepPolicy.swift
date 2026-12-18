import Foundation

/// Pure decision logic shared by the menu bar app and the root helper.
public enum SleepPolicy {
    /// Minutes before the window start at which the helper's repeating wake event fires.
    public static let wakeLeadMinutes = 1

    /// Whether sleep must be disabled right now.
    /// `leadMinutes` opens the window early: the helper uses it so the Mac, woken one minute
    /// before the window, does not fall back asleep with a closed lid before the window starts.
    public static func shouldKeepAwake(_ config: SleepConfig, at now: Date, leadMinutes: Int = 0,
                                       calendar: Calendar = .current) -> Bool {
        if let manual = config.manual, manual.isActive(at: now) { return manual.keepAwake }
        guard config.schedule.enabled else { return false }
        return isInsideWindow(config.schedule, at: now, leadMinutes: leadMinutes, calendar: calendar)
    }

    public static func isInsideWindow(_ schedule: SleepSchedule, at now: Date, leadMinutes: Int = 0,
                                      calendar: Calendar = .current) -> Bool {
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        let day = 24 * 60
        let from = schedule.awakeFrom.minuteOfDay
        // Equal ends mean a full day from `from`; with every day chosen that is always awake.
        let length = (schedule.awakeTo.minuteOfDay - from + day - 1) % day + 1
        let lead = leadMinutes % day
        // The window that started yesterday may still run; a lead may open tomorrow's before midnight.
        for offset in -1...1 {
            let start = offset * day + from - lead
            let end = offset * day + from + length
            guard minute >= start, minute < end,
                  let date = calendar.date(byAdding: .day, value: offset, to: now) else { continue }
            if schedule.weekdays.contains(calendar.component(.weekday, from: date)) { return true }
        }
        return false
    }

    /// The next moment the schedule flips between awake and asleep, or nil when it never does.
    public static func nextBoundary(_ schedule: SleepSchedule, after now: Date, calendar: Calendar = .current) -> Date? {
        guard schedule.enabled else { return nil }
        let current = isInsideWindow(schedule, at: now, calendar: calendar)
        let today = calendar.startOfDay(for: now)
        // The state only changes at a window start or end, so the first one with the other state is the flip.
        let candidates = (0...8).flatMap { offset -> [Date] in
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { return [] }
            return [schedule.awakeFrom, schedule.awakeTo].compactMap { time in
                calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: day)
            }
        }
        return candidates.filter { $0 > now }.sorted()
            .first { isInsideWindow(schedule, at: $0, calendar: calendar) != current }
    }

    /// `pmset repeat` days for a wake `leadMinutes` before each window: M T W R F S U, shifted
    /// one day back when the lead crosses midnight. Nil when no day is chosen.
    public static func wakeDays(_ schedule: SleepSchedule, leadMinutes: Int = wakeLeadMinutes) -> String? {
        let letters: [Int: Character] = [2: "M", 3: "T", 4: "W", 5: "R", 6: "F", 7: "S", 1: "U"]
        let shift = schedule.awakeFrom.minuteOfDay < leadMinutes ? 1 : 0
        let days = Set(schedule.weekdays.map { ($0 - 1 - shift + 7) % 7 + 1 })
        let result = String([2, 3, 4, 5, 6, 7, 1].filter(days.contains).compactMap { letters[$0] })
        return result.isEmpty ? nil : result
    }

    /// Manual toggle: keeps the choice until the schedule's next flip, or indefinitely without a schedule.
    public static func manualOverride(keepAwake: Bool, config: SleepConfig, at now: Date,
                                      calendar: Calendar = .current) -> SleepOverride {
        SleepOverride(keepAwake: keepAwake, until: nextBoundary(config.schedule, after: now, calendar: calendar))
    }

    /// Drops a manual choice that is no longer needed: expired, or equal to what the schedule says anyway
    /// with no schedule to fall back on.
    public static func normalized(_ config: SleepConfig, at now: Date) -> SleepConfig {
        var config = config
        if let manual = config.manual, !manual.isActive(at: now) { config.manual = nil }
        if let manual = config.manual, !config.schedule.enabled, !manual.keepAwake, manual.until == nil {
            config.manual = nil
        }
        return config
    }
}

/// Reading and parsing `pmset` output; no root needed for reads.
public enum PowerSettings {
    public static let pmset = "/usr/bin/pmset"

    public static func parseSleepDisabled(_ output: String) -> Bool? {
        for line in output.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.first == "SleepDisabled", let value = parts.last { return value == "1" }
        }
        return nil
    }

    public static func run(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pmset)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    public static func isSleepDisabled() -> Bool? { parseSleepDisabled(run(["-g"]).output) }
}
