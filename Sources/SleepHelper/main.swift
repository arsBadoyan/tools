import Foundation
import IOKit
import IOKit.pwr_mgt
import os
import SleepKit

/// Root helper registered by Tools.app through SMAppService. launchd keeps it running.
/// It is the only part that changes power settings: the app just writes the config.
enum Helper {
    static let logger = Logger(subsystem: "app.local.Tools.SleepHelper", category: "reconcile")
    /// Remembers which repeating wake event this helper set, so it never cancels events it did not create.
    static let stateURL = URL(fileURLWithPath: "/Library/Application Support/Tools/sleep-helper-wake")
    /// launchd starts a BundleProgram with a relative argv[0], so ask the kernel for the absolute path.
    static let executablePath: String = {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else {
            return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
        }
        return String(cString: buffer)
    }()
    static let executableDate = modificationDate(of: executablePath)

    static var rootPort: io_connect_t = 0
    static var directoryWatch: DispatchSourceFileSystemObject?

    static func reconcile(_ reason: String) {
        // A long-running process caches the time zone; the schedule follows the Mac's current one.
        NSTimeZone.resetSystemTimeZone()
        let now = Date()
        let config = SleepConfigStore.load()
        let keepAwake = SleepPolicy.shouldKeepAwake(config, at: now, leadMinutes: SleepPolicy.wakeLeadMinutes)
        let wasDisabled = PowerSettings.isSleepDisabled()
        if wasDisabled != keepAwake {
            let result = PowerSettings.run(["-a", "disablesleep", keepAwake ? "1" : "0"])
            logger.log("\(reason, privacy: .public): disablesleep \(keepAwake ? 1 : 0) → status \(result.status)")
            if wasDisabled == true, !keepAwake, result.status == 0 { sleepIfLidClosed() }
        }
        let schedule = config.schedule
        applyWakeEvent(schedule.enabled ? SleepPolicy.wakeDays(schedule).map { "\($0) \(schedule.awakeFrom.minuteBefore.label)" } : nil)
    }

    /// Clearing `disablesleep` with the lid already closed does not sleep the Mac by itself:
    /// the lid is only checked when it closes. Sleep now, but only when the system reports that
    /// a closed lid causes sleep, so clamshell mode with an external display is left alone.
    static func sleepIfLidClosed() {
        guard rootDomainFlag("AppleClamshellState"), rootDomainFlag("AppleClamshellCausesSleep") else { return }
        let result = PowerSettings.run(["sleepnow"])
        logger.log("lid closed after window: sleepnow → status \(result.status)")
    }

    static func rootDomainFlag(_ key: String) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) ?? false
    }

    /// Wakes the Mac one minute before the awake window starts. `wanted` is "DAYS HH:MM", e.g. "MTWRF 08:59".
    static func applyWakeEvent(_ wanted: String?) {
        let applied = (try? String(contentsOf: stateURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard wanted != applied else { return }
        if let wanted {
            let parts = wanted.split(separator: " ").map(String.init)
            guard parts.count == 2 else { return }
            let result = PowerSettings.run(["repeat", "wake", parts[0], "\(parts[1]):00"])
            logger.log("repeat wake \(wanted, privacy: .public) → status \(result.status)")
            guard result.status == 0 else { return }
            try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? wanted.write(to: stateURL, atomically: true, encoding: .utf8)
        } else if applied != nil {
            let result = PowerSettings.run(["repeat", "cancel"])
            logger.log("repeat cancel → status \(result.status)")
            try? FileManager.default.removeItem(at: stateURL)
        }
    }

    /// Reacts to the app saving the config. The file is replaced atomically, so the folder is watched.
    static func watchConfigFolder() {
        guard directoryWatch == nil else { return }
        let descriptor = open(SleepConfigStore.directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return } // Folder appears after the first save; the timer retries.
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                               eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler {
            if source.data.contains(.delete) || source.data.contains(.rename) {
                source.cancel()
                directoryWatch = nil
            }
            reconcile("config")
        }
        source.setCancelHandler { close(descriptor) }
        directoryWatch = source
        source.resume()
    }

    /// After build.sh replaces the app, exit so launchd restarts the new binary.
    static func exitIfReplaced() {
        if modificationDate(of: executablePath) != executableDate {
            logger.log("helper binary replaced, restarting")
            exit(0)
        }
    }

    static func modificationDate(of path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    // iokit_common_msg(x) = 0xE0000000 | x; the C macros do not import into Swift.
    static let canSystemSleep: UInt32 = 0xE000_0270
    static let systemWillSleep: UInt32 = 0xE000_0280
    static let systemHasPoweredOn: UInt32 = 0xE000_0300

    static func observePower() {
        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = 0
        rootPort = IORegisterForSystemPower(nil, &notifyPort, { _, _, messageType, argument in
            switch messageType {
            case Helper.canSystemSleep, Helper.systemWillSleep:
                IOAllowPowerChange(Helper.rootPort, Int(bitPattern: argument))
            case Helper.systemHasPoweredOn:
                // Runs right after a scheduled wake, before a closed lid sends the Mac back to sleep.
                Helper.reconcile("wake")
            default:
                break
            }
        }, &notifier)
        if rootPort != 0, let notifyPort {
            IONotificationPortSetDispatchQueue(notifyPort, .main)
        } else {
            logger.error("IORegisterForSystemPower failed")
        }
    }
}

guard getuid() == 0 else {
    FileHandle.standardError.write(Data("SleepHelper must run as root via launchd.\n".utf8))
    exit(1)
}

Helper.observePower()
Helper.watchConfigFolder()
Helper.reconcile("start")

let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(2))
timer.setEventHandler {
    Helper.exitIfReplaced()
    Helper.watchConfigFolder()
    Helper.reconcile("tick")
}
timer.resume()

dispatchMain()
