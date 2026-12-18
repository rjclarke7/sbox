import AppKit
import Combine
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

// MARK: - Sudo Approvals

/// Lenient decoding for broker records: a missing or mistyped field never drops the whole record.
private extension KeyedDecodingContainer {
    func string(_ key: Key) -> String {
        ((try? decodeIfPresent(String.self, forKey: key)) ?? nil) ?? ""
    }

    func optionalString(_ key: Key) -> String? {
        let value = (try? decodeIfPresent(String.self, forKey: key)) ?? nil
        return (value?.isEmpty ?? true) ? nil : value
    }

    func int(_ key: Key) -> Int? {
        if let value = (try? decodeIfPresent(Int.self, forKey: key)) ?? nil { return value }
        if let value = (try? decodeIfPresent(Double.self, forKey: key)) ?? nil, value.isFinite {
            return Int(value)
        }
        return nil
    }

    func bool(_ key: Key) -> Bool {
        ((try? decodeIfPresent(Bool.self, forKey: key)) ?? nil) ?? false
    }
}

/// A pending sudo request, as the broker relays it from the guest. Every string came from the VM:
/// the broker has made it inert, but it is still untrusted, so it is only ever shown verbatim.
struct ApprovalRequest: Decodable, Identifiable, Equatable, Sendable {
    let requestID: String
    let nonce: String
    /// SHA-256 of the exact request the guest will check the signature against.
    let reqSHA256: String
    let instance: String
    let vmID: String
    let user: String
    let uid: Int?
    let runasUser: String
    let runasUID: Int?
    let commandLine: String
    let truncated: Bool
    let cwd: String
    let tty: String
    let noninteractive: Bool
    let sessionKey: String?
    let sessionShort: String?
    let agent: String
    let expiresIn: Int
    /// Set when the snapshot arrives: expires_in counts from then.
    var deadline: Date = .distantFuture

    /// The broker keys requests by (instance, id), but the relay is hostile: it could re-use an id for
    /// different content. So identity here is the whole of what is shown and signed: selection, arming,
    /// errors and decisions all follow (instance, id, nonce, request hash), and any change is a new request.
    var id: String { "\(instance)/\(requestID)/\(nonce)/\(reqSHA256)" }

    /// Over-long requests are shown cut short, so they can only be denied.
    var canAllow: Bool { !noninteractive && !truncated }

    private enum CodingKeys: String, CodingKey {
        case id, nonce, instance, user, uid, cwd, tty, noninteractive, agent, truncated
        case reqSHA256 = "req_sha256"
        case vmID = "vm_id"
        case runasUser = "runas_user"
        case runasUID = "runas_uid"
        case commandLine = "command_line"
        case sessionKey = "session_key"
        case sessionShort = "session_short"
        case expiresIn = "expires_in"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestID = c.string(.id)
        nonce = c.string(.nonce)
        reqSHA256 = c.string(.reqSHA256)
        instance = c.string(.instance)
        vmID = c.string(.vmID)
        user = c.string(.user)
        uid = c.int(.uid)
        runasUser = c.string(.runasUser)
        runasUID = c.int(.runasUID)
        commandLine = c.string(.commandLine)
        truncated = c.bool(.truncated)
        cwd = c.string(.cwd)
        tty = c.string(.tty)
        noninteractive = c.bool(.noninteractive)
        sessionKey = c.optionalString(.sessionKey)
        sessionShort = c.optionalString(.sessionShort)
        agent = c.string(.agent)
        expiresIn = max(0, c.int(.expiresIn) ?? 0)
    }

    var canOpenWindow: Bool { sessionKey != nil && canAllow }
}

/// A 15 minute window: any root command from one session is allowed until it expires.
struct ApprovalWindow: Decodable, Identifiable, Equatable, Sendable {
    let vmID: String
    let sessionKey: String
    let sessionShort: String
    let instance: String
    let agent: String
    let expires: Int
    let expiresIn: Int
    var deadline: Date = .distantFuture

    var id: String { "\(vmID)/\(sessionKey)" }

    private enum CodingKeys: String, CodingKey {
        case instance, agent, expires
        case vmID = "vm_id"
        case sessionKey = "session_key"
        case sessionShort = "session_short"
        case expiresIn = "expires_in"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vmID = c.string(.vmID)
        sessionKey = c.string(.sessionKey)
        sessionShort = c.string(.sessionShort)
        instance = c.string(.instance)
        agent = c.string(.agent)
        expires = c.int(.expires) ?? 0
        expiresIn = max(0, c.int(.expiresIn) ?? 0)
    }
}

/// One of the broker's recent decisions (newest first).
struct ApprovalRecord: Decodable, Identifiable, Equatable, Sendable {
    let time: Int
    let instance: String
    let requestID: String
    let commandLine: String
    let agent: String
    let decision: String
    let decidedBy: String
    let openedWindow: Bool

    var id: String { "\(instance)/\(requestID)/\(time)" }

    private enum CodingKeys: String, CodingKey {
        case time, instance, id, agent, decision, window
        case commandLine = "command_line"
        case decidedBy = "decided_by"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        time = c.int(.time) ?? 0
        instance = c.string(.instance)
        requestID = c.string(.id)
        commandLine = c.string(.commandLine)
        agent = c.string(.agent)
        decision = c.string(.decision)
        decidedBy = c.string(.decidedBy)
        openedWindow = c.contains(.window) && !((try? c.decodeNil(forKey: .window)) ?? true)
    }

    var isAllowed: Bool { decision == "allow" }

    /// For example "Allowed once", "Allowed for 15 minutes in Terminal" or "Timed out".
    var outcome: String {
        let base: String
        switch decision {
        case "allow":
            if openedWindow { base = "Allowed for 15 minutes" }
            else if decidedBy == "window" { base = "Allowed by an open 15 minute window" }
            else { base = "Allowed once" }
        case "deny":
            base = decidedBy == "noninteractive" ? "Denied (sudo -n outside a window)" : "Denied"
        case "timeout":
            return "Timed out, so denied"
        case "cancelled":
            return "Cancelled in the VM"
        default:
            base = "Decided"
        }
        if decidedBy == "user:cli" { return base + " in Terminal" }
        if decidedBy == "another approver" { return base + " elsewhere" }
        return base
    }
}

struct ApprovalRelay: Decodable, Equatable, Sendable {
    let instance: String
    let connected: Bool

    private enum CodingKeys: String, CodingKey { case instance, connected }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        instance = c.string(.instance)
        connected = c.bool(.connected)
    }
}

/// The reply to approvals.wait and approvals.list.
struct ApprovalSnapshot: Decodable, Sendable {
    let ok: Bool
    let error: String?
    let seq: Int
    let epoch: String
    let pending: [ApprovalRequest]
    let windows: [ApprovalWindow]
    let recent: [ApprovalRecord]
    let relays: [ApprovalRelay]

    private enum CodingKeys: String, CodingKey { case ok, error, seq, epoch, pending, windows, recent, relays }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.bool(.ok)
        error = c.optionalString(.error)
        seq = c.int(.seq) ?? -1
        epoch = c.string(.epoch)
        pending = ((try? c.decodeIfPresent([ApprovalRequest].self, forKey: .pending)) ?? nil) ?? []
        windows = ((try? c.decodeIfPresent([ApprovalWindow].self, forKey: .windows)) ?? nil) ?? []
        recent = ((try? c.decodeIfPresent([ApprovalRecord].self, forKey: .recent)) ?? nil) ?? []
        relays = ((try? c.decodeIfPresent([ApprovalRelay].self, forKey: .relays)) ?? nil) ?? []
    }
}

enum ApprovalChoice: String, Sendable {
    case deny, once, window
}

/// Wording shared by the panel, the pane and Settings.
enum ApprovalText {
    /// The agent label is what the VM reports from process ancestry, so only known labels get a name.
    static func agentName(_ raw: String) -> String? {
        switch raw {
        case "claude": return "Claude Code"
        case "codex": return "Codex CLI"
        case "agy": return "Antigravity CLI"
        case "gemini": return "Gemini CLI"
        case "cursor": return "Cursor Agent"
        default: return nil
        }
    }

    static func title(for request: ApprovalRequest) -> String {
        let who = agentName(request.agent) ?? "A process in \(request.instance)"
        let target = request.runasUser.isEmpty || request.runasUser == "root" ? "root" : request.runasUser
        return "\(who) wants to run a command as \(target)"
    }

    static func countdown(_ seconds: Int) -> String {
        String(format: "%d:%02d", max(0, seconds) / 60, max(0, seconds) % 60)
    }

    static func minutesLeft(_ seconds: Int) -> String {
        if seconds < 60 { return "less than a minute left" }
        let minutes = Int((Double(seconds) / 60).rounded(.up))
        return minutes == 1 ? "1 minute left" : "\(minutes) minutes left"
    }

    static func remaining(until deadline: Date, now: Date) -> Int {
        max(0, Int(deadline.timeIntervalSince(now).rounded(.up)))
    }

    private static let london = TimeZone(identifier: "Europe/London") ?? .current

    /// UK time: "14:27" today, otherwise "17/12/2026 14:27".
    static func ukTime(_ unix: Int, now: Date = Date()) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(unix))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = london
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = london
        formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "dd/MM/yyyy HH:mm"
        return formatter.string(from: date)
    }
}

/// JSON-line RPC over the broker's Unix socket (broker.sock, mode 0600). The broker checks our uid;
/// we check that the socket's peer is our own uid too. Blocking: call it off the main actor.
enum BrokerRPC {
    static let maxResponseBytes = 8 << 20

    static var socketPath: String { "\(SboxViewModel.resolveStateRoot())/broker.sock" }

    static func call(path: String, method: String, params: [String: Any], timeout: TimeInterval) -> Data? {
        let pathBytes = Array(path.utf8)
        guard !pathBytes.isEmpty, pathBytes.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return nil }
        guard let body = try? JSONSerialization.data(withJSONObject: ["method": method, "params": params]) else { return nil }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            pathBytes.withUnsafeBytes { src in
                if let dst = raw.baseAddress, let s = src.baseAddress { Darwin.memcpy(dst, s, pathBytes.count) }
            }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard connected else { return nil }

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == getuid() else { return nil }

        var request = body
        request.append(0x0A)
        let sent = request.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        guard sent else { return nil }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while response.count <= maxResponseBytes {
            let n = buffer.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { break }
            if let newline = buffer[0..<n].firstIndex(of: 0x0A) {
                response.append(contentsOf: buffer[0..<newline])
                return response
            }
            response.append(contentsOf: buffer[0..<n])
        }
        return nil
    }
}

/// Keeps the app's view of pending sudo requests current. One long-poll (approvals.wait) is always
/// outstanding while the app runs, because a pending request blocks an agent in the VM.
@MainActor
final class ApprovalCenter: ObservableObject {
    static let shared = ApprovalCenter()

    @Published private(set) var pending: [ApprovalRequest] = []
    @Published private(set) var windows: [ApprovalWindow] = []
    @Published private(set) var recent: [ApprovalRecord] = []
    @Published private(set) var relays: [ApprovalRelay] = []
    /// False while the broker cannot be reached or does not offer approvals.
    @Published private(set) var isReachable = false
    /// Requests with a decision in flight.
    @Published private(set) var deciding: Set<String> = []
    /// The last decide error for a request, shown inline in the panel.
    @Published var errors: [String: String] = [:]
    @Published private(set) var revoking: Set<String> = []

