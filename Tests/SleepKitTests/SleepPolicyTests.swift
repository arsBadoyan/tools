import XCTest
@testable import SleepKit

final class SleepPolicyTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Yerevan")!
        return calendar
    }()

    private func at(_ hour: Int, _ minute: Int = 0, day: Int = 30) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute))!
    }

    private let day = SleepSchedule(enabled: true, awakeFrom: ClockTime(hour: 9, minute: 0), awakeTo: ClockTime(hour: 21, minute: 0))
    private let night = SleepSchedule(enabled: true, awakeFrom: ClockTime(hour: 22, minute: 0), awakeTo: ClockTime(hour: 6, minute: 0))

    func testDayWindow() {
        XCTAssertFalse(SleepPolicy.isInsideWindow(day, at: at(8, 59), calendar: calendar))
        XCTAssertTrue(SleepPolicy.isInsideWindow(day, at: at(9), calendar: calendar))
        XCTAssertTrue(SleepPolicy.isInsideWindow(day, at: at(20, 59), calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(day, at: at(21), calendar: calendar))
    }

    func testWindowAcrossMidnight() {
        XCTAssertTrue(SleepPolicy.isInsideWindow(night, at: at(23), calendar: calendar))
        XCTAssertTrue(SleepPolicy.isInsideWindow(night, at: at(5, 59), calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(night, at: at(6), calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(night, at: at(21, 59), calendar: calendar))
    }

    func testLeadOpensWindowAtScheduledWake() {
        XCTAssertTrue(SleepPolicy.isInsideWindow(day, at: at(8, 59), leadMinutes: 1, calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(day, at: at(8, 58), leadMinutes: 1, calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(day, at: at(21), leadMinutes: 1, calendar: calendar))
        let midnight = SleepSchedule(enabled: true, awakeFrom: ClockTime(hour: 0, minute: 0), awakeTo: ClockTime(hour: 6, minute: 0))
        XCTAssertTrue(SleepPolicy.isInsideWindow(midnight, at: at(23, 59), leadMinutes: 1, calendar: calendar))
        let always = SleepSchedule(enabled: true, awakeFrom: ClockTime(hour: 9, minute: 0), awakeTo: ClockTime(hour: 9, minute: 0))
        XCTAssertTrue(SleepPolicy.isInsideWindow(always, at: at(15), leadMinutes: 1, calendar: calendar))
        let manualSleep = SleepConfig(schedule: day, manual: SleepOverride(keepAwake: false, until: at(9)))
        XCTAssertFalse(SleepPolicy.shouldKeepAwake(manualSleep, at: at(8, 59), leadMinutes: 1, calendar: calendar))
    }

    private func days(_ count: Int, after date: Date) -> Date {
        calendar.date(byAdding: .day, value: count, to: date)!
    }

    // 2026-10-30 is a Friday.
    func testWorkdaysOnly() {
        var workdays = day
        workdays.weekdays = SleepSchedule.workdays
        XCTAssertTrue(SleepPolicy.isInsideWindow(workdays, at: at(12), calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(workdays, at: at(12, day: 31), calendar: calendar))
        // Friday evening: next flip is Monday morning, not Saturday.
        XCTAssertEqual(SleepPolicy.nextBoundary(workdays, after: at(22), calendar: calendar), days(3, after: at(9)))
        XCTAssertEqual(SleepPolicy.wakeDays(workdays), "MTWRF")
    }

    func testNightWindowBelongsToItsStartDay() {
        var friday = night
        friday.weekdays = [6]
        XCTAssertTrue(SleepPolicy.isInsideWindow(friday, at: at(23), calendar: calendar))
        XCTAssertTrue(SleepPolicy.isInsideWindow(friday, at: at(5, day: 31), calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(friday, at: at(23, day: 31), calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(friday, at: at(5), calendar: calendar))
    }

    func testMidnightStartWakesTheDayBefore() {
        var monday = SleepSchedule(enabled: true, awakeFrom: ClockTime(hour: 0, minute: 0), awakeTo: ClockTime(hour: 6, minute: 0))
        monday.weekdays = [2]
        XCTAssertEqual(SleepPolicy.wakeDays(monday), "U")
        // Sunday 2026-11-01 23:59 is inside thanks to the lead; Friday 23:59 is not.
        XCTAssertTrue(SleepPolicy.isInsideWindow(monday, at: days(2, after: at(23, 59)), leadMinutes: 1, calendar: calendar))
        XCTAssertFalse(SleepPolicy.isInsideWindow(monday, at: at(23, 59), leadMinutes: 1, calendar: calendar))
    }

    func testNoDaysNeverWakes() {
        var none = day
        none.weekdays = []
        XCTAssertFalse(SleepPolicy.isInsideWindow(none, at: at(12), calendar: calendar))
        XCTAssertNil(SleepPolicy.nextBoundary(none, after: at(12), calendar: calendar))
        XCTAssertNil(SleepPolicy.wakeDays(none))
    }

    func testAlwaysAwakeHasNoBoundary() {
        let always = SleepSchedule(enabled: true, awakeFrom: ClockTime(hour: 9, minute: 0), awakeTo: ClockTime(hour: 9, minute: 0))
        XCTAssertNil(SleepPolicy.nextBoundary(always, after: at(12), calendar: calendar))
    }

    func testOldConfigWithoutWeekdaysMeansEveryDay() throws {
        let json = #"{"enabled": true, "awakeFrom": {"hour": 9, "minute": 0}, "awakeTo": {"hour": 21, "minute": 0}}"#
        let schedule = try JSONDecoder().decode(SleepSchedule.self, from: Data(json.utf8))
        XCTAssertEqual(schedule, day)
    }

    func testDisabledScheduleSleepsNormally() {
        var schedule = day
        schedule.enabled = false
        XCTAssertFalse(SleepPolicy.shouldKeepAwake(SleepConfig(schedule: schedule), at: at(12), calendar: calendar))
        XCTAssertNil(SleepPolicy.nextBoundary(schedule, after: at(12), calendar: calendar))
    }

    func testOverrideWinsUntilItExpires() {
        let config = SleepConfig(schedule: day, manual: SleepOverride(keepAwake: true, until: at(23)))
        XCTAssertTrue(SleepPolicy.shouldKeepAwake(config, at: at(22), calendar: calendar))
        XCTAssertFalse(SleepPolicy.shouldKeepAwake(config, at: at(23), calendar: calendar))
    }

    func testIndefiniteOverrideWithoutSchedule() {
        let config = SleepConfig(manual: SleepOverride(keepAwake: true, until: nil))
        XCTAssertTrue(SleepPolicy.shouldKeepAwake(config, at: at(3), calendar: calendar))
    }

    func testManualToggleLastsUntilNextBoundary() {
        let config = SleepConfig(schedule: day)
        let manual = SleepPolicy.manualOverride(keepAwake: false, config: config, at: at(12), calendar: calendar)
        XCTAssertEqual(manual.until, at(21))
        let evening = SleepPolicy.manualOverride(keepAwake: true, config: config, at: at(22), calendar: calendar)
        XCTAssertEqual(evening.until, at(9, day: 31))
    }

    func testNormalizedDropsExpiredAndPointlessOverrides() {
        let expired = SleepConfig(schedule: day, manual: SleepOverride(keepAwake: true, until: at(10)))
        XCTAssertNil(SleepPolicy.normalized(expired, at: at(11)).manual)
        let pointless = SleepConfig(manual: SleepOverride(keepAwake: false, until: nil))
        XCTAssertNil(SleepPolicy.normalized(pointless, at: at(11)).manual)
    }

    func testMinuteBeforeWrapsMidnight() {
        XCTAssertEqual(ClockTime(hour: 9, minute: 0).minuteBefore.label, "08:59")
        XCTAssertEqual(ClockTime(hour: 0, minute: 0).minuteBefore.label, "23:59")
    }

    func testParseSleepDisabled() {
        let output = "System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n standby              1\n"
        XCTAssertEqual(PowerSettings.parseSleepDisabled(output), true)
        XCTAssertEqual(PowerSettings.parseSleepDisabled(" SleepDisabled  0\n"), false)
        XCTAssertNil(PowerSettings.parseSleepDisabled("Currently in use:\n sleep 1\n"))
    }

    func testConfigRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ToolsSleep-\(UUID())/sleep.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let config = SleepConfig(schedule: day, manual: SleepOverride(keepAwake: true, until: at(23)))
        try SleepConfigStore.save(config, to: url)
        XCTAssertEqual(SleepConfigStore.load(from: url), config)
    }

    func testOutOfRangeTimeIsClampedOnDecode() throws {
        let json = #"{"hour": 99, "minute": -5}"#
        let time = try JSONDecoder().decode(ClockTime.self, from: Data(json.utf8))
        XCTAssertEqual(time, ClockTime(hour: 23, minute: 0))
    }

    func testWritableConfigIsIgnored() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ToolsSleep-\(UUID())/sleep.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try SleepConfigStore.save(SleepConfig(schedule: day), to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
        XCTAssertEqual(SleepConfigStore.load(from: url), SleepConfig())
    }
}
