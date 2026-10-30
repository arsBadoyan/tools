import Foundation

/// Time of day in the Mac's current time zone, minute precision.
public struct ClockTime: Codable, Equatable, Hashable, Sendable {
    public var hour: Int
    public var minute: Int

    public init(hour: Int, minute: Int) {
        self.hour = min(max(hour, 0), 23)
        self.minute = min(max(minute, 0), 59)
    }

    public var minuteOfDay: Int { hour * 60 + minute }
    public var label: String { String(format: "%02d:%02d", hour, minute) }

    /// One minute earlier, wrapping past midnight.
    public var minuteBefore: ClockTime {
        let total = (minuteOfDay + 24 * 60 - 1) % (24 * 60)
        return ClockTime(hour: total / 60, minute: total % 60)
    }
}

/// Daily window in which the Mac must stay awake even with the lid closed.
/// Outside the window it sleeps as usual. `from > to` means the window crosses midnight.
public struct SleepSchedule: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var awakeFrom: ClockTime
    public var awakeTo: ClockTime

    public init(enabled: Bool = false,
                awakeFrom: ClockTime = ClockTime(hour: 9, minute: 0),
                awakeTo: ClockTime = ClockTime(hour: 21, minute: 0)) {
        self.enabled = enabled
        self.awakeFrom = awakeFrom
        self.awakeTo = awakeTo
    }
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
        guard let data = try? Data(contentsOf: url),
              let config = try? decoder.decode(SleepConfig.self, from: data) else { return SleepConfig() }
        return config
    }

    public static func save(_ config: SleepConfig, to url: URL = url) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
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