    private var task: Task<Void, Never>?
    private static let backoffSeconds: [Double] = [1, 2, 5, 10]

    init() {}

    #if SBOX_SNAPSHOT
    /// Snapshot harness only: fixed state, no polling.
    init(snapshotPending: [ApprovalRequest], windows: [ApprovalWindow] = [], recent: [ApprovalRecord] = [],
         relays: [ApprovalRelay] = [], errors: [String: String] = [:]) {
        let now = Date()
        pending = snapshotPending.map { var r = $0; r.deadline = now.addingTimeInterval(TimeInterval(r.expiresIn)); return r }
        self.windows = windows.map { var w = $0; w.deadline = now.addingTimeInterval(TimeInterval(w.expiresIn)); return w }
        self.recent = recent
        self.relays = relays
        self.errors = errors
        isReachable = true
    }
    #endif

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        var since = -1
        var failures = 0
        while !Task.isCancelled {
            let path = BrokerRPC.socketPath
            // since_seq -1 never matches, so the first call (and any after a failure) returns at once.
            let params: [String: Any] = ["since_seq": since, "timeout": since < 0 ? 0 : 25]
            let data = await Task.detached(priority: .userInitiated) {
                BrokerRPC.call(path: path, method: "approvals.wait", params: params, timeout: 35)
            }.value
            if let data, let snap = try? JSONDecoder().decode(ApprovalSnapshot.self, from: data), snap.ok {
                apply(snap)
                // A new epoch is a restarted broker: its snapshot is complete, so taking it resyncs.
                since = snap.seq
                failures = 0
                continue
            }
            // Broker down, restarting or without approvals: forget what can no longer be decided.
            since = -1
            if isReachable || !pending.isEmpty || !windows.isEmpty {
                isReachable = false
                pending = []
                windows = []
                relays = []
            }
            let delay = Self.backoffSeconds[min(failures, Self.backoffSeconds.count - 1)]
            failures += 1
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func apply(_ snap: ApprovalSnapshot) {
        let now = Date()
        let newPending = snap.pending.filter { !$0.requestID.isEmpty && !$0.nonce.isEmpty }.map { request -> ApprovalRequest in
            var r = request
            r.deadline = now.addingTimeInterval(TimeInterval(r.expiresIn))
            return r
        }
        let newWindows = snap.windows.map { window -> ApprovalWindow in
            var w = window
            w.deadline = now.addingTimeInterval(TimeInterval(w.expiresIn))
            return w
        }
        isReachable = true
        pending = newPending
        windows = newWindows
        recent = Array(snap.recent.prefix(10))
        relays = snap.relays
        let live = Set(newPending.map(\.id))
        errors = errors.filter { live.contains($0.key) }
    }

    /// Sends a decision. Returns true when the VM has it; otherwise the error shows in the panel.
    @discardableResult
    func decide(_ request: ApprovalRequest, _ choice: ApprovalChoice) async -> Bool {
        guard !deciding.contains(request.id) else { return false }
        // Only ever decide a request that is still listed exactly as it was shown.
        guard pending.contains(where: { $0.id == request.id }) else { return false }
        if choice != .deny && !request.canAllow { return false }
        deciding.insert(request.id)
        errors[request.id] = nil
        defer { deciding.remove(request.id) }
        let path = BrokerRPC.socketPath
        var params: [String: Any] = ["id": request.requestID, "nonce": request.nonce,
                                     "decision": choice.rawValue, "by": "menubar"]
        if !request.reqSHA256.isEmpty { params["req_sha256"] = request.reqSHA256 }
        let data = await Task.detached(priority: .userInitiated) {
            BrokerRPC.call(path: path, method: "approvals.decide", params: params, timeout: 30)
        }.value
        guard let data,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            errors[request.id] = "sbox did not answer. The request is still waiting."
            return false
        }
        if object["ok"] as? Bool == true {
            pending.removeAll { $0.id == request.id }
            return true
        }
        let message = (object["error"] as? String).map { String($0.prefix(300)) } ?? "The decision was not accepted."
        errors[request.id] = message.prefix(1).uppercased() + message.dropFirst()
        return false
    }

    func revoke(_ window: ApprovalWindow) async {
        guard !revoking.contains(window.id) else { return }
        revoking.insert(window.id)
        defer { revoking.remove(window.id) }
        let path = BrokerRPC.socketPath
        let params: [String: Any] = ["vm_id": window.vmID, "session_key": window.sessionKey]
        let data = await Task.detached(priority: .userInitiated) {
            BrokerRPC.call(path: path, method: "approvals.revoke", params: params, timeout: 10)
        }.value
        if let data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           object["ok"] as? Bool == true {
            windows.removeAll { $0.id == window.id }
        }
    }
}

/// Which request the panel shows, and whether its Allow buttons are armed yet.
@MainActor
final class ApprovalSelection: ObservableObject {
    @Published private(set) var currentID: String?
    /// The request the arming applies to. Allow is live only while this equals the request on screen, so
    /// a different record (even under the same short id) is never armed by an earlier one's delay.
    @Published private(set) var armedID: String?
    private var armWork: DispatchWorkItem?

    /// Allow buttons stay disabled for a second after a request appears or the panel comes forward, so a
    /// click or key press meant for another window cannot approve it.
    func isArmed(for id: String) -> Bool { armedID != nil && armedID == id && currentID == id }

    /// Selects a request. A different one always starts disarmed.
    func show(_ id: String?, armImmediately: Bool = false) {
        guard id != currentID || armImmediately else { return }
        currentID = id
        armImmediately ? arm(id) : rearm()
    }

    /// Disarms and restarts the delay for the current request.
    func rearm() {
        armWork?.cancel()
        armedID = nil
        guard let id = currentID else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.currentID == id else { return }
            self.armedID = id
        }
        armWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func arm(_ id: String?) {
        armWork?.cancel()
        armedID = id
    }
}

/// A floating panel on every Space. It takes key (for Esc and Return, which both deny) without
/// activating the app.
private final class ApprovalPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Shows the approval panel whenever requests are pending, and closes it when none are left.
@MainActor
final class ApprovalPanelController: NSObject {
    static let shared = ApprovalPanelController()

    let selection = ApprovalSelection()
    private var panel: ApprovalPanel?
    private var center: ApprovalCenter?
    private var subscription: AnyCancellable?
    private var lastIndex = 0

    func attach(_ center: ApprovalCenter) {
        guard self.center == nil else { return }
        self.center = center
        subscription = center.$pending
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pending in self?.update(pending) }
    }

    /// Brings the panel forward (the person asked for it), on a given request if one is named.
    func show(requestID: String? = nil) {
        guard let center, !center.pending.isEmpty else { return }
        if let requestID, center.pending.contains(where: { $0.id == requestID }) {
            selection.show(requestID)
        } else if selection.currentID.map({ id in !center.pending.contains { $0.id == id } }) ?? true {
            selection.show(center.pending[0].id)
        }
        present()
    }

    /// Runs on every snapshot. It takes focus only when a new request becomes the current one: a later
    /// snapshot for the same request (a countdown, another request joining the queue) leaves focus alone.
    private func update(_ pending: [ApprovalRequest]) {
        guard !pending.isEmpty else {
            selection.show(nil)
            panel?.orderOut(nil)
            return
        }
        if let current = selection.currentID, let index = pending.firstIndex(where: { $0.id == current }) {
            lastIndex = index
            if panel?.isVisible != true { present() }
        } else {
            // The shown request was decided, expired or replaced: show the one that took its place, as new.
            let index = min(lastIndex, pending.count - 1)
            selection.show(pending[index].id)
            present()
        }
    }

    /// Orders the panel front, makes it key and restarts the Allow delay.
    private func present() {
        guard let center else { return }
        let panel = self.panel ?? makePanel(center: center)
        self.panel = panel
        if !panel.isVisible {
            position(panel)
        }
        selection.rearm()
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func makePanel(center: ApprovalCenter) -> ApprovalPanel {
        let host = NSHostingController(rootView: ApprovalPanelView(center: center, selection: selection))
        host.sizingOptions = [.preferredContentSize]
        let panel = ApprovalPanel(
            contentRect: NSRect(x: 0, y: 0, width: ApprovalPanelView.width, height: 360),
            styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = host
        panel.title = "Root Request"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        return panel
    }

    /// Top centre of the screen with the mouse, below the menu bar, where an alert would appear.
    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { panel.center(); return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 60))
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
        // Always running: a pending sudo request blocks an agent in the VM until someone answers.
        ApprovalCenter.shared.start()
        ApprovalPanelController.shared.attach(ApprovalCenter.shared)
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

/// The status item: the padlock, with a dot cut into its corner while a root request waits.
private struct MenuBarLabel: View {
    @ObservedObject var viewModel: SboxViewModel
    @ObservedObject var approvals: ApprovalCenter

    var body: some View {
        let waiting = approvals.pending.count
        if let img = MenuBarIcon.image(enabled: viewModel.enabled, waitingRequests: waiting) {
            Image(nsImage: img)
        } else {
            Image(systemName: viewModel.enabled ? "lock.fill" : "lock.open.fill")
                .accessibilityLabel(MenuBarIcon.description(waitingRequests: waiting))
        }
    }
}

enum MenuBarIcon {
    static func description(waitingRequests: Int) -> String {
        switch waitingRequests {
        case 0: return "sbox Sandbox"
        case 1: return "sbox Sandbox, 1 root request waiting"
        default: return "sbox Sandbox, \(waitingRequests) root requests waiting"
        }
    }

    /// A template image, so the menu bar tints it. The badge is a dot with a clear ring around it,
    /// as system status items draw theirs.
    static func image(enabled: Bool, waitingRequests: Int) -> NSImage? {
        let symbolName = enabled ? "lock.fill" : "lock.open.fill"
        guard let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: "sbox Sandbox"),
              let configured = base.withSymbolConfiguration(
                  NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
              ) else {
            return nil
        }
        let badged = waitingRequests > 0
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
            if badged {
                let centre = NSPoint(x: drawRect.maxX - 0.5, y: rect.maxY - 4.5)
                let ring = NSRect(x: centre.x - 4.5, y: centre.y - 4.5, width: 9, height: 9)
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: ring).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill()
                NSBezierPath(ovalIn: ring.insetBy(dx: 1.5, dy: 1.5)).fill()
            }
            return true
        }
        canvas.isTemplate = true
        canvas.accessibilityDescription = description(waitingRequests: waitingRequests)
        return canvas
    }
}

// The snapshot harness (menubar/snapshot) compiles this file with -D SBOX_SNAPSHOT and supplies its own entry point.
#if !SBOX_SNAPSHOT
@main
struct SboxMenuApp: App {
    @NSApplicationDelegateAdaptor(SboxAppDelegate.self) private var appDelegate
    @StateObject private var viewModel = SboxViewModel()

