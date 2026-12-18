import AppKit
import Darwin
import Foundation
import SwiftUI

// MARK: - CLI JSON Models

struct SboxStatus: Codable, Sendable, Equatable {
    let sboxVersion: String
    let enabled: Bool
    let vmName: String
    let vmStatus: String
    let staleImage: Bool
    let brokerRunning: Bool
    let brokerPort: Int
    let activeSshConnections: Int
    let activeCliSessions: Int
    let defaultWorkspace: String
    let mounts: [String]
    let forwards: [PortForward]
    let idleTimeoutMinutes: Int
    let strictVms: [StrictVM]
    let enabledAgents: [String]
    let vmCpus: Int?
    let vmMemoryGib: Int?
    let vmDiskGib: Int?
    let hostCpus: Int?
    let hostRamGib: Int?

    var totalActiveSessions: Int {
        activeSshConnections + activeCliSessions
    }

    enum CodingKeys: String, CodingKey {
        case sboxVersion = "sbox_version"
        case enabled
        case vmName = "vm_name"
        case vmStatus = "vm_status"
        case staleImage = "stale_image"
        case brokerRunning = "broker_running"
        case brokerPort = "broker_port"
        case activeSshConnections = "active_ssh_connections"
        case activeCliSessions = "active_cli_sessions"
        case defaultWorkspace = "default_workspace"
        case mounts
        case forwards
        case idleTimeoutMinutes = "idle_timeout_minutes"
        case strictVms = "strict_vms"
        case enabledAgents = "enabled_agents"
        case vmCpus = "vm_cpus"
        case vmMemoryGib = "vm_memory_gib"
        case vmDiskGib = "vm_disk_gib"
        case hostCpus = "host_cpus"
        case hostRamGib = "host_ram_gib"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sboxVersion = try container.decode(String.self, forKey: .sboxVersion)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        vmName = try container.decode(String.self, forKey: .vmName)
        vmStatus = try container.decode(String.self, forKey: .vmStatus)
        staleImage = try container.decode(Bool.self, forKey: .staleImage)
        brokerRunning = try container.decode(Bool.self, forKey: .brokerRunning)
        brokerPort = try container.decode(Int.self, forKey: .brokerPort)
        activeSshConnections = try container.decode(Int.self, forKey: .activeSshConnections)
        activeCliSessions = try container.decode(Int.self, forKey: .activeCliSessions)
        defaultWorkspace = try container.decode(String.self, forKey: .defaultWorkspace)
        mounts = try container.decode([String].self, forKey: .mounts)
        forwards = try container.decode([PortForward].self, forKey: .forwards)
        idleTimeoutMinutes = try container.decode(Int.self, forKey: .idleTimeoutMinutes)
        strictVms = try container.decode([StrictVM].self, forKey: .strictVms)
        enabledAgents = try container.decodeIfPresent([String].self, forKey: .enabledAgents) ?? ["claude", "codex", "agy"]
        vmCpus = try container.decodeIfPresent(Int.self, forKey: .vmCpus)
        vmMemoryGib = try container.decodeIfPresent(Int.self, forKey: .vmMemoryGib)
        vmDiskGib = try container.decodeIfPresent(Int.self, forKey: .vmDiskGib)
        hostCpus = try container.decodeIfPresent(Int.self, forKey: .hostCpus)
        hostRamGib = try container.decodeIfPresent(Int.self, forKey: .hostRamGib)
    }
}

struct PortForward: Codable, Sendable, Hashable, Identifiable {
    let hostPort: Int
    let guestPort: Int

    var id: Int { hostPort }

    enum CodingKeys: String, CodingKey {
        case hostPort = "host_port"
        case guestPort = "guest_port"
    }
}

struct StrictVM: Codable, Sendable, Hashable, Identifiable {
    let name: String
    let status: String
    let workspace: String

    var id: String { name }
}

private struct RestartPromptResponse: Codable, Sendable {
    let status: String
    let activeSessions: Int?
    let path: String?

    enum CodingKeys: String, CodingKey {
        case status
        case activeSessions = "active_sessions"
        case path
    }
}

private struct MountActionResponse: Codable, Sendable {
    let status: String?
    let path: String?
    let error: String?
    let message: String?
}

struct CommandResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data

    var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

enum FolderLauncher: String, Sendable {
    case claude
    case claudeDesktop
    case codex
    case agy
    case agyDesktop
    case shell
    case strict

}

enum TerminalAction: Sendable {
    case shell(directory: String?)
    case agent(name: String, directory: String?)
    case login
    case update
    case refresh
    case uninstall
    case setAgents([String])
    case strictExportPatch(name: String)
    case strictCreate(folderPath: String)

    var cliArguments: [String]? {
        switch self {
        case .shell:
            return []
        case .agent(let name, _):
            let allowed: Set<String> = ["claude", "codex", "agy"]
            guard allowed.contains(name) else { return nil }
            return [name]
        case .login:
            return ["login"]
        case .update:
            return ["update"]
        case .refresh:
            return ["refresh"]
        case .uninstall:
            return ["uninstall"]
        case .setAgents(let agents):
            let allowed: Set<String> = ["claude", "codex", "agy"]
            guard !agents.isEmpty, agents.allSatisfy({ allowed.contains($0) }) else { return nil }
            return ["agents", "set", agents.joined(separator: ",")]
        case .strictExportPatch(let name):
            guard SboxViewModel.isValidStrictName(name) else { return nil }
            return ["--strict", "export-patch", "--name", name]
        case .strictCreate(let folderPath):
            guard !folderPath.isEmpty else { return nil }
            return ["--strict"]
        }
    }

    var workingDirectory: String? {
        switch self {
        case .strictCreate(let folderPath):
            return folderPath
        case .shell(let directory):
            return directory
        case .agent(_, let directory):
            return directory
        default:
            return nil
        }
    }
}

// MARK: - Broker Supervisor

@MainActor
final class BrokerSupervisor {
    static let shared = BrokerSupervisor()

    private static let backoffSeconds: [TimeInterval] = [1, 2, 5, 15]

    private var supervisorTask: Task<Void, Never>?
    private var currentProcess: Process?
    private var isShuttingDown = false

    private init() {}

    func startIfNeeded() {
        guard ProcessInfo.processInfo.environment["SBOX_NO_BROKER"] != "1" else { return }
        guard !isShuttingDown, supervisorTask == nil else { return }

        supervisorTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    func stopAndWait(timeout: TimeInterval = 2.0) {
        isShuttingDown = true
        supervisorTask?.cancel()
        supervisorTask = nil

        guard let proc = currentProcess else { return }
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(timeout)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                Darwin.kill(proc.processIdentifier, SIGKILL)
            }
        }
        currentProcess = nil
    }

    private func runLoop() async {
        var backoffIndex = 0
        let sockPath = "\(SboxViewModel.resolveStateRoot())/broker.sock"

        while !Task.isCancelled && !isShuttingDown {
            guard let binary = SboxViewModel.resolveSboxBinary() else {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binary)
            proc.arguments = ["_broker", "--foreground"]
            proc.standardInput = FileHandle.nullDevice

            var env = ProcessInfo.processInfo.environment
            env["PATH"] = SboxViewModel.explicitPathEnv
            proc.environment = env

            let startedAt = Date()
            currentProcess = proc

            let exitCode: Int32 = await withCheckedContinuation { continuation in
                proc.terminationHandler = { finishedProc in
                    continuation.resume(returning: finishedProc.terminationStatus)
                }
                do {
                    try proc.run()
                } catch {
                    proc.terminationHandler = nil
                    continuation.resume(returning: 127)
                }
            }

            if currentProcess === proc {
                currentProcess = nil
            }

            if Task.isCancelled || isShuttingDown {
                break
            }

            let runtime = Date().timeIntervalSince(startedAt)
            if runtime >= 30.0 {
                backoffIndex = 0
            }

            if exitCode == 0 {
                // Another broker likely owns broker.lock; wait and check socket before restarting.
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                while !Task.isCancelled && !isShuttingDown && Self.isBrokerSocketActive(at: sockPath) {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
                backoffIndex = 0
            } else {
                let delay = Self.backoffSeconds[min(backoffIndex, Self.backoffSeconds.count - 1)]
                backoffIndex = min(backoffIndex + 1, Self.backoffSeconds.count - 1)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    nonisolated private static func isBrokerSocketActive(at sockPath: String) -> Bool {
        let pathBytes = Array(sockPath.utf8)
        guard !pathBytes.isEmpty, pathBytes.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            return false
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            pathBytes.withUnsafeBytes { src in
                if let dstAddr = rawBuf.baseAddress, let srcAddr = src.baseAddress {
                    Darwin.memcpy(dstAddr, srcAddr, pathBytes.count)
                }
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, addrLen) == 0
            }
        }
    }
}

// MARK: - App Entrypoint

@MainActor
final class SboxAppDelegate: NSObject, NSApplicationDelegate {
    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?

    /// Set when termination must not prompt: a signal from launchd or `sbox ui stop`, or logout and shutdown.
    private var skipQuitConfirmation = false
    private var powerOffObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.skipQuitConfirmation = true
            }
        }
        BrokerSupervisor.shared.startIfNeeded()
    }

    /// The single quit confirmation, covering the pane's Quit row, ⌘Q, the app menu and AppleScript quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if skipQuitConfirmation || Self.isSystemQuitAppleEvent() {
            return .terminateNow
        }
        guard let viewModel = SboxViewModel.current,
              (viewModel.status?.totalActiveSessions ?? 0) > 0 else {
            return .terminateNow
        }
        Task { @MainActor in
            let confirmed = await viewModel.confirmQuitIfNeeded()
            NSApp.reply(toApplicationShouldTerminate: confirmed)
        }
        return .terminateLater
    }

    /// True when the quit Apple event comes from logout, restart or shutdown.
    private static func isSystemQuitAppleEvent() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication),
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else {
            return false
        }
        let systemReasons: Set<OSType> = [
            OSType(kAELogOut), OSType(kAEReallyLogOut),
            OSType(kAEShowRestartDialog), OSType(kAERestart),
            OSType(kAEShowShutdownDialog), OSType(kAEShutDown),
        ]
        return systemReasons.contains(reason.enumCodeValue) || systemReasons.contains(reason.typeCodeValue)
    }

    func applicationWillTerminate(_ notification: Notification) {
        BrokerSupervisor.shared.stopAndWait(timeout: 2.0)
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.skipQuitConfirmation = true
            BrokerSupervisor.shared.stopAndWait(timeout: 2.0)
            NSApp.terminate(nil)
        }
        termSrc.resume()
        sigtermSource = termSrc

        signal(SIGINT, SIG_IGN)
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.skipQuitConfirmation = true
            BrokerSupervisor.shared.stopAndWait(timeout: 2.0)
            NSApp.terminate(nil)
        }
        intSrc.resume()
        sigintSource = intSrc
    }
}

