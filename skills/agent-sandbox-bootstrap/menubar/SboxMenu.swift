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

enum ActivePage: Sendable {
    case main
    case settings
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        BrokerSupervisor.shared.startIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        BrokerSupervisor.shared.stopAndWait(timeout: 2.0)
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler {
            BrokerSupervisor.shared.stopAndWait(timeout: 2.0)
            NSApp.terminate(nil)
        }
        termSrc.resume()
        sigtermSource = termSrc

        signal(SIGINT, SIG_IGN)
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler {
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

    @Published var status: SboxStatus?
    @Published var isBusy: Bool = false
    @Published var busyLabel: String?
    @Published var transitionLabel: String?
    @Published var errorMessage: String?
    @Published var cliRemoved: Bool = false
    @Published var toastMessage: String?
    @Published var portInput: String = ""
    @Published var activePage: ActivePage = .main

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
    private var isPresentingModal: Bool = false
    private var resetPageOnNextOpen: Bool = false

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

    var orderedEnabledAgents: [String] {
        let enabledSet = Set(status?.enabledAgents ?? [])
        return Self.canonicalAgentOrder.filter { enabledSet.contains($0) }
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

    var antigravityDesktopAvailable: Bool {
        (status?.enabledAgents.contains("agy") ?? false)
            && FileManager.default.fileExists(atPath: Self.antigravityAppPath)
    }

    var formattedEnabledAgents: String {
        Self.formatAgentList(status?.enabledAgents ?? [])
    }

    var orderedDraftAgents: [String] {
        Self.canonicalAgentOrder.filter { draftAgents.contains($0) }
    }

    var hasAgentChanges: Bool {
        let current = Set(status?.enabledAgents ?? Self.canonicalAgentOrder)
        return draftAgents != current
    }

    var hasNewlyAddedAgents: Bool {
        let current = Set(status?.enabledAgents ?? Self.canonicalAgentOrder)
        return !draftAgents.subtracting(current).isEmpty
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
        BrokerSupervisor.shared.startIfNeeded()
        Task { [weak self] in
            await self?.refresh(silent: true)
        }
        startBackgroundRefresh()
    }

    // MARK: Formatting & Bounds Helpers

    nonisolated static func formatAgentList(_ agents: [String]) -> String {
        let knownSet = Set(agents)
        var ordered = canonicalAgentOrder.filter { knownSet.contains($0) }
        for agent in agents where !canonicalAgentOrder.contains(agent) && !ordered.contains(agent) {
            ordered.append(agent)
        }

        let displayNames = ordered.map { agent -> String in
            agent == "claude" ? "Claude" : agentDisplayName(agent)
        }

        switch displayNames.count {
        case 0:
            return ""
        case 1:
            return displayNames[0]
        case 2:
            return "\(displayNames[0]) & \(displayNames[1])"
        default:
            return displayNames.dropLast().joined(separator: ", ") + " & " + displayNames[displayNames.count - 1]
        }
    }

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

    // MARK: Navigation & Window Lifecycle

    func openSettings() {
        if let status {
            syncDrafts(from: status)
        }
        activePage = .settings
    }

    func backToMain(resetAgents: Bool = false) {
        if resetAgents {
            hasEditedAgents = false
        }
        hasEditedResources = false
        if let status {
            syncDrafts(from: status)
        }
        activePage = .main
    }

    func handleWindowBecomeKey() {
        if resetPageOnNextOpen {
            resetPageOnNextOpen = false
            backToMain(resetAgents: true)
        }
        startPolling()
    }

    func handleWindowResignKey() {
        stopPolling()
        if isPresentingModal {
            resetPageOnNextOpen = true
        } else {
            backToMain(resetAgents: true)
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

    private func runSimpleAction(
        _ arguments: [String],
        label: String,
        transition: String? = nil,
        successToast: String,
        failureFallback: String
    ) async {
        errorMessage = nil
        if let transition {
            transitionLabel = transition
        }
        defer {
            if transition != nil {
                transitionLabel = nil
            }
        }
        guard let res = await invokeSbox(arguments, label: label) else { return }
        if res.exitCode == 0 {
            showToast(successToast)
        } else {
            errorMessage = extractErrorMessage(from: res, fallback: failureFallback)
        }
        await refresh(silent: true, waitIfInFlight: true)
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

    private func performMountChange(subcommand: String, path: String, verb: String) async {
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
            return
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
            return
        }

        transitionLabel = nil

        if res.exitCode == 25 {
            let prompt = try? JSONDecoder().decode(RestartPromptResponse.self, from: res.stdout)
            let sessions = prompt?.activeSessions ?? (status?.totalActiveSessions ?? 1)
            let confirmed = await confirmFloatingAlert(
                title: "Restart sbox-dev to \(verb) folder?",
                message: "\(sessions) active session(s) connected to sbox-dev. Restarting (~8s) will briefly disconnect them.",
                confirmTitle: "Restart & \(capVerb)"
            )
            guard confirmed else { return }

            await runSimpleAction(
                [subcommand, "--", path, "--restart", "--json"],
                label: "Restarting sbox-dev…",
                transition: "Restarting sandbox…",
                successToast: "\(pastVerb) \(folderName)",
                failureFallback: "Failed to \(verb) \(folderName)."
            )
            return
        }

        errorMessage = extractErrorMessage(from: res, fallback: "Failed to \(verb) \(folderName).")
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

    func newStrictSandboxFlow() async {
        errorMessage = nil
        guard let folderURL = await chooseFolderPanel(
            prompt: "Create",
            message: "Choose a repository folder for a read-only Strict Sandbox"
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

    // MARK: Quick Actions & Strict VMs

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

    func quitFlow() async {
        let sessions = status?.totalActiveSessions ?? 0
        if sessions > 0 {
            let confirmed = await confirmFloatingAlert(
                title: "Quit sbox?",
                message: "\(sessions) active session(s) are connected. Quitting stops the SSH broker (host sbox) and disconnects them.",
                confirmTitle: "Quit",
                destructive: true
            )
            guard confirmed else { return }
        }
        NSApp.terminate(nil)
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
          printf '\\n[sbox exited with code %s — press Enter to close] ' "$_rc"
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
        isPresentingModal = true
        defer { isPresentingModal = false }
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
        isPresentingModal = true
        defer { isPresentingModal = false }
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

    private func chooseFolderPanel(prompt: String, message: String) async -> URL? {
        isPresentingModal = true
        defer { isPresentingModal = false }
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

// MARK: - Root Popover Container

struct SboxPopoverView: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        Group {
            switch viewModel.activePage {
            case .main:
                SboxMainView(viewModel: viewModel)
            case .settings:
                SboxSettingsView(viewModel: viewModel)
            }
        }
        .background(
            WindowKeyObserver(
                onBecomeKey: { viewModel.handleWindowBecomeKey() },
                onResignKey: { viewModel.handleWindowResignKey() }
            )
            .frame(width: 0, height: 0)
        )
    }
}

// MARK: - Main Control Center View

private struct SboxMainView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var status: SboxStatus? { viewModel.status }

    private var headerCircleColor: Color {
        if viewModel.transitionLabel != nil || viewModel.isTransientBroken {
            return .accentColor
        }
        if viewModel.isStatusDegraded { return .orange }
        guard let status else { return .secondary }
        if !status.enabled { return .secondary }
        if viewModel.isBrokenConfirmed { return .orange }
        return .green
    }

    private var headerCircleIcon: String {
        if viewModel.isStatusDegraded && viewModel.transitionLabel == nil { return "exclamationmark.triangle.fill" }
        guard let status else { return "lock.fill" }
        if !status.enabled { return "lock.open.fill" }
        if viewModel.isBrokenConfirmed { return "exclamationmark.triangle.fill" }
        return "lock.fill"
    }

    private var headerTitle: String {
        if let transition = viewModel.transitionLabel {
            return transition
        }
        if viewModel.isTransientBroken {
            return "Updating sandbox…"
        }
        if viewModel.isStatusDegraded {
            return "Status unavailable"
        }
        guard let status else { return "Checking sandbox…" }
        return status.enabled ? "New agent sessions: sandboxed" : "Agents run directly on your Mac"
    }

    private var headerSubtitle: String {
        if viewModel.transitionLabel != nil {
            return "Please wait…"
        }
        if viewModel.isTransientBroken {
            return "VM updating…"
        }
        if viewModel.isStatusDegraded {
            return "Last checked \(viewModel.lastCheckedText)"
        }
        guard let status else { return "Connecting…" }
        if !status.enabled {
            return "Sandbox off · VM \(status.vmStatus.lowercased())"
        }
        if viewModel.isBrokenConfirmed {
            return "VM needs attention"
        }
        if status.vmStatus == "Running" {
            let count = status.totalActiveSessions
            return count > 0
                ? "VM active · \(count) session\(count == 1 ? "" : "s")"
                : "VM active"
        }
        if status.vmStatus == "Stopped" || status.vmStatus == "Absent" || status.vmStatus == "NotCreated" {
            return "VM sleeping (auto-wakes)"
        }
        return "VM \(status.vmStatus.lowercased())"
    }

    private var headerSubtitleColor: Color {
        if viewModel.transitionLabel != nil || viewModel.isTransientBroken {
            return .secondary
        }
        if viewModel.isStatusDegraded || viewModel.isBrokenConfirmed {
            return .orange
        }
        return .secondary
    }

    private var extraMounts: [String] {
        guard let status else { return [] }
        return status.mounts.filter { $0 != status.defaultWorkspace }
    }

    private var activeForwardsBadge: String? {
        let count = status?.forwards.count ?? 0
        guard count > 0 else { return nil }
        return count == 1 ? "1 port" : "\(count) ports"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            if viewModel.cliRemoved {
                VStack(alignment: .leading, spacing: 6) {
                    Text("The sbox command was removed (for example by brew uninstall), but its VMs, SSH host, shell hooks and this app are still installed.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Finish Uninstalling sbox…") {
                        Task { await viewModel.uninstallSboxFlow() }
                    }
                    .accessibilityLabel("Finish uninstalling sbox")
                }
                .padding(8)
                .background(Color.orange.opacity(0.15))
                .cornerRadius(6)
            }

            if let err = viewModel.errorMessage {
                StatusBannerView(text: err, isError: true) {
                    viewModel.errorMessage = nil
                }
            } else if let toast = viewModel.toastMessage {
                StatusBannerView(text: toast, isError: false)
            }

            Divider()
            quickActionsSection

            Divider()
            agentHarnessesSection

            Divider()
            workspacesSection

            if let strictVMs = status?.strictVms, !strictVMs.isEmpty {
                Divider()
                strictSection(strictVMs)
            }

            Divider()
            controlsSection

            Divider()
            footerSection
        }
        .padding(12)
        .frame(width: 328)
    }

    // MARK: Sections

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                Circle()
                    .fill(headerCircleColor)
                    .frame(width: 28, height: 28)
                Image(systemName: headerCircleIcon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(headerTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(2)

                Text(headerSubtitle)
                    .font(.system(size: 11))
                    .foregroundColor(headerSubtitleColor)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if viewModel.isBusy {
                ProgressView()
                    .controlSize(.small)
                    .help(viewModel.busyLabel ?? "Working…")
            }

            if viewModel.isStatusDegraded && viewModel.transitionLabel == nil {
                Button("Retry") {
                    Task { await viewModel.refresh(silent: false) }
                }
                .controlSize(.small)
            }

            Toggle("", isOn: Binding(
                get: { viewModel.enabled },
                set: { newValue in
                    Task { await viewModel.setGlobalEnabled(newValue) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(viewModel.isBusy || status == nil)
        }
    }

    private var quickActionsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            PopoverSectionTitle("Quick Actions")

            ForEach(viewModel.orderedEnabledAgents, id: \.self) { agent in
                HoverMenuRow(title: "Open \(SboxViewModel.agentDisplayName(agent)) in Terminal", icon: "terminal") {
                    viewModel.openInTerminal(.agent(name: agent, directory: status?.defaultWorkspace))
                }
                .disabled(!viewModel.enabled)
            }

            if viewModel.antigravityDesktopAvailable {
                HoverMenuRow(title: "Open Antigravity Desktop", icon: "macwindow.badge.plus") {
                    viewModel.openAntigravity()
                }
                .disabled(!viewModel.enabled)
            }

            HoverMenuRow(title: "Open Sandbox Shell", icon: "terminal") {
                viewModel.openInTerminal(.shell(directory: status?.defaultWorkspace))
            }
            .disabled(!viewModel.enabled)

            HoverMenuRow(title: "New Strict Sandbox…", icon: "lock.shield") {
                Task { await viewModel.newStrictSandboxFlow() }
            }
            .disabled(viewModel.isBusy)
        }
    }

    private var agentHarnessesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            PopoverSectionTitle("Agent Harnesses")

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Claude Code (claude)", isOn: viewModel.agentBinding("claude"))
                    .toggleStyle(.checkbox)
                    .disabled(viewModel.isBusy || status == nil)

                Toggle("Codex CLI (codex)", isOn: viewModel.agentBinding("codex"))
                    .toggleStyle(.checkbox)
                    .disabled(viewModel.isBusy || status == nil)

                Toggle("Antigravity (agy)", isOn: viewModel.agentBinding("agy"))
                    .toggleStyle(.checkbox)
                    .disabled(viewModel.isBusy || status == nil)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 2)

            if viewModel.hasAgentChanges {
                if viewModel.draftAgents.isEmpty {
                    Text("Select at least one agent.")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 8)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        if viewModel.hasNewlyAddedAgents {
                            Text("Newly checked agents will install into base and open sign-in in Terminal.")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Spacer()
                            Button("Apply Changes…") {
                                viewModel.applyAgentChanges()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(viewModel.isBusy)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private var workspacesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            PopoverSectionTitle("Workspaces")

            if let defaultWS = status?.defaultWorkspace {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .foregroundColor(.accentColor)
                        .font(.system(size: 12))
                        .frame(width: 16)
                    Text(abbreviatePath(defaultWS))
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("Default")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer(minLength: 4)
                    HoverIconButton(icon: "arrow.right.circle", helpText: "Reveal in Finder") {
                        viewModel.revealInFinder(defaultWS)
                    }
                }
            }

            ForEach(extraMounts, id: \.self) { mountPath in
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .foregroundColor(.secondary)
                        .font(.system(size: 12))
                        .frame(width: 16)
                    Text(abbreviatePath(mountPath))
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    HoverIconButton(icon: "arrow.right.circle", helpText: "Reveal in Finder") {
                        viewModel.revealInFinder(mountPath)
                    }
                    HoverIconButton(icon: "eject", helpText: "Unmount folder") {
                        Task { await viewModel.unmountFolderFlow(mountPath) }
                    }
                    .disabled(viewModel.isBusy)
                }
            }

            HoverMenuRow(
                title: "Mount Folder…",
                icon: "folder.badge.plus",
                iconColor: .accentColor,
                font: .system(size: 13, weight: .medium)
            ) {
                Task { await viewModel.mountFolderFlow() }
            }
            .disabled(viewModel.isBusy)
        }
    }

    private func strictSection(_ vms: [StrictVM]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            PopoverSectionTitle("Strict Sandboxes")
            ForEach(vms) { vm in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(vm.name)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                        Text("\(vm.status) · \(abbreviatePath(vm.workspace))")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    HoverTextButton(
                        title: "Patch…",
                        helpText: "Export Patch in Terminal"
                    ) {
                        viewModel.openInTerminal(.strictExportPatch(name: vm.name))
                    }

                    HoverIconButton(
                        icon: "trash",
                        tint: .red,
                        helpText: "Destroy Strict Sandbox"
                    ) {
                        Task { await viewModel.destroyStrictVM(vm) }
                    }
                    .disabled(viewModel.isBusy)
                }
            }
        }
    }

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            if status?.vmStatus == "Running" {
                HoverMenuRow(title: "Sleep VM", icon: "moon") {
                    Task { await viewModel.sleepVM() }
                }
                .disabled(viewModel.isBusy || !viewModel.enabled)
            } else {
                HoverMenuRow(title: "Wake VM", icon: "bolt") {
                    Task { await viewModel.wakeVM() }
                }
                .disabled(viewModel.isBusy || !viewModel.enabled)
            }

            HoverMenuRow(
                title: "Manage & Settings…",
                icon: "gearshape",
                trailingText: activeForwardsBadge,
                showWarningDot: status?.staleImage == true,
                showChevron: true
            ) {
                viewModel.openSettings()
            }
        }
    }

    private var footerSection: some View {
        HStack {
            Text("v\(status?.sboxVersion ?? "0.3.1")")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Spacer()
            HoverTextButton(
                title: "Quit sbox (stops SSH host)",
                helpText: "Quits Menu Bar and background SSH broker"
            ) {
                Task { await viewModel.quitFlow() }
            }
        }
    }
}

// MARK: - Manage & Settings Subview (Control Center Drill-Down)

private struct SboxSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var status: SboxStatus? { viewModel.status }

    private var currentIdleTimeout: Int {
        status?.idleTimeoutMinutes ?? 45
    }

    private var presetIdleTimeouts: [Int] {
        [15, 30, 45, 60, 0]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topNavigationBar
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                if let err = viewModel.errorMessage {
                    StatusBannerView(text: err, isError: true) {
                        viewModel.errorMessage = nil
                    }
                } else if let toast = viewModel.toastMessage {
                    StatusBannerView(text: toast, isError: false)
                }

                portForwardingSection

                Divider()
                vmAndWorkspaceSection

                Divider()
                maintenanceSection
            }
            .padding(12)
        }
        .frame(width: 328)
    }

    private var topNavigationBar: some View {
        HStack(spacing: 8) {
            HoverBackButton {
                viewModel.backToMain()
            }

            Spacer()

            Text("Manage & Settings")
                .font(.system(size: 13, weight: .semibold))

            Spacer()

            if viewModel.isBusy {
                ProgressView()
                    .controlSize(.small)
                    .help(viewModel.busyLabel ?? "Working…")
            } else {
                Color.clear
                    .frame(width: 44, height: 16)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var portForwardingSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            PopoverSectionTitle("Port Forwarding")

            if let forwards = status?.forwards, !forwards.isEmpty {
                ForEach(forwards) { fwd in
                    HStack(spacing: 6) {
                        Image(systemName: "network")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        Text("localhost:\(fwd.hostPort) → \(fwd.guestPort)")
                            .font(.system(size: 13).monospacedDigit())
                        Spacer()
                        HoverIconButton(icon: "globe", helpText: "Open in Browser") {
                            viewModel.openPortInBrowser(fwd.hostPort)
                        }
                        HoverIconButton(icon: "xmark.circle", helpText: "Stop Forward") {
                            Task { await viewModel.removePortForward(fwd.hostPort) }
                        }
                        .disabled(viewModel.isBusy)
                    }
                }
            }

            HStack(spacing: 6) {
                TextField("Port (3000 or 8080:3000)", text: $viewModel.portInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit {
                        Task { await viewModel.addPortForward() }
                    }
                    .disabled(viewModel.isBusy || !viewModel.enabled)

                Button("Add") {
                    Task { await viewModel.addPortForward() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isBusy || !viewModel.enabled)
            }
        }
    }

    private var vmAndWorkspaceSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            PopoverSectionTitle("VM & Workspace")

            HStack(spacing: 6) {
                Text("Default Folder")
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                Spacer(minLength: 6)
                Text(abbreviatePath(status?.defaultWorkspace ?? "~/sbox-workspace"))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Change…") {
                    Task { await viewModel.changeDefaultWorkspaceFlow() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isBusy)
            }

            HStack(spacing: 6) {
                Text("Idle Auto-Sleep")
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                Spacer(minLength: 6)
                Picker("", selection: viewModel.idleTimeoutBinding) {
                    Text("15 min").tag(15)
                    Text("30 min").tag(30)
                    Text("45 min").tag(45)
                    Text("60 min").tag(60)
                    Text("Never").tag(0)
                    if !presetIdleTimeouts.contains(currentIdleTimeout) {
                        Text("\(currentIdleTimeout) min").tag(currentIdleTimeout)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
                .disabled(viewModel.isBusy || status == nil)
            }

            HStack(spacing: 6) {
                Text("CPUs")
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                Spacer(minLength: 6)
                Text("\(viewModel.draftCpus)")
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundColor(.secondary)
                Stepper(
                    "",
                    value: viewModel.draftCpusBinding,
                    in: 1...viewModel.maxHostCpus
                )
                .labelsHidden()
                .controlSize(.small)
                .disabled(viewModel.isBusy || status == nil)
            }

            HStack(spacing: 6) {
                Text("Memory")
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                Spacer(minLength: 6)
                Text("\(viewModel.draftMemoryGib) GiB")
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundColor(.secondary)
                Stepper(
                    "",
                    value: viewModel.draftMemoryBinding,
                    in: 2...viewModel.maxVmMemoryGib
                )
                .labelsHidden()
                .controlSize(.small)
                .disabled(viewModel.isBusy || status == nil)
            }

            HStack(spacing: 6) {
                Text("Disk")
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                Spacer(minLength: 6)
                Text("\(viewModel.draftDiskGib) GiB")
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundColor(.secondary)
                Stepper(
                    "",
                    value: viewModel.draftDiskBinding,
                    in: viewModel.minVmDiskGib...2000,
                    step: 10
                )
                .labelsHidden()
                .controlSize(.small)
                .disabled(viewModel.isBusy || status == nil)
            }

            if viewModel.hasResourceChanges {
                HStack {
                    Spacer()
                    Button("Apply Resources") {
                        Task { await viewModel.applyResourceChanges() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.isBusy)
                }
                .padding(.top, 2)
            }
        }
    }

    private var maintenanceSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            PopoverSectionTitle("Maintenance")

            HoverMenuRow(title: "Sign In Agents", icon: "person.badge.key") {
                viewModel.openInTerminal(.login)
            }

            HoverMenuRow(
                title: "Update Base Image",
                icon: "arrow.down.circle",
                trailingText: status?.staleImage == true ? "Update available" : nil,
                trailingColor: .orange
            ) {
                viewModel.openInTerminal(.update)
            }

            HoverMenuRow(title: "Rebuild sbox-dev", icon: "arrow.clockwise") {
                viewModel.openInTerminal(.refresh)
            }

            HoverMenuRow(title: "Verify Security Boundaries", icon: "checkmark.shield") {
                Task { await viewModel.verifySecurityBoundaries() }
            }
            .disabled(viewModel.isBusy)

            HoverMenuRow(
                title: "Uninstall sbox…",
                icon: "trash",
                titleColor: .red,
                iconColor: .red
            ) {
                Task { await viewModel.uninstallSboxFlow() }
            }
            .disabled(viewModel.isBusy)
        }
    }
}

// MARK: - Shared UI Components

private struct PopoverSectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
    }
}