    var body: some Scene {
        MenuBarExtra {
            SboxPopoverView(viewModel: viewModel)
        } label: {
            MenuBarLabel(viewModel: viewModel, approvals: viewModel.approvals)
        }
        .menuBarExtraStyle(.window)
    }
}
#endif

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

    /// Pending sudo requests and open windows, from the broker.
    let approvals: ApprovalCenter

    /// The folder row the arrow keys have moved to (shown only while the folder list has keyboard focus).
    @Published var folderKeyboardHighlight: String?
    /// Snapshot harness only: draws the keyboard highlight without real keyboard focus.
    private(set) var forcesFolderKeyboardHighlight = false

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
            return "Antigravity CLI"
        case "claude":
            return "Claude Code"
        case "codex":
            return "Codex CLI"
        default:
            return agent
        }
    }

    /// The name of an agent's desktop app, as it appears in /Applications.
    nonisolated static func desktopAppName(_ agent: String) -> String {
        switch agent {
        case "agy":
            return "Antigravity"
        case "claude":
            return "Claude"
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
        approvals = ApprovalCenter.shared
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

    #if SBOX_SNAPSHOT
    /// Snapshot harness only (never in the app build): a view model built from fixture state.
    /// It does not start the broker, poll, read UserDefaults or run the sbox CLI.
    init(
        snapshotStatus: SboxStatus?,
        statusFailures: Int = 0,
        lastStatusSuccess: Date? = nil,
        recentFolders: [String] = [],
        currentFolder: String? = nil,
        lastLauncher: FolderLauncher? = nil,
        claudeDesktopInstalled: Bool = false,
        claudeDesktopNeedsUpdate: Bool = false,
        antigravityDesktopInstalled: Bool = false,
        folderKeyboardHighlight: String? = nil,
        approvals: ApprovalCenter? = nil
    ) {
        self.approvals = approvals ?? ApprovalCenter(snapshotPending: [])
        status = snapshotStatus
        self.folderKeyboardHighlight = folderKeyboardHighlight
        forcesFolderKeyboardHighlight = folderKeyboardHighlight != nil
        consecutiveStatusFailures = statusFailures
        self.lastStatusSuccess = lastStatusSuccess
        self.recentFolders = recentFolders
        storedCurrentFolder = currentFolder
        self.lastLauncher = lastLauncher
        self.claudeDesktopInstalled = claudeDesktopInstalled
        self.claudeDesktopNeedsUpdate = claudeDesktopNeedsUpdate
        self.antigravityDesktopInstalled = antigravityDesktopInstalled
        if let snapshotStatus {
            syncDrafts(from: snapshotStatus)
        }
    }
    #endif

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

    func openSettings(tab: SettingsTab) {
        SettingsWindowController.shared.navigation.selection = tab
        SettingsWindowController.shared.show(viewModel: self)
    }

    func showApprovalPanel(requestID: String? = nil) {
        ApprovalPanelController.shared.show(requestID: requestID)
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
                message: "\(Self.sessionPhrase(sessions)) connected. Turning off sbox stops sbox-dev and ends terminal sessions in the VM.",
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
        guard let path = Self.normalisedAbsolutePath(folderURL.path) else {
            errorMessage = "Invalid folder path."
            return
        }
        if isMounted(path) {
            showToast("Already mounted: \(URL(fileURLWithPath: path).lastPathComponent)")
            return
        }
        await mountWithSingleConfirmation(path)
    }

    /// Plural-aware "N active terminal session(s)".
    private static func sessionPhrase(_ count: Int) -> String {
        count == 1 ? "1 active terminal session" : "\(count) active terminal sessions"
    }

    /// Mounts a folder after exactly one confirmation that covers both the access it grants and,
    /// when sbox-dev is running, the restart. A fresh status read supplies the live session count;
    /// if that read fails, the cached state is used and the count is treated as unknown.
    @discardableResult
    private func mountWithSingleConfirmation(_ path: String) async -> Bool {
        errorMessage = nil
        let folderName = URL(fileURLWithPath: path).lastPathComponent

        let before = lastStatusSuccess
        await refresh(silent: true, waitIfInFlight: true)
        let isFresh = lastStatusSuccess != nil && lastStatusSuccess != before
        if isFresh, isMounted(path) {
            showToast("Already mounted: \(folderName)")
            return true
        }
        let isRunning = status?.vmStatus == "Running"
        let sessions: Int? = isFresh ? (status?.totalActiveSessions ?? 0) : nil
        // A stale status cannot rule out a running VM, so warn about the restart anyway.
        let warnsRestart = isRunning || !isFresh

        var message = "This gives agents in \(vmName) read and write access to the folder."
        if warnsRestart {
            let lead = isRunning
                ? "This restarts \(vmName) (about 10 seconds)"
                : "If \(vmName) is running, this restarts it (about 10 seconds)"
            switch sessions {
            case .some(let count) where count > 0:
                message += " \(lead) and ends \(Self.sessionPhrase(count))."
            case .some:
                message += " \(lead). No terminal sessions are connected."
            case .none:
                message += " \(lead) and ends any terminal sessions in the VM."
            }
        }
        let confirmed = await confirmFloatingAlert(
            title: "Mount \(Self.displayPath(path)) in \(vmName)?",
            message: message,
            confirmTitle: warnsRestart ? "Mount and Restart" : "Mount",
            destructive: warnsRestart && (sessions ?? 1) > 0
        )
        guard confirmed else { return false }

        // Only a VM known to be running gets --restart up front: --restart would also start a stopped VM.
        let restartUpFront = isFresh && isRunning
        if warnsRestart { transitionLabel = "Restarting sandbox…" }
        defer { transitionLabel = nil }
        guard var res = await invokeSbox(
            ["mount", "--", path, restartUpFront ? "--restart" : "--no-restart", "--json"],
            label: restartUpFront ? "Restarting sbox-dev…" : "Mounting folder…"
        ) else { return false }

        if res.exitCode == 25 {
            // sbox-dev turned out to be running. The restart was already covered by the dialog,
            // unless the fresh status said it was stopped (a start in between), so ask only then.
            if !warnsRestart {
                let prompt = try? JSONDecoder().decode(RestartPromptResponse.self, from: res.stdout)
                let count = prompt?.activeSessions ?? 1
                let again = await confirmFloatingAlert(
                    title: "\(vmName) has just started",
                    message: "Mounting \(folderName) now restarts \(vmName). Restarting takes about 10 seconds and ends \(count > 0 ? Self.sessionPhrase(count) : "terminal sessions in the VM").",
                    confirmTitle: "Mount and Restart",
                    destructive: count > 0
                )
                guard again else { return false }
            }
            transitionLabel = "Restarting sandbox…"
            guard let retry = await invokeSbox(
                ["mount", "--", path, "--restart", "--json"],
                label: "Restarting sbox-dev…"
            ) else { return false }
            res = retry
        }

        if res.exitCode == 0 {
            let parsed = try? JSONDecoder().decode(MountActionResponse.self, from: res.stdout)
            showToast(parsed?.status == "already_mounted" ? "Already mounted: \(folderName)" : "Mounted \(folderName)")
            await refresh(silent: true, waitIfInFlight: true)
            return true
        }
        errorMessage = extractErrorMessage(from: res, fallback: "Failed to mount \(folderName).")
        await refresh(silent: true, waitIfInFlight: true)
        return false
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
                message: sessions > 0
                    ? "\(Self.sessionPhrase(sessions)) connected to sbox-dev. Restarting takes about 10 seconds and ends terminal sessions in the VM."
                    : "sbox-dev is running and must restart to \(verb) the folder. Restarting takes about 10 seconds and ends terminal sessions in the VM.",
                confirmTitle: "\(capVerb) and Restart",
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
        await setDefaultWorkspace(folderURL.path)
    }

    /// Makes an already mounted folder the default workspace, with the same restart handling.
    func useAsDefaultWorkspace(_ path: String) async {
        errorMessage = nil
        await setDefaultWorkspace(path)
    }

    private func setDefaultWorkspace(_ path: String) async {
        let name = URL(fileURLWithPath: path).lastPathComponent
        await performConfigUpdate(
            baseArguments: ["config", "--default-workspace", path],
            label: "Updating default folder…",
            restartTitle: "Restart sbox-dev to change default folder?",
            successToast: "Updated default folder to \(name)",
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

    /// Discards unapplied CPU, memory and disk edits.
    func revertResourceChanges() {
        hasEditedResources = false
        if let status {
            syncDrafts(from: status)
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
                ? "\(Self.sessionPhrase(sessions)) connected to sbox-dev. Restarting takes about 10 seconds and ends terminal sessions in the VM."
                : "sbox-dev is running and must restart to apply these changes. Restarting takes about 10 seconds and ends terminal sessions in the VM."
            let confirmed = await confirmFloatingAlert(
                title: restartTitle,
                message: sessionLine,
                confirmTitle: "Apply and Restart"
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

    /// Opens `sbox uninstall` in Terminal. The CLI lists exactly what it removes (including any exported
    /// patches) and asks [y/N] itself, so there is no second confirmation here.
    func uninstallSboxFlow() async {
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

    /// Mounted folders for the pane's folder list: the default workspace first, then the other mounts.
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
            guard await mountWithSingleConfirmation(path) else { return }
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
                errorMessage = "Needs the Claude app, version 2.110 or later."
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
        showToast("Opening Claude (SSH: sbox)…")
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
            message: "\(Self.sessionPhrase(sessions)) connected. Quitting stops the SSH broker (host sbox) and disconnects them.",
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

// MARK: - Shared Presentation Helpers

extension SboxViewModel {
    /// One line describing sbox-dev, shared by the pane's status module and the Virtual Machine settings.
    var vmStateDescription: String {
        if isTransientBroken { return "Updating…" }
        if isBrokenConfirmed { return "Needs attention" }
        guard let status else { return isStatusDegraded ? "Unknown" : "Checking…" }
        switch status.vmStatus {
        case "Running":
            let count = status.totalActiveSessions
            guard count > 0 else { return "Running" }
            return "Running · \(count) session\(count == 1 ? "" : "s")"
        case "Stopped", "Absent", "NotCreated":
            return status.enabled ? "Sleeping, wakes when you connect" : "Stopped"
        default:
            return status.vmStatus
        }
    }

    var vmNeedsAttention: Bool {
        isBrokenConfirmed
    }

    /// The installed desktop app's icon for an agent, or nil when there is no app to show.
    func desktopAppIcon(for agent: String) -> NSImage? {
        switch agent {
        case "claude":
            return claudeDesktopInstalled ? AppIcons.icon(forApp: Self.claudeDesktopAppPath) : nil
        case "agy":
            return antigravityDesktopInstalled ? AppIcons.icon(forApp: Self.antigravityAppPath) : nil
        default:
            return nil
        }
    }
}

/// App icons read from /Applications, once per path.
@MainActor
enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    #if SBOX_SNAPSHOT
    /// Snapshot harness only: stand-in icons for apps that are not installed where it runs.
    static var snapshotIcons: [String: NSImage] = [:]
    #endif

    static func icon(forApp path: String) -> NSImage {
        #if SBOX_SNAPSHOT
        if let icon = snapshotIcons[path] { return icon }
        #endif
        if let cached = cache[path] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        cache[path] = icon
        return icon
    }
}

@MainActor
private final class HoverState: ObservableObject {
    @Published var isHovered = false
}

/// An agent's look, shared by the pane and Settings: its app icon when the app is installed,
/// otherwise a tinted circle with a monogram. CLI uses carry a small Terminal badge.
private struct AgentIcon: View {
    let agent: String
    let appIcon: NSImage?
    var showsTerminalBadge: Bool = false
    var size: CGFloat = 26
    var isDimmed: Bool = false

    private var monogram: String {
        switch agent {
        case "claude": return "Cl"
        case "codex": return "Cx"
        case "agy": return "Ag"
        default: return String(agent.prefix(2)).capitalized
        }
    }

    private var tint: Color {
        switch agent {
        case "claude": return .orange
        case "codex": return .indigo
        default: return .blue
        }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let appIcon {
                    // App icons carry a transparent margin; scale up so the artwork matches a monogram.
                    Image(nsImage: appIcon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: size * 1.18, height: size * 1.18)
                } else {
                    // With a badge, the letters sit up and left so the badge does not cover them.
                    Text(monogram)
                        .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .offset(x: showsTerminalBadge ? -size * 0.08 : 0, y: showsTerminalBadge ? -size * 0.08 : 0)
                        .frame(width: size, height: size)
                        .background(Circle().fill(tint.gradient))
                }
            }
            .frame(width: size, height: size)

            if showsTerminalBadge {
                // Terminal's own look: a light prompt on a dark tile, in both appearances,
                // ringed in the window colour so it separates from the icon underneath.
                Text(verbatim: ">_")
                    .font(.system(size: size * 0.27, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .frame(width: size * 0.56, height: size * 0.46)
                    .background(
                        RoundedRectangle(cornerRadius: size * 0.1, style: .continuous)
                            .fill(Color(white: 0.16))
                    )
                    .padding(1.5)
                    .background(
                        RoundedRectangle(cornerRadius: size * 0.1 + 1.5, style: .continuous)
                            .fill(Color(nsColor: .windowBackgroundColor))
                    )
                    .offset(x: size * 0.24, y: size * 0.16)
            }
        }
        .opacity(isDimmed ? 0.4 : 1)
        .accessibilityHidden(true)
    }
}

// MARK: - Control Centre Pane

/// The pane's spacing follows Control Centre: 12 pt outer margins, 8 pt between modules,
/// 12 pt between groups, and 10 pt inside a module.
private enum PaneMetrics {
    static let width: CGFloat = 360
    static let margin: CGFloat = 12
    static let moduleSpacing: CGFloat = 8
    static let groupSpacing: CGFloat = 12
    static let moduleInset: CGFloat = 10
    static let moduleRadius: CGFloat = 12
    static let iconDiameter: CGFloat = 26
    static let statusIconDiameter: CGFloat = 32
}

/// The pane's content. Internal (not private) so the snapshot harness can render it without the
/// window observer, which would start polling.
struct SboxControlPaneView: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: PaneMetrics.groupSpacing) {
            StatusModule(viewModel: viewModel)
            PaneNoticesView(viewModel: viewModel)
            RootRequestsModule(viewModel: viewModel, approvals: viewModel.approvals)
            FolderListModule(viewModel: viewModel)
            LaunchModuleGrid(viewModel: viewModel)
            PaneFooterRows(viewModel: viewModel)
        }
        .padding(PaneMetrics.margin)
        .frame(width: PaneMetrics.width)
    }
}

/// A Control Centre module: a rounded rectangle on the pane's material. The fill is a hierarchical
/// style, so it is darker than the material in Light Mode and lighter in Dark Mode.
private struct ModuleBackground: ViewModifier {
    var isPressed: Bool = false

    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaneMetrics.moduleRadius, style: .continuous)
        return content
            .background(shape.fill(isPressed ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.quaternary)))
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(Color(nsColor: .separatorColor))
                }
            }
    }
}