@main
struct SboxMenuApp: App {
    @NSApplicationDelegateAdaptor(SboxAppDelegate.self) private var appDelegate
    @StateObject private var viewModel = SboxViewModel()

    var body: some Scene {
        MenuBarExtra {
            SboxPopoverView(viewModel: viewModel)
        } label: {
            if let img = Self.menuBarNSImage(enabled: viewModel.enabled) {
                Image(nsImage: img)
            } else {
                Image(systemName: viewModel.enabled ? "lock.fill" : "lock.open.fill")
                    .accessibilityLabel("sbox Sandbox")
            }
        }
        .menuBarExtraStyle(.window)
    }

    private static func menuBarNSImage(enabled: Bool) -> NSImage? {
        let symbolName = enabled ? "lock.fill" : "lock.open.fill"
        guard let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: "sbox Sandbox"),
              let configured = base.withSymbolConfiguration(
                  NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
              ) else {
            return nil
        }
        // Center the narrow padlock glyph inside a standard macOS 22x18 menu bar canvas
        // so horizontal spacing matches neighboring system and app status bar icons.
        let canvasSize = NSSize(width: 22, height: 18)
        let canvas = NSImage(size: canvasSize, flipped: false) { rect in
            let symSize = configured.size
            let drawRect = NSRect(
                x: ((rect.width - symSize.width) / 2.0).rounded(),
                y: ((rect.height - symSize.height) / 2.0).rounded(),
                width: symSize.width,
                height: symSize.height
            )
            configured.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
        canvas.isTemplate = true
        canvas.accessibilityDescription = "sbox Sandbox"
        return canvas
    }
}

// MARK: - ViewModel

@MainActor
final class SboxViewModel: ObservableObject {
    nonisolated static let canonicalAgentOrder = ["claude", "codex", "agy"]

    /// The app's single view model, so the app delegate can check sessions before quitting.
    static weak var current: SboxViewModel?

    @Published var status: SboxStatus?
    @Published var isBusy: Bool = false
    @Published var busyLabel: String?
    @Published var transitionLabel: String?
    @Published var errorMessage: String?
    @Published var cliRemoved: Bool = false
    @Published var toastMessage: String?
    @Published var portInput: String = ""
    @Published private(set) var recentFolders: [String] = []
    /// The folder every launch module acts on, as last chosen in the pane. Use `currentFolder` to read it.
    @Published private(set) var storedCurrentFolder: String?
    /// The launcher used most recently; its module is drawn with the accent colour.
    @Published private(set) var lastLauncher: FolderLauncher?

    // Draft Settings State (uses @Published instead of SwiftUI State for CommandLineTools compatibility)
    @Published var draftAgents: Set<String> = ["claude", "codex", "agy"]
    @Published var draftCpus: Int = 4
    @Published var draftMemoryGib: Int = 8
    @Published var draftDiskGib: Int = 80

    @Published private(set) var consecutiveStatusFailures: Int = 0
    @Published private(set) var lastStatusSuccess: Date?

    private var pollingTask: Task<Void, Never>?
    private var backgroundRefreshTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var isRefreshing: Bool = false
    private var firstBrokenSeenAt: Date?
    private var hasEditedAgents: Bool = false
    private var hasEditedResources: Bool = false
    private var isPaneKey: Bool = false
    private var isSettingsOpen: Bool = false

    var enabled: Bool {
        status?.enabled ?? false
    }

    var isBrokenConfirmed: Bool {
        guard transitionLabel == nil,
              status?.vmStatus == "Broken",
              let firstSeen = firstBrokenSeenAt else {
            return false
        }
        return Date().timeIntervalSince(firstSeen) >= 5.0
    }

    var isTransientBroken: Bool {
        status?.vmStatus == "Broken" && !isBrokenConfirmed
    }

    nonisolated static let commandTimedOutExitCode: Int32 = 124
    nonisolated static let statusTimeoutSeconds: TimeInterval = 15
    nonisolated static let actionTimeoutSeconds: TimeInterval = 120
    nonisolated static let backgroundRefreshSeconds: UInt64 = 45

    var isStatusDegraded: Bool {
        consecutiveStatusFailures >= 2
    }

    var lastCheckedText: String {
        guard let lastStatusSuccess else { return "never" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = TimeZone(identifier: "Europe/London")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: lastStatusSuccess)
    }

    nonisolated static func agentDisplayName(_ agent: String) -> String {
        switch agent {
        case "agy":
            return "Antigravity"
        case "claude":
            return "Claude Code"
        case "codex":
            return "Codex"
        default:
            return agent
        }
    }

    nonisolated static let antigravityAppPath = "/Applications/Antigravity.app"

    @Published private(set) var antigravityDesktopInstalled: Bool = false

    nonisolated static let claudeDesktopAppPath = "/Applications/Claude.app"
    nonisolated static let claudeDesktopMinimumVersion = [2, 110, 0]
    nonisolated static let recentFoldersDefaultsKey = "recentFolders"
    nonisolated static let currentFolderDefaultsKey = "currentFolder"
    nonisolated static let lastLauncherDefaultsKey = "lastLauncher"
    nonisolated static let recentFoldersStoredLimit = 10
    nonisolated static let recentFoldersShownLimit = 5

    @Published private(set) var claudeDesktopInstalled: Bool = false
    /// True only when the installed version parses and is lower than the minimum.
    @Published private(set) var claudeDesktopNeedsUpdate: Bool = false

    /// Re-reads which desktop apps are installed and Claude Desktop's version. Called when the
    /// pane or Settings opens, not on every render.
    func refreshDesktopAppInfo() {
        let fm = FileManager.default
        let antigravity = fm.fileExists(atPath: Self.antigravityAppPath)
        let claude = fm.fileExists(atPath: Self.claudeDesktopAppPath)
        let needsUpdate = claude && Self.claudeDesktopVersionIsTooOld()
        if antigravity != antigravityDesktopInstalled { antigravityDesktopInstalled = antigravity }
        if claude != claudeDesktopInstalled { claudeDesktopInstalled = claude }
        if needsUpdate != claudeDesktopNeedsUpdate { claudeDesktopNeedsUpdate = needsUpdate }
    }

    /// The VM name to show in the UI.
    var vmName: String {
        guard let name = status?.vmName, !name.isEmpty else { return "sbox-dev" }
        return name
    }

    /// True when launch modules and the folder picker can act: status is known and the CLI is still installed.
    var canControlSandbox: Bool {
        status != nil && !cliRemoved
    }

    func isAgentEnabled(_ agent: String) -> Bool {
        status?.enabledAgents.contains(agent) ?? false
    }

    nonisolated private static func claudeDesktopVersionIsTooOld() -> Bool {
        let plist = "\(Self.claudeDesktopAppPath)/Contents/Info.plist"
        guard let info = NSDictionary(contentsOfFile: plist),
              let version = info["CFBundleShortVersionString"] as? String,
              let parts = Self.parseVersion(version) else { return false }
        return Self.compareVersions(parts, Self.claudeDesktopMinimumVersion) < 0
    }

    nonisolated static func parseVersion(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }

    nonisolated static func compareVersions(_ lhs: [Int], _ rhs: [Int]) -> Int {
        for i in 0..<max(lhs.count, rhs.count) {
            let l = i < lhs.count ? lhs[i] : 0
            let r = i < rhs.count ? rhs[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        return 0
    }

    var orderedDraftAgents: [String] {
        Self.canonicalAgentOrder.filter { draftAgents.contains($0) }
    }

    var hasAgentChanges: Bool {
        let current = Set(status?.enabledAgents ?? Self.canonicalAgentOrder)
        return draftAgents != current
    }

    var maxHostCpus: Int {
        max(1, status?.hostCpus ?? ProcessInfo.processInfo.processorCount)
    }

    var maxVmMemoryGib: Int {
        let hostRam = status?.hostRamGib ?? max(4, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)))
        return max(2, hostRam - 2)
    }

    var minVmDiskGib: Int {
        let current = status?.vmDiskGib ?? 80
        return min(2000, max(20, current))
    }

    var hasResourceChanges: Bool {
        guard let status else { return false }
        let curCpus = clampedCpu(status.vmCpus ?? draftCpus)
        let curMem = clampedMemory(status.vmMemoryGib ?? draftMemoryGib)
        let curDisk = clampedDisk(status.vmDiskGib ?? draftDiskGib)
        return draftCpus != curCpus || draftMemoryGib != curMem || draftDiskGib != curDisk
    }

    init() {
        recentFolders = Self.loadRecentFolders()
        storedCurrentFolder = UserDefaults.standard.string(forKey: Self.currentFolderDefaultsKey)
        Self.current = self
        refreshDesktopAppInfo()
        lastLauncher = UserDefaults.standard.string(forKey: Self.lastLauncherDefaultsKey).flatMap(FolderLauncher.init(rawValue:))
        BrokerSupervisor.shared.startIfNeeded()
        Task { [weak self] in
            await self?.refresh(silent: true)
        }
        startBackgroundRefresh()
    }

    // MARK: Formatting & Bounds Helpers

    private func clampedCpu(_ value: Int) -> Int {
        min(maxHostCpus, max(1, value))
    }

    private func clampedMemory(_ value: Int) -> Int {
        min(maxVmMemoryGib, max(2, value))
    }

    private func clampedDisk(_ value: Int) -> Int {
        min(2000, max(minVmDiskGib, value))
    }