private func abbreviatePath(_ path: String) -> String {
    let home = SboxViewModel.homeDirectory
    if path == home { return "~" }
    if path.hasPrefix(home + "/") {
        return "~" + String(path.dropFirst(home.count))
    }
    return path
}

private struct StatusBannerView: View {
    let text: String
    let isError: Bool
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(isError ? .red : .green)
            Text(text)
                .font(.system(size: 11))
                .foregroundColor(isError ? .red : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let onDismiss {
                HoverIconButton(icon: "xmark", helpText: "Dismiss", action: onDismiss)
            }
        }
        .padding(7)
        .background((isError ? Color.red : Color.green).opacity(0.1))
        .cornerRadius(6)
    }
}

@MainActor
private final class HoverState: ObservableObject {
    @Published var isHovered = false
}

private struct HoverMenuRow: View {
    let title: String
    let icon: String
    var titleColor: Color = .primary
    var iconColor: Color = .secondary
    var font: Font = .system(size: 13)
    var trailingText: String? = nil
    var trailingColor: Color = .secondary
    var showWarningDot: Bool = false
    var showChevron: Bool = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .frame(width: 16)
                    .foregroundColor(isEnabled ? iconColor : .secondary)
                Text(title)
                    .font(font)
                    .foregroundColor(isEnabled ? titleColor : .secondary)
                Spacer()
                if let trailingText {
                    Text(trailingText)
                        .font(.system(size: 11))
                        .foregroundColor(trailingColor)
                }
                if showWarningDot {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                }
                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hover.isHovered && isEnabled ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.45)
        .onHover { hover.isHovered = $0 }
    }
}

private struct HoverBackButton: View {
    let action: () -> Void

    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                Text("Back")
                    .font(.system(size: 13))
            }
            .foregroundColor(hover.isHovered ? .primary : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hover.isHovered ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovered = $0 }
    }
}

private struct HoverIconButton: View {
    let icon: String
    var tint: Color = .secondary
    let helpText: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundColor(isEnabled ? (hover.isHovered && tint == .secondary ? .primary : tint) : .secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hover.isHovered && isEnabled ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.45)
        .help(helpText)
        .onHover { hover.isHovered = $0 }
    }
}

private struct HoverTextButton: View {
    let title: String
    let helpText: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(isEnabled ? (hover.isHovered ? .primary : .secondary) : .secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hover.isHovered && isEnabled ? Color.primary.opacity(0.08) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.45)
        .help(helpText)
        .onHover { hover.isHovered = $0 }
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