private extension View {
    func moduleBackground(isPressed: Bool = false) -> some View {
        modifier(ModuleBackground(isPressed: isPressed))
    }
}

/// The round glyph at the leading edge of a module. A tint fills the circle, as Control Centre
/// does for a control that is on.
private struct ModuleIcon: View {
    let systemImage: String
    var tint: Color?
    var diameter: CGFloat = PaneMetrics.iconDiameter
    /// Overrides the environment's enabled state, for labels inside a disabled button.
    var isDimmed: Bool?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    private var glyphStyle: AnyShapeStyle {
        if tint != nil { return AnyShapeStyle(Color(nsColor: .alternateSelectedControlTextColor)) }
        return (isDimmed ?? !isEnabled) ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary)
    }

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: diameter * 0.5, weight: .medium))
            .foregroundStyle(glyphStyle)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.quaternary)))
            .overlay {
                if contrast == .increased && tint == nil {
                    Circle().strokeBorder(Color(nsColor: .separatorColor))
                }
            }
            .accessibilityHidden(true)
    }
}

/// A module's title and subtitle, in Control Centre's type ramp. Only the title dims when the
/// module is unavailable, so the reason underneath stays readable.
private struct ModuleText: View {
    let title: String
    let subtitle: String
    var subtitleIsWarning: Bool = false
    var subtitleTruncation: Text.TruncationMode = .tail
    /// Overrides the environment's enabled state, for labels inside a disabled button.
    var isDimmed: Bool?

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle((isDimmed ?? !isEnabled) ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .truncationMode(.tail)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(subtitleIsWarning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .truncationMode(subtitleTruncation)
            }
        }
        .lineLimit(1)
    }
}

private struct PaneSectionLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: Status Module

/// sbox on or off, and the state of sbox-dev. This module is where VM management will grow.
private struct StatusModule: View {
    @ObservedObject var viewModel: SboxViewModel

    private var status: SboxStatus? { viewModel.status }

    private var isWorking: Bool {
        viewModel.isBusy || viewModel.transitionLabel != nil
    }

    private var vmRunning: Bool {
        status?.vmStatus == "Running"
    }

    /// Sleep when running; Wake when sbox is on and sbox-dev sleeps; Start when sbox is off.
    private var vmActionTitle: String {
        if vmRunning { return "Sleep" }
        return viewModel.enabled ? "Wake" : "Start"
    }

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
            return "Not responding"
        }
        guard let status else { return "Checking status…" }
        if !status.enabled {
            return "Agents run directly on your Mac"
        }
        if viewModel.isBrokenConfirmed {
            return "\(viewModel.vmName) needs attention"
        }
        return "New agent sessions are sandboxed"
    }

    /// Only a confirmed broken VM is shown in orange here; "not responding" has its own notice.
    private var subtitleIsWarning: Bool {
        viewModel.transitionLabel == nil && !viewModel.isTransientBroken && viewModel.isBrokenConfirmed
    }

    private var symbol: (name: String, tint: Color?) {
        if viewModel.transitionLabel != nil || viewModel.isTransientBroken {
            return ("arrow.triangle.2.circlepath", .accentColor)
        }
        if viewModel.isBrokenConfirmed {
            return ("exclamationmark.triangle.fill", .orange)
        }
        if viewModel.isStatusDegraded {
            return ("questionmark", nil)
        }
        guard let status else { return ("lock.fill", nil) }
        return status.enabled ? ("lock.fill", .green) : ("lock.open.fill", nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: PaneMetrics.moduleInset) {
                ModuleIcon(systemImage: symbol.name, tint: symbol.tint, diameter: PaneMetrics.statusIconDiameter)

                VStack(alignment: .leading, spacing: 1) {
                    Text("sbox")
                        .font(.headline)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(subtitleIsWarning ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                if isWorking {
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
            .padding(PaneMetrics.moduleInset)

            Divider()
                .padding(.leading, PaneMetrics.moduleInset * 2 + PaneMetrics.statusIconDiameter)
                .padding(.trailing, PaneMetrics.moduleInset)

            HStack(spacing: PaneMetrics.moduleInset) {
                ModuleIcon(systemImage: "server.rack", diameter: PaneMetrics.iconDiameter)
                    .frame(width: PaneMetrics.statusIconDiameter)

                ModuleText(
                    title: viewModel.vmName,
                    subtitle: viewModel.vmStateDescription,
                    subtitleIsWarning: viewModel.vmNeedsAttention
                )

                Spacer(minLength: 8)

                Button(vmActionTitle) {
                    Task {
                        if vmRunning {
                            await viewModel.sleepVM()
                        } else {
                            await viewModel.wakeVM()
                        }
                    }
                }
                .controlSize(.small)
                .disabled(viewModel.isBusy || !viewModel.canControlSandbox)
                .accessibilityLabel("\(vmActionTitle) \(viewModel.vmName)")
                .help(vmRunning
                      ? "Stop \(viewModel.vmName) now. It wakes when you next connect."
                      : "Start \(viewModel.vmName) now")
            }
            .padding(.horizontal, PaneMetrics.moduleInset)
            .padding(.vertical, 8)
        }
        .moduleBackground()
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

/// The pane's current error (dismissable) or confirmation message.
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
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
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
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .padding(PaneMetrics.moduleInset)
        .moduleBackground()
    }
}

// MARK: Folders Module

/// The folders mounted in sbox-dev, as a single-selection list in the style of Control Centre's
/// Wi-Fi networks. The selected folder is where new agent sessions and shells start.
/// The folder list draws its own row highlight, so the system focus ring around the list is hidden
/// where SwiftUI allows it (macOS 14 and later). On macOS 13 the ring stays, which is still accessible.
private struct NoFocusRing: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.focusEffectDisabled()
        } else {
            content
        }
    }
}

private struct FolderListModule: View {
    @ObservedObject var viewModel: SboxViewModel

    private static let rowHeight: CGFloat = 40
    private static let maxListHeight: CGFloat = 180

    @FocusState private var listFocused: Bool

    private var folders: [(path: String, isDefault: Bool)] {
        viewModel.mountedFoldersForMenu
    }

    private var isDisabled: Bool {
        viewModel.isBusy || !viewModel.canControlSandbox || !viewModel.enabled
    }

    /// Shrinks to fit a short list; about four and a half rows when longer, so the scroll shows.
    private var listHeight: CGFloat {
        min(CGFloat(max(folders.count, 1)) * Self.rowHeight, Self.maxListHeight)
    }

    private var showsKeyboardHighlight: Bool {
        (listFocused || viewModel.forcesFolderKeyboardHighlight) && !isDisabled
    }

    /// The first press highlights the current folder (or the first row); later presses move by one row.
    private func moveHighlight(_ direction: MoveCommandDirection) {
        let paths = folders.map(\.path)
        guard !paths.isEmpty, !isDisabled else { return }
        let next: String
        if let current = viewModel.folderKeyboardHighlight, let index = paths.firstIndex(of: current) {
            switch direction {
            case .up: next = paths[max(index - 1, 0)]
            case .down: next = paths[min(index + 1, paths.count - 1)]
            default: return
            }
        } else {
            guard direction == .up || direction == .down else { return }
            next = paths.first(where: { viewModel.isCurrentFolder($0) }) ?? paths[0]
        }
        guard next != viewModel.folderKeyboardHighlight else { return }
        viewModel.folderKeyboardHighlight = next
        if NSWorkspace.shared.isVoiceOverEnabled {
            let name = URL(fileURLWithPath: next).lastPathComponent
            let suffix = viewModel.isCurrentFolder(next) ? ", selected" : ""
            NSAccessibility.post(
                element: NSApp.keyWindow as Any,
                notification: .announcementRequested,
                userInfo: [.announcement: name + suffix, .priority: NSAccessibilityPriorityLevel.high.rawValue]
            )
        }
    }

