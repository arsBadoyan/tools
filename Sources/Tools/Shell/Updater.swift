import AppKit
import Combine
import os
import Security
import SwiftUI

/// Numeric dotted version: "v1.10.0" > "1.9". Anything else is not a version.
struct AppVersion: Comparable, CustomStringConvertible {
    let parts: [Int]

    init?(_ text: String) {
        let fields = (text.hasPrefix("v") ? String(text.dropFirst()) : text)
            .split(separator: ".", omittingEmptySubsequences: false)
        let numbers = fields.compactMap { field in
            field.allSatisfy { $0.isASCII && $0.isNumber } ? Int(field) : nil
        }
        guard !numbers.isEmpty, numbers.count == fields.count else { return nil }
        parts = numbers
    }

    var description: String { parts.map(String.init).joined(separator: ".") }

    static func == (lhs: Self, rhs: Self) -> Bool { !(lhs < rhs) && !(rhs < lhs) }
    static func < (lhs: Self, rhs: Self) -> Bool {
        for index in 0..<max(lhs.parts.count, rhs.parts.count) {
            let left = index < lhs.parts.count ? lhs.parts[index] : 0
            let right = index < rhs.parts.count ? rhs.parts[index] : 0
            if left != right { return left < right }
        }
        return false
    }
}

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Updates Tools from the GitHub releases that release.sh publishes.
/// The bundle contains a root helper, so a download is installed only when it is signed
/// by the same team as the running app and really carries the announced version.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    enum State: Equatable {
        case idle, checking, upToDate
        case downloading(String), ready(String), failed(String)
    }

    private struct Staged {
        let version: AppVersion
        let app: URL
        let directory: URL
    }

    nonisolated private static let repository = "arsBadoyan/tools"
    nonisolated private static let logger = Logger(subsystem: "app.local.Tools", category: "update")
    private static let automaticKey = "updateAutomatically"
    private static let checkInterval: TimeInterval = 6 * 60 * 60
    /// An automatic restart waits until nobody has touched the Mac for this long.
    private static let idleInterval: TimeInterval = 60

    @Published private(set) var state = State.idle
    @Published var automatic: Bool {
        didSet {
            UserDefaults.standard.set(automatic, forKey: Self.automaticKey)
            if automatic { lastCheck = .distantPast }
        }
    }

    let currentVersion = AppVersion(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
    private var staged: Staged?
    private var lastCheck = Date.distantPast
    private var timer: Timer?

    private init() {
        automatic = UserDefaults.standard.object(forKey: Self.automaticKey) as? Bool ?? true
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private var busy: Bool {
        switch state {
        case .checking, .downloading: return true
        default: return false
        }
    }

    private func tick() {
        guard automatic, !busy else { return }
        if Date().timeIntervalSince(lastCheck) >= Self.checkInterval {
            Task { await check() }
        } else if staged != nil, isIdle {
            installAndRelaunch()
        }
    }

    private var isIdle: Bool {
        let anyInput = CGEventType(rawValue: ~0)!
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        // The menu bar icon lives in a window of its own; any other visible window is in use.
        let windowOpen = NSApp.windows.contains { $0.isVisible && $0.className != "NSStatusBarWindow" }
        return idle >= Self.idleInterval && !windowOpen
    }

    // MARK: Steps

    func check() async {
        guard !busy else { return }
        lastCheck = Date()
        state = .checking
        do {
            guard let currentVersion else { throw UpdateError("неизвестна текущая версия") }
            let latest = try await Self.latestVersion()
            if let staged, staged.version >= latest {
                state = .ready(staged.version.description)
                return
            }
            guard latest > currentVersion else {
                state = .upToDate
                return
            }
            state = .downloading(latest.description)
            let fresh = try await Self.download(latest)
            discardStaged()
            staged = fresh
            state = .ready(latest.description)
            Self.logger.log("update \(latest.description, privacy: .public) is ready")
        } catch {
            Self.logger.error("update check failed: \(error.localizedDescription, privacy: .public)")
            state = .failed(error.localizedDescription)
        }
    }

    func installAndRelaunch() {
        guard let staged else { return }
        let target = Bundle.main.bundleURL
        do {
            try Self.verify(staged.app, version: staged.version)
            // Swaps whole bundles, so the running executables are never written in place.
            // The sleep helper notices the new file and restarts itself.
            _ = try FileManager.default.replaceItemAt(target, withItemAt: staged.app)
            Self.logger.log("installed \(staged.version.description, privacy: .public), relaunching")
            discardStaged()
            let relaunch = Process()
            relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
            relaunch.arguments = ["-c", "while /bin/kill -0 \"$0\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$1\"",
                                  String(ProcessInfo.processInfo.processIdentifier), target.path]
            try relaunch.run()
            NSApp.terminate(nil)
        } catch {
            Self.logger.error("install failed: \(error.localizedDescription, privacy: .public)")
            discardStaged()
            state = .failed(error.localizedDescription)
        }
    }

    private func discardStaged() {
        if let staged { try? FileManager.default.removeItem(at: staged.directory) }
        staged = nil
    }

    nonisolated private static func latestVersion() async throws -> AppVersion {
        struct Release: Decodable { let tag_name: String }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        try requireOK(response)
        guard let version = AppVersion(try JSONDecoder().decode(Release.self, from: data).tag_name) else {
            throw UpdateError("непонятный номер версии в релизе")
        }
        return version
    }

    nonisolated private static func download(_ version: AppVersion) async throws -> Staged {
        let url = URL(string: "https://github.com/\(repository)/releases/download/v\(version)/Tools.zip")!
        let (zip, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: zip) }
        try requireOK(response)
        // A folder on the same volume as the app, so the final swap is a rename.
        let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: Bundle.main.bundleURL, create: true)
        do {
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", zip.path, directory.path]
            try unzip.run()
            unzip.waitUntilExit()
            guard unzip.terminationStatus == 0 else { throw UpdateError("архив не распаковался") }
            let app = directory.appendingPathComponent("Tools.app")
            try verify(app, version: version)
            return Staged(version: version, app: app, directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    nonisolated private static func requireOK(_ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateError("GitHub ответил кодом \(status)") }
    }

    // MARK: Trust

    nonisolated private static func verify(_ app: URL, version: AppVersion) throws {
        guard let team = ownTeam() else { throw UpdateError("эта сборка Tools не подписана, обновить её нельзя") }
        try verifySignature(of: app, team: team)
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let text = plist?["CFBundleShortVersionString"] as? String, AppVersion(text) == version else {
            throw UpdateError("версия в архиве не совпадает с релизом")
        }
    }

    nonisolated static func verifySignature(of app: URL, team: String) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let text = "identifier \"app.local.Tools\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw UpdateError("подпись обновления не прошла проверку")
        }
    }

    nonisolated private static func ownTeam() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }
}

struct UpdateSettings: View {
    @ObservedObject var updater: Updater

    private var status: String {
        switch updater.state {
        case .idle: return ""
        case .checking: return "Проверяю…"
        case .upToDate: return "Последняя версия"
        case .downloading(let version): return "Скачиваю \(version)…"
        case .ready(let version): return "Готова версия \(version)"
        case .failed(let reason): return "Не удалось: \(reason)"
        }
    }

    var body: some View {
        Toggle("Обновлять автоматически", isOn: $updater.automatic)
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tools \(updater.currentVersion?.description ?? "—")")
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if case .ready = updater.state {
                Button("Обновить и перезапустить") { updater.installAndRelaunch() }
            } else {
                Button("Проверить обновления") { Task { await updater.check() } }
                    .disabled(updater.state == .checking || status.hasPrefix("Скачиваю"))
            }
        }
        Text("Проверяет релизы на GitHub каждые 6 часов и ставит новую версию, когда за Mac никто не работает.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
