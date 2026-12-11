import SwiftUI

struct GuestsView: View {
    @EnvironmentObject var appState: AppState
    @State private var searchText = ""
    @State private var typeFilter = "all"
    @State private var onlyRunning = false

    private var filteredGuests: [PveGuest] {
        let all = appState.snapshot?.guests ?? []
        return all.filter { g in
            if typeFilter == "qemu" && g.type != .qemu { return false }
            if typeFilter == "lxc" && g.type != .lxc { return false }
            if onlyRunning && !g.isRunning { return false }
            if !searchText.isEmpty {
                let q = searchText.lowercased()
                return g.name.lowercased().contains(q)
                    || "\(g.vmid)".contains(q)
                    || g.node.lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("类型", selection: $typeFilter) {
                        Text("全部").tag("all")
                        Text("VM (QEMU)").tag("qemu")
                        Text("容器 (LXC)").tag("lxc")
                    }
                    .pickerStyle(.segmented)

                    Toggle("仅显示运行中", isOn: $onlyRunning)
                }

                Section("实例列表 (\(filteredGuests.count))") {
                    if filteredGuests.isEmpty {
                        Text("暂无匹配的虚拟机或容器")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredGuests) { guest in
                            NavigationLink {
                                GuestDetailView(guest: guest)
                            } label: {
                                guestRow(guest)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $searchText, prompt: "搜索名称、VMID 或节点")
            .navigationTitle("VM & 容器")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 8) {
                        RoutePillButton()
                        Button {
                            Task { await appState.refreshCluster() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
            }
            .refreshable {
                await appState.refreshCluster()
            }
        }
    }

    private func guestRow(_ g: PveGuest) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(statusColor(g).opacity(0.16))
                    .frame(width: 38, height: 38)
                Image(systemName: g.type == .qemu ? "desktopcomputer" : "shippingbox.fill")
                    .font(.subheadline)
                    .foregroundStyle(statusColor(g))
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("\(g.vmid)")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                    Text(g.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                }
                Text(
                    g.isRunning
                    ? "\(g.type.label) · \(g.node) · CPU \(Formatters.percent(g.cpu)) · 内存 \(Formatters.bytes(g.mem))"
                    : "\(g.type.label) · \(g.node) · \(g.status)"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func statusColor(_ g: PveGuest) -> Color {
        if g.isRunning { return .green }
        if g.isPaused { return .orange }
        return .secondary
    }
}

// MARK: - Guest Detail View

struct GuestDetailView: View {
    @EnvironmentObject var appState: AppState
    let guest: PveGuest

    @State private var timeframe = "hour"
    @State private var rrdPoints: [PveRrdPoint] = []
    @State private var isLoadingRrd = true
    @State private var actionBusy = false
    @State private var confirmAction: (action: String, label: String)?
    @State private var launchedTask: (node: String, upid: String, title: String)?
    @State private var errorAlert: String?

    private var currentGuest: PveGuest {
        appState.snapshot?.guests.first(where: { $0.id == guest.id }) ?? guest
    }

    var body: some View {
        let g = currentGuest
        List {
            Section("运行状态") {
                HStack {
                    Label(g.status.uppercased(), systemImage: "circle.fill")
                        .font(.caption.bold())
                        .foregroundStyle(g.isRunning ? .green : (g.isPaused ? .orange : .secondary))
                    Spacer()
                    Text("\(g.type.label) · \(g.node)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if g.uptime > 0 {
                        Text("· \(Formatters.uptime(g.uptime))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                MetricProgressView(label: "CPU (\(g.cpus) vCPU)", valueText: Formatters.percent(g.cpu), ratio: g.cpu)
                MetricProgressView(label: "内存", valueText: "\(Formatters.bytes(g.mem)) / \(Formatters.bytes(g.maxMem))", ratio: g.memRatio)
                LabeledContent("网络 入 / 出", value: "\(Formatters.bytes(g.netIn)) / \(Formatters.bytes(g.netOut))")
                LabeledContent("磁盘配额", value: Formatters.bytes(g.maxDisk))
            }

            Section("远程控制台") {
                if g.type == .qemu {
                    NavigationLink {
                        NoVncConsoleView(title: g.name, node: g.node, guestType: g.type, vmid: g.vmid)
                    } label: {
                        Label("noVNC 图形桌面", systemImage: "display")
                    }
                    .disabled(!g.isRunning)
                }

                NavigationLink {
                    XtermConsoleView(title: "\(g.name) (\(g.vmid))", node: g.node, guestType: g.type, vmid: g.vmid)
                } label: {
                    Label(g.type == .lxc ? "打开 LXC Shell 终端" : "打开串口终端 (xterm)", systemImage: "terminal.fill")
                }
                .disabled(!g.isRunning)
            }

            Section("电源控制") {
                Button {
                    Task { await runPower("start", label: "开机") }
                } label: {
                    Label("开机 (Start)", systemImage: "play.fill")
                }
                .disabled(actionBusy || g.isRunning)

                Button {
                    confirmAction = ("shutdown", "优雅关机")
                } label: {
                    Label("优雅关机 (Shutdown)", systemImage: "power")
                }
                .disabled(actionBusy || !g.isRunning)

                Button {
                    confirmAction = ("reboot", "重启")
                } label: {
                    Label("重启 (Reboot)", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(actionBusy || !g.isRunning)

                if g.type == .qemu {
                    if g.isPaused {
                        Button {
                            Task { await runPower("resume", label: "恢复") }
                        } label: {
                            Label("恢复运行 (Resume)", systemImage: "play.circle")
                        }
                        .disabled(actionBusy)
                    } else {
                        Button {
                            confirmAction = ("suspend", "挂起")
                        } label: {
                            Label("挂起 (Suspend)", systemImage: "pause.circle")
                        }
                        .disabled(actionBusy || !g.isRunning)
                    }
                }

                Button(role: .destructive) {
                    confirmAction = ("stop", "强制断电")
                } label: {
                    Label("强制断电 (Force Stop)", systemImage: "bolt.slash.fill")
                }
                .disabled(actionBusy || g.isStopped)
            }

            Section {
                RrdChartCard(
                    title: "历史监控图表",
                    points: rrdPoints,
                    timeframe: $timeframe,
                    isLoading: isLoadingRrd
                ) {
                    Task { await loadRrd() }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("\(g.vmid) · \(g.name)")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadRrd() }
        .refreshable {
            await appState.refreshCluster()
            await loadRrd()
        }
        .confirmationDialog(
            "确认对 \(g.name) 执行「\(confirmAction?.label ?? "")」？",
            isPresented: Binding(get: { confirmAction != nil }, set: { if !$0 { confirmAction = nil } }),
            titleVisibility: .visible
        ) {
            if let act = confirmAction {
                Button("确认\(act.label)", role: act.action == "stop" ? .destructive : nil) {
                    Task { await runPower(act.action, label: act.label) }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { launchedTask != nil }, set: { if !$0 { launchedTask = nil } })) {
            if let t = launchedTask {
                NavigationStack {
                    TaskLogView(node: t.node, upid: t.upid, title: t.title)
                        .environmentObject(appState)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("关闭") { launchedTask = nil }
                            }
                        }
                }
            }
        }
        .alert("操作失败", isPresented: Binding(get: { errorAlert != nil }, set: { if !$0 { errorAlert = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorAlert ?? "")
        }
    }

    private func loadRrd() async {
        isLoadingRrd = true
        do {
            rrdPoints = try await appState.pveAPI.fetchGuestRrd(
                node: guest.node,
                type: guest.type,
                vmid: guest.vmid,
                timeframe: timeframe
            )
        } catch {
            AppLogger.shared.error("pve", "Guest RRD failed: \(error.localizedDescription)")
        }
        isLoadingRrd = false
    }

    private func runPower(_ action: String, label: String) async {
        actionBusy = true
        defer { actionBusy = false }
        do {
            let upid = try await appState.pveAPI.guestPowerAction(
                node: guest.node,
                type: guest.type,
                vmid: guest.vmid,
                action: action
            )
            if !upid.isEmpty {
                launchedTask = (guest.node, upid, "\(label) · \(guest.name)")
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await appState.refreshCluster()
        } catch {
            errorAlert = error.localizedDescription
        }
    }
}
