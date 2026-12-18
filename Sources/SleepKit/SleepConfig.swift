import Foundation

/// Time of day in the Mac's current time zone, minute precision.
public struct ClockTime: Codable, Equatable, Hashable, Sendable {
    public var hour: Int
    public var minute: Int

    public init(hour: Int, minute: Int) {
        self.hour = min(max(hour, 0), 23)
        self.minute = min(max(minute, 0), 59)
    }

    /// Decoding goes through `init(hour:minute:)` so a hand-edited config cannot carry an out-of-range time.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(hour: try container.decode(Int.self, forKey: .hour),
                  minute: try container.decode(Int.self, forKey: .minute))
    }

    public var minuteOfDay: Int { hour * 60 + minute }
    public var label: String { String(format: "%02d:%02d", hour, minute) }

    /// One minute earlier, wrapping past midnight.
    public var minuteBefore: ClockTime {
        let total = (minuteOfDay + 24 * 60 - 1) % (24 * 60)
        return ClockTime(hour: total / 60, minute: total % 60)
    }
}

/// Window in which the Mac must stay awake even with the lid closed, on the chosen days.
/// Outside the window it sleeps as usual. `from > to` means the window crosses midnight;
/// such a window belongs to the day it starts on (Fri 22:00–06:00 runs into Saturday morning).
public struct SleepSchedule: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var awakeFrom: ClockTime
    public var awakeTo: ClockTime
    /// Days the window starts on, as `Calendar` weekdays: 1 = Sunday … 7 = Saturday.
    public var weekdays: Set<Int>

    public static let everyDay: Set<Int> = Set(1...7)
    public static let workdays: Set<Int> = Set(2...6)

    public init(enabled: Bool = false,
                awakeFrom: ClockTime = ClockTime(hour: 9, minute: 0),
                awakeTo: ClockTime = ClockTime(hour: 21, minute: 0),
                weekdays: Set<Int> = SleepSchedule.everyDay) {
        self.enabled = enabled
        self.awakeFrom = awakeFrom
        self.awakeTo = awakeTo
        self.weekdays = weekdays.filter { (1...7).contains($0) }
    }

    /// Configs written before `weekdays` existed mean every day.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: try container.decode(Bool.self, forKey: .enabled),
                  awakeFrom: try container.decode(ClockTime.self, forKey: .awakeFrom),
                  awakeTo: try container.decode(ClockTime.self, forKey: .awakeTo),
                  weekdays: try container.decodeIfPresent(Set<Int>.self, forKey: .weekdays) ?? SleepSchedule.everyDay)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(awakeFrom, forKey: .awakeFrom)
        try container.encode(awakeTo, forKey: .awakeTo)
        try container.encode(weekdays.sorted(), forKey: .weekdays)
    }

    private enum CodingKeys: String, CodingKey { case enabled, awakeFrom, awakeTo, weekdays }
}

/// A manual choice that wins over the schedule until `until`; `nil` means until changed again.
public struct SleepOverride: Codable, Equatable, Sendable {
    public var keepAwake: Bool
    public var until: Date?

    public init(keepAwake: Bool, until: Date?) {
        self.keepAwake = keepAwake
        self.until = until
    }

    public func isActive(at now: Date) -> Bool { until.map { now < $0 } ?? true }
}

public struct SleepConfig: Codable, Equatable, Sendable {
    public var schedule: SleepSchedule
    public var manual: SleepOverride?

    public init(schedule: SleepSchedule = SleepSchedule(), manual: SleepOverride? = nil) {
        self.schedule = schedule
        self.manual = manual
    }
}

/// The config lives in a shared folder so the root helper can read it without any
/// knowledge of the user's home, and launchd-independent file watching stays simple.
public enum SleepConfigStore {
    public static let directory = URL(fileURLWithPath: "/Users/Shared/Tools", isDirectory: true)
    public static let url = directory.appendingPathComponent("sleep.json")

    public static func load(from url: URL = url) -> SleepConfig {
        guard isProtected(url), let data = try? Data(contentsOf: url),
              let config = try? decoder.decode(SleepConfig.self, from: data) else { return SleepConfig() }
        return config
    }

    public static func save(_ config: SleepConfig, to url: URL = url) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }

    /// The root helper acts on this file, so it is ignored when the file or its folder is writable
    /// by anyone but the owner, or when either is a symlink. Settings then fall back to normal sleep.
    static func isProtected(_ url: URL) -> Bool {
        [url.deletingLastPathComponent().path, url.path].allSatisfy { path in
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            return (info.st_mode & S_IFMT) != S_IFLNK && (info.st_mode & (S_IWGRP | S_IWOTH)) == 0
        }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
