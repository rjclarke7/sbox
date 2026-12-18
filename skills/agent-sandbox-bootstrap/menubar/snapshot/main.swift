// Snapshot harness for SboxMenu.swift. Renders the menu bar pane and every Settings pane from
// fixture state to PNG files, in Light and Dark Mode, at 2x. Build and run with snapshot.sh.
//
// It never runs the sbox CLI, touches launchd or starts the SSH broker: view models come from
// SboxViewModel.init(snapshotStatus:...), which exists only when compiled with -D SBOX_SNAPSHOT,
// and the pane is rendered without the window observer that starts polling.

import AppKit
import SwiftUI

// MARK: - Fixtures

@MainActor
enum Fixture {
    static let home = NSHomeDirectory()
    /// Real folders, because the pane checks that its current folder exists.
    static let workspace = home + "/sbox-workspace"
    static let repo = workspace + "/sbox"
    static let notes = home + "/Documents"

    /// Builds a status by decoding JSON, the same path the app takes for `sbox status --json`.
    static func status(
        enabled: Bool = true,
        vmStatus: String = "Running",
        sshSessions: Int = 1,
        cliSessions: Int = 1,
        agents: [String] = ["claude", "codex", "agy"],
        staleImage: Bool = false,
        mounts: [String]? = nil,
        forwards: [(Int, Int)] = [],
        strict: [(String, String, String)] = []
    ) -> SboxStatus {
        let json: [String: Any] = [
            "sbox_version": "0.9.2",
            "enabled": enabled,
            "vm_name": "sbox-dev",
            "vm_status": vmStatus,
            "stale_image": staleImage,
            "broker_running": true,
            "broker_port": 2222,
            "active_ssh_connections": sshSessions,
            "active_cli_sessions": cliSessions,
            "default_workspace": workspace,
            "mounts": mounts ?? [workspace, repo],
            "forwards": forwards.map { ["host_port": $0.0, "guest_port": $0.1] },
            "idle_timeout_minutes": 45,
            "strict_vms": strict.map { ["name": $0.0, "status": $0.1, "workspace": $0.2] },
            "enabled_agents": agents,
            "vm_cpus": 4,
            "vm_memory_gib": 8,
            "vm_disk_gib": 80,
            "host_cpus": 10,
            "host_ram_gib": 32,
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(SboxStatus.self, from: data)
    }

    /// The first `count` of seven mounts: the default workspace, the repository (both real
    /// folders), then others that only need to look plausible.
    static func mounts(_ count: Int) -> [String] {
        Array([
            workspace, repo, notes,
            home + "/code/api-gateway", home + "/code/web-dashboard",
            home + "/code/infra/terraform-modules", home + "/Desktop/scratch",
        ].prefix(count))
    }

    /// A pending sudo request, decoded from broker JSON like the app's long-poll replies.
    static func request(
        id: String,
        agent: String = "claude",
        command: String,
        cwd: String? = nil,
        expiresIn: Int = 102,
        truncated: Bool = false,
        session: String? = "4f2a9c"
    ) -> ApprovalRequest {
        var json: [String: Any] = [
            "id": id, "nonce": String(repeating: "ab", count: 32), "instance": "sbox-dev", "vm_id": "a1b2c3d4",
            "user": "rob", "uid": 501, "runas_user": "root", "runas_uid": 0, "command": "/usr/bin/apt-get",
            "argv": command.split(separator: " ").map(String.init), "command_line": command, "truncated": truncated,
            "cwd": cwd ?? repo, "tty": "/dev/pts/2", "noninteractive": false, "agent": agent, "pid": 48211,
            "created": 1_797_000_000, "expires": 1_797_000_120, "expires_in": expiresIn,
        ]
        if let session {
            json["session_key"] = "48190:1203344"
            json["session_short"] = session
        } else {
            json["session_key"] = NSNull()
            json["session_short"] = ""
        }
        return decode(json)
    }

    static func window(agent: String = "codex", session: String = "9d31e0", expiresIn: Int = 754) -> ApprovalWindow {
        decode([
            "vm_id": "a1b2c3d4", "session_key": "51022:1209911", "session_short": session, "instance": "sbox-dev",
            "agent": agent, "expires": Int(Date().timeIntervalSince1970) + expiresIn, "expires_in": expiresIn,
        ])
    }

    static func record(_ command: String, decision: String, by: String = "user:menubar", window: Bool = false,
                       agent: String = "claude", minutesAgo: Int) -> ApprovalRecord {
        decode([
            "time": Int(Date().timeIntervalSince1970) - minutesAgo * 60, "instance": "sbox-dev", "vm_id": "a1b2c3d4",
            "id": String(format: "%08x", command.hashValue & 0xffffffff), "command_line": command, "agent": agent,
            "decision": decision, "decided_by": by, "window": window ? ["session": "9d31e0"] : NSNull(),
        ])
    }

    static func relay() -> ApprovalRelay {
        decode(["instance": "sbox-dev", "vm_id": "a1b2c3d4", "connected": true, "signer": "SHA256:x"])
    }

    static func decode<T: Decodable>(_ json: [String: Any]) -> T {
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(T.self, from: data)
    }

    static let longCommand = """
        bash -c set -euo pipefail; for pkg in build-essential libssl-dev pkg-config protobuf-compiler \
        libpq-dev postgresql-client redis-tools; do apt-get install -y --no-install-recommends "$pkg"; done; \
        curl -fsSL https://deb.nodesource.com/setup_22.x | bash -; apt-get install -y nodejs; \
        npm install -g pnpm@9 typescript@5.6 tsx; echo 'export PNPM_HOME=/usr/local/share/pnpm' >> /etc/profile.d/pnpm.sh; \
        systemctl daemon-reload; systemctl enable --now postgresql redis-server; \
        sed -i 's/^#listen_addresses.*/listen_addresses = '"'"'localhost'"'"'/' /etc/postgresql/17/main/postgresql.conf; \
        update-ca-certificates --fresh; chown -R rob:rob /home/rob.linux/.cache /home/rob.linux/.npm; \
        ln -sf /usr/local/share/pnpm/pnpm /usr/local/bin/pnpm; install -m 0755 ./scripts/dev-proxy /usr/local/bin/dev-proxy; \
        printf '%s\n' 'net.ipv4.ip_unprivileged_port_start=0' > /etc/sysctl.d/90-dev.conf; sysctl --system
        """

    static var recentDecisions: [ApprovalRecord] {
        [
            record("apt-get install -y ripgrep", decision: "allow", minutesAgo: 3),
            record("systemctl restart docker", decision: "allow", window: true, agent: "codex", minutesAgo: 6),
            record("rm -rf /var/lib/apt/lists/*", decision: "deny", minutesAgo: 14),
            record("tee /etc/hosts", decision: "timeout", minutesAgo: 31),
            record("nft list ruleset", decision: "deny", by: "noninteractive", agent: "agy", minutesAgo: 52),
            record("apt-get update", decision: "allow", by: "user:cli", minutesAgo: 75),
        ]
    }

    static var settingsStatus: SboxStatus {
        status(
            staleImage: true,
            mounts: [workspace, repo, notes],
            forwards: [(3000, 3000), (8080, 5173)],
            strict: [
                ("review-auth", "Running", repo),
                ("spike-parser", "Stopped", workspace + "/parser"),
            ]
        )
    }
}

// MARK: - Stand-in App Icons

@MainActor
enum StandInIcons {
    /// A plain app-style icon (white symbol on a coloured squircle) for an app that is not
    /// installed where the harness runs, so the "app installed" look can still be rendered.
    static func make(systemImage: String, colour: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 128, height: 128), flipped: false) { rect in
            let tile = rect.insetBy(dx: 12, dy: 12)
            colour.setFill()
            NSBezierPath(roundedRect: tile, xRadius: 24, yRadius: 24).fill()
            let config = NSImage.SymbolConfiguration(pointSize: 56, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let symbol = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let size = symbol.size
                symbol.draw(in: NSRect(x: tile.midX - size.width / 2, y: tile.midY - size.height / 2,
                                       width: size.width, height: size.height))
            }
            return true
        }
    }

    /// The app's own .icns, read straight from its bundle. NSWorkspace's icon lookup needs the
    /// icon services daemon, which a sandboxed harness cannot reach (it returns a placeholder).
    static func bundleIcon(_ appPath: String) -> NSImage? {
        let info = NSDictionary(contentsOfFile: appPath + "/Contents/Info.plist")
        guard var name = info?["CFBundleIconFile"] as? String else { return nil }
        if !name.hasSuffix(".icns") { name += ".icns" }
        return NSImage(contentsOfFile: appPath + "/Contents/Resources/" + name)
    }

    /// Registers each app's real bundle icon when it is installed, otherwise a stand-in.
    static func install() {
        let apps: [(path: String, symbol: String, colour: NSColor)] = [
            (SboxViewModel.claudeDesktopAppPath, "asterisk", .systemOrange),
            (SboxViewModel.antigravityAppPath, "triangle.fill", .systemBlue),
        ]
        for app in apps {
            AppIcons.snapshotIcons[app.path] = bundleIcon(app.path) ?? make(systemImage: app.symbol, colour: app.colour)
        }
    }
}

