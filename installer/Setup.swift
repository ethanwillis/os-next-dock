import SwiftUI

// Keep the assistant independent of the login agent. It can restore Apple’s
// Dock from a mounted image even if the installed launcher is not responding.
private enum Installer {
    static let payload = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ZigDock.app")
    static let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory(), isDirectory: true)
    static let destination = home.appendingPathComponent("Applications/ZigDock.app")
    static let data = home.appendingPathComponent("Library/Application Support/ZigDock")
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(_ bundle: URL, _ script: String, _ argument: String) throws -> String {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = bundle.appendingPathComponent("Contents/Resources/scripts/\(script)")
        task.arguments = [argument]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let log = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard task.terminationStatus == 0 else {
            throw Failure(message: log.isEmpty ? "\(script) stopped with status \(task.terminationStatus)." : log)
        }
        return log
    }

    static func install(_ files: [String: Data]) throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        for (name, contents) in files {
            try contents.write(to: staging.appendingPathComponent(name), options: .withoutOverwriting)
        }
        _ = try run(payload, "install-dock", staging.path)
    }

    static func openAccessibility() {
        NSWorkspace.shared.activateFileViewerSelecting([destination])
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    var installing = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        installing ? .terminateCancel : .terminateNow
    }
}

@main
struct Setup: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        Window("Install OS Next Dock", id: "setup") {
            Assistant(delegate: delegate)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

private enum Step: String, CaseIterable {
    case welcome = "Welcome", importDock = "Your Dock", activate = "Activation", finish = "Finish"
}

private struct Assistant: View {
    let delegate: AppDelegate
    @State private var step: Step = .welcome
    @State private var migration: DockMigration?
    @State private var saved: Set<String> = []
    @State private var shouldImport = true
    @State private var replace = true
    @State private var restored = false
    @State private var confirmRestore = false
    @State private var progress: String?
    @State private var problem: String?
    @State private var status = ""