    private func syncDrafts(from decoded: SboxStatus) {
        let liveAgents = Set(decoded.enabledAgents)
        if !hasEditedAgents || draftAgents == liveAgents {
            draftAgents = liveAgents
            hasEditedAgents = false
        }

        let liveCpus = min(max(1, decoded.hostCpus ?? maxHostCpus), max(1, decoded.vmCpus ?? 4))
        let hostRam = decoded.hostRamGib ?? max(4, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)))
        let maxMem = max(2, hostRam - 2)
        let liveMem = min(maxMem, max(2, decoded.vmMemoryGib ?? 8))
        let liveDisk = min(2000, max(20, decoded.vmDiskGib ?? 80))

        if !hasEditedResources || (draftCpus == liveCpus && draftMemoryGib == liveMem && draftDiskGib == liveDisk) {
            draftCpus = liveCpus
            draftMemoryGib = liveMem
            draftDiskGib = liveDisk
            hasEditedResources = false
        }
    }

    // MARK: Settings Window & Polling Lifecycle

    func openSettings() {
        SettingsWindowController.shared.show(viewModel: self)
    }

    /// Called by the Settings window just before it is shown.
    func settingsWillOpen() {
        if !isSettingsOpen, let status {
            syncDrafts(from: status)
        }
        isSettingsOpen = true
        refreshDesktopAppInfo()
        updatePolling()
    }

    /// Called when the Settings window closes: unapplied agent and resource edits are discarded.
    func settingsDidClose() {
        isSettingsOpen = false
        hasEditedAgents = false
        hasEditedResources = false
        if let status {
            syncDrafts(from: status)
        }
        updatePolling()
    }

    func handleWindowBecomeKey() {
        isPaneKey = true
        refreshDesktopAppInfo()
        updatePolling()
    }

    func handleWindowResignKey() {
        isPaneKey = false
        updatePolling()
    }

    /// Polls quickly while the pane or the Settings window is open; otherwise the slow background refresh runs.
    private func updatePolling() {
        if isPaneKey || isSettingsOpen {
            startPolling()
        } else {
            stopPolling()
        }
    }

    // MARK: Bindings for Settings Form

    func agentBinding(_ agentId: String) -> Binding<Bool> {
        Binding(
            get: { self.draftAgents.contains(agentId) },
            set: { isOn in
                self.hasEditedAgents = true
                if isOn {
                    self.draftAgents.insert(agentId)
                } else {
                    self.draftAgents.remove(agentId)
                }
            }
        )
    }

    var idleTimeoutBinding: Binding<Int> {
        Binding(
            get: { self.status?.idleTimeoutMinutes ?? 45 },
            set: { newValue in
                let current = self.status?.idleTimeoutMinutes ?? 45
                guard newValue != current else { return }
                Task { await self.setIdleTimeout(newValue) }
            }
        )
    }

    var draftCpusBinding: Binding<Int> {
        Binding(
            get: { self.clampedCpu(self.draftCpus) },
            set: { newValue in
                self.hasEditedResources = true
                self.draftCpus = self.clampedCpu(newValue)
            }
        )
    }

    var draftMemoryBinding: Binding<Int> {
        Binding(
            get: { self.clampedMemory(self.draftMemoryGib) },
            set: { newValue in
                self.hasEditedResources = true
                self.draftMemoryGib = self.clampedMemory(newValue)
            }
        )
    }

    var draftDiskBinding: Binding<Int> {
        Binding(
            get: { self.clampedDisk(self.draftDiskGib) },
            set: { newValue in
                self.hasEditedResources = true
                self.draftDiskGib = self.clampedDisk(newValue)
            }
        )
    }

    // MARK: Environment & Validation Helpers

    nonisolated static var homeDirectory: String {
        NSHomeDirectory()
    }

    nonisolated static var explicitPathEnv: String {
        "/opt/homebrew/bin:/usr/local/bin:\(homeDirectory)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    }

    nonisolated static func resolveSboxBinary() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let envBin = ProcessInfo.processInfo.environment["SBOX_BIN"], !envBin.isEmpty {
            candidates.append(NSString(string: envBin).expandingTildeInPath)
        }
        candidates.append("/opt/homebrew/bin/sbox")
        candidates.append("/usr/local/bin/sbox")
        candidates.append("\(homeDirectory)/.local/bin/sbox")
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return found
        }
        // The installed CLI was removed (e.g. `brew uninstall sbox`) but sbox state is still present:
        // fall back to the private runtime copy so status and "Finish Uninstall" keep working.
        let runtimeCopy = runtimeSboxBinary
        return fm.isExecutableFile(atPath: runtimeCopy) ? runtimeCopy : nil
    }

    nonisolated static var runtimeSboxBinary: String {
        "\(resolveStateRoot())/runtime/scripts/sbox"
    }

    /// True when only the private runtime copy of sbox is left, i.e. the user removed the CLI without `sbox uninstall`.
    nonisolated static var isCLIRemoved: Bool {
        resolveSboxBinary() == runtimeSboxBinary
    }

    nonisolated static func resolveStateRoot() -> String {
        if let envRoot = ProcessInfo.processInfo.environment["AGENT_SANDBOX_STATE_ROOT"], !envRoot.isEmpty {
            return NSString(string: envRoot).expandingTildeInPath
        }
        return "\(homeDirectory)/.local/state/agent-sandbox"
    }

    nonisolated static func isValidStrictName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 32 else { return false }
        guard let first = name.first,
              (first >= "a" && first <= "z") || (first >= "0" && first <= "9") else {
            return false
        }
        return name.allSatisfy {
            ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-"
        }
    }

    nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: Polling Lifecycle

    func startPolling() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.refresh(silent: true)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// Slow refresh so the menu bar padlock stays current while the popover is closed.
    /// refresh() ignores calls while another is in flight, so refreshes never overlap.
    private func startBackgroundRefresh() {
        guard backgroundRefreshTask == nil else { return }
        backgroundRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.backgroundRefreshSeconds * 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if self.pollingTask == nil {
                    await self.refresh(silent: true)
                }
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    // MARK: Subprocess Execution (Off Main Thread)

    nonisolated private static func runCLI(
        binary: String,
        arguments: [String],
        timeout: TimeInterval
    ) async -> CommandResult {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = arguments

            var env = ProcessInfo.processInfo.environment
            env["PATH"] = explicitPathEnv
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            do {
                try process.run()
            } catch {
                let msg = Data(error.localizedDescription.utf8)
                return CommandResult(exitCode: 127, stdout: Data(), stderr: msg)
            }

            var outData = Data()
            var errData = Data()
            let outFD = outPipe.fileHandleForReading.fileDescriptor
            let errFD = errPipe.fileHandleForReading.fileDescriptor
            var fds = [
                pollfd(fd: outFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: errFD, events: Int16(POLLIN), revents: 0),
            ]
            var buffer = [UInt8](repeating: 0, count: 8192)
            let deadline = Date().addingTimeInterval(timeout)
            var timedOut = false

            while fds[0].fd >= 0 || fds[1].fd >= 0 {
                fds[0].revents = 0
                fds[1].revents = 0
                let ready = Darwin.poll(&fds, 2, 250)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 {
                    if Date() >= deadline {
                        timedOut = true
                        break
                    }
                    // Process has exited but a descendant still holds the pipes open: stop waiting.
                    if !process.isRunning { break }
                    continue
                }
                for idx in 0..<2 where fds[idx].fd >= 0 {
                    let rev = fds[idx].revents
                    if (rev & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                        let count = Darwin.read(fds[idx].fd, &buffer, buffer.count)
                        if count > 0 {
                            if idx == 0 {
                                outData.append(buffer, count: count)
                            } else {
                                errData.append(buffer, count: count)
                            }
                        } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                            fds[idx].fd = -1
                        }
                    }
                }
            }

            if timedOut {
                if process.isRunning {
                    process.terminate()
                    let killDeadline = Date().addingTimeInterval(2.0)
                    while process.isRunning && Date() < killDeadline {
                        usleep(50_000)
                    }
                    if process.isRunning {
                        Darwin.kill(process.processIdentifier, SIGKILL)
                    }
                }
                process.waitUntilExit()
                let secs = Int(timeout)
                let msg = Data("Timed out after \(secs)s: \(URL(fileURLWithPath: binary).lastPathComponent) \(arguments.first ?? "")".utf8)
                return CommandResult(exitCode: commandTimedOutExitCode, stdout: outData, stderr: msg)
            }

            process.waitUntilExit()
            return CommandResult(exitCode: process.terminationStatus, stdout: outData, stderr: errData)
        }.value
    }

    private func invokeSbox(
        _ arguments: [String],
        label: String? = nil,
        timeout: TimeInterval = SboxViewModel.actionTimeoutSeconds
    ) async -> CommandResult? {
        guard let binary = Self.resolveSboxBinary() else {
            errorMessage = "sbox CLI not found. Install sbox or set SBOX_BIN."
            return nil
        }
        if let label {
            isBusy = true
            busyLabel = label
        }
        defer {
            if label != nil {
                isBusy = false
                busyLabel = nil
            }
        }
        return await Self.runCLI(binary: binary, arguments: arguments, timeout: timeout)
    }

    func refresh(silent: Bool = false, waitIfInFlight: Bool = false) async {
        cliRemoved = Self.isCLIRemoved
        if waitIfInFlight {
            while isRefreshing {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        } else if isRefreshing {
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        guard let result = await invokeSbox(["status", "--json"], timeout: Self.statusTimeoutSeconds) else {
            consecutiveStatusFailures += 1
            return
        }
        if result.exitCode == 0 {
            do {
                let decoded = try JSONDecoder().decode(SboxStatus.self, from: result.stdout)
                if decoded.vmStatus == "Broken" && transitionLabel == nil {
                    if firstBrokenSeenAt == nil {
                        firstBrokenSeenAt = Date()
                    }
                } else {
                    firstBrokenSeenAt = nil
                }
                status = decoded
                syncDrafts(from: decoded)
                consecutiveStatusFailures = 0
                lastStatusSuccess = Date()
                if !silent {
                    errorMessage = nil
                }
            } catch {
                consecutiveStatusFailures += 1
                if !silent {
                    errorMessage = "Failed to parse sbox status: \(error.localizedDescription)"
                }
            }
        } else {
            consecutiveStatusFailures += 1
            if !silent {
                errorMessage = extractErrorMessage(from: result, fallback: "Failed to read sbox status.")
            }
        }
    }

    @discardableResult
    private func runSimpleAction(
        _ arguments: [String],
        label: String,
        transition: String? = nil,
        successToast: String,
        failureFallback: String
    ) async -> Bool {
        errorMessage = nil
        if let transition {
            transitionLabel = transition
        }
        defer {
            if transition != nil {
                transitionLabel = nil
            }
        }
        guard let res = await invokeSbox(arguments, label: label) else { return false }
        let succeeded = res.exitCode == 0
        if succeeded {
            showToast(successToast)
        } else {
            errorMessage = extractErrorMessage(from: res, fallback: failureFallback)
        }
        await refresh(silent: true, waitIfInFlight: true)
        return succeeded
    }

    // MARK: Global Toggle & Lifecycle

    func setGlobalEnabled(_ newValue: Bool) async {
        if newValue {
            await runSimpleAction(
                ["on"],
                label: "Enabling sbox…",
                transition: "Starting sandbox…",
                successToast: "sbox enabled",
                failureFallback: "Failed to enable sbox."
            )
            return
        }

        let sessions = status?.totalActiveSessions ?? 0
        if sessions > 0 {
            let confirmed = await confirmFloatingAlert(
                title: "Turn off sbox?",
                message: "\(sessions) active session(s) connected. Turning sbox OFF will stop sbox-dev and disconnect them.",
                confirmTitle: "Turn Off",
                destructive: true
            )
            guard confirmed else { return }
        }

        await runSimpleAction(
            ["off"],
            label: "Turning off sbox…",
            transition: "Stopping sandbox…",
            successToast: "sbox turned off",
            failureFallback: "Failed to turn off sbox."
        )
    }

    func wakeVM() async {
        await runSimpleAction(
            ["ensure"],
            label: "Waking sbox-dev…",
            transition: "Starting sandbox…",
            successToast: "sbox-dev is running",
            failureFallback: "Failed to wake sbox-dev."
        )
    }

    func sleepVM() async {
        await runSimpleAction(
            ["stop"],
            label: "Stopping sbox-dev…",
            transition: "Stopping sandbox…",
            successToast: "sbox-dev stopped",
            failureFallback: "Failed to stop sbox-dev."
        )
    }

    // MARK: Mounts

    func mountFolderFlow() async {
        errorMessage = nil
        guard let folderURL = await chooseFolderPanel(
            prompt: "Mount",
            message: "Choose a folder to mount into sbox-dev"
        ) else { return }
        await performMountChange(subcommand: "mount", path: folderURL.path, verb: "mount")
    }

    func unmountFolderFlow(_ path: String) async {
        await performMountChange(subcommand: "unmount", path: path, verb: "unmount")
    }

    @discardableResult
    private func performMountChange(subcommand: String, path: String, verb: String) async -> Bool {
        errorMessage = nil
        let folderName = URL(fileURLWithPath: path).lastPathComponent
        let capVerb = verb.prefix(1).uppercased() + verb.dropFirst()
        let pastVerb = "\(capVerb)ed"

        transitionLabel = "Restarting sandbox…"
        let res = await invokeSbox(
            [subcommand, "--", path, "--no-restart", "--json"],
            label: "\(capVerb)ing folder…"
        )
        guard let res else {
            transitionLabel = nil
            return false
        }

        if res.exitCode == 0 {
            let parsed = try? JSONDecoder().decode(MountActionResponse.self, from: res.stdout)
            if subcommand == "mount", parsed?.status == "already_mounted" {
                showToast("Already mounted: \(folderName)")
            } else {
                showToast("\(pastVerb) \(folderName)")
            }
            await refresh(silent: true, waitIfInFlight: true)
            transitionLabel = nil
            return true
        }

        transitionLabel = nil

        if res.exitCode == 25 {
            let prompt = try? JSONDecoder().decode(RestartPromptResponse.self, from: res.stdout)
            let sessions = prompt?.activeSessions ?? (status?.totalActiveSessions ?? 1)
            let confirmed = await confirmFloatingAlert(
                title: "Restart sbox-dev to \(verb) folder?",
                message: "\(sessions) active session(s) connected to sbox-dev. Restarting takes about 10 seconds and ends terminal sessions in the VM.",
                confirmTitle: "Restart & \(capVerb)",
                destructive: true
            )
            guard confirmed else { return false }

            return await runSimpleAction(
                [subcommand, "--", path, "--restart", "--json"],
                label: "Restarting sbox-dev…",
                transition: "Restarting sandbox…",
                successToast: "\(pastVerb) \(folderName)",
                failureFallback: "Failed to \(verb) \(folderName)."
            )
        }

        errorMessage = extractErrorMessage(from: res, fallback: "Failed to \(verb) \(folderName).")
        return false
    }

    // MARK: Settings & Configuration

    func applyAgentChanges() {
        let agents = orderedDraftAgents
        guard !agents.isEmpty else {
            errorMessage = "Select at least one agent."
            return
        }
        hasEditedAgents = false
        openInTerminal(.setAgents(agents))
    }

    func revertAgentChanges() {
        hasEditedAgents = false
        draftAgents = Set(status?.enabledAgents ?? Self.canonicalAgentOrder)
    }

    func setIdleTimeout(_ minutes: Int) async {
        await runSimpleAction(
            ["config", "--idle-timeout", String(minutes), "--json"],
            label: "Updating idle timeout…",
            successToast: minutes == 0 ? "Idle auto-sleep set to Never" : "Idle auto-sleep set to \(minutes) min",
            failureFallback: "Failed to update idle auto-sleep."
        )
    }

    func changeDefaultWorkspaceFlow() async {
        errorMessage = nil
        guard let folderURL = await chooseFolderPanel(
            prompt: "Choose",
            message: "Choose a default workspace folder for sbox-dev"
        ) else { return }

        await performConfigUpdate(
            baseArguments: ["config", "--default-workspace", folderURL.path],
            label: "Updating default folder…",
            restartTitle: "Restart sbox-dev to change default folder?",
            successToast: "Updated default folder to \(folderURL.lastPathComponent)",
            failureFallback: "Failed to update default workspace."
        )
    }

    func applyResourceChanges() async {
        let cpus = clampedCpu(draftCpus)
        let mem = clampedMemory(draftMemoryGib)
        let disk = clampedDisk(draftDiskGib)

        let succeeded = await performConfigUpdate(
            baseArguments: [
                "config",
                "--cpus", String(cpus),
                "--memory", String(mem),
                "--disk", String(disk),
            ],
            label: "Updating VM resources…",
            restartTitle: "Restart sbox-dev to apply VM resources?",
            successToast: "Updated VM resources (\(cpus) CPU, \(mem) GiB, \(disk) GiB)",
            failureFallback: "Failed to update VM resources."
        )
        if succeeded {
            hasEditedResources = false
        }
    }

    @discardableResult
    private func performConfigUpdate(
        baseArguments: [String],
        label: String,
        restartTitle: String,
        successToast: String,
        failureFallback: String
    ) async -> Bool {
        errorMessage = nil
        guard let res = await invokeSbox(baseArguments + ["--no-restart", "--json"], label: label) else {
            return false
        }

        if res.exitCode == 0 {
            showToast(successToast)
            await refresh(silent: true, waitIfInFlight: true)
            return true
        }

        if res.exitCode == 25 {
            let prompt = try? JSONDecoder().decode(RestartPromptResponse.self, from: res.stdout)
            let sessions = prompt?.activeSessions ?? (status?.totalActiveSessions ?? 1)
            let sessionLine = sessions > 0
                ? "\(sessions) active session(s) connected to sbox-dev. Restarting (~8s) will briefly disconnect them."
                : "sbox-dev is currently running and must restart (~8s) to apply these changes."
            let confirmed = await confirmFloatingAlert(
                title: restartTitle,
                message: sessionLine,
                confirmTitle: "Restart & Apply"
            )
            guard confirmed else { return false }

            transitionLabel = "Restarting sandbox…"
            defer { transitionLabel = nil }

            guard let restartRes = await invokeSbox(baseArguments + ["--restart", "--json"], label: "Restarting sbox-dev…") else {
                return false
            }
            if restartRes.exitCode == 0 {
                showToast(successToast)
                await refresh(silent: true, waitIfInFlight: true)
                return true
            }
            errorMessage = extractErrorMessage(from: restartRes, fallback: failureFallback)
            await refresh(silent: true, waitIfInFlight: true)
            return false
        }

        errorMessage = extractErrorMessage(from: res, fallback: failureFallback)
        return false
    }

    /// Strict sandboxes copy a host folder into their own VM; the folder is never mounted into sbox-dev.
    func newStrictSandboxFlow(startingIn folder: String? = nil) async {
        errorMessage = nil
        guard let folderURL = await chooseFolderPanel(
            prompt: "Create",
            message: "Choose a repository folder for a read-only Strict Sandbox",
            startingIn: folder
        ) else { return }
        openInTerminal(.strictCreate(folderPath: folderURL.path))
    }

    func verifySecurityBoundaries() async {
        errorMessage = nil
        guard let res = await invokeSbox(["verify", "sbox-dev"], label: "Verifying security boundaries…") else {
            return
        }

        if res.exitCode == 0 {
            let lines = res.stdoutString
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
            let passLines = lines.filter { $0.hasPrefix("PASS:") || $0.hasPrefix("✓") }
            let summaryLines = passLines.isEmpty ? lines : passLines
            let summary = summaryLines.prefix(10).joined(separator: "\n")
            await infoFloatingAlert(
                title: "Security Boundaries Verified",
                message: summary.isEmpty ? "All sbox-dev security boundary checks passed." : summary,
                style: .informational
            )
        } else {
            let msg = extractErrorMessage(from: res, fallback: "sbox-dev security verification failed.")
            await infoFloatingAlert(
                title: "Security Verification Failed",
                message: msg,
                style: .warning
            )
        }
    }

    func uninstallSboxFlow() async {
        let confirmed = await confirmFloatingAlert(
            title: "Uninstall sbox?",
            message: "This stops and deletes sbox VMs, removes the SSH broker and shell hooks, and uninstalls sbox. Your host workspace folders are not touched.",
            confirmTitle: "Uninstall",
            destructive: true
        )
        guard confirmed else { return }
        openInTerminal(.uninstall)
    }

    // MARK: Port Forwarding

    func addPortForward() async {
        errorMessage = nil
        let trimmed = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Enter a port (e.g. 3000 or 8080:3000)."
            return
        }

        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        let hostPort: Int
        let guestPort: Int
        if parts.count == 1, let p = Int(parts[0]) {
            hostPort = p
            guestPort = p
        } else if parts.count == 2, let hp = Int(parts[0]), let gp = Int(parts[1]) {
            hostPort = hp
            guestPort = gp
        } else {
            errorMessage = "Invalid port format. Use 3000 or 8080:3000."
            return
        }

        guard (1024...65535).contains(hostPort) else {
            errorMessage = "Host port must be between 1024 and 65535."
            return
        }
        guard (1...65535).contains(guestPort) else {
            errorMessage = "Guest port must be between 1 and 65535."
            return
        }
        if let brokerPort = status?.brokerPort, hostPort == brokerPort {
            errorMessage = "Port \(hostPort) is reserved for the sbox SSH broker."
            return
        }

        guard let res = await invokeSbox(
            ["forward", "add", String(hostPort), String(guestPort), "--json"],
            label: "Forwarding port \(hostPort)…"
        ) else { return }

        if res.exitCode == 0 {
            portInput = ""
            showToast("Forwarding localhost:\(hostPort) → \(guestPort)")
            await refresh(silent: true)
        } else {
            errorMessage = extractErrorMessage(from: res, fallback: "Failed to forward port \(hostPort).")
        }
    }

    func removePortForward(_ hostPort: Int) async {
        guard (1024...65535).contains(hostPort) else { return }
        await runSimpleAction(
            ["forward", "remove", String(hostPort), "--json"],
            label: "Stopping forward \(hostPort)…",
            successToast: "Stopped forward on port \(hostPort)",
            failureFallback: "Failed to stop port \(hostPort)."
        )
    }

    func openPortInBrowser(_ hostPort: Int) {
        guard (1024...65535).contains(hostPort),
              let url = URL(string: "http://127.0.0.1:\(hostPort)") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: Folder Launchers

    /// Returns a standardised absolute path, or nil if the input is not absolute.
    nonisolated static func normalisedAbsolutePath(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    nonisolated static func displayPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    nonisolated static func loadRecentFolders() -> [String] {
        let stored = UserDefaults.standard.stringArray(forKey: recentFoldersDefaultsKey) ?? []
        return stored.filter { path in
            var isDir: ObjCBool = false
            return path.hasPrefix("/")
                && FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
                && isDir.boolValue
        }
    }

    func isMounted(_ path: String) -> Bool {
        guard let folder = Self.normalisedAbsolutePath(path) else { return false }
        for mount in status?.mounts ?? [] {
            guard let root = Self.normalisedAbsolutePath(mount) else { continue }
            if folder == root { return true }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if folder.hasPrefix(prefix) { return true }
        }
        return false
    }

    /// Recent folders that are not mounted (mounted ones are listed in their own section).
    var recentFoldersForMenu: [String] {
        Array(recentFolders.filter { !isMounted($0) }.prefix(Self.recentFoldersShownLimit))
    }

    /// Mounted folders for the Folder menu: the default workspace first, then the other mounts.
    var mountedFoldersForMenu: [(path: String, isDefault: Bool)] {
        guard let status else { return [] }
        let defaultPath = status.defaultWorkspace
        var entries: [(path: String, isDefault: Bool)] = []
        var seen = Set<String>()
        let ordered = [defaultPath] + status.mounts.filter { $0 != defaultPath }
        for path in ordered where status.mounts.contains(path) && seen.insert(path).inserted {
            entries.append((path, path == defaultPath))
        }
        return entries
    }

    nonisolated static func isExistingDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// The folder the launch modules act on. Falls back to the default workspace when the chosen
    /// folder no longer exists or is no longer mounted.
    var currentFolder: String? {
        if let stored = storedCurrentFolder,
           Self.isExistingDirectory(stored),
           status == nil || isMounted(stored) {
            return stored
        }
        if let workspace = status?.defaultWorkspace, !workspace.isEmpty {
            return workspace
        }
        return storedCurrentFolder
    }

    /// The current folder's name, shortened in the middle so the Folder pop-up keeps a sensible width.
    var currentFolderName: String {
        guard let folder = currentFolder, !folder.isEmpty else { return "None" }
        let name = URL(fileURLWithPath: folder).lastPathComponent
        guard name.count > 28 else { return name }
        return "\(name.prefix(13))…\(name.suffix(13))"
    }

    func isCurrentFolder(_ path: String) -> Bool {
        guard let current = currentFolder else { return false }
        return Self.normalisedAbsolutePath(current) == Self.normalisedAbsolutePath(path)
    }

    private func recordRecentFolder(_ path: String) {
        var recents = Self.loadRecentFolders().filter { $0 != path }
        recents.insert(path, at: 0)
        recents = Array(recents.prefix(Self.recentFoldersStoredLimit))
        recentFolders = recents
        UserDefaults.standard.set(recents, forKey: Self.recentFoldersDefaultsKey)
    }

    private func setCurrentFolder(_ path: String) {
        storedCurrentFolder = path
        UserDefaults.standard.set(path, forKey: Self.currentFolderDefaultsKey)
        recordRecentFolder(path)
    }

    private func recordLauncher(_ launcher: FolderLauncher) {
        lastLauncher = launcher
        UserDefaults.standard.set(launcher.rawValue, forKey: Self.lastLauncherDefaultsKey)
    }

    /// Makes a folder the pane's current folder. A nil folder shows the folder chooser first.
    /// An unmounted folder is mounted after confirmation, and only becomes current if the mount succeeds.
    func selectFolderFlow(_ folder: String?) async {
        errorMessage = nil
        guard status != nil else {
            errorMessage = "sbox status is unavailable. Try again in a moment."
            return
        }
        var chosen = folder
        if chosen == nil {
            guard let url = await chooseFolderPanel(
                prompt: "Choose",
                message: "Choose a folder for agents and shells to open in"
            ) else { return }
            chosen = url.path
        }
        guard let chosen, let path = Self.normalisedAbsolutePath(chosen) else {
            errorMessage = "Invalid folder path."
            return
        }
        guard Self.isExistingDirectory(path) else {
            errorMessage = "Folder not found: \(Self.displayPath(path))"
            return
        }

        if !isMounted(path) {
            // Ask about access first. The restart question (with the live session count) comes from
            // performMountChange, which tries --no-restart and only restarts after a second confirmation.
            let shown = Self.displayPath(path)
            var message = "This gives agents in \(vmName) read and write access to the folder."
            if status?.vmStatus == "Running" {
                message += " \(vmName) is running, so it restarts to add the folder (about 10 seconds). If agents are connected, you are asked again before it restarts."
            }
            let confirmed = await confirmFloatingAlert(
                title: "Mount \(shown) in \(vmName)?",
                message: message,
                confirmTitle: "Mount",
                destructive: true
            )
            guard confirmed else { return }
            guard await performMountChange(subcommand: "mount", path: path, verb: "mount") else { return }
        }

        setCurrentFolder(path)
    }

    /// Opens a launcher. Folder launchers use the current folder, which was mounted when it was chosen,
    /// so launching never prompts to mount.
    func launch(_ launcher: FolderLauncher) {
        errorMessage = nil
        guard status != nil else {
            errorMessage = "sbox status is unavailable. Try again in a moment."
            return
        }
        switch launcher {
        case .agyDesktop:
            recordLauncher(launcher)
            openAntigravity()
        case .strict:
            recordLauncher(launcher)
            Task { await newStrictSandboxFlow(startingIn: currentFolder) }
        case .claude:
            guard let path = mountedLaunchFolder() else { return }
            record(launcher, folder: path)
            openInTerminal(.agent(name: "claude", directory: path))
        case .codex:
            guard let path = mountedLaunchFolder() else { return }
            record(launcher, folder: path)
            openInTerminal(.agent(name: "codex", directory: path))
        case .agy:
            guard let path = mountedLaunchFolder() else { return }
            record(launcher, folder: path)
            openInTerminal(.agent(name: "agy", directory: path))
        case .shell:
            guard let path = mountedLaunchFolder() else { return }
            record(launcher, folder: path)
            openInTerminal(.shell(directory: path))
        case .claudeDesktop:
            if claudeDesktopNeedsUpdate {
                errorMessage = "Needs Claude Desktop 2.110 or later."
                return
            }
            guard let path = mountedLaunchFolder() else { return }
            record(launcher, folder: path)
            openClaudeDesktop(folder: path)
        }
    }

    /// The current folder if it exists and is mounted in the VM; otherwise sets an error and returns nil.
    private func mountedLaunchFolder() -> String? {
        guard let folder = currentFolder, let path = Self.normalisedAbsolutePath(folder) else {
            errorMessage = "Choose a folder first."
            return nil
        }
        guard Self.isExistingDirectory(path) else {
            errorMessage = "Folder not found: \(Self.displayPath(path))"
            return nil
        }
        guard isMounted(path) else {
            errorMessage = "\(Self.displayPath(path)) is not mounted in \(vmName). Choose it from the Folder menu to mount it."
            return nil
        }
        return path
    }

    private func record(_ launcher: FolderLauncher, folder: String) {
        recordRecentFolder(folder)
        recordLauncher(launcher)
    }

    func openClaudeDesktop(folder: String) {
        guard Self.normalisedAbsolutePath(folder) != nil else {
            errorMessage = "Invalid folder path."
            return
        }
        guard FileManager.default.fileExists(atPath: Self.claudeDesktopAppPath) else {
            errorMessage = "Claude.app not found in /Applications."
            return
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        let encodedFolder = folder.addingPercentEncoding(withAllowedCharacters: allowed) ?? folder
        var components = URLComponents()
        components.scheme = "claude"
        components.host = "code"
        components.path = "/new"
        components.percentEncodedQueryItems = [
            URLQueryItem(name: "ssh_host", value: "sbox"),
            URLQueryItem(name: "ssh_folder", value: encodedFolder),
        ]
        guard let url = components.url else {
            errorMessage = "Failed to build the Claude Desktop link."
            return
        }
        showToast("Opening Claude Desktop (SSH: sbox)…")
        NSWorkspace.shared.open(url)
    }

    func openAntigravity() {
        let appPath = Self.antigravityAppPath
        guard FileManager.default.fileExists(atPath: appPath) else {
            errorMessage = "Antigravity.app not found in /Applications."
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["--ssh-host=sbox"]
        showToast("Opening Antigravity (SSH: sbox)…")
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: config) { [weak self] _, error in
            if let error {
                Task { @MainActor [weak self] in
                    self?.errorMessage = "Failed to open Antigravity: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Quits through NSApp.terminate, so applicationShouldTerminate asks about sessions exactly once.
    func quit() {
        NSApp.terminate(nil)
    }

    /// Asks before quitting while sessions are connected. Uses the latest polled count.
    func confirmQuitIfNeeded() async -> Bool {
        let sessions = status?.totalActiveSessions ?? 0
        guard sessions > 0 else { return true }
        return await confirmFloatingAlert(
            title: "Quit sbox?",
            message: "\(sessions) active session(s) are connected. Quitting stops the SSH broker (host sbox) and disconnects them.",
            confirmTitle: "Quit",
            destructive: true
        )
    }

    func revealInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func destroyStrictVM(_ vm: StrictVM) async {
        errorMessage = nil
        guard Self.isValidStrictName(vm.name) else {
            errorMessage = "Invalid strict sandbox name."
            return
        }

        let confirmed = await confirmFloatingAlert(
            title: "Destroy strict sandbox '\(vm.name)'?",
            message: "This stops and deletes VM '\(vm.name)'. Your host workspace files are not touched, but any changes that exist only inside the VM and have not been exported are lost. Export a patch first if you need them.",
            confirmTitle: "Destroy",
            destructive: true
        )
        guard confirmed else { return }

        await runSimpleAction(
            ["--strict", "destroy", "--name", vm.name],
            label: "Destroying \(vm.name)…",
            successToast: "Destroyed \(vm.name)",
            failureFallback: "Failed to destroy \(vm.name)."
        )
    }

    // MARK: Zero-TCC Terminal Handoff

    func openInTerminal(_ action: TerminalAction) {
        errorMessage = nil
        guard let binary = Self.resolveSboxBinary() else {
            errorMessage = "sbox CLI not found. Install sbox or set SBOX_BIN."
            return
        }
        guard let cliArgs = action.cliArguments else {
            errorMessage = "Invalid sandbox action."
            return
        }

        let tmpDirPath = "\(Self.resolveStateRoot())/tmp"
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                atPath: tmpDirPath,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let tmpURL = URL(fileURLWithPath: tmpDirPath)
            let values = try tmpURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else {
                errorMessage = "Refusing unsafe temp directory for Terminal handoff."
                return
            }
        } catch {
            errorMessage = "Failed to prepare Terminal script directory: \(error.localizedDescription)"
            return
        }

        let scriptPath = "\(tmpDirPath)/sbox-action-\(UUID().uuidString.lowercased()).command"
        let quotedCmd = ([Self.shellQuote(binary)] + cliArgs.map { Self.shellQuote($0) }).joined(separator: " ")
        let cdLine: String
        if let dir = action.workingDirectory {
            cdLine = "cd \(Self.shellQuote(dir)) || exit 1\n"
        } else {
            cdLine = ""
        }
        let script = """
        #!/bin/sh
        export PATH=\(Self.shellQuote(Self.explicitPathEnv))
        rm -f "$0"
        \(cdLine)\(quotedCmd)
        _rc=$?
        if [ "$_rc" -ne 0 ]; then
          printf '\\n[sbox exited with code %s. Press Enter to close.] ' "$_rc"
          read -r _dummy
        fi
        """

        let fd = Darwin.open(scriptPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o700)
        guard fd >= 0 else {
            errorMessage = "Failed to create Terminal launcher script."
            return
        }

        let bytes = Array(script.utf8)
        let writeOK = bytes.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var total = 0
            while total < bytes.count {
                let written = Darwin.write(fd, base.advanced(by: total), bytes.count - total)
                if written <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                total += written
            }
            return true
        }
        Darwin.close(fd)

        guard writeOK else {
            try? fm.removeItem(atPath: scriptPath)
            errorMessage = "Failed to write Terminal launcher script."
            return
        }

        NSWorkspace.shared.open(URL(fileURLWithPath: scriptPath))
    }

    // MARK: Floating AppKit Dialogs

    private func confirmFloatingAlert(
        title: String,
        message: String,
        confirmTitle: String,
        destructive: Bool = false
    ) async -> Bool {
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = title
                    alert.informativeText = message
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: confirmTitle)
                    alert.addButton(withTitle: "Cancel")
                    // Cancel is the default (Return) button; the confirm action must be clicked deliberately.
                    alert.buttons[0].keyEquivalent = ""
                    alert.buttons[1].keyEquivalent = "\r"
                    alert.buttons[0].hasDestructiveAction = destructive
                    alert.window.level = .floating
                    let response = alert.runModal()
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
            }
        }
    }

    private func infoFloatingAlert(title: String, message: String, style: NSAlert.Style) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = title
                    alert.informativeText = message
                    alert.alertStyle = style
                    alert.addButton(withTitle: "OK")
                    alert.window.level = .floating
                    _ = alert.runModal()
                    continuation.resume()
                }
            }
        }
    }

    private func chooseFolderPanel(prompt: String, message: String, startingIn folder: String? = nil) async -> URL? {
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NSApp.activate(ignoringOtherApps: true)
                    let panel = NSOpenPanel()
                    panel.level = .floating
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    panel.canCreateDirectories = false
                    panel.prompt = prompt
                    panel.message = message
                    if let folder, Self.isExistingDirectory(folder) {
                        panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true)
                    }
                    let response = panel.runModal()
                    continuation.resume(returning: response == .OK ? panel.url : nil)
                }
            }
        }
    }

    // MARK: Feedback Helpers

    private func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    private func extractErrorMessage(from result: CommandResult, fallback: String) -> String {
        for data in [result.stdout, result.stderr] where !data.isEmpty {
            if let parsed = try? JSONDecoder().decode(MountActionResponse.self, from: data) {
                if let msg = parsed.error ?? parsed.message, !msg.isEmpty {
                    return msg
                }
            }
        }
        let err = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !err.isEmpty { return err }
        let out = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty { return out }
        return fallback
    }
}