// MARK: - Rendering

@MainActor
enum Snapshot {
    static var outputDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sbox-snaps")
    static let appearances: [(suffix: String, name: NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]

    static func settle() {
        for _ in 0..<3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    /// Draws a view hierarchy into a 2x bitmap and writes it as PNG.
    static func write(_ view: NSView, name: String) {
        let url = outputDirectory.appendingPathComponent("\(name).png")
        guard let png = bitmap(view).representation(using: .png, properties: [:]) else { fatalError("PNG encoding failed for \(name)") }
        try! png.write(to: url)
        print(url.path)
    }

    /// Draws the Settings window, then its sidebar rows on top. On macOS 26 and later the sidebar
    /// lives in a Liquid Glass container whose content is drawn out of process, so cacheDisplay
    /// leaves it blank; the same SettingsSidebar view is rendered on its own and laid over it.
    static func writeSettings(_ window: NSWindow, controller: SettingsWindowController, model: SboxViewModel, name: String) {
        let frameView = window.contentView!.superview!
        let bounds = frameView.bounds
        let base = bitmap(frameView)

        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        let sidebarSize = NSSize(width: 200, height: bounds.height - titlebarHeight)
        let sidebarHost = NSHostingView(rootView:
            // No selection: an inactive offscreen window draws the selected row as a black bar.
            SettingsSidebar(viewModel: model, navigation: SettingsNavigation.unselected())
                .scrollContentBackground(.hidden)
                .frame(width: sidebarSize.width, height: sidebarSize.height)
                .background(Color(nsColor: .windowBackgroundColor))
        )
        let sidebarWindow = NSWindow(
            contentRect: NSRect(origin: .zero, size: sidebarSize),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        sidebarWindow.appearance = window.appearance
        sidebarWindow.backgroundColor = .clear
        sidebarWindow.isOpaque = false
        sidebarWindow.contentView = sidebarHost
        settle()
        sidebarHost.layoutSubtreeIfNeeded()
        settle()
        // Its materials also draw flat white offscreen; hide them so only the rows are drawn.
        hideEffectViews(in: sidebarHost)
        let sidebar = bitmap(sidebarHost)

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { fatalError("Could not allocate bitmap for \(name)") }
        rep.size = bounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        base.draw(in: bounds)
        // The glass sidebar draws flat white offscreen; lay the separately drawn rows (on the
        // window background) over it, below the title bar.
        sidebar.draw(in: NSRect(origin: .zero, size: sidebarSize))
        NSGraphicsContext.restoreGraphicsState()
        let url = outputDirectory.appendingPathComponent("\(name).png")
        try! rep.representation(using: .png, properties: [:])!.write(to: url)
        print(url.path)
    }

    static func hideEffectViews(in view: NSView) {
        for subview in view.subviews {
            if subview is NSVisualEffectView {
                subview.isHidden = true
            } else {
                hideEffectViews(in: subview)
            }
        }
    }

    /// A 2x bitmap of a view.
    static func bitmap(_ view: NSView) -> NSBitmapImageRep {
        let bounds = view.bounds
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width * 2),
            pixelsHigh: Int(bounds.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { fatalError("Could not allocate bitmap") }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    /// The pane, on the window background (materials draw flat offscreen), sized to fit.
    static func pane(_ name: String, _ makeModel: () -> SboxViewModel) {
        for appearance in appearances {
            let model = makeModel()
            let root = SboxControlPaneView(viewModel: model)
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: root)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 360, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: appearance.name)
            window.contentView = host
            settle()
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            settle()
            write(host, name: "pane-\(name)-\(appearance.suffix)")
        }
    }

    /// The approval panel's content on the window background, at its real width.
    static func panel(_ name: String, _ make: () -> (ApprovalCenter, ApprovalSelection)) {
        for appearance in appearances {
            let (center, selection) = make()
            let root = ApprovalPanelView(center: center, selection: selection)
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: root)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: ApprovalPanelView.width, height: 400),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.appearance = NSAppearance(named: appearance.name)
            window.contentView = host
            settle()
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            settle()
            write(host, name: "panel-\(name)-\(appearance.suffix)")
        }
    }

