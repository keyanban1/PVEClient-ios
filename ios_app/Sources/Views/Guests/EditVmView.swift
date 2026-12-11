import SwiftUI

struct HardwareDeviceItem: Identifiable, Equatable {
    var id: String { key }
    let key: String
    let value: String
    let category: Category

    enum Category: Int {
        case disk = 0
        case unusedDisk = 1
        case network = 2
        case other = 3

        var title: String {
            switch self {
            case .disk: return "磁盘与光驱"
            case .unusedDisk: return "未使用磁盘（可永久删除）"
            case .network: return "网络设备"
            case .other: return "PCI / USB / 其他硬件"
            }
        }
    }

    var isCdrom: Bool { value.contains("media=cdrom") }
    var isResizableDisk: Bool {
        category == .disk && !isCdrom &&
        (key.hasPrefix("scsi") || key.hasPrefix("virtio") || key.hasPrefix("sata") || key.hasPrefix("ide"))
    }

    var iconName: String {
        if isCdrom { return "opticaldisc" }
        switch category {
        case .disk: return "internaldrive.fill"
        case .unusedDisk: return "externaldrive.badge.minus"
        case .network: return "network"
        case .other: return "cpu.fill"
        }
    }

    var tint: Color {
        if isCdrom { return .blue }
        switch category {
        case .disk: return .purple
        case .unusedDisk: return .orange
        case .network: return .teal
        case .other: return .indigo
        }
    }
}

struct EditVmView: View {
    @EnvironmentObject var appState: AppState
    let guest: PveGuest
    let initialTab: Int

    @State private var tab: Int
    @State private var rawConfig: [String: Any] = [:]
    @State private var devices: [HardwareDeviceItem] = []
    @State private var loading = true
    @State private var busy = false
    @State private var alertMessage: String?

    // Editable Options (matching Proxmox VE Options + Compute)
    @State private var vmName = ""
    @State private var tags = ""
    @State private var descriptionText = ""
    @State private var onBoot = false
    @State private var startupOrder = ""
    @State private var osType = "l26"
    @State private var bootOrder = ""
    @State private var tabletPointer = true
    @State private var hotplug = "disk,network,usb"
    @State private var acpiEnabled = true
    @State private var kvmEnabled = true
    @State private var freezeCpu = false
    @State private var localtimeRtc = false
    @State private var protectionLock = false
    @State private var sockets = 1
    @State private var cores = 2
    @State private var cpuType = "x86-64-v2-AES"
    @State private var numa = false
    @State private var memoryText = "2048"
    @State private var balloonEnabled = true
    @State private var minMemoryText = "2048"
    @State private var vga = "std"
    @State private var machine = "i440fx"
    @State private var bios = "seabios"
    @State private var qemuAgent = false
    @State private var qemuAgentFstrim = false

    init(guest: PveGuest, initialTab: Int = 0) {
        self.guest = guest
        self.initialTab = initialTab
        self._tab = State(initialValue: initialTab)
    }

    // Delete hardware confirmation
    @State private var pendingDeleteDevice: HardwareDeviceItem?

    // Resize disk sheet
    @State private var resizingDevice: HardwareDeviceItem?
    @State private var resizeAddGBText = "10"

    // Add hardware sheets
    @State private var showAddDiskSheet = false
    @State private var showAddNicSheet = false
    @State private var showIsoSheet = false

    // Add disk fields
    @State private var newDiskBusPrefix = "scsi"
    @State private var newDiskStorage = ""
    @State private var newDiskSizeText = "32"
    @State private var newDiskDiscard = true
    @State private var newDiskSsd = false

    // Add NIC fields
    @State private var newNicBridge = "vmbr0"
    @State private var newNicModel = "virtio"
    @State private var newNicVlan = ""
    @State private var newNicFirewall = true

    // ISO fields
    @State private var isoTargetSlot = "ide2"
    @State private var selectedIsoVolid = ""
    @State private var availableIsos: [String] = []
    @State private var availableBridges: [String] = ["vmbr0"]