    private var canImport: Bool { saved.count < 3 }
    private var buttonTitle: String {
        switch step {
        case .welcome: return "Continue"
        case .importDock: return "Install"
        case .activate: return replace ? "Make Default" : "Start at Login"
        case .finish: return "Done"
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(alignment: .leading, spacing: 20) {
                if let progress {
                    Spacer()
                    VStack(spacing: 16) {
                        ProgressView().controlSize(.large)
                        Text(progress).font(.title2.bold())
                        Text("Keep the disk image mounted until setup finishes.").foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                } else {
                    switch step {
                    case .welcome: welcome
                    case .importDock: importDock
                    case .activate: activation
                    case .finish: finish
                    }
                }
                Spacer(minLength: 0)
                Divider()
                HStack(spacing: 12) {
                    if step == .welcome {
                        Button("Restore Apple’s Dock…") { confirmRestore = true }.buttonStyle(.link)
                    } else if step == .importDock {
                        Button("Back") { step = .welcome }
                    }
                    Spacer()
                    if step != .finish {
                        Button(step == .activate ? "Not Now" : "Cancel") { NSApp.terminate(nil) }
                            .keyboardShortcut(.cancelAction)
                    }
                    Button(buttonTitle, action: advance).keyboardShortcut(.defaultAction)
                }.controlSize(.large).disabled(progress != nil)
            }
            .padding(.horizontal, 32).padding(.top, 40).padding(.bottom, 24)
            .frame(width: 528, height: 508, alignment: .topLeading)
        }
        .frame(width: 740, height: 508)
        .confirmationDialog("Restore Apple’s Dock?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore Apple’s Dock") { restore() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Exit fullscreen first. Setup will start Apple’s Dock, restore its saved settings and remove ZigDock’s login items. The app and your pins stay on this Mac.")
        }
        .sheet(isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Setup couldn’t finish").font(.title2.bold())
                Text(recovery).fixedSize(horizontal: false, vertical: true)
                DisclosureGroup("Show details") {
                    ScrollView {
                        Text(verbatim: problem ?? "").font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 170).padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                HStack {
                    if step == .activate { Button("Open Accessibility…", action: Installer.openAccessibility) }
                    Spacer()
                    Button("OK") { problem = nil }.keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 480)
        }
    }

    private var recovery: String {
        let log = problem ?? ""
        if log.contains("without a ready Cmd-Tab") || log.contains("lost its Cmd-Tab") {
            return "ZigDock couldn’t take over Command-Tab. Quit any other app switcher, enable the installed ZigDock in Accessibility and try again. Or choose Keep Apple’s Dock hidden."
        }
        if log.contains("macOS did not let") {
            return "macOS prevented Apple’s Dock from being turned off. Choose Keep Apple’s Dock hidden to run ZigDock alongside it."
        }
        if log.contains("fullscreen windows") {
            return "Exit fullscreen in all apps and wait for the animation to finish before retrying."
        }
        if let reason = log.split(separator: "\n").last, reason.hasPrefix("install-dock: ") {
            return String(reason.dropFirst("install-dock: ".count))
        }
        return "Check the details below. If macOS blocked the app, review Privacy & Security and Login Items in System Settings before retrying."
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 78, height: 78).padding(.leading, -7)
            Text("OS Next Dock").font(.system(size: 21, weight: .bold)).padding(.top, 8)
            Text("Setup Assistant").foregroundStyle(.white.opacity(0.72)).padding(.top, 4)
            Spacer().frame(height: 42)
            ForEach(Step.allCases, id: \.self) { item in
                let index = Step.allCases.firstIndex(of: item)!
                let done = index < Step.allCases.firstIndex(of: step)!
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(step == item ? Color.white : .white.opacity(0.13))
                        if done {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.mint)
                        } else {
                            Text("\(index + 1)").font(.system(size: 12, weight: .bold))
                                .foregroundStyle(step == item ? Color(red: 0.08, green: 0.2, blue: 0.37) : .white.opacity(0.75))
                        }
                    }.frame(width: 25, height: 25)
                    Text(item.rawValue).fontWeight(step == item ? .semibold : .regular)
                        .foregroundStyle(.white.opacity(step == item ? 1 : 0.72))
                }.frame(height: 44)
            }
            Spacer()
            Text("Version \(Installer.version)").font(.callout).foregroundStyle(.white.opacity(0.65))
        }
        .foregroundStyle(.white).padding(.horizontal, 24).padding(.top, 42).padding(.bottom, 28)
        .frame(width: 212, height: 508, alignment: .leading)
        .background(LinearGradient(colors: [Color(red: 0.09, green: 0.27, blue: 0.44), Color(red: 0.06, green: 0.1, blue: 0.21)], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea())
    }

    private func header(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 26, weight: .bold))
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func feature(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.system(size: 19, weight: .medium)).foregroundStyle(.tint)
                .frame(width: 40, height: 40).background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var welcome: some View {
        header("Set up OS Next Dock", "Install a native app launcher and Command-Tab switcher for your account. No administrator password or developer tools needed.")
        Divider()
        feature("square.grid.2x2", "Bring your apps along", "Copy pinned apps in order, plus your Dock position and auto-hide preference. Your Apple Dock pins stay intact.")
        feature("person.crop.circle", "Install just for you", "Setup puts ZigDock.app in ~/Applications. You choose how it starts at login.")
        feature("arrow.uturn.backward", "Switch back anytime", "Reopen this installer and choose Restore Apple’s Dock. Exit fullscreen before installing or restoring.")
    }

    @ViewBuilder private var importDock: some View {
        if let migration {
            header("Your Dock", "Existing ZigDock pins and preferences take priority. Only missing settings are imported.")
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Copy my Apple Dock settings", isOn: $shouldImport).toggleStyle(.switch)
                    .disabled(!canImport).font(.headline)
                Divider()
                row("Pinned apps", "pins.json", migration.pins.count == 1 ? "1 app" : "\(migration.pins.count) apps", "No pins")
                row("Position", "position", migration.position.capitalized, "Bottom")
                row("Automatically hide", "autohide", migration.autoHide ? "On" : "Off", "On")
            }.padding(16).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            Text("Files, stacks, spacers and recent apps stay in Apple’s Dock. The imported settings are saved locally.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            feature("folder", "~/Applications/ZigDock.app", "Updates replace the previous app. If ZigDock is active, setup restores Apple’s Dock until you activate the new copy.")
        }
    }

    private func row(_ label: String, _ key: String, _ native: String, _ fresh: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(saved.contains(key) ? "Keep existing" : shouldImport ? native : fresh).fontWeight(.medium)
        }
    }

    @ViewBuilder private var activation: some View {
        header("Choose your default Dock", "ZigDock is installed. Choose how it should run now and each time you sign in.")
        VStack(alignment: .leading, spacing: 12) {
            Picker("Login mode", selection: $replace) {
                Text("Replace Apple’s Dock").tag(true)
                Text("Keep Apple’s Dock hidden").tag(false)
            }.labelsHidden().pickerStyle(.segmented)
            Text(replace ? "Turns off Apple’s Dock, Mission Control, Spaces, hot corners and Launchpad for your account. The fullscreen replacement supports macOS 14 only. Setup checks Command-Tab before switching." : "Keeps Apple’s Dock running but hides its bar with a two-second delay. Native fullscreen, Mission Control and Spaces stay available. Apple handles Command-Tab if ZigDock can’t claim it.")
                .fixedSize(horizontal: false, vertical: true)
        }.padding(14).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        VStack(alignment: .leading, spacing: 10) {
            feature("accessibility", "Allow window fitting", "Enable ZigDock in Accessibility to fit windows around a visible bar or take over busy shortcuts. Remove an old entry with − first, then drag in the app selected in Finder.")
            Button("Open Accessibility…", action: Installer.openAccessibility).padding(.leading, 54)
        }
    }

    @ViewBuilder private var finish: some View {
        if restored {
            header("Apple’s Dock is back", "ZigDock’s login items are off. Apple’s Dock will start the next time you sign in.")
            feature("folder", "Keep or remove the app", "You can move ~/Applications/ZigDock.app to the Trash now. Your saved pins stay in Application Support.")
        } else {
            header("Your Dock is ready", replace ? "ZigDock now starts at login instead of Apple’s Dock." : "ZigDock starts at login. Apple’s Dock runs in the background with its bar hidden.")
            feature("dock.rectangle", "Find it in the menu bar", "Click the Dock icon to reveal a hidden bar. Right-click it to change position, auto-hide and workspace options.")
            feature("command", status.contains("Cmd-Tab switcher: ready") ? "Command-Tab is ready" : "Apple handles Command-Tab", status.contains("Fullscreen: ready") ? "The macOS 14 fullscreen helper is active." : replace ? "The fullscreen helper isn’t supported on this system. Restore Apple’s Dock if you need native fullscreen." : "Native fullscreen and Mission Control are available.")
            if status.contains("needs Accessibility") {
                Button("Enable window fitting in Accessibility…", action: Installer.openAccessibility)
            }
            Text("You can eject the disk image. To switch back later, reopen the installer and choose Restore Apple’s Dock.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func advance() {
        switch step {
        case .welcome:
            migration = DockMigration.current()
            saved = Set(["pins.json", "autohide", "position"].filter {
                FileManager.default.fileExists(atPath: Installer.data.appendingPathComponent($0).path)
            })
            shouldImport = canImport
            step = .importDock
        case .importDock:
            let plan = shouldImport ? migration : nil
            perform("Installing ZigDock…", next: .activate) {
                try Installer.install(plan?.files ?? [:])
                return ""
            }
        case .activate:
            let mode = replace ? "zig" : "zig-hidden"
            perform("Checking login services…", next: .finish) {
                _ = try Installer.run(Installer.destination, "use-dock", mode)
                return try Installer.run(Installer.destination, "zig-dock", "status")
            }
        case .finish: NSApp.terminate(nil)
        }
    }

    private func restore() {
        perform("Restoring Apple’s Dock…", next: .finish) {
            try Installer.run(Installer.payload, "use-dock", "apple")
        }
    }

    private func perform(_ message: String, next: Step, action: @escaping @Sendable () throws -> String) {
        let close = NSApp.keyWindow?.standardWindowButton(.closeButton)
        delegate.installing = true
        close?.isEnabled = false
        progress = message
        Task { @MainActor in
            defer {
                delegate.installing = false
                close?.isEnabled = true
                progress = nil
            }
            do {
                status = try await Task.detached(priority: .userInitiated, operation: action).value
                restored = step == .welcome
                step = next
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