    /// The status item image, plain and badged, enlarged on a menu bar coloured strip.
    static func menuBarIcons() {
        for appearance in appearances {
            let row = HStack(spacing: 18) {
                ForEach([0, 1], id: \.self) { waiting in
                    Image(nsImage: MenuBarIcon.image(enabled: true, waitingRequests: waiting)!)
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 66, height: 54)
                        .foregroundStyle(.primary)
                }
            }
            .padding(14)
            .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: row)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 90),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance.name)
            window.contentView = host
            settle()
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            settle()
            write(host, name: "menubar-icon-\(appearance.suffix)")
        }
    }

    /// The real Settings window (sidebar and toolbar included), one image per pane.
    static func settings(_ tab: SettingsTab, _ makeModel: () -> SboxViewModel) {
        for appearance in appearances {
            let model = makeModel()
            let controller = SettingsWindowController()
            let window = controller.makeWindow(viewModel: model)
            window.appearance = NSAppearance(named: appearance.name)
            controller.navigation.selection = tab
            if tab == .rootAccess {
                // Tall enough to show every section of this pane in one image.
                window.setContentSize(NSSize(width: SettingsWindowController.defaultContentSize.width, height: 1180))
            }
            // Never ordered in: it stays off screen, and ordering in would let the window server
            // constrain its frame to whatever screen this process can see.
            settle()
            window.contentView?.layoutSubtreeIfNeeded()
            settle()
            writeSettings(window, controller: controller, model: model, name: "settings-\(tab.rawValue)-\(appearance.suffix)")
        }
    }
}