// MARK: - Root Pane Container

struct SboxPopoverView: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        SboxControlPaneView(viewModel: viewModel)
            .background(
                WindowKeyObserver(
                    onBecomeKey: { viewModel.handleWindowBecomeKey() },
                    onResignKey: { viewModel.handleWindowResignKey() }
                )
                .frame(width: 0, height: 0)
            )
    }
}

// MARK: - Control Centre Pane

private enum PaneMetrics {
    static let width: CGFloat = 320
    static let padding: CGFloat = 16
    static let sectionSpacing: CGFloat = 12
    static let moduleDiameter: CGFloat = 44
}

private struct SboxControlPaneView: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: PaneMetrics.sectionSpacing) {
            PaneHeaderView(viewModel: viewModel)
            PaneNoticesView(viewModel: viewModel)
            Divider()
            FolderPickerRow(viewModel: viewModel)
            LaunchModuleGrid(viewModel: viewModel)
            Divider()
            PaneFooterRows(viewModel: viewModel)
        }
        .padding(PaneMetrics.padding)
        .frame(width: PaneMetrics.width)
    }
}

// MARK: Header

private struct PaneHeaderView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var status: SboxStatus? { viewModel.status }

    private var subtitle: String {
        if let transition = viewModel.transitionLabel {
            return transition
        }
        if viewModel.isBusy, let label = viewModel.busyLabel {
            return label
        }
        if viewModel.isTransientBroken {
            return "Updating \(viewModel.vmName)…"
        }
        if viewModel.isStatusDegraded {
            return "Status unavailable"
        }
        guard let status else { return "Checking status…" }
        if !status.enabled {
            return "Agents run directly on your Mac"
        }
        if viewModel.isBrokenConfirmed {
            return "\(viewModel.vmName) needs attention"
        }
        switch status.vmStatus {
        case "Running":
            let count = status.totalActiveSessions
            guard count > 0 else { return "\(viewModel.vmName) running" }
            return "\(viewModel.vmName) running · \(count) session\(count == 1 ? "" : "s")"
        case "Stopped", "Absent", "NotCreated":
            return "\(viewModel.vmName) sleeping"
        default:
            return "\(viewModel.vmName) \(status.vmStatus.lowercased())"
        }
    }

    private var subtitleIsWarning: Bool {
        viewModel.transitionLabel == nil
            && !viewModel.isTransientBroken
            && (viewModel.isStatusDegraded || viewModel.isBrokenConfirmed)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("sbox")
                    .font(.headline)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(subtitleIsWarning ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            if viewModel.isBusy || viewModel.transitionLabel != nil {
                ProgressView()
                    .controlSize(.small)
                    .help(viewModel.busyLabel ?? "Working…")
            }

            Toggle("Sandboxing", isOn: Binding(
                get: { viewModel.enabled },
                set: { newValue in
                    Task { await viewModel.setGlobalEnabled(newValue) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(viewModel.isBusy || !viewModel.canControlSandbox)
            .help(viewModel.enabled
                  ? "Turn off sandboxing. New agent sessions then run directly on your Mac."
                  : "Turn on sandboxing. New agent sessions then run in \(viewModel.vmName).")
        }
    }
}

// MARK: Notices

private struct PaneNoticesView: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        if viewModel.cliRemoved {
            NoticeBox(systemImage: "exclamationmark.triangle.fill", tint: .orange) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("The sbox command was removed (for example by brew uninstall), but its VMs, SSH host, shell hooks and this app are still installed.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Finish Uninstalling sbox…") {
                        Task { await viewModel.uninstallSboxFlow() }
                    }
                    .controlSize(.small)
                }
            }
        }

        if viewModel.isStatusDegraded && viewModel.transitionLabel == nil {
            NoticeBox(systemImage: "exclamationmark.triangle.fill", tint: .orange) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("sbox is not responding. Last checked \(viewModel.lastCheckedText).")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Retry") {
                        Task { await viewModel.refresh(silent: false) }
                    }
                    .controlSize(.small)
                }
            }
        }

        MessageNotice(viewModel: viewModel)
    }
}