    private var diskStoragesForNode: [PveStorage] {
        (appState.snapshot?.storages ?? []).filter {
            $0.node == guest.node && $0.active && $0.content.contains("images")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("编辑分区", selection: $tab) {
                Text("硬件").tag(0)
                Text("选项").tag(1)
                Text("快照").tag(2)
                Text("备份").tag(3)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(AppTheme.canvas)

            if tab == 2 {
                GuestSnapshotsSectionView(guest: guest)
            } else if tab == 3 {
                GuestBackupsSectionView(guest: guest)
            } else if loading {
                Spacer()
                ProgressView("正在读取虚拟机配置…")
                Spacer()
            } else if tab == 0 {
                hardwareTab
            } else {
                optionsTab
            }
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("编辑 \(guest.vmid) · \(guest.name)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if tab == 0 && guest.type == .qemu {
                    Menu {
                        Button {
                            prepareAddDisk()
                            showAddDiskSheet = true
                        } label: {
                            Label("添加硬盘", systemImage: "internaldrive.fill")
                        }
                        Button {
                            showAddNicSheet = true
                        } label: {
                            Label("添加网卡", systemImage: "network")
                        }
                        Button {
                            isoTargetSlot = devices.first(where: \.isCdrom)?.key ?? "ide2"
                            showIsoSheet = true
                        } label: {
                            Label("挂载 / 更换 ISO", systemImage: "opticaldisc")
                        }
                    } label: {
                        Label("添加硬件", systemImage: "plus.circle.fill")
                    }
                } else if tab == 1 {
                    Button {
                        Task { await saveOptions() }
                    } label: {
                        if busy { ProgressView() } else { Text("保存").bold() }
                    }
                    .disabled(busy)
                }
            }
        }
        .task { await loadAll() }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: Binding(get: { pendingDeleteDevice != nil }, set: { if !$0 { pendingDeleteDevice = nil } }),
            titleVisibility: .visible
        ) {
            if let dev = pendingDeleteDevice {
                Button(dev.category == .unusedDisk ? "永久销毁磁盘 \(dev.key)" : "确认移除 \(dev.key)", role: .destructive) {
                    Task { await executeDeleteHardware(dev) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(deleteDialogMessage)
        }
        .sheet(item: $resizingDevice) { dev in
            resizeSheet(dev)
        }
        .sheet(isPresented: $showAddDiskSheet) {
            addDiskSheet
        }
        .sheet(isPresented: $showAddNicSheet) {
            addNicSheet
        }
        .sheet(isPresented: $showIsoSheet) {
            isoMountSheet
        }
        .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - Tab 0: Hardware Manager

    private var hardwareTab: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if guest.isRunning {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill").foregroundStyle(.blue)
                        Text("虚拟机运行中，部分硬件修改会在下次重启后生效（橙色标记为待生效）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pveCard(padding: 12, cornerRadius: 14)
                }

                ForEach([HardwareDeviceItem.Category.disk, .unusedDisk, .network, .other], id: \.rawValue) { cat in
                    let items = devices.filter { $0.category == cat }
                    if !items.isEmpty {
                        SectionLabelRow(title: "\(cat.title) (\(items.count))")
                        VStack(spacing: 10) {
                            ForEach(items) { item in
                                hardwareRowCard(item)
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .refreshable { await loadAll() }
    }

    private func hardwareRowCard(_ item: HardwareDeviceItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(item.tint.opacity(0.16))
                        .frame(width: 34, height: 34)
                    Image(systemName: item.iconName)
                        .font(.subheadline)
                        .foregroundStyle(item.tint)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.key)
                        .font(.subheadline.bold().monospaced())
                    Text(item.value)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                if item.isResizableDisk {
                    Button {
                        resizeAddGBText = "10"
                        resizingDevice = item
                    } label: {
                        Label("扩容", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if item.isCdrom {
                    Button {
                        isoTargetSlot = item.key
                        showIsoSheet = true
                    } label: {
                        Label("更换/弹出 ISO", systemImage: "opticaldisc")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()

                Button(role: .destructive) {
                    pendingDeleteDevice = item
                } label: {
                    Label(
                        item.category == .unusedDisk ? "永久删除" : (item.category == .disk && !item.isCdrom ? "分离/删除" : "删除硬件"),
                        systemImage: "trash"
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
                .disabled(busy)
            }
        }
        .pveCard(padding: 13, cornerRadius: 16)
    }

    // MARK: - Tab 1: General & Compute Options

    private var optionsTab: some View {
        Form {
            Section("常规与启动选项 (Options)") {
                TextField("名称", text: $vmName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("标签 Tags（分号分隔）", text: $tags)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("备注", text: $descriptionText)
                Toggle("开机自启动 (Start at boot)", isOn: $onBoot)
                TextField("启动/关机顺序（如 order=1,up=30）", text: $startupOrder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("删除保护 (Protection)", isOn: $protectionLock)
            }

            if guest.type == .qemu {
                Section("引导与固件选项") {
                    Picker("操作系统类型 (OS Type)", selection: $osType) {
                        Text("Linux 6.x - 2.6 (l26)").tag("l26")
                        Text("Windows 11 / 2022").tag("win11")
                        Text("Windows 10 / 2019").tag("win10")
                        Text("Windows 8 / 2012").tag("win8")
                        Text("Windows 7 / 2008r2").tag("win7")
                        Text("Solaris").tag("solaris")
                        Text("其他 (other)").tag("other")
                    }
                    TextField("引导顺序（如 order=scsi0;ide2;net0）", text: $bootOrder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("使用平板指针 (Tablet · 推荐 noVNC 开启)", isOn: $tabletPointer)
                    Toggle("RTC 使用本地时间 (Windows 推荐)", isOn: $localtimeRtc)
                    Toggle("ACPI 支持", isOn: $acpiEnabled)
                    Toggle("KVM 硬件虚拟化", isOn: $kvmEnabled)
                    Toggle("启动时冻结 CPU (Freeze)", isOn: $freezeCpu)
                    Picker("热插拔 (Hotplug)", selection: $hotplug) {
                        Text("默认 (disk,network,usb)").tag("disk,network,usb")
                        Text("全部启用 (含 CPU/内存)").tag("disk,network,usb,memory,cpu")
                        Text("禁用 (0)").tag("0")
                    }
                    Toggle("启用 QEMU Guest Agent", isOn: $qemuAgent)
                    if qemuAgent {
                        Toggle("克隆磁盘后自动 fstrim", isOn: $qemuAgentFstrim)
                    }
                }
            }

            Section("CPU 配置") {
                if guest.type == .qemu {
                    Stepper("插槽数 (Sockets)：\(sockets)", value: $sockets, in: 1...4)
                }
                Stepper("核心数 (Cores)：\(cores)", value: $cores, in: 1...64)
                if guest.type == .qemu {
                    Picker("CPU 类别", selection: $cpuType) {
                        Text("x86-64-v2-AES").tag("x86-64-v2-AES")
                        Text("host（宿主机直通）").tag("host")
                        Text("x86-64-v3").tag("x86-64-v3")
                        Text("kvm64").tag("kvm64")
                        Text("qemu64").tag("qemu64")
                    }
                    Toggle("启用 NUMA", isOn: $numa)
                }
            }

            Section("内存配置") {
                HStack {
                    Text("内存 (MiB)")
                    Spacer()
                    TextField("2048", text: $memoryText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                    Text("MB").foregroundStyle(.secondary)
                }
                if guest.type == .qemu {
                    Toggle("启用 Ballooning 内存气球", isOn: $balloonEnabled)
                    if balloonEnabled {
                        HStack {
                            Text("最小内存 (MiB)")
                            Spacer()
                            TextField("2048", text: $minMemoryText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                            Text("MB").foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if guest.type == .qemu {
                Section("显示与系统") {
                    Picker("显卡 (Display)", selection: $vga) {
                        Text("默认 (std)").tag("std")
                        Text("VirtIO-GPU").tag("virtio")
                        Text("SPICE (qxl)").tag("qxl")
                        Text("VMware (vmware)").tag("vmware")
                        Text("串口终端 (serial0)").tag("serial0")
                        Text("无 (none)").tag("none")
                    }
                    Picker("机型 (Machine)", selection: $machine) {
                        Text("默认 (i440fx)").tag("i440fx")
                        Text("q35").tag("q35")
                    }
                    Picker("BIOS", selection: $bios) {
                        Text("SeaBIOS").tag("seabios")
                        Text("OVMF (UEFI)").tag("ovmf")
                    }
                }
            }

            Section {
                Button {
                    Task { await saveOptions() }
                } label: {
                    HStack {
                        Spacer()
                        if busy { ProgressView() } else { Text("保存全部选项修改").bold() }
                        Spacer()
                    }
                }
                .disabled(busy)
            }
        }
    }

    // MARK: - Sub-Sheets (Resize / Add Disk / Add NIC / ISO)

    private func resizeSheet(_ dev: HardwareDeviceItem) -> some View {
        NavigationStack {
            Form {
                Section("磁盘扩容 · \(dev.key)") {
                    Text(dev.value)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    HStack {
                        Text("增加容量 (GiB)")
                        Spacer()
                        TextField("10", text: $resizeAddGBText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                        Text("GB").foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("确认扩容 +\(resizeAddGBText) GB") {
                        Task { await executeResize(dev) }
                    }
                    .bold()
                    .disabled(busy || (Int(resizeAddGBText) ?? 0) < 1)
                }
            }
            .navigationTitle("磁盘扩容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { resizingDevice = nil }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var addDiskSheet: some View {
        NavigationStack {
            Form {
                Section("新增硬盘配置") {
                    Picker("总线类型", selection: $newDiskBusPrefix) {
                        Text("SCSI (推荐)").tag("scsi")
                        Text("VirtIO Block").tag("virtio")
                        Text("SATA").tag("sata")
                    }
                    if diskStoragesForNode.isEmpty {
                        TextField("存储池名称", text: $newDiskStorage)
                            .textInputAutocapitalization(.never)
                    } else {
                        Picker("存储池", selection: $newDiskStorage) {
                            ForEach(diskStoragesForNode) { st in
                                Text("\(st.storage)（可用 \(Formatters.bytes(max(0, st.total - st.used)))）")
                                    .tag(st.storage)
                            }
                        }
                    }
                    HStack {
                        Text("容量 (GiB)")
                        Spacer()
                        TextField("32", text: $newDiskSizeText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                        Text("GB").foregroundStyle(.secondary)
                    }
                    Toggle("丢弃 / TRIM (Discard)", isOn: $newDiskDiscard)
                    if newDiskBusPrefix != "virtio" {
                        Toggle("SSD 仿真", isOn: $newDiskSsd)
                    }
                }
                Section {
                    Button("添加硬盘") {
                        Task { await executeAddDisk() }
                    }
                    .bold()
                    .disabled(busy || newDiskStorage.isEmpty)
                }
            }
            .navigationTitle("添加硬盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { showAddDiskSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var addNicSheet: some View {
        NavigationStack {
            Form {
                Section("新增网卡配置") {
                    Picker("网桥 (Bridge)", selection: $newNicBridge) {
                        ForEach(availableBridges, id: \.self) { br in
                            Text(br).tag(br)
                        }
                    }
                    Picker("网卡模型", selection: $newNicModel) {
                        Text("VirtIO（推荐）").tag("virtio")
                        Text("Intel E1000").tag("e1000")
                        Text("RTL8139").tag("rtl8139")
                        Text("VMware vmxnet3").tag("vmxnet3")
                    }
                    TextField("VLAN 标签（可选 1~4094）", text: $newNicVlan)
                        .keyboardType(.numberPad)
                    Toggle("启用防火墙", isOn: $newNicFirewall)
                }
                Section {
                    Button("添加网卡") {
                        Task { await executeAddNic() }
                    }
                    .bold()
                    .disabled(busy)
                }
            }
            .navigationTitle("添加网卡")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { showAddNicSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var isoMountSheet: some View {
        NavigationStack {
            Form {
                Section("目标光驱槽位：\(isoTargetSlot)") {
                    Picker("选择 ISO 镜像", selection: $selectedIsoVolid) {
                        Text("弹出光盘（不使用介质）").tag("")
                        ForEach(availableIsos, id: \.self) { iso in
                            Text(iso.components(separatedBy: "/").last ?? iso).tag(iso)
                        }
                    }
                }
                Section {
                    Button(selectedIsoVolid.isEmpty ? "弹出光盘" : "挂载所选 ISO") {
                        Task { await executeMountIso() }
                    }
                    .bold()
                    .disabled(busy)
                }
            }
            .navigationTitle("光驱与 ISO")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { showIsoSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - Actions & Config Parsing

    private var deleteDialogTitle: String {
        guard let dev = pendingDeleteDevice else { return "确认删除" }
        if dev.category == .unusedDisk {
            return "永久删除未使用磁盘 \(dev.key)？"
        }
        if dev.category == .disk && !dev.isCdrom {
            return "分离磁盘 \(dev.key)？"
        }
        return "确认删除硬件 \(dev.key)？"
    }

    private var deleteDialogMessage: String {
        guard let dev = pendingDeleteDevice else { return "" }
        if dev.category == .unusedDisk {
            return "此操作会从存储池中永久销毁磁盘镜像（\(dev.value)），无法恢复！"
        }
        if dev.category == .disk && !dev.isCdrom {
            return "该磁盘将从虚拟机中分离并变为「未使用磁盘 (unused*)」，如需彻底销毁数据可随后再删除 unused*。"
        }
        return "将从虚拟机配置中移除 \(dev.key)（\(dev.value)）。"
    }

    private func loadAll() async {
        loading = true
        do {
            let cfg = try await appState.pveAPI.fetchGuestConfig(node: guest.node, type: guest.type, vmid: guest.vmid)
            rawConfig = cfg
            parseConfig(cfg)
            let storages = appState.snapshot?.storages ?? []
            async let isos = appState.pveAPI.fetchNodeIsos(node: guest.node, storages: storages)
            async let bridges = appState.pveAPI.fetchNodeBridges(node: guest.node)
            availableIsos = await isos
            availableBridges = await bridges
            if let firstBr = availableBridges.first, !availableBridges.contains(newNicBridge) {
                newNicBridge = firstBr
            }
        } catch {
            alertMessage = "读取配置失败：\(error.localizedDescription)"
        }
        loading = false
    }

    private func parseConfig(_ cfg: [String: Any]) {
        vmName = (cfg["name"] as? String) ?? (cfg["hostname"] as? String) ?? guest.name
        tags = cfg["tags"] as? String ?? ""
        descriptionText = cfg["description"] as? String ?? ""
        onBoot = (cfg["onboot"] as? Int == 1) || (cfg["onboot"] as? String == "1")
        startupOrder = cfg["startup"] as? String ?? ""
        osType = cfg["ostype"] as? String ?? "l26"
        bootOrder = cfg["boot"] as? String ?? ""
        tabletPointer = cfg["tablet"] == nil ? true : ((cfg["tablet"] as? Int == 1) || (cfg["tablet"] as? String == "1"))
        hotplug = cfg["hotplug"] as? String ?? "disk,network,usb"
        acpiEnabled = cfg["acpi"] == nil ? true : ((cfg["acpi"] as? Int == 1) || (cfg["acpi"] as? String == "1"))
        kvmEnabled = cfg["kvm"] == nil ? true : ((cfg["kvm"] as? Int == 1) || (cfg["kvm"] as? String == "1"))
        freezeCpu = (cfg["freeze"] as? Int == 1) || (cfg["freeze"] as? String == "1")
        localtimeRtc = (cfg["localtime"] as? Int == 1) || (cfg["localtime"] as? String == "1")
        protectionLock = (cfg["protection"] as? Int == 1) || (cfg["protection"] as? String == "1")
        sockets = max(1, (cfg["sockets"] as? Int) ?? Int("\(cfg["sockets"] ?? "1")") ?? 1)
        cores = max(1, (cfg["cores"] as? Int) ?? Int("\(cfg["cores"] ?? "\(guest.cpus)")") ?? guest.cpus)
        cpuType = cfg["cpu"] as? String ?? "x86-64-v2-AES"
        numa = (cfg["numa"] as? Int == 1) || (cfg["numa"] as? String == "1")

        let mem = (cfg["memory"] as? Int) ?? Int("\(cfg["memory"] ?? "2048")") ?? 2048
        memoryText = "\(mem)"
        if let bal = cfg["balloon"] {
            let balInt = (bal as? Int) ?? Int("\(bal)") ?? mem
            if balInt == 0 {
                balloonEnabled = false
                minMemoryText = "\(mem)"
            } else {
                balloonEnabled = true
                minMemoryText = "\(balInt)"
            }
        } else {
            balloonEnabled = true
            minMemoryText = "\(mem)"
        }

        vga = cfg["vga"] as? String ?? "std"
        let rawMachine = cfg["machine"] as? String ?? "i440fx"
        machine = rawMachine.contains("q35") ? "q35" : "i440fx"
        bios = cfg["bios"] as? String ?? "seabios"
        let agentStr = "\(cfg["agent"] ?? "")"
        qemuAgent = agentStr == "1" || agentStr.contains("enabled=1")
        qemuAgentFstrim = agentStr.contains("fstrim_cloned_disks=1")

        var parsed: [HardwareDeviceItem] = []
        for (k, v) in cfg {
            let valStr = "\(v)"
            if k.hasPrefix("unused") {
                parsed.append(HardwareDeviceItem(key: k, value: valStr, category: .unusedDisk))
            } else if k.hasPrefix("scsi") && k != "scsihw" {
                parsed.append(HardwareDeviceItem(key: k, value: valStr, category: .disk))
            } else if k.hasPrefix("virtio") || k.hasPrefix("sata") || k.hasPrefix("ide")
                        || k.hasPrefix("efidisk") || k.hasPrefix("tpmstate") || k == "rootfs" || k.hasPrefix("mp") {
                parsed.append(HardwareDeviceItem(key: k, value: valStr, category: .disk))
            } else if k.hasPrefix("net") {
                parsed.append(HardwareDeviceItem(key: k, value: valStr, category: .network))
            } else if k.hasPrefix("hostpci") || k.hasPrefix("usb") || k.hasPrefix("serial")
                        || k.hasPrefix("audio") || k.hasPrefix("rng") {
                parsed.append(HardwareDeviceItem(key: k, value: valStr, category: .other))
            }
        }
        parsed.sort {
            if $0.category.rawValue != $1.category.rawValue {
                return $0.category.rawValue < $1.category.rawValue
            }
            return $0.key.localizedStandardCompare($1.key) == .orderedAscending
        }
        devices = parsed
    }

    private func saveOptions() async {
        busy = true
        defer { busy = false }
        var params: [String: String] = [
            "onboot": onBoot ? "1" : "0",
            "protection": protectionLock ? "1" : "0",
            "cores": "\(cores)",
            "memory": "\(max(256, Int(memoryText) ?? 2048))"
        ]
        if !startupOrder.trimmingCharacters(in: .whitespaces).isEmpty {
            params["startup"] = startupOrder.trimmingCharacters(in: .whitespaces)
        }
        if guest.type == .qemu {
            if !vmName.trimmingCharacters(in: .whitespaces).isEmpty {
                params["name"] = vmName.trimmingCharacters(in: .whitespaces)
            }
            params["ostype"] = osType
            if !bootOrder.trimmingCharacters(in: .whitespaces).isEmpty {
                params["boot"] = bootOrder.trimmingCharacters(in: .whitespaces)
            }
            params["tablet"] = tabletPointer ? "1" : "0"
            params["hotplug"] = hotplug
            params["acpi"] = acpiEnabled ? "1" : "0"
            params["kvm"] = kvmEnabled ? "1" : "0"
            params["freeze"] = freezeCpu ? "1" : "0"
            params["localtime"] = localtimeRtc ? "1" : "0"
            params["sockets"] = "\(sockets)"
            params["cpu"] = cpuType
            params["numa"] = numa ? "1" : "0"
            params["vga"] = vga
            params["bios"] = bios
            if machine == "q35" { params["machine"] = "q35" }
            if qemuAgent {
                params["agent"] = qemuAgentFstrim ? "enabled=1,fstrim_cloned_disks=1" : "enabled=1"
            } else {
                params["agent"] = "0"
            }
            let mem = max(256, Int(memoryText) ?? 2048)
            let minMem = Int(minMemoryText) ?? mem
            if !balloonEnabled {
                params["balloon"] = "0"
            } else if minMem > 0 && minMem < mem {
                params["balloon"] = "\(minMem)"
            }
        } else {
            if !vmName.trimmingCharacters(in: .whitespaces).isEmpty {
                params["hostname"] = vmName.trimmingCharacters(in: .whitespaces)
            }
        }
        if !tags.trimmingCharacters(in: .whitespaces).isEmpty {
            params["tags"] = tags.trimmingCharacters(in: .whitespaces)
        }
        if !descriptionText.isEmpty {
            params["description"] = descriptionText
        }

        do {
            try await appState.pveAPI.updateGuestConfig(node: guest.node, type: guest.type, vmid: guest.vmid, params: params)
            await loadAll()
            await appState.refreshCluster()
            alertMessage = "配置已保存（部分硬件项需重启生效）。"
        } catch {
            alertMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    private func executeDeleteHardware(_ dev: HardwareDeviceItem) async {
        busy = true
        defer { busy = false }
        do {
            try await appState.pveAPI.deleteGuestHardware(node: guest.node, type: guest.type, vmid: guest.vmid, keys: [dev.key])
            await loadAll()
            alertMessage = dev.category == .unusedDisk
                ? "已永久删除磁盘 \(dev.key)。"
                : "已移除硬件 \(dev.key)。"
        } catch {
            alertMessage = "删除硬件失败：\(error.localizedDescription)"
        }
    }

    private func executeResize(_ dev: HardwareDeviceItem) async {
        guard let addGB = Int(resizeAddGBText), addGB >= 1 else { return }
        busy = true
        defer { busy = false }
        do {
            try await appState.pveAPI.resizeGuestDisk(node: guest.node, type: guest.type, vmid: guest.vmid, diskKey: dev.key, addGB: addGB)
            resizingDevice = nil
            await loadAll()
            alertMessage = "已成功为 \(dev.key) 扩容 +\(addGB) GB。"
        } catch {
            alertMessage = "扩容失败：\(error.localizedDescription)"
        }
    }

    private func prepareAddDisk() {
        if newDiskStorage.isEmpty, let first = diskStoragesForNode.first {
            newDiskStorage = first.storage
        }
    }

    private func nextFreeSlot(prefix: String) -> String {
        let used = Set(devices.map(\.key))
        for i in 0..<32 {
            let key = "\(prefix)\(i)"
            if !used.contains(key) { return key }
        }
        return "\(prefix)0"
    }

    private func executeAddDisk() async {
        let sizeGB = max(1, Int(newDiskSizeText) ?? 32)
        let slot = nextFreeSlot(prefix: newDiskBusPrefix)
        var parts = ["\(newDiskStorage):\(sizeGB)"]
        if newDiskDiscard { parts.append("discard=on") }
        if newDiskSsd && newDiskBusPrefix != "virtio" { parts.append("ssd=1") }

        busy = true
        defer { busy = false }
        do {
            try await appState.pveAPI.updateGuestConfig(
                node: guest.node,
                type: guest.type,
                vmid: guest.vmid,
                params: [slot: parts.joined(separator: ",")]
            )
            showAddDiskSheet = false
            await loadAll()
            alertMessage = "已添加硬盘 \(slot) (\(sizeGB) GB)。"
        } catch {
            alertMessage = "添加硬盘失败：\(error.localizedDescription)"
        }
    }

    private func executeAddNic() async {
        let slot = nextFreeSlot(prefix: "net")
        var parts = [newNicModel, "bridge=\(newNicBridge)"]
        if let vlan = Int(newNicVlan.trimmingCharacters(in: .whitespaces)), vlan >= 1 && vlan <= 4094 {
            parts.append("tag=\(vlan)")
        }
        if newNicFirewall { parts.append("firewall=1") }

        busy = true
        defer { busy = false }
        do {
            try await appState.pveAPI.updateGuestConfig(
                node: guest.node,
                type: guest.type,
                vmid: guest.vmid,
                params: [slot: parts.joined(separator: ",")]
            )
            showAddNicSheet = false
            await loadAll()
            alertMessage = "已添加网卡 \(slot)。"
        } catch {
            alertMessage = "添加网卡失败：\(error.localizedDescription)"
        }
    }

    private func executeMountIso() async {
        let value = selectedIsoVolid.isEmpty ? "none,media=cdrom" : "\(selectedIsoVolid),media=cdrom"
        busy = true
        defer { busy = false }
        do {
            try await appState.pveAPI.updateGuestConfig(
                node: guest.node,
                type: guest.type,
                vmid: guest.vmid,
                params: [isoTargetSlot: value]
            )
            showIsoSheet = false
            await loadAll()
            alertMessage = selectedIsoVolid.isEmpty ? "已弹出光盘 (\(isoTargetSlot))。" : "已挂载 ISO 到 \(isoTargetSlot)。"
        } catch {
            alertMessage = "操作失败：\(error.localizedDescription)"
        }
    }
}
