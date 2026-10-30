import AppKit
import ServiceManagement
import SwiftUI

struct RootView: View {
    @ObservedObject var state: ShellState
    let modules: [ToolModule]
    let open: (String?) -> Void
    let openSettings: () -> Void

    var body: some View {
        if let page = state.page, let module = modules.first(where: { $0.id == page }) {
            VStack(spacing: 0) {
                ZStack {
                    Label(module.title, systemImage: module.symbol).font(.headline)
                    HStack {
                        Button { open(nil) } label: { Label("Tools", systemImage: "chevron.left") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                        Spacer()
                        settingsButton
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
                module.makePage()
            }
        } else {
            HomeView(modules: modules, open: open, settingsButton: AnyView(settingsButton))
        }
    }

    private var settingsButton: some View {
        Button(action: openSettings) { Image(systemName: "gearshape") }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("Настройки Tools")
    }
}

private struct HomeView: View {
    let modules: [ToolModule]
    let open: (String?) -> Void
    let settingsButton: AnyView

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Tools").font(.headline)
                Spacer()
                settingsButton
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(modules.indices, id: \.self) { index in
                    Tile(module: modules[index]) { open(modules[index].id) }
                }
            }
        }
        .padding(14)
        .frame(width: 320)
    }
}

private struct Tile: View {
    let module: ToolModule
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: module.symbol)
                    .font(.system(size: 22, weight: .medium))
                    .frame(width: 48, height: 48)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(Color.accentColor)
                Text(module.title).font(.system(size: 13, weight: .semibold))
                module.makeTileStatus()
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 128)
            .padding(8)
            .background(Color.primary.opacity(hovered ? 0.09 : 0.05), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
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
        .frame(width: 460, height: 520)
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