/// The current error (dismissable) or confirmation message, shared by the pane and Settings.
private struct MessageNotice: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        if let error = viewModel.errorMessage {
            NoticeBox(systemImage: "exclamationmark.octagon.fill", tint: .red) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(error)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        viewModel.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
            }
        } else if let toast = viewModel.toastMessage {
            NoticeBox(systemImage: "checkmark.circle.fill", tint: .green) {
                Text(toast)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct NoticeBox<Content: View>: View {
    let systemImage: String
    let tint: Color
    @ViewBuilder let content: Content

    var body: some View {
        GroupBox {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.callout)
            .padding(4)
        }
    }
}

// MARK: Folder

private struct FolderPickerRow: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        HStack(spacing: 8) {
            Text("Folder")
                .accessibilityHidden(true)
            Spacer(minLength: 8)
            Menu {
                let recents = viewModel.recentFoldersForMenu
                if !recents.isEmpty {
                    Section("Recent") {
                        ForEach(recents, id: \.self) { path in
                            folderItem(path: path, title: "\(SboxViewModel.displayPath(path)) (not mounted)")
                        }
                    }
                }

                Section("Mounted in \(viewModel.vmName)") {
                    ForEach(viewModel.mountedFoldersForMenu, id: \.path) { entry in
                        folderItem(
                            path: entry.path,
                            title: entry.isDefault
                                ? "\(SboxViewModel.displayPath(entry.path)) (default)"
                                : SboxViewModel.displayPath(entry.path)
                        )
                    }
                }

                Divider()

                Button("Choose Folder…") {
                    Task { await viewModel.selectFolderFlow(nil) }
                }
            } label: {
                Text(viewModel.currentFolderName)
                    .lineLimit(1)
            }
            .fixedSize()
            .help(viewModel.currentFolder.map { "Agents and shells open in \(SboxViewModel.displayPath($0))" } ?? "Choose a folder")
            .accessibilityLabel("Folder")
            .accessibilityValue(viewModel.currentFolderName)
        }
        .disabled(viewModel.isBusy || !viewModel.canControlSandbox || !viewModel.enabled)
    }

    private func folderItem(path: String, title: String) -> some View {
        Toggle(title, isOn: Binding(
            get: { viewModel.isCurrentFolder(path) },
            set: { _ in
                Task { await viewModel.selectFolderFlow(path) }
            }
        ))
    }
}