    private func chooseHighlighted() {
        guard !isDisabled, let path = viewModel.folderKeyboardHighlight,
              folders.contains(where: { $0.path == path }) else { return }
        Task { await viewModel.selectFolderFlow(path) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                PaneSectionLabel(title: "Folders in \(viewModel.vmName)")
                Spacer(minLength: 8)
                if !folders.isEmpty {
                    Text("\(folders.count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .padding(.trailing, 4)
                        .accessibilityLabel("\(folders.count) folder\(folders.count == 1 ? "" : "s")")
                }
            }

            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        if folders.isEmpty {
                            Text(viewModel.status == nil ? "Folders appear when sbox responds" : "No folders are mounted")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: Self.rowHeight)
                        }
                        ForEach(folders, id: \.path) { entry in
                            FolderRow(
                                viewModel: viewModel,
                                path: entry.path,
                                isDefault: entry.isDefault,
                                isSelected: viewModel.isCurrentFolder(entry.path),
                                isKeyboardHighlighted: showsKeyboardHighlight
                                    && viewModel.folderKeyboardHighlight == entry.path
                            )
                            .frame(height: Self.rowHeight)
                            .id(entry.path)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .frame(height: listHeight)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Folders in \(viewModel.vmName)")
                // Wi-Fi style keyboard use: Up and Down move a highlight, Return or Space chooses it.
                // Only plain keys are handled, so ⌘, and ⌘Q still reach the menu. VoiceOver users
                // keep the row buttons themselves (VO-Space), and hear the highlighted folder announced.
                .focusable(!isDisabled && !folders.isEmpty)
                .focused($listFocused)
                .modifier(NoFocusRing())
                .onMoveCommand { direction in
                    moveHighlight(direction)
                }
                .onCommand(#selector(NSResponder.insertNewline(_:))) {
                    chooseHighlighted()
                }
                .background {
                    if listFocused {
                        Button("") { chooseHighlighted() }
                            .keyboardShortcut(.space, modifiers: [])
                            .opacity(0)
                            .frame(width: 0, height: 0)
                            .accessibilityHidden(true)
                    }
                }
                .onChange(of: viewModel.folderKeyboardHighlight) { path in
                    guard let path else { return }
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(path)
                    }
                }
                .onChange(of: listFocused) { focused in
                    if !focused { viewModel.folderKeyboardHighlight = nil }
                }
                }

                Divider()
                    .padding(.horizontal, PaneMetrics.moduleInset)

                PaneMenuRow(title: "Add Folder…", systemImage: "plus") {
                    Task { await viewModel.selectFolderFlow(nil) }
                }
                .help("Choose a folder to mount in \(viewModel.vmName). New sessions then start there.")
                .padding(4)
            }
            .padding(.vertical, 4)
            .moduleBackground()
            .disabled(isDisabled)
        }
    }
}

/// One folder: a Wi-Fi style row. The selected folder gets the accent circle and a checkmark.
private struct FolderRow: View {
    @ObservedObject var viewModel: SboxViewModel
    let path: String
    let isDefault: Bool
    let isSelected: Bool
    var isKeyboardHighlighted: Bool = false

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var hover = HoverState()

    private var highlightFill: AnyShapeStyle {
        guard isEnabled else { return AnyShapeStyle(Color.clear) }
        // Same fill as hover, as in the Wi-Fi list.
        return isKeyboardHighlighted || hover.isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.clear)
    }

    private var name: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    private var location: String {
        "in \(SboxViewModel.displayPath(URL(fileURLWithPath: path).deletingLastPathComponent().path))"
    }

    var body: some View {
        Button {
            Task { await viewModel.selectFolderFlow(path) }
        } label: {
            HStack(spacing: 8) {
                ModuleIcon(systemImage: "folder.fill", tint: isSelected && isEnabled ? .accentColor : nil)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(name)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if isDefault {
                            Text("Default")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(.quaternary))
                        }
                    }
                    Text(location)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(isEnabled ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 6)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(highlightFill)
            )
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovered = $0 }
        .help("New agent sessions and shells start in \(SboxViewModel.displayPath(path))")
        .accessibilityLabel(isDefault ? "\(name), default folder" : name)
        .accessibilityValue(SboxViewModel.displayPath(path))
        .accessibilityHint(isSelected ? "" : "Start new sessions in this folder")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("Show in Finder") {
                viewModel.revealInFinder(path)
            }
            Button("Use as Default") {
                Task { await viewModel.useAsDefaultWorkspace(path) }
            }
            .disabled(isDefault || viewModel.isBusy)
            if !isDefault {
                Divider()
                Button("Remove from \(viewModel.vmName)") {
                    Task { await viewModel.unmountFolderFlow(path) }
                }
                .disabled(viewModel.isBusy)
            }
        }
    }
}

// MARK: Launch Modules

/// What a launch module shows at its leading edge.
private enum LaunchIcon {
    case agent(String, appIcon: NSImage?, terminalBadge: Bool)
    case symbol(String)
}

private struct LaunchModule: Identifiable {
    let id: String
    let caption: String
    /// The module's second line: how it opens, or briefly why it cannot.
    let detail: String
    let icon: LaunchIcon
    let accessibilityLabel: String
    let help: String
    let isAvailable: Bool
    let action: () -> Void
}

/// Why one module cannot open: `help` for the tooltip and VoiceOver, `short` for its second line.
private struct LaunchBlocker {
    let help: String
    let short: String
}

/// The launchers. Only agents installed in sbox-dev get a row, and only installed desktop apps
/// get a tile; an agent without its app gets a full-width Terminal tile.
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
        _ launcher: FolderLauncher,
        id: String,
        caption: String,
        readyDetail: String,
        icon: LaunchIcon,
        accessibilityLabel: String,
        readyHelp: String,
        blocker: LaunchBlocker? = nil,
        needsSandboxOn: Bool = true
    ) -> LaunchModule {
        let general = needsSandboxOn ? globalBlocker : appBlocker
        let reason = general ?? blocker?.help
        return LaunchModule(
            id: id,
            caption: caption,
            detail: blocker?.short ?? readyDetail,
            icon: icon,
            accessibilityLabel: accessibilityLabel,
            help: reason ?? readyHelp,
            isAvailable: reason == nil,
            action: { viewModel.launch(launcher) }
        )
    }

    private func cliModule(_ launcher: FolderLauncher, agent: String) -> LaunchModule {
        let name = SboxViewModel.agentDisplayName(agent)
        return module(launcher, id: agent, caption: name, readyDetail: "Terminal",
                      icon: .agent(agent, appIcon: viewModel.desktopAppIcon(for: agent), terminalBadge: true),
                      accessibilityLabel: "Open \(name) in Terminal",
                      readyHelp: "Open \(name) in Terminal in \(folderShown)")
    }

    /// The desktop app tile, or nil when the app is not installed or not supported.
    private func appModule(for agent: String) -> LaunchModule? {
        let name = SboxViewModel.desktopAppName(agent)
        switch agent {
        case "claude" where viewModel.claudeDesktopInstalled:
            let blocker = viewModel.claudeDesktopNeedsUpdate
                ? LaunchBlocker(help: "Needs the Claude app, version 2.110 or later", short: "Update required")
                : nil
            return module(.claudeDesktop, id: "claudeDesktop", caption: name, readyDetail: "App",
                          icon: .agent(agent, appIcon: viewModel.desktopAppIcon(for: agent), terminalBadge: false),
                          accessibilityLabel: "Open the \(name) app",
                          readyHelp: "Open the \(name) app over SSH in \(folderShown)",
                          blocker: blocker)
        case "agy" where viewModel.antigravityDesktopInstalled:
            return module(.agyDesktop, id: "agyDesktop", caption: name, readyDetail: "App",
                          icon: .agent(agent, appIcon: viewModel.desktopAppIcon(for: agent), terminalBadge: false),
                          accessibilityLabel: "Open the \(name) app",
                          readyHelp: "Open the \(name) app over SSH. Choose the folder in \(name).")
        default:
            return nil
        }
    }

    private static let cliLaunchers: [String: FolderLauncher] = ["claude": .claude, "codex": .codex, "agy": .agy]

    /// One row per agent installed in sbox-dev: its Terminal tile, then its app tile if any.
    private var agentRows: [[LaunchModule]] {
        SboxViewModel.canonicalAgentOrder
            .filter { viewModel.isAgentEnabled($0) }
            .compactMap { agent in
                guard let launcher = Self.cliLaunchers[agent] else { return nil }
                return [cliModule(launcher, agent: agent)] + [appModule(for: agent)].compactMap { $0 }
            }
    }

    private var sandboxRow: [LaunchModule] {
        [
            module(.shell, id: "shell", caption: "Shell", readyDetail: "In \(viewModel.vmName)",
                   icon: .symbol("apple.terminal.fill"),
                   accessibilityLabel: "Open a shell in \(viewModel.vmName)",
                   readyHelp: "Open a shell in \(viewModel.vmName) in \(folderShown)"),
            module(.strict, id: "strict", caption: "Strict Sandbox", readyDetail: "Read-only copy",
                   icon: .symbol("lock.shield.fill"),
                   accessibilityLabel: "New strict sandbox",
                   readyHelp: "Choose a repository folder for a read-only strict sandbox. Nothing is mounted into \(viewModel.vmName).",
                   needsSandboxOn: false),
        ]
    }

    /// Ties the launchers to the selected folder.
    private var agentsTitle: String {
        guard viewModel.currentFolder != nil else { return "Open in sbox" }
        return "Open in \u{2018}\(viewModel.currentFolderName)\u{2019}"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PaneMetrics.groupSpacing) {
            VStack(alignment: .leading, spacing: 6) {
                PaneSectionLabel(title: agentsTitle)
                agentsContent
            }
            VStack(alignment: .leading, spacing: 6) {
                PaneSectionLabel(title: "Sandbox")
                moduleRow(sandboxRow)
            }
        }
    }

    @ViewBuilder
    private var agentsContent: some View {
        if viewModel.status != nil && !viewModel.enabled {
            TurnOnPrompt(viewModel: viewModel)
        } else if viewModel.status == nil {
            PaneHint(text: "Agents appear when sbox responds")
        } else if agentRows.isEmpty {
            PaneHint(text: "No agents are installed. Choose them in Settings.")
        } else {
            VStack(spacing: PaneMetrics.moduleSpacing) {
                ForEach(Array(agentRows.enumerated()), id: \.offset) { _, row in
                    moduleRow(row)
                }
            }
        }
    }

    private func moduleRow(_ row: [LaunchModule]) -> some View {
        HStack(spacing: PaneMetrics.moduleSpacing) {
            ForEach(row) { item in
                Button(action: item.action) {
                    HStack(spacing: 8) {
                        iconView(item)
                        ModuleText(title: item.caption, subtitle: item.detail, isDimmed: !item.isAvailable)
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(ModuleButtonStyle())
                .disabled(!item.isAvailable)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(item.accessibilityLabel)
                .accessibilityHint(item.isAvailable ? "" : item.help)
                .help(item.help)
            }
        }
    }

    @ViewBuilder
    private func iconView(_ item: LaunchModule) -> some View {
        switch item.icon {
        case let .agent(agent, appIcon, terminalBadge):
            AgentIcon(agent: agent, appIcon: appIcon, showsTerminalBadge: terminalBadge,
                      size: PaneMetrics.iconDiameter, isDimmed: !item.isAvailable)
        case let .symbol(name):
            ModuleIcon(systemImage: name, isDimmed: !item.isAvailable)
        }
    }
}

/// A one-line secondary hint in place of a group's content.
private struct PaneHint: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "info.circle")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(PaneMetrics.moduleInset)
            .moduleBackground()
    }
}

