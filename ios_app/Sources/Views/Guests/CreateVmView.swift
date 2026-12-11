import SwiftUI

struct CreateVmView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var onCreated: ((String, String, String) -> Void)?

    @State private var selectedNode = ""
    @State private var vmidText = "100"
    @State private var name = ""
    @State private var osType = "l26"
    @State private var selectedIso = ""
    @State private var cores = 2
    @State private var memoryMB = 2048
    @State private var selectedStorage = ""
    @State private var diskSizeGB = 32
    @State private var selectedBridge = "vmbr0"
    @State private var startAfterCreate = false

    @State private var availableIsos: [String] = []
    @State private var availableBridges: [String] = ["vmbr0"]
    @State private var loadingMeta = false
    @State private var submitting = false
    @State private var errorMessage: String?

    private let osTypes: [(String, String)] = [
        ("l26", "Linux 6.x / 5.x (l26)"),
        ("win11", "Windows 11"),
        ("win10", "Windows 10"),
        ("other", "其他系统 (other)")
    ]

    private let memoryPresets: [Int] = [1024, 2048, 4096, 8192, 16384]
    private let diskPresets: [Int] = [16, 32, 64, 128, 256]

    private var onlineNodes: [PveNode] {
        (appState.snapshot?.nodes ?? []).filter(\.isOnline)
    }

    private var diskStoragesForNode: [PveStorage] {
        (appState.snapshot?.storages ?? []).filter {
            $0.node == selectedNode && $0.active && $0.content.contains("images")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("目标节点与标识") {
                    if onlineNodes.isEmpty {
                        Text("暂无在线节点，请先刷新集群状态")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("宿主机节点", selection: $selectedNode) {
                            ForEach(onlineNodes) { node in
                                Text(node.node).tag(node.node)
                            }
                        }
                        .onChange(of: selectedNode) { _ in
                            Task { await loadNodeResources() }
                        }
                    }

                    HStack {
                        Text("VMID")
                        Spacer()
                        TextField("100", text: $vmidText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 100)
                    }

                    TextField("虚拟机名称（如 ubuntu-2404）", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("操作系统与安装镜像") {
                    Picker("系统类型", selection: $osType) {
                        ForEach(osTypes, id: \.0) { code, label in
                            Text(label).tag(code)
                        }
                    }

                    Picker("ISO 镜像", selection: $selectedIso) {
                        Text("暂不挂载 ISO").tag("")
                        ForEach(availableIsos, id: \.self) { iso in
                            Text(shortIsoName(iso)).tag(iso)
                        }
                    }

                    if loadingMeta {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在加载节点镜像与网桥…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("计算与内存") {
                    Stepper("CPU 核心数：\(cores) 核", value: $cores, in: 1...32)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("内存大小")
                            Spacer()
                            Text("\(memoryMB) MB (\(String(format: "%.1f", Double(memoryMB) / 1024.0)) GB)")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(memoryPresets, id: \.self) { mb in
                                    Button("\(mb / 1024) GB") {
                                        memoryMB = mb
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(memoryMB == mb ? .accentColor : .secondary)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section("磁盘与网络") {
                    if diskStoragesForNode.isEmpty {
                        TextField("磁盘存储池（如 local-lvm）", text: $selectedStorage)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        Picker("系统盘存储池", selection: $selectedStorage) {
                            ForEach(diskStoragesForNode) { st in
                                Text("\(st.storage)（可用 \(Formatters.bytes(max(0, st.total - st.used)))）")
                                    .tag(st.storage)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("系统盘容量")
                            Spacer()
                            Text("\(diskSizeGB) GB")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(diskPresets, id: \.self) { gb in
                                    Button("\(gb) GB") {
                                        diskSizeGB = gb
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(diskSizeGB == gb ? .accentColor : .secondary)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    Picker("网络网桥", selection: $selectedBridge) {
                        ForEach(availableBridges, id: \.self) { br in
                            Text(br).tag(br)
                        }
                    }
                }

                Section {
                    Toggle("创建完成后自动开机", isOn: $startAfterCreate)
                }

                if let err = errorMessage {
                    Section {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("新建虚拟机 (VM)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await submit() }
                    } label: {
                        if submitting {
                            ProgressView()
                        } else {
                            Text("创建").bold()
                        }
                    }
                    .disabled(submitting || selectedNode.isEmpty)
                }
            }
            .task { await initializeDefaults() }
        }
    }

    private func initializeDefaults() async {
        if selectedNode.isEmpty, let first = onlineNodes.first {
            selectedNode = first.node
        }
        if let nextId = try? await appState.pveAPI.fetchNextVmid(), nextId >= 100 {
            vmidText = "\(nextId)"
        }
        await loadNodeResources()
    }

    private func loadNodeResources() async {
        guard !selectedNode.isEmpty else { return }
        loadingMeta = true
        if let firstDisk = diskStoragesForNode.first {
            if !diskStoragesForNode.contains(where: { $0.storage == selectedStorage }) {
                selectedStorage = firstDisk.storage
            }
        }
        let storages = appState.snapshot?.storages ?? []
        async let isosTask = appState.pveAPI.fetchNodeIsos(node: selectedNode, storages: storages)
        async let bridgesTask = appState.pveAPI.fetchNodeBridges(node: selectedNode)
        availableIsos = await isosTask
        availableBridges = await bridgesTask
        if !availableBridges.contains(selectedBridge), let firstBr = availableBridges.first {
            selectedBridge = firstBr
        }
        loadingMeta = false
    }

    private func submit() async {
        guard let vmid = Int(vmidText.trimmingCharacters(in: .whitespaces)), vmid >= 100 else {
            errorMessage = "请输入有效的 VMID（>= 100）"
            return
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "请输入虚拟机名称（仅限字母、数字与连字符）"
            return
        }
        let storage = selectedStorage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !storage.isEmpty else {
            errorMessage = "请选择系统盘存储池"
            return
        }

        submitting = true
        errorMessage = nil
        do {
            let upid = try await appState.pveAPI.createQemuVm(
                node: selectedNode,
                vmid: vmid,
                name: trimmedName,
                cores: cores,
                memoryMB: memoryMB,
                osType: osType,
                diskStorage: storage,
                diskSizeGB: diskSizeGB,
                isoVolid: selectedIso.isEmpty ? nil : selectedIso,
                bridge: selectedBridge,
                startAfterCreate: startAfterCreate
            )
            await appState.refreshCluster()
            let node = selectedNode
            dismiss()
            if !upid.isEmpty {
                onCreated?(node, upid, "创建 VM \(vmid) · \(trimmedName)")
            }
        } catch {
            errorMessage = "创建失败：\(error.localizedDescription)"
        }
        submitting = false
    }

    private func shortIsoName(_ volid: String) -> String {
        volid.components(separatedBy: "/").last ?? volid
    }
}
