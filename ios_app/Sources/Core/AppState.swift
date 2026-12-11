import Foundation
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    let bridge = BridgeClient()
    lazy var pveAPI = PveAPIClient(bridge: bridge)

    // Startup & Bridge
    @Published var bridgeReady = false
    @Published var bridgeError: String?

    // Tailscale
    @Published var tsStatus = TsStatus()
    @Published var tsHostname: String = UserDefaults.standard.string(forKey: "ts_hostname") ?? "pveclient-ios"
    @Published var tsControlUrl: String = UserDefaults.standard.string(forKey: "ts_control_url") ?? ""
    @Published var tsAutoStart: Bool = UserDefaults.standard.bool(forKey: "ts_auto_start")
    @Published var tsAcceptRoutes: Bool = (UserDefaults.standard.object(forKey: "ts_accept_routes") as? Bool) ?? true
    @Published var tsAuthKey: String = KeychainStore.load(account: "ts_auth_key") ?? ""

    // Servers
    @Published var servers: [ServerProfile] = []
    @Published var activeServerId: String?

    // Session & Data
    @Published var isDemoMode = false
    @Published var routeState = RouteState()
    @Published var snapshot: PveClusterSnapshot?
    @Published var isConnecting = false
    @Published var waitingForTailscale = false
    @Published var isRefreshing = false
    @Published var sessionError: String?

    // TOTP 2FA Challenge
    @Published var pendingTfaChallenge: String?
    @Published var pendingTfaUsername: String?

    private var currentTicket: String?
    private var currentCsrf: String?
    private var tsPollTask: Task<Void, Never>?
    private var hasEnteredBackground = false
    private var pendingReprobeAfterConnect = false
    private var tsPostReadyRetryCount = 0

    var activeServer: ServerProfile? {
        if let id = activeServerId, let match = servers.first(where: { $0.id == id }) {
            return match
        }
        return servers.first
    }

    init() {
        loadSavedServers()
    }

    func bootstrap() async {
        guard !bridgeReady else { return }
        AppLogger.shared.info("app", "Bootstrapping PVEClient native iOS app")
        do {
            try bridge.start()
            bridgeReady = true
            bridgeError = nil
            await refreshTailscaleStatus()
            if tsAutoStart && !tsStatus.started {
                await startTailscale()
            } else if tsStatus.started {
                startTailscalePolling()
            }
            if activeServer != nil {
                await connectActiveServer(forceProbe: true)
            }
        } catch {
            bridgeError = error.localizedDescription
            AppLogger.shared.error("app", "Bootstrap failed: \(error.localizedDescription)")
        }
    }

    func handleDidEnterBackground() {
        hasEnteredBackground = true
    }

    func handleForegroundResume() async {
        guard bridgeReady, hasEnteredBackground else { return }
        hasEnteredBackground = false
        AppLogger.shared.info("lifecycle", "App entered foreground; verifying bridge listener & waking tsnet")
        do {
            try bridge.ensureRunning()
        } catch {
            AppLogger.shared.error("lifecycle", "Failed to recover bridge listener on resume: \(error.localizedDescription)")
        }
        if tsStatus.started {
            if let st = try? await bridge.wakeTailscale() {
                applyTailscaleStatus(st)
            }
        }
        guard !isDemoMode, activeServer != nil, !isConnecting else { return }
        if snapshot == nil || routeState.mode == .auto {
            await reprobeRoutes()
        } else {
            await refreshCluster()
        }
    }

    // MARK: - Tailscale Actions

    func saveTailscaleSettings() {
        let host = tsHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        tsHostname = host.isEmpty ? "pveclient-ios" : host
        UserDefaults.standard.set(tsHostname, forKey: "ts_hostname")
        UserDefaults.standard.set(tsControlUrl.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "ts_control_url")
        UserDefaults.standard.set(tsAutoStart, forKey: "ts_auto_start")
        UserDefaults.standard.set(tsAcceptRoutes, forKey: "ts_accept_routes")
        let key = tsAuthKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            KeychainStore.delete(account: "ts_auth_key")
        } else {
            KeychainStore.save(key, account: "ts_auth_key")
        }
    }

    func startTailscale() async {
        saveTailscaleSettings()
        do {
            let st = try await bridge.startTailscale(
                hostname: tsHostname,
                authKey: tsAuthKey.trimmingCharacters(in: .whitespacesAndNewlines),
                controlUrl: tsControlUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                acceptRoutes: tsAcceptRoutes
            )
            applyTailscaleStatus(st)
            startTailscalePolling()
        } catch {
            AppLogger.shared.error("tailscale", "Start failed: \(error.localizedDescription)")
            tsStatus.lastError = error.localizedDescription
        }
    }

    func stopTailscale() async {
        tsPollTask?.cancel()
        waitingForTailscale = false
        do {
            tsStatus = try await bridge.stopTailscale()
        } catch {
            AppLogger.shared.error("tailscale", "Stop failed: \(error.localizedDescription)")
        }
    }

    func logoutTailscale() async {
        tsPollTask?.cancel()
        waitingForTailscale = false
        do {
            tsStatus = try await bridge.logoutTailscale()
        } catch {
            AppLogger.shared.error("tailscale", "Logout failed: \(error.localizedDescription)")
        }
    }

    func refreshTailscaleStatus() async {
        if let st = try? await bridge.fetchTailscaleStatus() {
            applyTailscaleStatus(st)
        }
    }

    private func applyTailscaleStatus(_ newStatus: TsStatus) {
        let wasRunning = tsStatus.isRunning
        tsStatus = newStatus

        if !newStatus.started || newStatus.needsLogin {
            if waitingForTailscale {
                waitingForTailscale = false
                if newStatus.needsLogin {
                    sessionError = "Tailscale 需要重新登录认证，请前往「设置 → Tailscale」完成登录。"
                }
            }
            return
        }

        if newStatus.isRunning {
            if isConnecting {
                if !wasRunning {
                    pendingReprobeAfterConnect = true
                    AppLogger.shared.info("tailscale", "Embedded tsnet became Running during active connect; queued auto re-probe")
                }
                return
            }

            let becameRunning = !wasRunning
            if becameRunning || waitingForTailscale {
                if becameRunning {
                    AppLogger.shared.info("tailscale", "Embedded tsnet is now Running")
                }
                Task { await handleTailscaleBecameRunning() }
            }
        }
    }

    private func handleTailscaleBecameRunning() async {
        guard bridgeReady, !isDemoMode, activeServer != nil, !isConnecting else { return }
        let tsProbeReachable = routeState.probes["tailscale"]?.reachable ?? false
        let shouldReprobe =
            waitingForTailscale ||
            snapshot == nil ||
            (routeState.mode == .auto && routeState.activeRoute != "lan" && routeState.activeRoute != "tailscale") ||
            (routeState.mode == .tailscale && !tsProbeReachable)

        guard shouldReprobe else { return }
        waitingForTailscale = false
        tsPostReadyRetryCount = 0
        AppLogger.shared.info("router", "Auto re-probing routes after Tailscale came online")
        if snapshot == nil {
            await connectActiveServer(forceProbe: true)
        } else {
            await reprobeRoutes()
        }
    }

    private func startTailscalePolling() {
        tsPollTask?.cancel()
        tsPollTask = Task {
            while !Task.isCancelled {
                let fastInterval = !tsStatus.isRunning || waitingForTailscale
                try? await Task.sleep(nanoseconds: fastInterval ? 1_000_000_000 : 15_000_000_000)
                if Task.isCancelled { break }
                await refreshTailscaleStatus()
                if !tsStatus.started { break }
            }
        }
    }

    // MARK: - Server Persistence

    func loadSavedServers() {
        if let data = UserDefaults.standard.data(forKey: "pve_servers_v1"),
           let decoded = try? JSONDecoder().decode([ServerProfile].self, from: data) {
            servers = decoded
        }
        activeServerId = UserDefaults.standard.string(forKey: "pve_active_server_id") ?? servers.first?.id
    }

    func enterDemoMode() {
        DemoClusterStore.shared.reset()
        isDemoMode = true
        pveAPI.demoMode = true
        sessionError = nil
        pendingTfaChallenge = nil
        var demoRoute = RouteState()
        demoRoute.activeRoute = "lan"
        demoRoute.latencyMs = 3
        demoRoute.mode = .auto
        routeState = demoRoute
        snapshot = DemoClusterStore.shared.snapshot()
        AppLogger.shared.info("demo", "Entered offline interactive Demo Mode")
    }

    func exitDemoMode() async {
        isDemoMode = false
        pveAPI.demoMode = false
        resetSession()
        if activeServer != nil {
            await connectActiveServer(forceProbe: true)
        }
    }

    func saveServer(_ profile: ServerProfile, secret: ServerSecret) async {
        if isDemoMode {
            isDemoMode = false
            pveAPI.demoMode = false
        }
        if let idx = servers.firstIndex(where: { $0.id == profile.id }) {
            servers[idx] = profile
        } else {
            servers.append(profile)
        }
        persistServers()
        if let secretData = try? JSONEncoder().encode(secret),
           let str = String(data: secretData, encoding: .utf8) {
            KeychainStore.save(str, account: "pve_secret_\(profile.id)")
        }
        activeServerId = profile.id
        UserDefaults.standard.set(profile.id, forKey: "pve_active_server_id")
        resetSession()
        await connectActiveServer(forceProbe: true)
    }

    func deleteServer(id: String) {
        servers.removeAll { $0.id == id }
        KeychainStore.delete(account: "pve_secret_\(id)")
        if activeServerId == id {
            activeServerId = servers.first?.id
            UserDefaults.standard.set(activeServerId, forKey: "pve_active_server_id")
            resetSession()
        }
        persistServers()
    }

    func selectServer(id: String) async {
        isDemoMode = false
        pveAPI.demoMode = false
        activeServerId = id
        UserDefaults.standard.set(id, forKey: "pve_active_server_id")
        resetSession()
        await connectActiveServer(forceProbe: true)
    }

    func loadSecret(for serverId: String) -> ServerSecret {
        guard let raw = KeychainStore.load(account: "pve_secret_\(serverId)"),
              let data = raw.data(using: .utf8),
              let secret = try? JSONDecoder().decode(ServerSecret.self, from: data) else {
            return ServerSecret()
        }
        return secret
    }

    private func persistServers() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: "pve_servers_v1")
        }
    }

    // MARK: - Proxmox Session

    func resetSession() {
        currentTicket = nil
        currentCsrf = nil
        snapshot = nil
        sessionError = nil
        waitingForTailscale = false
        pendingReprobeAfterConnect = false
        tsPostReadyRetryCount = 0
        pendingTfaChallenge = nil
        pendingTfaUsername = nil
    }

    func connectActiveServer(forceProbe: Bool) async {
        guard bridgeReady, let profile = activeServer, !isConnecting else { return }
        isConnecting = true
        waitingForTailscale = false
        pendingReprobeAfterConnect = false
        sessionError = nil
        pendingTfaChallenge = nil

        do {
            let secret = loadSecret(for: profile.id)
            var state = try await bridge.configureTarget(
                profile: profile,
                secret: secret,
                ticket: currentTicket ?? "",
                csrfToken: currentCsrf ?? ""
            )
            if forceProbe {
                state = try await bridge.probeRoutes()
            }
            routeState = state

            if forceProbe && !state.probes.isEmpty && !state.probes.values.contains(where: \.reachable) {
                let queuedReprobe = pendingReprobeAfterConnect
                pendingReprobeAfterConnect = false
                let latestTs = try? await bridge.fetchTailscaleStatus()
                let wasRunning = tsStatus.isRunning
                if let st = latestTs {
                    tsStatus = st
                }
                isConnecting = false

                let tsNowRunning = tsStatus.isRunning
                let tsNotReadyDuringProbe = state.probes["tailscale"]?.error == "tailscale not connected"
                if tsNowRunning && (queuedReprobe || !wasRunning || tsNotReadyDuringProbe || tsPostReadyRetryCount < 2) {
                    tsPostReadyRetryCount += 1
                    waitingForTailscale = true
                    AppLogger.shared.info("tailscale", "tsnet is Running after unreachable probe; scheduling automatic retry #\(tsPostReadyRetryCount)")
                    Task {
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        await self.connectActiveServer(forceProbe: true)
                    }
                    return
                }

                if tsStatus.started && !tsStatus.isRunning && !tsStatus.needsLogin {
                    waitingForTailscale = true
                    sessionError = nil
                    if tsPollTask == nil || tsPollTask?.isCancelled == true {
                        startTailscalePolling()
                    }
                    AppLogger.shared.info("pve", "No routes reachable yet while tsnet is still starting; waiting for Running")
                } else {
                    waitingForTailscale = false
                    let details = state.probes
                        .sorted(by: { $0.key < $1.key })
                        .map { "\($0.key): \($0.value.error ?? "不可达")" }
                        .joined(separator: "；")
                    let hint = (!tsStatus.started && profile.routeMode != .lan) ? "（若不在内网，请先在「设置 → Tailscale」启动内置节点）" : ""
                    sessionError = "暂无可用连接链路（\(details)）\(hint)"
                    AppLogger.shared.warn("pve", "No reachable routes after probe: \(details)")
                }
                return
            }

            if profile.authMode == .password && (currentTicket?.isEmpty ?? true) {
                let res = try await pveAPI.createTicket(
                    username: profile.fullUsername,
                    password: secret.password
                )
                if res.needTfa {
                    pendingTfaChallenge = res.ticket
                    pendingTfaUsername = profile.fullUsername
                    isConnecting = false
                    AppLogger.shared.info("pve", "TOTP verification required for \(profile.fullUsername)")
                    return
                }
                currentTicket = res.ticket
                currentCsrf = res.csrfToken
                try await bridge.updateTicketAuth(ticket: res.ticket, csrfToken: res.csrfToken)
            }

            snapshot = try await pveAPI.fetchClusterSnapshot()
            isConnecting = false
            waitingForTailscale = false
            tsPostReadyRetryCount = 0
            AppLogger.shared.info("pve", "Connected to \(profile.name) via \(routeState.activeRoute) (\(routeState.latencyMs)ms)")
            if routeState.activeRoute == "tailscale" && !tsStatus.isRunning {
                await refreshTailscaleStatus()
            }
        } catch {
            isConnecting = false
            waitingForTailscale = false
            sessionError = error.localizedDescription
            AppLogger.shared.error("pve", "Connect failed: \(error.localizedDescription)")
        }
    }

    func submitTotp(code: String) async {
        guard let challenge = pendingTfaChallenge,
              let username = pendingTfaUsername else { return }
        isConnecting = true
        sessionError = nil
        do {
            let res = try await pveAPI.createTicket(
                username: username,
                password: "",
                tfaChallenge: challenge,
                totpCode: code.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            currentTicket = res.ticket
            currentCsrf = res.csrfToken
            try await bridge.updateTicketAuth(ticket: res.ticket, csrfToken: res.csrfToken)
            pendingTfaChallenge = nil
            pendingTfaUsername = nil
            snapshot = try await pveAPI.fetchClusterSnapshot()
            isConnecting = false
        } catch {
            isConnecting = false
            sessionError = "TOTP 验证失败: \(error.localizedDescription)"
            AppLogger.shared.error("pve", "TOTP failed: \(error.localizedDescription)")
        }
    }

    func refreshCluster() async {
        if isDemoMode {
            snapshot = DemoClusterStore.shared.snapshot()
            return
        }
        guard bridgeReady, activeServer != nil else { return }
        if snapshot == nil {
            await connectActiveServer(forceProbe: true)
            return
        }
        isRefreshing = true
        sessionError = nil
        do {
            snapshot = try await pveAPI.fetchClusterSnapshot()
            isRefreshing = false
        } catch let err as PveAPIError where err.statusCode == 401 {
            AppLogger.shared.warn("pve", "PVE ticket expired (401); re-authenticating")
            currentTicket = nil
            currentCsrf = nil
            isRefreshing = false
            await connectActiveServer(forceProbe: false)
        } catch {
            isRefreshing = false
            sessionError = error.localizedDescription
        }
    }

    func switchRouteMode(_ mode: RouteMode) async {
        if let id = activeServer?.id, let idx = servers.firstIndex(where: { $0.id == id }) {
            servers[idx].routeMode = mode
            persistServers()
        }
        if snapshot == nil {
            await connectActiveServer(forceProbe: true)
            return
        }
        isRefreshing = true
        sessionError = nil
        do {
            _ = try await bridge.setRouteMode(mode)
            routeState = try await bridge.probeRoutes()
            await refreshCluster()
        } catch {
            isRefreshing = false
            sessionError = "切换链路失败: \(error.localizedDescription)"
        }
    }

    func reprobeRoutes() async {
        if snapshot == nil {
            await connectActiveServer(forceProbe: true)
            return
        }
        isRefreshing = true
        sessionError = nil
        do {
            routeState = try await bridge.probeRoutes()
            await refreshCluster()
        } catch {
            isRefreshing = false
            sessionError = "重新探测失败: \(error.localizedDescription)"
        }
    }
}