/// Shown instead of the agent tiles while sandboxing is off.
private struct TurnOnPrompt: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        HStack(spacing: 8) {
            Label("Turn on sandboxing to launch agents", systemImage: "info.circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Turn On") {
                Task { await viewModel.setGlobalEnabled(true) }
            }
            .controlSize(.small)
            .disabled(viewModel.isBusy || !viewModel.canControlSandbox)
            .help("Turn on sandboxing. New agent sessions then run in \(viewModel.vmName).")
        }
        .padding(PaneMetrics.moduleInset)
        .moduleBackground()
    }
}

/// A launch module: a real Button (keyboard focus, accessibility, disabled state) drawn as a
/// Control Centre module that darkens while pressed. The label draws its own unavailable state,
/// so the environment's disabled dimming is not applied on top of it.
private struct ModuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.isEnabled, true)
            .padding(.horizontal, PaneMetrics.moduleInset)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: PaneMetrics.moduleRadius, style: .continuous))
            .moduleBackground(isPressed: configuration.isPressed)
    }
}

// MARK: Footer Rows

/// Menu-style rows, as at the foot of the Wi-Fi and Bluetooth menus.
private struct PaneFooterRows: View {
    @ObservedObject var viewModel: SboxViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
                .padding(.horizontal, PaneMetrics.moduleInset)
                .padding(.bottom, 4)

            PaneMenuRow(
                title: "Settings…",
                shortcut: "⌘,",
                badge: viewModel.status?.staleImage == true ? "Update available" : nil
            ) {
                viewModel.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)

            PaneMenuRow(title: "Quit sbox", shortcut: "⌘Q") {
                viewModel.quit()
            }
            .keyboardShortcut("q", modifiers: .command)
            .help("Quits the menu bar app and stops the Host sbox SSH broker")
        }
    }
}

private struct PaneMenuRow: View {
    let title: String
    var systemImage: String?
    var shortcut: String?
    var badge: String?
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(isEnabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                        .frame(width: 16)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                Spacer(minLength: 8)
                if let badge {
                    Label(badge, systemImage: "circle.fill")
                        .labelStyle(BadgeLabelStyle())
                }
                if let shortcut {
                    Text(shortcut)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, PaneMetrics.moduleInset)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hover.isHovered && isEnabled ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.clear))
            )
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovered = $0 }
    }
}

/// A small orange dot followed by a caption, for "Update available".
private struct BadgeLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
                .font(.system(size: 6))
                .foregroundStyle(.orange)
            configuration.title
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Settings Window

enum SettingsTab: String, CaseIterable, Identifiable {
    case agents
    case folders
    case rootAccess
    case strict
    case ports
    case vm
    case maintenance

    var id: String { rawValue }

    var title: String {
        switch self {
        case .agents: return "Agents"
        case .folders: return "Folders"
        case .rootAccess: return "Root Access"
        case .strict: return "Strict Sandboxes"
        case .ports: return "Port Forwarding"
        case .vm: return "Virtual Machine"
        case .maintenance: return "Maintenance"
        }
    }

    var systemImage: String {
        switch self {
        case .agents: return "sparkles"
        case .folders: return "folder.fill"
        case .rootAccess: return "hand.raised.fill"
        case .strict: return "lock.shield.fill"
        case .ports: return "network"
        case .vm: return "server.rack"
        case .maintenance: return "wrench.and.screwdriver.fill"
        }
    }

    var tint: Color {
        switch self {
        case .agents: return .purple
        case .folders: return .blue
        case .rootAccess: return .red
        case .strict: return .orange
        case .ports: return .teal
        case .vm: return .indigo
        case .maintenance: return .gray
        }
    }

    func summary(vmName: String) -> String {
        switch self {
        case .agents: return "Choose which coding agents are installed in \(vmName), and sign in to them."
        case .folders: return "Folders on your Mac that agents in \(vmName) can read and write."
        case .rootAccess: return "Agents in \(vmName) run commands as root only after you allow them here."
        case .strict: return "Separate VMs that each work on a read-only copy of one repository."
        case .ports: return "Reach servers running in \(vmName) from your Mac."
        case .vm: return "The resources \(vmName) uses, and when it sleeps."
        case .maintenance: return "Updates, checks and uninstalling sbox."
        }
    }

    @MainActor
    func makeView(_ viewModel: SboxViewModel) -> AnyView {
        switch self {
        case .agents: return AnyView(AgentsSettingsView(viewModel: viewModel))
        case .folders: return AnyView(FoldersSettingsView(viewModel: viewModel))
        case .rootAccess: return AnyView(RootAccessSettingsView(viewModel: viewModel, approvals: viewModel.approvals))
        case .strict: return AnyView(StrictSandboxesSettingsView(viewModel: viewModel))
        case .ports: return AnyView(PortForwardingSettingsView(viewModel: viewModel))
        case .vm: return AnyView(VMSettingsView(viewModel: viewModel))
        case .maintenance: return AnyView(MaintenanceSettingsView(viewModel: viewModel))
        }
    }
}

/// The Settings sidebar selection, owned by the window controller so it survives the window closing.
@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var selection: SettingsTab? = .agents
}

/// System Settings layout: a sidebar of panes and a grouped form for the selected one.
struct SettingsRootView: View {
    @ObservedObject var viewModel: SboxViewModel
    @ObservedObject var navigation: SettingsNavigation

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(viewModel: viewModel, navigation: navigation)
                .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 240)
        } detail: {
            (navigation.selection ?? .agents).makeView(viewModel)
        }
        .frame(minWidth: 640, minHeight: 420)
    }
}

/// The Settings sidebar. Internal so the snapshot harness can draw it: on macOS 26 and later the
/// sidebar sits in a Liquid Glass container that offscreen rendering cannot capture.
struct SettingsSidebar: View {
    @ObservedObject var viewModel: SboxViewModel
    @ObservedObject var navigation: SettingsNavigation

    var body: some View {
        List(selection: $navigation.selection) {
            ForEach(SettingsTab.allCases) { tab in
                Label {
                    Text(tab.title)
                } icon: {
                    SettingsIcon(systemImage: tab.systemImage, tint: tab.tint, size: 20)
                }
                .badge(badgeCount(for: tab))
                .tag(tab)
            }
        }
        .listStyle(.sidebar)
    }

    private func badgeCount(for tab: SettingsTab) -> Int {
        switch tab {
        case .strict: return viewModel.status?.strictVms.count ?? 0
        case .ports: return viewModel.status?.forwards.count ?? 0
        default: return 0
        }
    }
}

/// A System Settings style icon: a white glyph on a coloured rounded square.
private struct SettingsIcon: View {
    let systemImage: String
    let tint: Color
    let size: CGFloat

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(tint.gradient)
            )
            .accessibilityHidden(true)
    }
}

/// The first group of every pane, as in System Settings: its icon, name and purpose, centred.
/// An optional status line (for example sbox-dev's state) sits underneath.
private struct SettingsPaneHeader: View {
    let tab: SettingsTab
    let vmName: String
    var status: String?
    var statusIsWarning: Bool = false

    var body: some View {
        Section {
            VStack(spacing: 6) {
                SettingsIcon(systemImage: tab.systemImage, tint: tab.tint, size: 48)
                    .padding(.bottom, 2)
                Text(tab.title)
                    .font(.title3.weight(.semibold))
                Text(tab.summary(vmName: vmName))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let status {
                    Text(status)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(statusIsWarning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
        }
    }
}

/// A Settings row with a title, an optional second line and trailing controls, all vertically
/// centred (LabeledContent aligns trailing controls to the first line instead).
private struct SettingsActionRow<Trailing: View>: View {
    let title: String
    var subtitle: String?
    var subtitleIsWarning: Bool = false
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(subtitleIsWarning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

/// A "…" menu for a list row's less frequent actions.
private struct RowActionsMenu<Content: View>: View {
    let accessibilityLabel: String
    @ViewBuilder let content: Content

    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(accessibilityLabel)
        .help("More actions")
    }
}

/// Shown at the foot of a group with unapplied edits; Revert and Apply appear only when dirty.
private struct PendingChangesRow: View {
    let applyTitle: String
    let canApply: Bool
    let revert: () -> Void
    let apply: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label("Not applied yet", systemImage: "circle.fill")
                .labelStyle(BadgeLabelStyle())
            Spacer()
            Button("Revert", action: revert)
            Button(applyTitle, action: apply)
                .keyboardShortcut(.defaultAction)
                .disabled(!canApply)
        }
    }
}

/// A standard Settings window with a System Settings style sidebar.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    static let defaultContentSize = NSSize(width: 700, height: 620)
    static let minimumContentSize = NSSize(width: 640, height: 420)

    let navigation = SettingsNavigation()
    private var window: NSWindow?
    private weak var viewModel: SboxViewModel?
    private var titleSubscription: AnyCancellable?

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

    /// Builds the Settings window. Internal so the snapshot harness can render it.
    func makeWindow(viewModel: SboxViewModel) -> NSWindow {
        let host = NSHostingController(rootView: SettingsRootView(viewModel: viewModel, navigation: navigation))
        // The window, not SwiftUI, owns its size: it opens at defaultContentSize and can grow.
        host.sizingOptions = []
        let window = SettingsWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbar = NSToolbar(identifier: "SboxSettings")
        window.toolbarStyle = .unified
        window.contentMinSize = Self.minimumContentSize
        window.setContentSize(Self.defaultContentSize)
        window.isReleasedWhenClosed = false
        window.delegate = self
        titleSubscription = navigation.$selection.sink { [weak window] tab in
            window?.title = (tab ?? .agents).title
        }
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

/// Shows the busy state and the current error or confirmation near the top of a Settings form.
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
            SettingsPaneHeader(tab: .agents, vmName: viewModel.vmName)
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                Group {
                    ForEach(SboxViewModel.canonicalAgentOrder, id: \.self) { agent in
                        agentRow(agent)
                    }
                }
                .disabled(controlsDisabled)

                if viewModel.hasAgentChanges {
                    PendingChangesRow(
                        applyTitle: "Apply Changes…",
                        canApply: !viewModel.draftAgents.isEmpty && !viewModel.isBusy,
                        revert: { viewModel.revertAgentChanges() },
                        apply: { viewModel.applyAgentChanges() }
                    )
                    .disabled(viewModel.isBusy)
                }
            } header: {
                Text("Installed in \(viewModel.vmName)")
            } footer: {
                Text(viewModel.draftAgents.isEmpty
                     ? "Select at least one agent."
                     : "Newly enabled agents install into the base image and open sign-in in Terminal.")
                    .foregroundStyle(viewModel.draftAgents.isEmpty ? Color.orange : Color.secondary)
            }

            Section {
                SettingsActionRow(title: "Sign in to agents", subtitle: "Opens in Terminal") {
                    Button("Sign In…") {
                        viewModel.openInTerminal(.login)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// An agent row: its icon, name and command on the left, a switch centred on the right.
    private func agentRow(_ agent: String) -> some View {
        let title = SboxViewModel.agentDisplayName(agent)
        return HStack(spacing: 10) {
            AgentIcon(agent: agent, appIcon: viewModel.desktopAppIcon(for: agent), showsTerminalBadge: true, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(agent)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 8)
            Toggle("\(title) (\(agent))", isOn: viewModel.agentBinding(agent))
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }
}

/// Small borderless icon buttons for list rows, in the secondary colour.
private struct RowIconButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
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
            SettingsPaneHeader(tab: .folders, vmName: viewModel.vmName)
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                if mounts.isEmpty {
                    Text("No folders are mounted.")
                        .foregroundStyle(.secondary)
                }
                ForEach(mounts, id: \.path) { entry in
                    mountRow(entry)
                }
            } header: {
                HStack {
                    Text("Mounted in \(viewModel.vmName)")
                    Spacer()
                    Button("Mount Folder…") {
                        Task { await viewModel.mountFolderFlow() }
                    }
                    .controlSize(.small)
                    .disabled(viewModel.isBusy || status == nil)
                }
            } footer: {
                Text("sbox opens in the default folder when you have not chosen another one.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func defaultActions(_ entry: (path: String, isDefault: Bool)) -> some View {
        Button("Use as Default") {
            Task { await viewModel.useAsDefaultWorkspace(entry.path) }
        }
        .disabled(entry.isDefault || viewModel.isBusy || status == nil)
        Button("Choose Another Default Folder…") {
            Task { await viewModel.changeDefaultWorkspaceFlow() }
        }
        .disabled(viewModel.isBusy || status == nil)
    }

    private func mountRow(_ entry: (path: String, isDefault: Bool)) -> some View {
        let name = URL(fileURLWithPath: entry.path).lastPathComponent
        return HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .foregroundStyle(Color.accentColor)
                .imageScale(.large)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                    if entry.isDefault {
                        Text("Default")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(.quaternary))
                    }
                }
                Text(SboxViewModel.displayPath(entry.path))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            RowIconButton(systemImage: "magnifyingglass.circle.fill", label: "Show \(name) in Finder") {
                viewModel.revealInFinder(entry.path)
            }
            if !entry.isDefault {
                RowIconButton(systemImage: "eject.circle.fill", label: "Unmount \(name)") {
                    Task { await viewModel.unmountFolderFlow(entry.path) }
                }
                .disabled(viewModel.isBusy)
            }
            RowActionsMenu(accessibilityLabel: "More actions for \(name)") {
                defaultActions(entry)
            }
        }
        .contextMenu {
            defaultActions(entry)
        }
    }
}

private struct StrictSandboxesSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var vms: [StrictVM] { viewModel.status?.strictVms ?? [] }