extension SettingsNavigation {
    static func unselected() -> SettingsNavigation {
        let navigation = SettingsNavigation()
        navigation.selection = nil
        return navigation
    }
}

// MARK: - Entry Point

@main
struct SnapshotMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if CommandLine.arguments.count > 1 {
            Snapshot.outputDirectory = URL(fileURLWithPath: CommandLine.arguments[1])
        }
        try! FileManager.default.createDirectory(at: Snapshot.outputDirectory, withIntermediateDirectories: true)
        StandInIcons.install()

        // Pane states.
        Snapshot.pane("running") {
            SboxViewModel(
                snapshotStatus: Fixture.status(mounts: Fixture.mounts(4)),
                lastStatusSuccess: Date(),
                currentFolder: Fixture.repo,
                lastLauncher: .claude,
                claudeDesktopInstalled: true
            )
        }
        Snapshot.pane("sleeping") {
            SboxViewModel(
                snapshotStatus: Fixture.status(vmStatus: "Stopped", sshSessions: 0, cliSessions: 0, staleImage: true),
                currentFolder: Fixture.workspace,
                claudeDesktopInstalled: true
            )
        }
        Snapshot.pane("off") {
            SboxViewModel(
                snapshotStatus: Fixture.status(enabled: false, vmStatus: "Stopped", sshSessions: 0, cliSessions: 0),
                currentFolder: Fixture.workspace,
                claudeDesktopInstalled: true
            )
        }
        Snapshot.pane("unavailable") {
            SboxViewModel(
                snapshotStatus: nil,
                statusFailures: 3,
                lastStatusSuccess: Date().addingTimeInterval(-600)
            )
        }
        Snapshot.pane("folders-1") {
            SboxViewModel(
                snapshotStatus: Fixture.status(mounts: Fixture.mounts(1)),
                currentFolder: Fixture.workspace,
                claudeDesktopInstalled: true,
                antigravityDesktopInstalled: true
            )
        }
        Snapshot.pane("folders-7") {
            SboxViewModel(
                snapshotStatus: Fixture.status(mounts: Fixture.mounts(7)),
                currentFolder: Fixture.repo,
                claudeDesktopInstalled: true
            )
        }
        Snapshot.pane("folders-keyboard") {
            // Arrow keys have moved the highlight to api-gateway; the checkmark stays on the current folder.
            SboxViewModel(
                snapshotStatus: Fixture.status(mounts: Fixture.mounts(4)),
                currentFolder: Fixture.repo,
                claudeDesktopInstalled: true,
                folderKeyboardHighlight: Fixture.home + "/code/api-gateway"
            )
        }
        Snapshot.pane("agent-without-app") {
            // Claude Code and Antigravity CLI are installed in sbox-dev, but neither desktop app is.
            SboxViewModel(
                snapshotStatus: Fixture.status(agents: ["claude", "agy"]),
                currentFolder: Fixture.repo
            )
        }
        Snapshot.pane("claude-only") {
            SboxViewModel(
                snapshotStatus: Fixture.status(sshSessions: 0, cliSessions: 1, agents: ["claude"]),
                currentFolder: Fixture.repo,
                lastLauncher: .claudeDesktop,
                claudeDesktopInstalled: true
            )
        }
        Snapshot.pane("all-agents-desktop-old") {
            SboxViewModel(
                snapshotStatus: Fixture.status(),
                currentFolder: Fixture.repo,
                lastLauncher: .shell,
                claudeDesktopInstalled: true,
                claudeDesktopNeedsUpdate: true,
                antigravityDesktopInstalled: true
            )
        }
        Snapshot.pane("error-busy") {
            let model = SboxViewModel(
                snapshotStatus: Fixture.status(),
                currentFolder: Fixture.repo,
                claudeDesktopInstalled: true
            )
            model.isBusy = true
            model.busyLabel = "Mounting folder…"
            model.transitionLabel = "Restarting sandbox…"
            model.errorMessage = "Failed to mount ~/Documents: folder is outside your home directory."
            return model
        }

        // Sudo approvals.
        Snapshot.pane("root-requests") {
            SboxViewModel(
                snapshotStatus: Fixture.status(mounts: Fixture.mounts(2)),
                currentFolder: Fixture.repo,
                claudeDesktopInstalled: true,
                approvals: ApprovalCenter(
                    snapshotPending: [Fixture.request(id: "7c1e09ab", command: "apt-get install -y postgresql-17 redis-server")],
                    windows: [Fixture.window()],
                    relays: [Fixture.relay()]
                )
            )
        }
        Snapshot.panel("one") {
            let request = Fixture.request(id: "7c1e09ab", command: "apt-get install -y postgresql-17 redis-server")
            let selection = ApprovalSelection()
            selection.show(request.id, armImmediately: true)
            return (ApprovalCenter(snapshotPending: [request]), selection)
        }
        Snapshot.panel("long") {
            let request = Fixture.request(id: "0b44d2e1", command: Fixture.longCommand, cwd: Fixture.home + "/code/infra/terraform-modules/environments/staging", truncated: true)
            let selection = ApprovalSelection()
            selection.show(request.id, armImmediately: true)
            return (ApprovalCenter(snapshotPending: [request]), selection)
        }
        Snapshot.panel("queue") {
            let requests = [
                Fixture.request(id: "11aa22bb", command: "systemctl restart nginx", expiresIn: 41),
                Fixture.request(id: "33cc44dd", agent: "codex", command: "chown -R rob:rob /srv/app", expiresIn: 88, session: "9d31e0"),
                Fixture.request(id: "55ee66ff", agent: "unknown", command: "mount -t tmpfs tmpfs /mnt/scratch", expiresIn: 117, session: nil),
            ]
            let selection = ApprovalSelection()
            selection.show(requests[1].id, armImmediately: true)
            return (ApprovalCenter(
                snapshotPending: requests,
                errors: [requests[1].id: "The VM did not acknowledge the decision in time"]
            ), selection)
        }
        Snapshot.menuBarIcons()

        // Settings panes, with 3 mounts, 2 strict VMs and 2 port forwards.
        for tab in SettingsTab.allCases {
            Snapshot.settings(tab) {
                let model = SboxViewModel(
                    snapshotStatus: Fixture.settingsStatus,
                    currentFolder: Fixture.repo,
                    claudeDesktopInstalled: true,
                    antigravityDesktopInstalled: true,
                    approvals: tab == .rootAccess ? ApprovalCenter(
                        snapshotPending: [Fixture.request(id: "7c1e09ab", command: "apt-get install -y postgresql-17")],
                        windows: [Fixture.window()],
                        recent: Fixture.recentDecisions,
                        relays: [Fixture.relay()]
                    ) : nil
                )
                if tab == .agents {
                    // Show an unapplied change, so Revert and Apply are enabled.
                    model.agentBinding("agy").wrappedValue = false
                }
                if tab == .vm {
                    // Likewise an unapplied resource change.
                    model.draftCpusBinding.wrappedValue = 6
                }
                return model
            }
        }
    }
}
