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
        if schedule.awakeFrom == schedule.awakeTo { return true }
        let from = (schedule.awakeFrom.minuteOfDay - leadMinutes % day + day) % day
        let to = schedule.awakeTo.minuteOfDay
        if from == to { return true }
        if from < to { return minute >= from && minute < to }
        return minute >= from || minute < to
    }

    /// The next moment the schedule flips between awake and asleep, or nil without a schedule.
    public static func nextBoundary(_ schedule: SleepSchedule, after now: Date, calendar: Calendar = .current) -> Date? {
        guard schedule.enabled, schedule.awakeFrom != schedule.awakeTo else { return nil }
        return [schedule.awakeFrom, schedule.awakeTo]
            .compactMap { time in
                calendar.nextDate(after: now, matching: DateComponents(hour: time.hour, minute: time.minute, second: 0),
                                  matchingPolicy: .nextTime)
            }
            .min()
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
