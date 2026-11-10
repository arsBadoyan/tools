import AppKit
import ServiceManagement
import SwiftUI

/// The panel always shows one module page. The first module is the home page;
/// the others are reached from the menu in the top right corner.
struct RootView: View {
    @ObservedObject var state: ShellState
    let modules: [ToolModule]
    let open: (String?) -> Void
    let openSettings: () -> Void

    private var current: ToolModule? {
        modules.first { $0.id == state.page } ?? modules.first
    }

    var body: some View {
        if let module = current {
            VStack(spacing: 0) {
                ZStack {
                    Label(module.title, systemImage: module.symbol).font(.headline)
                    HStack {
                        if let home = modules.first, home !== module {
                            Button { open(nil) } label: { Label(home.title, systemImage: "chevron.left") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                        }
                        Spacer()
                        toolsMenu(current: module)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
                module.makePage()
            }
        }
    }

    private func toolsMenu(current: ToolModule) -> some View {
        Menu {
            ForEach(modules.indices, id: \.self) { index in
                let module = modules[index]
                if module !== current {
                    Button { open(module.id) } label: { Label(module.title, systemImage: module.symbol) }
                }
            }
            Divider()
            Button("Настройки…", action: openSettings)
        } label: { Image(systemName: "square.grid.2x2") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Другие инструменты и настройки")
    }
}

struct SettingsView: View {
    let modules: [ToolModule]
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    var body: some View {
        Form {
            Section("Общие") {
                Toggle("Запускать Tools при входе", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
            }
            ForEach(modules.indices, id: \.self) { index in
                if let settings = modules[index].makeSettings() {
                    Section(modules[index].title) { settings }
                }
            }
            Section {
                HStack {
                    Text("Tools \(version)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Завершить Tools") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 600)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        loginError = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = "Не удалось изменить автозапуск: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}