// MARK: Launch Modules

private struct LaunchModule: Identifiable {
    let id: String
    let caption: String
    let systemImage: String
    let accessibilityLabel: String
    let help: String
    let isAvailable: Bool
    let isProminent: Bool
    let action: () -> Void
}

private struct LaunchModuleGrid: View {
    @ObservedObject var viewModel: SboxViewModel

    private var folderShown: String {
        viewModel.currentFolder.map(SboxViewModel.displayPath) ?? "the current folder"
    }

    /// Why no module can act right now, whether or not sandboxing is on.
    private var appBlocker: String? {
        if viewModel.cliRemoved { return "The sbox command is not installed" }
        if viewModel.status == nil { return "sbox status is unavailable" }
        if viewModel.isBusy || viewModel.transitionLabel != nil { return viewModel.busyLabel ?? "Please wait" }
        return nil
    }

    /// Why modules that run in sbox-dev cannot launch right now, or nil when sbox is ready.
    private var globalBlocker: String? {
        if let blocker = appBlocker { return blocker }
        if !viewModel.enabled { return "Turn on sandboxing to launch" }
        return nil
    }

    private func module(
        _ launcher: FolderLauncher?,
        id: String,
        caption: String,
        systemImage: String,
        accessibilityLabel: String,
        readyHelp: String,
        blocker: String?,
        needsSandboxOn: Bool = true
    ) -> LaunchModule {
        // A module that is never available (no launcher) always explains why, whatever sbox's state.
        let general = needsSandboxOn ? globalBlocker : appBlocker
        let reason = launcher == nil ? blocker : (general ?? blocker)
        return LaunchModule(
            id: id,
            caption: caption,
            systemImage: systemImage,
            accessibilityLabel: accessibilityLabel,
            help: reason ?? readyHelp,
            isAvailable: reason == nil,
            isProminent: reason == nil && launcher != nil && launcher == viewModel.lastLauncher,
            action: { if let launcher { viewModel.launch(launcher) } }
        )
    }