    var body: some View {
        Form {
            SettingsPaneHeader(tab: .strict, vmName: viewModel.vmName)
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                if vms.isEmpty {
                    Text("No strict sandboxes.")
                        .foregroundStyle(.secondary)
                }
                ForEach(vms) { vm in
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield")
                            .foregroundStyle(.secondary)
                            .imageScale(.large)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(vm.name)
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(vm.status == "Running" ? Color.green : Color.secondary)
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                                Text("\(vm.status) · \(SboxViewModel.displayPath(vm.workspace))")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("Export Patch…") {
                            viewModel.openInTerminal(.strictExportPatch(name: vm.name))
                        }
                        .controlSize(.small)
                        .help("Export the sandbox's changes as a patch in Terminal")
                        RowActionsMenu(accessibilityLabel: "More actions for \(vm.name)") {
                            Button("Destroy…", role: .destructive) {
                                Task { await viewModel.destroyStrictVM(vm) }
                            }
                            .disabled(viewModel.isBusy)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Sandboxes")
                    Spacer()
                    Button("New Strict Sandbox…") {
                        Task { await viewModel.newStrictSandboxFlow() }
                    }
                    .controlSize(.small)
                    .disabled(viewModel.isBusy)
                }
            } footer: {
                Text("Each strict sandbox copies one repository read-only into its own VM. Export a patch to bring its changes back.")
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
            SettingsPaneHeader(tab: .ports, vmName: viewModel.vmName)
            SettingsMessagesSection(viewModel: viewModel)

            Section("Active forwards") {
                if forwards.isEmpty {
                    Text("No ports are forwarded.")
                        .foregroundStyle(.secondary)
                }
                ForEach(forwards) { forward in
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.left.arrow.right")
                            .foregroundStyle(.secondary)
                            .imageScale(.large)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Button {
                                viewModel.openPortInBrowser(forward.hostPort)
                            } label: {
                                HStack(spacing: 3) {
                                    Text(verbatim: "localhost:\(forward.hostPort)")
                                        .monospacedDigit()
                                    Image(systemName: "arrow.up.forward")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            .buttonStyle(.link)
                            .help("Open in Browser")
                            .accessibilityLabel("Open localhost port \(String(forward.hostPort)) in browser")
                            Text(verbatim: "to \(viewModel.vmName):\(forward.guestPort)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer(minLength: 8)
                        RowActionsMenu(accessibilityLabel: "More actions for port \(String(forward.hostPort))") {
                            Button("Open in Browser") {
                                viewModel.openPortInBrowser(forward.hostPort)
                            }
                            Divider()
                            Button("Stop Forwarding", role: .destructive) {
                                Task { await viewModel.removePortForward(forward.hostPort) }
                            }
                            .disabled(viewModel.isBusy)
                        }
                    }
                }
            }

            Section {
                HStack(spacing: 8) {
                    Text("Port")
                        .accessibilityHidden(true)
                    Spacer(minLength: 8)
                    TextField("Port", text: $viewModel.portInput, prompt: Text(verbatim: "3000 or 8080:3000"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .frame(width: 160)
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
            SettingsPaneHeader(
                tab: .vm,
                vmName: viewModel.vmName,
                status: "\(viewModel.vmName): \(viewModel.vmStateDescription)",
                statusIsWarning: viewModel.vmNeedsAttention
            )
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                Group {
                    resourceRow("CPUs", detail: "Up to \(viewModel.maxHostCpus)", value: "\(viewModel.draftCpus)") {
                        Stepper("CPUs", value: viewModel.draftCpusBinding, in: 1...viewModel.maxHostCpus)
                    }
                    resourceRow("Memory", detail: "Up to \(viewModel.maxVmMemoryGib) GiB", value: "\(viewModel.draftMemoryGib) GiB") {
                        Stepper("Memory", value: viewModel.draftMemoryBinding, in: 2...viewModel.maxVmMemoryGib)
                    }
                    resourceRow("Disk", detail: "Can only grow", value: "\(viewModel.draftDiskGib) GiB") {
                        Stepper("Disk", value: viewModel.draftDiskBinding, in: viewModel.minVmDiskGib...2000, step: 10)
                    }
                }
                .disabled(controlsDisabled)

                if viewModel.hasResourceChanges {
                    PendingChangesRow(
                        applyTitle: "Apply Resources…",
                        canApply: !viewModel.isBusy,
                        revert: { viewModel.revertResourceChanges() },
                        apply: { Task { await viewModel.applyResourceChanges() } }
                    )
                    .disabled(viewModel.isBusy)
                }
            } header: {
                Text("Resources")
            } footer: {
                Text("Applying new resources restarts \(viewModel.vmName).")
                    .foregroundStyle(.secondary)
            }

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

    private func resourceRow<S: View>(
        _ title: String,
        detail: String,
        value: String,
        @ViewBuilder stepper: () -> S
    ) -> some View {
        SettingsActionRow(title: title, subtitle: detail) {
            HStack(spacing: 8) {
                Text(value)
                    .monospacedDigit()
                stepper()
                    .labelsHidden()
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct MaintenanceSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel

    private var status: SboxStatus? { viewModel.status }

    var body: some View {
        Form {
            SettingsPaneHeader(tab: .maintenance, vmName: viewModel.vmName)
            SettingsMessagesSection(viewModel: viewModel)

            Section {
                LabeledContent("Version") {
                    Text(status?.sboxVersion ?? "Unknown")
                        .textSelection(.enabled)
                }

                SettingsActionRow(
                    title: "Base image",
                    subtitle: status?.staleImage == true ? "Update available. Opens in Terminal." : "Opens in Terminal",
                    subtitleIsWarning: status?.staleImage == true
                ) {
                    Button("Update…") {
                        viewModel.openInTerminal(.update)
                    }
                }

                SettingsActionRow(title: "Rebuild \(viewModel.vmName)", subtitle: "Opens in Terminal") {
                    Button("Rebuild…") {
                        viewModel.openInTerminal(.refresh)
                    }
                }

                SettingsActionRow(
                    title: "Security boundaries",
                    subtitle: "Checks that \(viewModel.vmName) is isolated as expected"
                ) {
                    Button("Verify") {
                        Task { await viewModel.verifySecurityBoundaries() }
                    }
                    .disabled(viewModel.isBusy)
                }
            }

            Section {
                SettingsActionRow(title: "Uninstall sbox", subtitle: "Your folders are not touched") {
                    Button("Uninstall…", role: .destructive) {
                        Task { await viewModel.uninstallSboxFlow() }
                    }
                    .disabled(viewModel.isBusy)
                }
            } footer: {
                Text("Removes sbox VMs, the SSH broker and shell hooks. Terminal lists everything first and asks you to confirm.")
                    .foregroundStyle(.secondary)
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

// MARK: Approval Panel

/// The panel's content: one request at a time, with Deny as the default (Return and Esc).
struct ApprovalPanelView: View {
    static let width: CGFloat = 500

    @ObservedObject var center: ApprovalCenter
    @ObservedObject var selection: ApprovalSelection

    private var index: Int? {
        guard let id = selection.currentID else { return center.pending.isEmpty ? nil : 0 }
        return center.pending.firstIndex { $0.id == id } ?? (center.pending.isEmpty ? nil : 0)
    }

    var body: some View {
        Group {
            if let index {
                // Capture the record itself: a decision goes to exactly what is on screen, never to
                // whatever sits at this index when the click lands.
                let request = center.pending[index]
                ApprovalRequestView(
                    request: request,
                    position: index + 1,
                    count: center.pending.count,
                    isDeciding: center.deciding.contains(request.id),
                    // Armed only for this exact record (id, nonce and hash): a fallback to another
                    // record, or the same id with new content, shows disarmed until the delay passes.
                    isArmed: selection.isArmed(for: request.id),
                    error: center.errors[request.id],
                    onPage: { step in page(from: index, by: step) },
                    onDecide: { choice in decide(request, choice) }
                )
            } else {
                Text("No requests are waiting.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 18)
        .frame(width: Self.width)
    }

    private func page(from index: Int, by step: Int) {
        let count = center.pending.count
        guard count > 1 else { return }
        selection.show(center.pending[(index + step + count) % count].id)
    }

    private func decide(_ request: ApprovalRequest, _ choice: ApprovalChoice) {
        // Allow is pointer only: a key press (Space or Return on a focused button, from Full Keyboard
        // Access or anything else) never allows. Deny stays on Return and Esc.
        if choice != .deny && NSApp.currentEvent?.type == .keyDown { return }
        guard choice == .deny || selection.isArmed(for: request.id) else { return }
        Task { await center.decide(request, choice) }
    }
}

private struct CommandHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private final class MeasuredHeight: ObservableObject {
    @Published var value: CGFloat = 0
}

private struct ApprovalRequestView: View {
    let request: ApprovalRequest
    let position: Int
    let count: Int
    let isDeciding: Bool
    let isArmed: Bool
    let error: String?
    let onPage: (Int) -> Void
    let onDecide: (ApprovalChoice) -> Void

    private static let commandMaxHeight: CGFloat = 180

    @StateObject private var commandHeight = MeasuredHeight()

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            let left = ApprovalText.remaining(until: request.deadline, now: context.date)
            content(secondsLeft: left)
        }
    }

    private func content(secondsLeft: Int) -> some View {
        let expired = secondsLeft == 0
        let canAllow = isArmed && !isDeciding && !expired && request.canAllow
        return VStack(alignment: .leading, spacing: 14) {
            header

            commandBox

            if request.truncated {
                Label("This command is longer than sbox can show, so what you see is cut short. It can only be denied.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            details

            HStack(spacing: 6) {
                Image(systemName: expired ? "clock.badge.xmark" : "clock")
                    .accessibilityHidden(true)
                Text(expired ? "Expired. The VM denies it." : "Denied automatically in \(ApprovalText.countdown(secondsLeft))")
                    .monospacedDigit()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)

            if let error {
                Label {
                    Text(verbatim: error).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.octagon.fill")
                }
                .font(.callout)
                .foregroundStyle(.red)
            }

            Divider()

            buttons(canAllow: canAllow)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            SettingsIcon(systemImage: "hand.raised.fill", tint: .red, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(ApprovalText.title(for: request))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(ApprovalText.agentName(request.agent) == nil
                     ? "The VM could not tell which agent started it."
                     : "Agent name as reported by \(request.instance).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if count > 1 {
                HStack(spacing: 2) {
                    Button { onPage(-1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Previous request")
                    Text("\(position) of \(count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(minWidth: 44)
                    Button { onPage(1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("Next request")
                }
                .buttonStyle(.borderless)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Request \(position) of \(count)")
            }
        }
    }

    /// The whole command, monospaced and selectable. It wraps and scrolls; it is never cut short here.
    private var commandBox: some View {
        let text = Text(verbatim: request.commandLine.isEmpty ? "(empty command)" : request.commandLine)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        return ScrollView(.vertical) {
            text.background(
                GeometryReader { proxy in
                    Color.clear.preference(key: CommandHeightKey.self, value: proxy.size.height)
                }
            )
        }
        // As tall as the command, up to a limit; longer commands scroll.
        .frame(height: min(max(commandHeight.value, 36), Self.commandMaxHeight))
        .onPreferenceChange(CommandHeightKey.self) { commandHeight.value = $0 }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor))
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Command")
        .accessibilityValue(request.commandLine)
    }

    private var details: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
            detailRow("Run as", runAs)
            detailRow("Folder", request.cwd.isEmpty ? "Unknown" : request.cwd)
            detailRow("Requested by", requestedBy)
            detailRow("VM", request.instance)
            detailRow("Session", request.sessionShort ?? "None (not from a terminal session)")
        }
        .font(.callout)
    }

    private var runAs: String {
        let name = request.runasUser.isEmpty ? "root" : request.runasUser
        return request.runasUID.map { "\(name) (uid \($0))" } ?? name
    }

    private var requestedBy: String {
        var text = request.user.isEmpty ? "Unknown user" : request.user
        if let uid = request.uid { text += " (uid \(uid))" }
        if !request.tty.isEmpty { text += " on \(request.tty)" }
        return text
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Text(verbatim: value)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func buttons(canAllow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if request.noninteractive {
                Text("This came from sudo -n, which is only ever allowed inside a 15 minute window.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .center, spacing: 8) {
                if request.canOpenWindow {
                    Button("Allow for 15 Minutes") { onDecide(.window) }
                        .disabled(!canAllow)
                        .focusable(false)
                        .help("Any root command from this session, without asking, for 15 minutes")
                }
                Spacer(minLength: 8)
                if isDeciding {
                    ProgressView().controlSize(.small)
                }
                if !request.truncated {
                    Button("Allow Once") { onDecide(.once) }
                        .disabled(!canAllow)
                        .focusable(false)
                }
                Button("Deny") { onDecide(.deny) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isDeciding)
            }
            .background {
                // Esc denies too.
                Button("") { onDecide(.deny) }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isDeciding)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            if request.canOpenWindow {
                Text("Allow for 15 Minutes: any root command from this session (\(request.sessionShort ?? "")) runs without asking.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !request.noninteractive && !request.truncated {
                Text("Not from a terminal session, so it can only be allowed once.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: Root Requests Module

/// Shown in the pane only while a request is waiting or a 15 minute window is open.
private struct RootRequestsModule: View {
    @ObservedObject var viewModel: SboxViewModel
    @ObservedObject var approvals: ApprovalCenter

    var body: some View {
        if !approvals.pending.isEmpty || !approvals.windows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                PaneSectionLabel(title: "Root Access")
                TimelineView(.periodic(from: Date(), by: 1)) { context in
                    VStack(spacing: 0) {
                        ForEach(approvals.pending) { request in
                            PendingRequestRow(request: request, now: context.date) {
                                viewModel.showApprovalPanel(requestID: request.id)
                            }
                        }
                        ForEach(approvals.windows) { window in
                            OpenWindowRow(
                                window: window,
                                now: context.date,
                                isRevoking: approvals.revoking.contains(window.id)
                            ) {
                                Task { await approvals.revoke(window) }
                            }
                        }
                        Divider()
                            .padding(.horizontal, PaneMetrics.moduleInset)
                        PaneMenuRow(title: "Root Access Settings…") {
                            viewModel.openSettings(tab: .rootAccess)
                        }
                        .padding(4)
                    }
                }
                .padding(.vertical, 4)
                .moduleBackground()
            }
        }
    }
}

private struct PendingRequestRow: View {
    let request: ApprovalRequest
    let now: Date
    let action: () -> Void

    @StateObject private var hover = HoverState()

    var body: some View {
        let left = ApprovalText.remaining(until: request.deadline, now: now)
        Button(action: action) {
            HStack(spacing: 8) {
                ModuleIcon(systemImage: "hand.raised.fill", tint: .red)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(ApprovalText.agentName(request.agent) ?? request.instance)
                            .font(.callout.weight(.semibold))
                        Text("waiting")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text(verbatim: request.commandLine)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .truncationMode(.tail)
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                Text(ApprovalText.countdown(left))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hover.isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.clear))
                    .padding(.horizontal, 4)
            )
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovered = $0 }
        .help("Review this request")
        .accessibilityLabel("\(ApprovalText.title(for: request)). \(ApprovalText.countdown(left)) left")
        .accessibilityHint("Opens the request so you can allow or deny it")
    }
}

private struct OpenWindowRow: View {
    let window: ApprovalWindow
    let now: Date
    let isRevoking: Bool
    let revoke: () -> Void

    var body: some View {
        let left = ApprovalText.remaining(until: window.deadline, now: now)
        HStack(spacing: 8) {
            ModuleIcon(systemImage: "lock.open.fill", tint: .orange)
            ModuleText(
                title: "\(ApprovalText.agentName(window.agent) ?? "Session") · \(window.sessionShort)",
                subtitle: "Any root command, \(ApprovalText.minutesLeft(left))"
            )
            Spacer(minLength: 8)
            Button("Revoke", action: revoke)
                .controlSize(.small)
                .disabled(isRevoking)
                .help("End this window now. Root commands from the session ask again.")
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .accessibilityElement(children: .combine)
    }
}

// MARK: Root Access Settings

private struct RootAccessSettingsView: View {
    @ObservedObject var viewModel: SboxViewModel
    @ObservedObject var approvals: ApprovalCenter

    private var statusLine: (String, Bool) {
        if !approvals.isReachable { return ("sbox is not responding, so requests cannot reach this Mac", true) }
        let connected = approvals.relays.filter(\.connected).map(\.instance)
        if connected.isEmpty { return ("No VM is connected for approvals", false) }
        return ("Connected to \(connected.joined(separator: ", "))", false)
    }

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            Form {
                SettingsPaneHeader(
                    tab: .rootAccess,
                    vmName: viewModel.vmName,
                    status: statusLine.0,
                    statusIsWarning: statusLine.1
                )

                Section {
                    explanation("Each sudo in \(viewModel.vmName) waits for you on this Mac. A panel shows the full command, and Deny is the default.")
                    explanation("Allow Once runs that command only. Allow for 15 Minutes lets the same terminal session run any root command without asking until the time runs out.")
                    explanation("Requests you do not answer within 2 minutes are denied. sudo -n is denied unless a window is open.")
                } header: {
                    Text("How approval works")
                }

                if !approvals.pending.isEmpty {
                    Section("Waiting for you") {
                        ForEach(approvals.pending) { request in
                            HStack(spacing: 8) {
                                Image(systemName: "hand.raised.fill")
                                    .foregroundStyle(.red)
                                    .imageScale(.large)
                                    .frame(width: 24)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ApprovalText.title(for: request))
                                    Text(verbatim: request.commandLine)
                                        .font(.system(.subheadline, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                Spacer(minLength: 8)
                                Text(ApprovalText.countdown(ApprovalText.remaining(until: request.deadline, now: context.date)))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Button("Review…") {
                                    viewModel.showApprovalPanel(requestID: request.id)
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Section {
                    if approvals.windows.isEmpty {
                        Text("No session can run root commands without asking.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(approvals.windows) { window in
                        let left = ApprovalText.remaining(until: window.deadline, now: context.date)
                        HStack(spacing: 8) {
                            Image(systemName: "lock.open")
                                .foregroundStyle(.secondary)
                                .imageScale(.large)
                                .frame(width: 24)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(ApprovalText.agentName(window.agent) ?? "Unknown agent") in \(window.instance), session \(window.sessionShort)")
                                Text("Until \(ApprovalText.ukTime(window.expires)), \(ApprovalText.minutesLeft(left))")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button("Revoke") {
                                Task { await approvals.revoke(window) }
                            }
                            .controlSize(.small)
                            .disabled(approvals.revoking.contains(window.id))
                        }
                    }
                } header: {
                    Text("Open windows")
                } footer: {
                    Text("Revoke ends a window early. The session's next root command asks again.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    if approvals.recent.isEmpty {
                        Text("No decisions yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(approvals.recent) { record in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: record.isAllowed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(record.isAllowed ? Color.green : Color.secondary)
                                .frame(width: 24)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: record.commandLine)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(3)
                                    .truncationMode(.tail)
                                Text("\(record.outcome) · \(ApprovalText.agentName(record.agent) ?? "Unknown agent") · \(record.instance) · \(ApprovalText.ukTime(record.time, now: context.date))")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Recent decisions")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("The last 10 since sbox started. Times are UK time.")
                        Self.terminalHint
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
    }

    /// "In Terminal, run sbox approvals …" with the commands in monospace.
    private static var terminalHint: Text {
        let parts: [(String, Bool)] = [
            ("In Terminal, run ", false), ("sbox approvals", true), (" to see requests, then ", false),
            ("sbox approve <id>", true), (" or ", false), ("sbox deny <id>", true), (".", false),
        ]
        var text = Text(verbatim: "")
        for (part, isCode) in parts {
            let piece = Text(verbatim: part)
            text = text + (isCode ? piece.font(.system(.subheadline, design: .monospaced)) : piece)
        }
        return text
    }

    private func explanation(_ text: String) -> some View {
        Text(text)
            .fixedSize(horizontal: false, vertical: true)
    }
}
