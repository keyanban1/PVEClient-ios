import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var appState: AppState
    @Binding var selectedTab: Int
    @State private var showAddServer = false
    @State private var totpCode = ""

    private var showTotpBinding: Binding<Bool> {
        Binding(
            get: { appState.pendingTfaChallenge != nil },
            set: { if !$0 { appState.pendingTfaChallenge = nil } }
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if !appState.bridgeReady {
                    VStack(spacing: 14) {
                        if let err = appState.bridgeError {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.orange)
                            Text("内置网络内核启动失败")
                                .font(.headline)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("重试启动") {
                                Task { await appState.bootstrap() }
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            ProgressView("正在启动内置 Go 网络核心…")
                        }
                    }
                    .padding()
                } else if appState.activeServer == nil {
                    VStack(spacing: 16) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 52))
                            .foregroundStyle(.secondary)
                        Text("欢迎使用 PVEClient")
                            .font(.title3.bold())
                        Text("添加 Proxmox VE 服务器，支持内网直连、内置 Tailscale (tsnet) 与公网远程自动无缝切换。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button {
                            showAddServer = true
                        } label: {
                            Label("添加 Proxmox 服务器", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                } else {
                    clusterContent
                }
            }
            .navigationTitle(appState.activeServer?.name ?? "PVE 总览")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 8) {
                        RoutePillButton()
                        Button {
                            Task { await appState.refreshCluster() }
                        } label: {
                            if appState.isRefreshing || appState.isConnecting {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showAddServer) {
                ServerEditView(existing: nil)
                    .environmentObject(appState)
            }
            .alert("Proxmox 二步验证 (TOTP)", isPresented: showTotpBinding) {
                TextField("6 位动态验证码", text: $totpCode)
                    .keyboardType(.numberPad)
                Button("取消", role: .cancel) {
                    appState.pendingTfaChallenge = nil
                    totpCode = ""
                }
                Button("验证") {
                    let code = totpCode
                    totpCode = ""
                    Task { await appState.submitTotp(code: code) }
                }
            } message: {
                Text("请输入 \(appState.pendingTfaUsername ?? "") 的 TOTP 验证码")
            }
        }
    }

    private var clusterContent: some View {
        List {
            if let err = appState.sessionError {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("连接异常", systemImage: "exclamationmark.circle.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(.red)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("重新探测并连接") {
                                Task { await appState.connectActiveServer(forceProbe: true) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("查看诊断日志") {
                                selectedTab = 4
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            if let snap = appState.snapshot {
                Section("集群概览") {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        kpiTile(
                            title: "虚拟机 (QEMU)",
                            value: "\(snap.runningVms) / \(snap.totalVms)",
                            subtitle: "运行中 / 总计",
                            icon: "desktopcomputer",
                            color: .blue
                        )
                        kpiTile(
                            title: "容器 (LXC)",
                            value: "\(snap.runningContainers) / \(snap.totalContainers)",
                            subtitle: "运行中 / 总计",
                            icon: "shippingbox.fill",
                            color: .teal
                        )
                        kpiTile(
                            title: "集群 CPU",
                            value: Formatters.percent(snap.avgCpuUsage),
                            subtitle: "共 \(snap.totalCpus) 核",
                            icon: "cpu",
                            color: .orange
                        )
                        kpiTile(
                            title: "集群内存",
                            value: Formatters.bytes(snap.usedMem),
                            subtitle: "总计 \(Formatters.bytes(snap.totalMem))",
                            icon: "memorychip",
                            color: .purple
                        )
                    }
                    .padding(.vertical, 4)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }

                Section("集群节点 (\(snap.nodes.count))") {
                    ForEach(snap.nodes) { node in
                        NavigationLink {
                            NodeDetailView(node: node)
                        } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Circle()
                                        .fill(node.isOnline ? Color.green : Color.red)
                                        .frame(width: 9, height: 9)
                                    Text(node.node)
                                        .font(.headline)
                                    Spacer()
                                    Text("运行 \(Formatters.uptime(node.uptime))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                MetricProgressView(
                                    label: "CPU (\(node.maxCpu) 核)",
                                    valueText: Formatters.percent(node.cpu),
                                    ratio: node.cpu
                                )
                                MetricProgressView(
                                    label: "内存",
                                    valueText: "\(Formatters.bytes(node.mem)) / \(Formatters.bytes(node.maxMem))",
                                    ratio: node.memRatio
                                )
                                MetricProgressView(
                                    label: "系统盘",
                                    valueText: "\(Formatters.bytes(node.disk)) / \(Formatters.bytes(node.maxDisk))",
                                    ratio: node.diskRatio
                                )
                            }
                            .padding(.vertical, 6)
                        }
                    }
                }
            } else {
                Section {
                    HStack {
                        Spacer()
                        if appState.isConnecting {
                            ProgressView("正在探测最优链路并连接 Proxmox…")
                                .padding(.vertical, 28)
                        } else {
                            Button("立即连接") {
                                Task { await appState.connectActiveServer(forceProbe: true) }
                            }
                            .buttonStyle(.borderedProminent)
                            .padding(.vertical, 24)
                        }
                        Spacer()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await appState.refreshCluster()
        }
    }

    private func kpiTile(title: String, value: String, subtitle: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.title3.bold().monospacedDigit())
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Node Detail View

struct NodeDetailView: View {
    @EnvironmentObject var appState: AppState
    let node: PveNode

    @State private var timeframe = "hour"
    @State private var rrdPoints: [PveRrdPoint] = []
    @State private var isLoadingRrd = true
    @State private var pveVersion = "--"
    @State private var kernelVersion = "--"
    @State private var cpuModel = "--"
    @State private var pendingPowerCommand: (cmd: String, label: String)?
    @State private var alertMessage: String?

    var body: some View {
        List {
            Section("实时资源") {
                MetricProgressView(label: "CPU (\(node.maxCpu) 核)", valueText: Formatters.percent(node.cpu), ratio: node.cpu)
                MetricProgressView(label: "内存", valueText: "\(Formatters.bytes(node.mem)) / \(Formatters.bytes(node.maxMem))", ratio: node.memRatio)
                MetricProgressView(label: "系统盘", valueText: "\(Formatters.bytes(node.disk)) / \(Formatters.bytes(node.maxDisk))", ratio: node.diskRatio)
            }

            Section("系统信息") {
                LabeledContent("运行时间", value: Formatters.uptime(node.uptime))
                LabeledContent("CPU 型号", value: cpuModel)
                LabeledContent("PVE 版本", value: pveVersion)
                LabeledContent("内核版本", value: kernelVersion)
            }

            Section {
                RrdChartCard(
                    title: "节点资源趋势",
                    points: rrdPoints,
                    timeframe: $timeframe,
                    isLoading: isLoadingRrd
                ) {
                    Task { await loadDetails() }
                }
            }

            Section("节点管理") {
                NavigationLink {
                    XtermConsoleView(title: "Shell · \(node.node)", node: node.node, guestType: nil, vmid: nil)
                } label: {
                    Label("打开节点 Shell 终端", systemImage: "terminal.fill")
                }

                Button {
                    pendingPowerCommand = ("reboot", "重启")
                } label: {
                    Label("重启宿主机节点", systemImage: "arrow.triangle.2.circlepath")
                }

                Button(role: .destructive) {
                    pendingPowerCommand = ("shutdown", "关机")
                } label: {
                    Label("关闭宿主机节点", systemImage: "power")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(node.node)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadDetails() }
        .refreshable { await loadDetails() }
        .confirmationDialog(
            "确认\(pendingPowerCommand?.label ?? "")节点 \(node.node)？",
            isPresented: Binding(
                get: { pendingPowerCommand != nil },
                set: { if !$0 { pendingPowerCommand = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let action = pendingPowerCommand {
                Button("确认\(action.label)", role: .destructive) {
                    Task { await executePower(action.cmd, label: action.label) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作会影响该宿主机上运行的所有虚拟机与容器。")
        }
        .alert("操作提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func loadDetails() async {
        isLoadingRrd = true
        do {
            async let rrd = appState.pveAPI.fetchNodeRrd(node.node, timeframe: timeframe)
            async let st = appState.pveAPI.fetchNodeStatus(node.node)
            rrdPoints = try await rrd
            let statusDict = try await st
            pveVersion = statusDict["pveversion"] as? String ?? "--"
            kernelVersion = statusDict["kversion"] as? String ?? "--"
            if let cpu = statusDict["cpuinfo"] as? [String: Any] {
                cpuModel = cpu["model"] as? String ?? "--"
            }
        } catch {
            AppLogger.shared.error("pve", "Load node detail failed: \(error.localizedDescription)")
        }
        isLoadingRrd = false
    }

    private func executePower(_ cmd: String, label: String) async {
        do {
            try await appState.pveAPI.nodePowerAction(node.node, command: cmd)
            alertMessage = "已向节点 \(node.node) 发送\(label)指令。"
        } catch {
            alertMessage = "\(label)失败: \(error.localizedDescription)"
        }
    }
}