    private func agentBlocker(_ agent: String) -> String? {
        viewModel.isAgentEnabled(agent)
            ? nil
            : "Enable \(SboxViewModel.agentDisplayName(agent)) in Settings"
    }

    private var rows: [[LaunchModule]] {
        let claudeDesktopBlocker: String? = {
            if !viewModel.claudeDesktopInstalled { return "Claude Desktop not installed" }
            if viewModel.claudeDesktopNeedsUpdate { return "Needs Claude Desktop 2.110 or later" }
            return agentBlocker("claude")
        }()
        let antigravityBlocker: String? = {
            if !viewModel.antigravityDesktopInstalled { return "Antigravity not installed" }
            return agentBlocker("agy")
        }()

        return [
            [
                module(.claude, id: "claude", caption: "Claude Code", systemImage: "terminal",
                       accessibilityLabel: "Open Claude Code in Terminal",
                       readyHelp: "Open Claude Code in Terminal in \(folderShown)",
                       blocker: agentBlocker("claude")),
                module(.claudeDesktop, id: "claudeDesktop", caption: "Claude Desktop", systemImage: "macwindow",
                       accessibilityLabel: "Open Claude Desktop",
                       readyHelp: "Open Claude Desktop over SSH in \(folderShown)",
                       blocker: claudeDesktopBlocker),
            ],
            [
                module(.codex, id: "codex", caption: "Codex", systemImage: "terminal",
                       accessibilityLabel: "Open Codex in Terminal",
                       readyHelp: "Open Codex in Terminal in \(folderShown)",
                       blocker: agentBlocker("codex")),
                module(nil, id: "codexDesktop", caption: "Codex Desktop", systemImage: "macwindow",
                       accessibilityLabel: "Open Codex Desktop",
                       readyHelp: "",
                       blocker: "Not supported yet"),
            ],
            [
                module(.agy, id: "agy", caption: "Antigravity CLI", systemImage: "terminal",
                       accessibilityLabel: "Open Antigravity CLI in Terminal",
                       readyHelp: "Open Antigravity CLI in Terminal in \(folderShown)",
                       blocker: agentBlocker("agy")),
                module(.agyDesktop, id: "agyDesktop", caption: "Antigravity", systemImage: "macwindow",
                       accessibilityLabel: "Open Antigravity Desktop",
                       readyHelp: "Open Antigravity Desktop over SSH. Choose the folder in Antigravity.",
                       blocker: antigravityBlocker),
            ],
            [
                module(.shell, id: "shell", caption: "Sandbox Shell", systemImage: "apple.terminal",
                       accessibilityLabel: "Open a shell in \(viewModel.vmName)",
                       readyHelp: "Open a shell in \(viewModel.vmName) in \(folderShown)",
                       blocker: nil),
                module(.strict, id: "strict", caption: "Strict Sandbox…", systemImage: "lock.shield",
                       accessibilityLabel: "New strict sandbox",
                       readyHelp: "Choose a repository folder for a read-only strict sandbox. Nothing is mounted into \(viewModel.vmName).",
                       blocker: nil,
                       needsSandboxOn: false),
            ],
        ]
    }

    var body: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 16) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(row) { item in
                        Button(action: item.action) {
                            Label(item.caption, systemImage: item.systemImage)
                        }
                        .buttonStyle(ControlModuleButtonStyle(isProminent: item.isProminent))
                        .disabled(!item.isAvailable)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(item.accessibilityLabel)
                        .accessibilityHint(item.isAvailable ? "" : item.help)
                        .help(item.help)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// Control Centre style module: a round icon with a caption underneath. Built on a real Button,
/// so it keeps keyboard focus, accessibility and the standard disabled state.
private struct ControlModuleButtonStyle: ButtonStyle {
    let isProminent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(ControlModuleLabelStyle(isPressed: configuration.isPressed, isProminent: isProminent))
    }
}

private struct ControlModuleLabelStyle: LabelStyle {
    let isPressed: Bool
    let isProminent: Bool

    func makeBody(configuration: Configuration) -> some View {
        ControlModuleLabel(
            icon: configuration.icon,
            title: configuration.title,
            isPressed: isPressed,
            isProminent: isProminent
        )
    }
}

private struct ControlModuleLabel<Icon: View, Title: View>: View {
    let icon: Icon
    let title: Title
    let isPressed: Bool
    let isProminent: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    private var circleFill: AnyShapeStyle {
        if isProminent && isEnabled {
            return AnyShapeStyle(Color.accentColor.opacity(isPressed ? 0.75 : 1))
        }
        return isPressed ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.quaternary)
    }

    private var iconStyle: AnyShapeStyle {
        if !isEnabled { return AnyShapeStyle(.tertiary) }
        if isProminent { return AnyShapeStyle(Color(nsColor: .alternateSelectedControlTextColor)) }
        return AnyShapeStyle(.primary)
    }

    var body: some View {
        VStack(spacing: 8) {
            icon
                .font(.title2)
                .foregroundStyle(iconStyle)
                .frame(width: PaneMetrics.moduleDiameter, height: PaneMetrics.moduleDiameter)
                .background(Circle().fill(circleFill))
                .overlay {
                    if contrast == .increased {
                        Circle().strokeBorder(Color(nsColor: .separatorColor))
                    }
                }
            title
                .font(.caption)
                .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

// MARK: Footer Rows

private struct PaneFooterRows: View {
    @ObservedObject var viewModel: SboxViewModel

    private var vmRunning: Bool {
        viewModel.status?.vmStatus == "Running"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            footerRow(vmRunning ? "Sleep \(viewModel.vmName)" : "Wake \(viewModel.vmName)") {
                Task {
                    if vmRunning {
                        await viewModel.sleepVM()
                    } else {
                        await viewModel.wakeVM()
                    }
                }
            }
            .disabled(viewModel.isBusy || !viewModel.enabled || !viewModel.canControlSandbox)

            footerRow(
                "Settings…",
                shortcut: "⌘,",
                badge: viewModel.status?.staleImage == true ? "Update available" : nil
            ) {
                viewModel.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)

            footerRow("Quit sbox", shortcut: "⌘Q") {
                viewModel.quit()
            }
            .keyboardShortcut("q", modifiers: .command)
            .help("Quits the menu bar app and stops the Host sbox SSH broker")
        }
    }

    private func footerRow(
        _ title: String,
        shortcut: String? = nil,
        badge: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 8)
                if let badge {
                    Text(badge)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let shortcut {
                    Text(shortcut)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }
}

// MARK: - Settings Window

private enum SettingsTab: CaseIterable {
    case agents
    case folders
    case strict
    case ports
    case vm
    case maintenance

    var title: String {
        switch self {
        case .agents: return "Agents"
        case .folders: return "Folders"
        case .strict: return "Strict Sandboxes"
        case .ports: return "Port Forwarding"
        case .vm: return "VM"
        case .maintenance: return "Maintenance"
        }
    }

    var systemImage: String {
        switch self {
        case .agents: return "person.2"
        case .folders: return "folder"
        case .strict: return "lock.shield"
        case .ports: return "network"
        case .vm: return "cpu"
        case .maintenance: return "wrench.and.screwdriver"
        }
    }

    @MainActor
    func makeView(_ viewModel: SboxViewModel) -> AnyView {
        let content: AnyView
        switch self {
        case .agents: content = AnyView(AgentsSettingsView(viewModel: viewModel))
        case .folders: content = AnyView(FoldersSettingsView(viewModel: viewModel))
        case .strict: content = AnyView(StrictSandboxesSettingsView(viewModel: viewModel))
        case .ports: content = AnyView(PortForwardingSettingsView(viewModel: viewModel))
        case .vm: content = AnyView(VMSettingsView(viewModel: viewModel))
        case .maintenance: content = AnyView(MaintenanceSettingsView(viewModel: viewModel))
        }
        return AnyView(content.frame(width: 540, height: 420))
    }
}

/// A standard Settings window with toolbar tabs, each hosting a grouped SwiftUI Form.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private weak var viewModel: SboxViewModel?

    func show(viewModel: SboxViewModel) {
        self.viewModel = viewModel
        let window = self.window ?? makeWindow(viewModel: viewModel)
        viewModel.settingsWillOpen()
        // A menu bar (LSUIElement) app's windows can be lost behind other apps; become a regular
        // app (Dock icon, ⌘Tab) while Settings is open.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(viewModel: SboxViewModel) -> NSWindow {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for tab in SettingsTab.allCases {
            let host = NSHostingController(rootView: tab.makeView(viewModel))
            host.title = tab.title
            let item = NSTabViewItem(viewController: host)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.systemImage, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }

        let window = SettingsWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        return window
    }

    func windowWillClose(_ notification: Notification) {
        viewModel?.settingsDidClose()
        NSApp.setActivationPolicy(.accessory)
    }
}

/// Handles ⌘W and ⌘Q itself, because a menu bar app may have no main menu to provide them.
private final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "w":
                performClose(nil)
                return true
            case "q":
                NSApp.terminate(nil)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Shows the busy state and the current error or confirmation at the top of a Settings form.
private struct SettingsMessagesSection: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        if viewModel.isBusy || viewModel.errorMessage != nil || viewModel.toastMessage != nil {
            Section {
                if viewModel.isBusy {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(viewModel.busyLabel ?? "Working…")
                            .foregroundStyle(.secondary)
                    }
                }
                if let error = viewModel.errorMessage {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                        Text(error)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("Dismiss") {
                            viewModel.errorMessage = nil
                        }
                        .controlSize(.small)
                    }
                } else if let toast = viewModel.toastMessage {
                    Label {
                        Text(toast)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
            }
        }
    }
}

