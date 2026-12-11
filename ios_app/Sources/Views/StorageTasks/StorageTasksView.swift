import SwiftUI

struct StorageTasksView: View {
    @EnvironmentObject var appState: AppState
    @State private var segment = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("视图", selection: $segment) {
                    Text("存储池").tag(0)
                    Text("任务日志").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if segment == 0 {
                    storageList
                } else {
                    taskList
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("存储 & 任务")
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
        }
    }

    private var storageList: some View {
        let storages = appState.snapshot?.storages ?? []
        return List {
            if storages.isEmpty {
                Text("暂无存储池数据")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(storages) { st in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Circle()
                                .fill(st.active ? Color.green : Color.secondary)
                                .frame(width: 8, height: 8)
                            Text(st.storage)
                                .font(.headline)
                            Spacer()
                            Text("\(st.node) · \(st.type)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        MetricProgressView(
                            label: "容量占用 (\(Formatters.percent(st.usageRatio)))",
                            valueText: "\(Formatters.bytes(st.used)) / \(Formatters.bytes(st.total))",
                            ratio: st.usageRatio
                        )
                        if !st.content.isEmpty {
                            Text("内容: \(st.content)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await appState.refreshCluster() }
    }

    private var taskList: some View {
        let tasks = appState.snapshot?.tasks ?? []
        return List {
            if tasks.isEmpty {
                Text("暂无近期任务")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(tasks) { task in
                    NavigationLink {
                        TaskLogView(node: task.node, upid: task.upid, title: "\(task.type) · \(task.node)")
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: task.isRunning ? "arrow.triangle.2.circlepath.circle.fill" : (task.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill"))
                                .foregroundStyle(task.isRunning ? .blue : (task.isSuccess ? .green : .red))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(task.targetId.isEmpty ? task.type : "\(task.type) (\(task.targetId))")
                                    .font(.subheadline.weight(.semibold))
                                Text("\(task.node) · \(task.user) · \(Formatters.timestamp(task.startTime))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(task.isRunning ? "运行中" : task.status)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(task.isRunning ? .blue : (task.isSuccess ? .green : .red))
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await appState.refreshCluster() }
    }
}

// MARK: - Live Streaming UPID Task Log View

struct TaskLogView: View {
    @EnvironmentObject var appState: AppState
    let node: String
    let upid: String
    let title: String

    @State private var lines: [String] = []
    @State private var status = "running"
    @State private var exitStatus = ""
    @State private var errorMsg: String?

    var body: some View {
        VStack(spacing: 0) {
            if let err = errorMsg {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12))
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if lines.isEmpty && status == "running" {
                            ProgressView("正在拉取任务日志…")
                                .tint(.white)
                                .foregroundStyle(.white)
                                .padding()
                        } else if lines.isEmpty {
                            Text("无日志输出")
                                .foregroundStyle(.gray)
                                .padding()
                        } else {
                            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(Color(red: 0.9, green: 0.93, blue: 0.95))
                                    .textSelection(.enabled)
                                    .id(idx)
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(red: 0.05, green: 0.07, blue: 0.09))
                .onChange(of: lines.count) { count in
                    if count > 0 {
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Text(status == "running" ? "运行中" : (exitStatus.isEmpty ? status : exitStatus))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(status == "running" ? .blue : (exitStatus == "OK" ? .green : .red))
            }
        }
        .task {
            await pollLoop()
        }
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            do {
                async let stTask = appState.pveAPI.fetchTaskStatus(node: node, upid: upid)
                async let logTask = appState.pveAPI.fetchTaskLog(node: node, upid: upid, start: lines.count, limit: 200)
                let st = try await stTask
                let newLines = try await logTask
                status = st["status"] as? String ?? "unknown"
                exitStatus = st["exitstatus"] as? String ?? ""
                if !newLines.isEmpty {
                    lines.append(contentsOf: newLines)
                }
                errorMsg = nil
                if status != "running" { break }
            } catch {
                errorMsg = error.localizedDescription
                break
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
}
