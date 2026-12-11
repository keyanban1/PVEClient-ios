import SwiftUI
import UIKit

struct SettingsAndLogsHubView: View {
    @EnvironmentObject var appState: AppState
    @State private var showAddServer = false
    @State private var editingServer: ServerProfile?
    @State private var totalLogBytes: Int64 = 0

    var body: some View {
        NavigationStack {
            List {
                Section("Proxmox 服务器") {
                    if appState.servers.isEmpty {
                        Button {
                            showAddServer = true
                        } label: {
                            Label("添加第一个 PVE 服务器", systemImage: "plus.circle.fill")
                        }
                    } else {
                        ForEach(appState.servers) { srv in
                            let isActive = srv.id == appState.activeServer?.id
                            HStack {
                                Button {
                                    Task { await appState.selectServer(id: srv.id) }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isActive ? "checkmark.circle.fill" : "server.rack")
                                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(srv.name)
                                                .font(.body.weight(isActive ? .semibold : .regular))
                                                .foregroundStyle(.primary)
                                            Text(endpointSummary(srv))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Spacer()
                                Button {
                                    editingServer = srv
                                } label: {
                                    Image(systemName: "pencil.circle")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    appState.deleteServer(id: srv.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }

                        Button {
                            showAddServer = true
                        } label: {
                            Label("添加新服务器", systemImage: "plus")
                        }
                    }
                }

                Section {
                    NavigationLink {
                        LogsCenterView()
                    } label: {
                        HStack {
                            Label("诊断日志收集与清理", systemImage: "doc.text.magnifyingglass")
                            Spacer()
                            Text(Formatters.bytes(totalLogBytes))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("调试与真机日志")
                } footer: {
                    Text("自动汇总 iOS 端与 Go 内核（tsnet / 路由探测 / 代理 / WebSocket）日志并脱敏密钥，支持一键导出分享文件或清理释放空间。")
                }

                Section("关于") {
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
                    LabeledContent("内核架构", value: "SwiftUI + Go tsnet (XCFramework)")
                    LabeledContent("本地代理端口", value: appState.bridgeReady ? "127.0.0.1:\(appState.bridge.port)" : "未启动")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置与日志")
            .sheet(isPresented: $showAddServer) {
                ServerEditView(existing: nil)
                    .environmentObject(appState)
            }
            .sheet(item: $editingServer) { srv in
                ServerEditView(existing: srv)
                    .environmentObject(appState)
            }
            .task { await refreshLogFootprint() }
        }
    }

    private func endpointSummary(_ srv: ServerProfile) -> String {
        var tags: [String] = []
        if !srv.lanUrl.isEmpty { tags.append("内网") }
        if !srv.tailscaleUrl.isEmpty { tags.append("Tailscale") }
        if !srv.publicUrl.isEmpty { tags.append("公网") }
        tags.append(srv.authMode == .token ? "Token" : "密码")
        return tags.joined(separator: " · ")
    }

    private func refreshLogFootprint() async {
        let swiftBytes = AppLogger.shared.swiftFileBytes()
        let goBytes = (try? await appState.bridge.fetchGoLogs(limit: 1))?.fileBytes ?? 0
        totalLogBytes = swiftBytes + goBytes
    }
}

// MARK: - Diagnostic Logs Center (Collect, Inspect, Share, Copy, Clear)

struct LogsCenterView: View {
    @EnvironmentObject var appState: AppState

    @State private var goSnapshot: GoLogSnapshot?
    @State private var entries: [UnifiedLogEntry] = []
    @State private var sourceFilter = "ALL"  // ALL | Go | iOS
    @State private var levelFilter = "ALL"   // ALL | WARN+ | ERROR
    @State private var searchText = ""
    @State private var exportURL: URL?
    @State private var showClearConfirm = false
    @State private var statusBanner: String?

    private var filteredEntries: [UnifiedLogEntry] {
        Array(
            entries.filter { e in
                if sourceFilter != "ALL" && e.source != sourceFilter { return false }
                if levelFilter == "WARN+" && !(e.level == .warn || e.level == .error) { return false }
                if levelFilter == "ERROR" && e.level != .error { return false }
                if !searchText.isEmpty {
                    let q = searchText.lowercased()
                    return e.message.lowercased().contains(q)
                        || e.category.lowercased().contains(q)
                }
                return true
            }.reversed()
        )
    }

    private var totalDiskBytes: Int64 {
        AppLogger.shared.swiftFileBytes() + (goSnapshot?.fileBytes ?? 0)
    }

    var body: some View {
        List {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("已收集 \(entries.count) 条日志")
                            .font(.headline)
                        Text("磁盘占用：\(Formatters.bytes(totalDiskBytes))（已自动脱敏密钥与密码）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 2)

                HStack(spacing: 10) {
                    if let url = exportURL {
                        ShareLink(item: url) {
                            Label("分享日志文件", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button {
                            prepareExport()
                        } label: {
                            Label("生成分享文件", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button {
                        copyAllLogs()
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清理", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 4)

                Picker("来源", selection: $sourceFilter) {
                    Text("全部来源").tag("ALL")
                    Text("Go 内核").tag("Go")
                    Text("iOS 端").tag("iOS")
                }
                .pickerStyle(.segmented)

                Picker("级别", selection: $levelFilter) {
                    Text("全部级别").tag("ALL")
                    Text("警告+错误").tag("WARN+")
                    Text("仅错误").tag("ERROR")
                }
                .pickerStyle(.segmented)
            }

            Section("日志明细（最新在前，显示 \(filteredEntries.count) 条）") {
                if filteredEntries.isEmpty {
                    Text("暂无匹配的日志记录")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredEntries) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(item.level.rawValue)
                                    .font(.caption2.bold())
                                    .foregroundStyle(colorFor(item.level))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(colorFor(item.level).opacity(0.14), in: Capsule())
                                Text("\(item.source)/\(item.category)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(shortTime(item.timestamp))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.message)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: "搜索日志关键词或模块名")
        .navigationTitle("诊断日志中心")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reloadLogs() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task { await reloadLogs() }
        .refreshable { await reloadLogs() }
        .confirmationDialog("确认清理全部日志？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空 iOS 与 Go 内核日志", role: .destructive) {
                Task { await clearAllLogs() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空内存与磁盘上的所有历史日志（约 \(Formatters.bytes(totalDiskBytes))）。")
        }
        .alert("提示", isPresented: Binding(get: { statusBanner != nil }, set: { if !$0 { statusBanner = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(statusBanner ?? "")
        }
    }

    private func reloadLogs() async {
        goSnapshot = try? await appState.bridge.fetchGoLogs(limit: 800)
        entries = AppLogger.shared.mergeEntries(goEntries: goSnapshot?.entries ?? [])
        prepareExport(silent: true)
    }

    private func prepareExport(silent: Bool = false) {
        let text = AppLogger.shared.buildDiagnosticsText(
            goSnapshot: goSnapshot,
            routeState: appState.routeState,
            tsStatus: appState.tsStatus,
            activeServer: appState.activeServer
        )
        do {
            exportURL = try AppLogger.shared.writeExportFile(text: text)
        } catch {
            if !silent {
                statusBanner = "生成日志文件失败: \(error.localizedDescription)"
            }
        }
    }

    private func copyAllLogs() {
        let text = AppLogger.shared.buildDiagnosticsText(
            goSnapshot: goSnapshot,
            routeState: appState.routeState,
            tsStatus: appState.tsStatus,
            activeServer: appState.activeServer
        )
        UIPasteboard.general.string = text
        statusBanner = "已复制完整诊断日志（\(entries.count) 条），可直接粘贴发送。"
    }

    private func clearAllLogs() async {
        AppLogger.shared.clearSwiftLogs()
        try? await appState.bridge.clearGoLogs()
        exportURL = nil
        await reloadLogs()
        statusBanner = "已清空全部 iOS 与 Go 内核日志。"
    }

    private func colorFor(_ level: LogLevel) -> Color {
        switch level {
        case .error: return .red
        case .warn: return .orange
        case .info: return .blue
        case .debug: return .secondary
        }
    }

    private func shortTime(_ iso: String) -> String {
        if let tIdx = iso.firstIndex(of: "T") {
            let afterT = iso[iso.index(after: tIdx)...]
            return String(afterT.prefix(8))
        }
        return iso
    }
}