private struct AgentsSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var controlsDisabled: Bool {
        viewModel.isBusy || viewModel.status == nil
    }

    var body: some View {
        Form {
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                Toggle("Claude Code (claude)", isOn: viewModel.agentBinding("claude"))
                Toggle("Codex CLI (codex)", isOn: viewModel.agentBinding("codex"))
                Toggle("Antigravity (agy)", isOn: viewModel.agentBinding("agy"))
            } header: {
                Text("Enabled agents")
            } footer: {
                Text(viewModel.draftAgents.isEmpty
                     ? "Select at least one agent."
                     : "Newly enabled agents install into the base image and open sign-in in Terminal.")
                    .foregroundStyle(viewModel.draftAgents.isEmpty ? Color.orange : Color.secondary)
            }
            .disabled(controlsDisabled)

            Section {
                HStack {
                    Spacer()
                    Button("Revert") {
                        viewModel.revertAgentChanges()
                    }
                    .disabled(!viewModel.hasAgentChanges || viewModel.isBusy)
                    Button("Apply Changes…") {
                        viewModel.applyAgentChanges()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!viewModel.hasAgentChanges || viewModel.draftAgents.isEmpty || viewModel.isBusy)
                }
            }

            Section("Sign-in") {
                LabeledContent {
                    Button("Sign In…") {
                        viewModel.openInTerminal(.login)
                    }
                } label: {
                    Text("Sign in to agents")
                    Text("Opens in Terminal")
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct FoldersSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var status: SboxStatus? { viewModel.status }

    private var mounts: [(path: String, isDefault: Bool)] {
        viewModel.mountedFoldersForMenu
    }

    var body: some View {
        Form {
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                LabeledContent {
                    Button("Change…") {
                        Task { await viewModel.changeDefaultWorkspaceFlow() }
                    }
                    .disabled(viewModel.isBusy || status == nil)
                } label: {
                    Text("Default folder")
                    Text(SboxViewModel.displayPath(status?.defaultWorkspace ?? "~/sbox-workspace"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } footer: {
                Text("The folder sbox opens in when you have not chosen another one.")
                    .foregroundStyle(.secondary)
            }

            Section("Mounted in \(viewModel.vmName)") {
                if mounts.isEmpty {
                    Text("No folders are mounted.")
                        .foregroundStyle(.secondary)
                }
                ForEach(mounts, id: \.path) { entry in
                    HStack(spacing: 8) {
                        Label {
                            Text(SboxViewModel.displayPath(entry.path))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } icon: {
                            Image(systemName: entry.isDefault ? "folder.fill" : "folder")
                        }
                        if entry.isDefault {
                            Text("Default")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("Show in Finder") {
                            viewModel.revealInFinder(entry.path)
                        }
                        .controlSize(.small)
                        if !entry.isDefault {
                            Button("Unmount") {
                                Task { await viewModel.unmountFolderFlow(entry.path) }
                            }
                            .controlSize(.small)
                            .disabled(viewModel.isBusy)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Mount Folder…") {
                        Task { await viewModel.mountFolderFlow() }
                    }
                    .disabled(viewModel.isBusy || status == nil)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct StrictSandboxesSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var vms: [StrictVM] { viewModel.status?.strictVms ?? [] }

    var body: some View {
        Form {
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                if vms.isEmpty {
                    Text("No strict sandboxes.")
                        .foregroundStyle(.secondary)
                }
                ForEach(vms) { vm in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(vm.name)
                            Text("\(vm.status) · \(SboxViewModel.displayPath(vm.workspace))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Button("Export Patch…") {
                            viewModel.openInTerminal(.strictExportPatch(name: vm.name))
                        }
                        .controlSize(.small)
                        .help("Export the sandbox's changes as a patch in Terminal")
                        Button("Destroy…", role: .destructive) {
                            Task { await viewModel.destroyStrictVM(vm) }
                        }
                        .controlSize(.small)
                        .disabled(viewModel.isBusy)
                    }
                }
                HStack {
                    Spacer()
                    Button("New Strict Sandbox…") {
                        Task { await viewModel.newStrictSandboxFlow() }
                    }
                    .disabled(viewModel.isBusy)
                }
            } header: {
                Text("Strict sandboxes")
            } footer: {
                Text("A strict sandbox is a separate VM with a read-only copy of one repository. Export a patch to bring its changes back.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct PortForwardingSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var forwards: [PortForward] { viewModel.status?.forwards ?? [] }

    var body: some View {
        Form {
            SettingsMessagesSection(viewModel: viewModel)

            Section("Active forwards") {
                if forwards.isEmpty {
                    Text("No ports are forwarded.")
                        .foregroundStyle(.secondary)
                }
                ForEach(forwards) { forward in
                    HStack(spacing: 8) {
                        Text("localhost:\(forward.hostPort) → \(viewModel.vmName):\(forward.guestPort)")
                            .monospacedDigit()
                        Spacer(minLength: 8)
                        Button("Open in Browser") {
                            viewModel.openPortInBrowser(forward.hostPort)
                        }
                        .controlSize(.small)
                        Button("Stop") {
                            Task { await viewModel.removePortForward(forward.hostPort) }
                        }
                        .controlSize(.small)
                        .disabled(viewModel.isBusy)
                    }
                }
            }

            Section {
                HStack(spacing: 8) {
                    TextField("Port", text: $viewModel.portInput, prompt: Text("3000 or 8080:3000"))
                        .onSubmit {
                            Task { await viewModel.addPortForward() }
                        }
                    Button("Add") {
                        Task { await viewModel.addPortForward() }
                    }
                }
                .disabled(viewModel.isBusy || !viewModel.enabled)
            } header: {
                Text("Add a forward")
            } footer: {
                Text(viewModel.enabled
                     ? "Enter a port, or host:guest to use a different port on your Mac."
                     : "Turn on sandboxing to forward ports.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct VMSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var controlsDisabled: Bool {
        viewModel.isBusy || viewModel.status == nil
    }

    private var currentIdleTimeout: Int {
        viewModel.status?.idleTimeoutMinutes ?? 45
    }

    private let presetIdleTimeouts = [15, 30, 45, 60, 0]

    var body: some View {
        Form {
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                resourceRow("CPUs", value: "\(viewModel.draftCpus)") {
                    Stepper("CPUs", value: viewModel.draftCpusBinding, in: 1...viewModel.maxHostCpus)
                }
                resourceRow("Memory", value: "\(viewModel.draftMemoryGib) GiB") {
                    Stepper("Memory", value: viewModel.draftMemoryBinding, in: 2...viewModel.maxVmMemoryGib)
                }
                resourceRow("Disk", value: "\(viewModel.draftDiskGib) GiB") {
                    Stepper("Disk", value: viewModel.draftDiskBinding, in: viewModel.minVmDiskGib...2000, step: 10)
                }
                HStack {
                    Spacer()
                    Button("Apply Resources…") {
                        Task { await viewModel.applyResourceChanges() }
                    }
                    .disabled(!viewModel.hasResourceChanges || viewModel.isBusy)
                }
            } header: {
                Text("\(viewModel.vmName) resources")
            } footer: {
                Text("Applying new resources restarts \(viewModel.vmName). Disk size can only grow.")
                    .foregroundStyle(.secondary)
            }
            .disabled(controlsDisabled)

            Section {
                Picker("Idle auto-sleep", selection: viewModel.idleTimeoutBinding) {
                    Text("15 minutes").tag(15)
                    Text("30 minutes").tag(30)
                    Text("45 minutes").tag(45)
                    Text("60 minutes").tag(60)
                    Text("Never").tag(0)
                    if !presetIdleTimeouts.contains(currentIdleTimeout) {
                        Text("\(currentIdleTimeout) minutes").tag(currentIdleTimeout)
                    }
                }
                .disabled(controlsDisabled)
            } header: {
                Text("Sleep")
            } footer: {
                Text("\(viewModel.vmName) sleeps after this long with no sessions, and wakes automatically when you connect.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func resourceRow<S: View>(_ title: String, value: String, @ViewBuilder stepper: () -> S) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(value)
                    .monospacedDigit()
                stepper()
                    .labelsHidden()
            }
        }
    }
}

private struct MaintenanceSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var status: SboxStatus? { viewModel.status }

    var body: some View {
        Form {
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                LabeledContent("Version", value: status?.sboxVersion ?? "Unknown")

                LabeledContent {
                    Button("Update…") {
                        viewModel.openInTerminal(.update)
                    }
                } label: {
                    Text("Base image")
                    Text(status?.staleImage == true ? "Update available. Opens in Terminal." : "Opens in Terminal")
                }

                LabeledContent {
                    Button("Rebuild…") {
                        viewModel.openInTerminal(.refresh)
                    }
                } label: {
                    Text("Rebuild \(viewModel.vmName)")
                    Text("Opens in Terminal")
                }

                LabeledContent {
                    Button("Verify") {
                        Task { await viewModel.verifySecurityBoundaries() }
                    }
                    .disabled(viewModel.isBusy)
                } label: {
                    Text("Security boundaries")
                    Text("Checks that \(viewModel.vmName) is isolated as expected")
                }
            }

            Section {
                LabeledContent {
                    Button("Uninstall…", role: .destructive) {
                        Task { await viewModel.uninstallSboxFlow() }
                    }
                    .disabled(viewModel.isBusy)
                } label: {
                    Text("Uninstall sbox")
                    Text("Removes sbox VMs, the SSH broker and shell hooks. Your folders are not touched.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Window Key Polling Observer (Ventura 13+ Fix)

private struct WindowKeyObserver: NSViewRepresentable {
    let onBecomeKey: @MainActor () -> Void
    let onResignKey: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onBecomeKey: onBecomeKey, onResignKey: onResignKey)
    }

    func makeNSView(context: Context) -> ObserverNSView {
        let view = ObserverNSView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        context.coordinator.onBecomeKey = onBecomeKey
        context.coordinator.onResignKey = onResignKey
    }

    final class ObserverNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }

    @MainActor
    final class Coordinator {
        var onBecomeKey: @MainActor () -> Void
        var onResignKey: @MainActor () -> Void
        private weak var observedWindow: NSWindow?
        private var becomeTask: Task<Void, Never>?
        private var resignTask: Task<Void, Never>?

        init(onBecomeKey: @escaping @MainActor () -> Void, onResignKey: @escaping @MainActor () -> Void) {
            self.onBecomeKey = onBecomeKey
            self.onResignKey = onResignKey
        }

        deinit {
            becomeTask?.cancel()
            resignTask?.cancel()
        }

        func attach(to window: NSWindow?) {
            if observedWindow === window { return }
            becomeTask?.cancel()
            resignTask?.cancel()
            becomeTask = nil
            resignTask = nil
            observedWindow = window

            guard let window else {
                onResignKey()
                return
            }

            if window.isKeyWindow {
                onBecomeKey()
            }

            becomeTask = Task { @MainActor [weak self, weak window] in
                guard let window else { return }
                for await _ in NotificationCenter.default.notifications(
                    named: NSWindow.didBecomeKeyNotification,
                    object: window
                ) {
                    self?.onBecomeKey()
                }
            }
            resignTask = Task { @MainActor [weak self, weak window] in
                guard let window else { return }
                for await _ in NotificationCenter.default.notifications(
                    named: NSWindow.didResignKeyNotification,
                    object: window
                ) {
                    self?.onResignKey()
                }
            }
        }
    }
}
