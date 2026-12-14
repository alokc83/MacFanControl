import SwiftUI
import ServiceManagement

@main
struct MacFanControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var agent = Agent.shared
    @State private var curve = CurveStore.shared

    var body: some Scene {
        Window("MacFanControl", id: "main") {
            ContentView()
                .environment(agent)
                .environment(curve)
        }
        .defaultSize(width: 580, height: 760)

        MenuBarExtra {
            MenuContent().environment(agent).environment(curve)
        } label: {
            Image(systemName: "fan")
            if let f = agent.state.fans.first { Text("\(Int(f.actual))") }
        }

        Settings {
            SettingsView()
        }
    }
}

enum Prefs {
    static let keepOnQuit = "keepOnQuit"
    static let menuBarOnly = "menuBarOnly"

    @MainActor static func applyActivationPolicy() {
        let menuOnly = UserDefaults.standard.bool(forKey: menuBarOnly)
        NSApp.setActivationPolicy(menuOnly ? .accessory : .regular)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        Agent.shared.startReadOnly()
        Prefs.applyActivationPolicy()
        if UserDefaults.standard.bool(forKey: Prefs.menuBarOnly) {
            // Menu-bar-only mode starts with no window; it opens from the menu bar item.
            DispatchQueue.main.async {
                for w in NSApp.windows where w.identifier?.rawValue.hasPrefix("main") == true { w.close() }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @MainActor func applicationWillTerminate(_ notification: Notification) {
        // The agent also restores automatic control by itself when it sees EOF on its
        // command pipe, so a crash of this app is covered too.
        Agent.shared.stop(keep: AppDelegate.keepOnce || UserDefaults.standard.bool(forKey: Prefs.keepOnQuit))
    }

    @MainActor static var keepOnce = false
}

// MARK: - Menu bar

struct MenuContent: View {
    @Environment(Agent.self) var agent
    @Environment(CurveStore.self) var curve
    @Environment(\.openWindow) var openWindow
    @AppStorage(Prefs.keepOnQuit) private var keepOnQuit = false

    var body: some View {
        ForEach(agent.state.fans) { f in
            Text("\(f.name): \(Int(f.actual)) RPM · \(f.want.uppercased())")
        }
        if let s = agent.state.smoothed { Text(String(format: "Curve input %.1f°C", s)) }
        Divider()
        Section("Presets") {
            ForEach(Preset.allCases) { p in
                Button(p.title) { p.apply(agent: agent, curve: curve) }
                    .disabled(!agent.state.root)
            }
        }
        if !agent.state.root {
            Button("Enable Control…") { agent.enableControl() }
        }
        Divider()
        Button("Open MacFanControl…") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        SettingsLink { Text("Settings…") }
        Divider()
        Button(keepOnQuit ? "Quit (keep fan settings)" : "Quit (restore auto)") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
        Button(keepOnQuit ? "Quit and Restore Auto" : "Quit and Keep Fan Settings") {
            AppDelegate.keepOnce = !keepOnQuit
            if keepOnQuit { UserDefaults.standard.set(false, forKey: Prefs.keepOnQuit) }
            NSApp.terminate(nil)
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @AppStorage(Prefs.keepOnQuit) private var keepOnQuit = false
    @AppStorage(Prefs.menuBarOnly) private var menuBarOnly = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Toggle("Keep fan settings when MacFanControl quits", isOn: $keepOnQuit)
            Text("Off (recommended): fans return to automatic control on quit. On: manual speeds stay pinned after quitting, and a running curve stops updating.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Menu bar only (no Dock icon)", isOn: $menuBarOnly)
                .onChange(of: menuBarOnly) { _, _ in Prefs.applyActivationPolicy() }
            Toggle("Launch at login", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        loginError = nil
                    } catch {
                        loginError = error.localizedDescription
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
            if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .frame(width: 440)
    }
}
