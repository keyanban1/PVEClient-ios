import Foundation

struct PveAPIError: LocalizedError {
    let statusCode: Int?
    let message: String

    var errorDescription: String? {
        if let code = statusCode {
            return "PVE HTTP \(code): \(message)"
        }
        return message
    }
}

final class PveAPIClient {
    private let bridge: BridgeClient
    private let session: URLSession

    init(bridge: BridgeClient) {
        self.bridge = bridge
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 40
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Auth

    func createTicket(
        username: String,
        password: String,
        tfaChallenge: String? = nil,
        totpCode: String? = nil
    ) async throws -> PveTicketResult {
        var form: [String: String] = [
            "username": username,
            "password": (tfaChallenge != nil && totpCode != nil) ? "totp:\(totpCode!)" : password
        ]
        if let tfaChallenge, !tfaChallenge.isEmpty {
            form["tfa-challenge"] = tfaChallenge
        }
        let dict = try await postFormDict("/access/ticket", form: form)
        let ticket = dict["ticket"] as? String ?? ""
        let csrf = dict["CSRFPreventionToken"] as? String ?? ""
        let user = dict["username"] as? String ?? username
        let needTfa = (dict["NeedTFA"] as? Int == 1) ||
                      (dict["NeedTFA"] as? Bool == true) ||
                      ticket.hasPrefix("PVE:!tfa!")
        return PveTicketResult(ticket: ticket, csrfToken: csrf, username: user, needTfa: needTfa)
    }

    // MARK: - Cluster & Nodes

    func fetchNodes() async throws -> [PveNode] {
        let arr = try await getArray("/nodes")
        return arr.map { d in
            PveNode(
                node: d["node"] as? String ?? "",
                status: d["status"] as? String ?? "unknown",
                cpu: Self.asDouble(d["cpu"]),
                maxCpu: Self.asInt(d["maxcpu"]),
                mem: Self.asInt64(d["mem"]),
                maxMem: Self.asInt64(d["maxmem"]),
                disk: Self.asInt64(d["disk"]),
                maxDisk: Self.asInt64(d["maxdisk"]),
                uptime: Self.asInt(d["uptime"])
            )
        }
    }

    func fetchNodeStatus(_ node: String) async throws -> [String: Any] {
        try await getDict("/nodes/\(node)/status")
    }

    func nodePowerAction(_ node: String, command: String) async throws {
        AppLogger.shared.warn("pve", "Executing node power action \(command) on \(node)")
        _ = try await postFormRaw("/nodes/\(node)/status", form: ["command": command])
    }

    func fetchNodeRrd(_ node: String, timeframe: String) async throws -> [PveRrdPoint] {
        let arr = try await getArray("/nodes/\(node)/rrddata?timeframe=\(timeframe)")
        return parseRrd(arr)
    }

    // MARK: - Guests (QEMU & LXC)

    func fetchClusterGuests() async throws -> [PveGuest] {
        let arr = try await getArray("/cluster/resources?type=vm")
        return arr.map { d in
            let vmid = Self.asInt(d["vmid"])
            let rawName = (d["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let typeStr = d["type"] as? String ?? "qemu"
            return PveGuest(
                vmid: vmid,
                name: rawName.isEmpty ? "VM \(vmid)" : rawName,
                node: d["node"] as? String ?? "",
                type: typeStr == "lxc" ? .lxc : .qemu,
                status: d["status"] as? String ?? "stopped",
                cpu: Self.asDouble(d["cpu"]),
                cpus: max(1, Self.asInt(d["maxcpu"] ?? d["cpus"])),
                mem: Self.asInt64(d["mem"]),
                maxMem: Self.asInt64(d["maxmem"]),
                disk: Self.asInt64(d["disk"]),
                maxDisk: Self.asInt64(d["maxdisk"]),
                uptime: Self.asInt(d["uptime"]),
                netIn: Self.asInt64(d["netin"]),
                netOut: Self.asInt64(d["netout"])
            )
        }.sorted { $0.vmid < $1.vmid }
    }

    func fetchGuestRrd(node: String, type: PveGuestType, vmid: Int, timeframe: String) async throws -> [PveRrdPoint] {
        let arr = try await getArray("/nodes/\(node)/\(type.rawValue)/\(vmid)/rrddata?timeframe=\(timeframe)")
        return parseRrd(arr)
    }

    func guestPowerAction(node: String, type: PveGuestType, vmid: Int, action: String) async throws -> String {
        AppLogger.shared.info("pve", "Guest \(type.rawValue)/\(vmid) on \(node) action=\(action)")
        let raw = try await postFormRaw("/nodes/\(node)/\(type.rawValue)/\(vmid)/status/\(action)", form: [:])
        return raw as? String ?? ""
    }

    // MARK: - Consoles (noVNC & xterm.js)

    func createVncProxy(node: String, type: PveGuestType, vmid: Int) async throws -> PveConsoleTicket {
        let d = try await postFormDict("/nodes/\(node)/\(type.rawValue)/\(vmid)/vncproxy", form: ["websocket": "1"])
        return PveConsoleTicket(
            port: Self.asInt(d["port"]),
            ticket: d["ticket"] as? String ?? "",
            user: d["user"] as? String ?? "",
            upid: d["upid"] as? String ?? ""
        )
    }

    func createTermProxy(node: String, type: PveGuestType? = nil, vmid: Int? = nil) async throws -> PveConsoleTicket {
        let path: String
        if let type, let vmid {
            path = "/nodes/\(node)/\(type.rawValue)/\(vmid)/termproxy"
        } else {
            path = "/nodes/\(node)/termproxy"
        }
        let d = try await postFormDict(path, form: [:])
        return PveConsoleTicket(
            port: Self.asInt(d["port"]),
            ticket: d["ticket"] as? String ?? "",
            user: d["user"] as? String ?? "",
            upid: d["upid"] as? String ?? ""
        )
    }

    // MARK: - Storage & Tasks

    func fetchClusterStorages() async throws -> [PveStorage] {
        let arr = try await getArray("/cluster/resources?type=storage")
        return arr.map { d in
            PveStorage(
                storage: d["storage"] as? String ?? "",
                node: d["node"] as? String ?? "",
                type: d["plugintype"] as? String ?? d["type"] as? String ?? "",
                content: d["content"] as? String ?? "",
                used: Self.asInt64(d["disk"] ?? d["used"]),
                total: Self.asInt64(d["maxdisk"] ?? d["total"]),
                active: (d["status"] as? String == "available") || (Self.asInt(d["active"]) == 1)
            )
        }.sorted { $0.storage < $1.storage }
    }

    func fetchClusterTasks(limit: Int = 60) async throws -> [PveTask] {
        let arr = try await getArray("/cluster/tasks")
        let tasks = arr.map { d in
            PveTask(
                upid: d["upid"] as? String ?? "",
                node: d["node"] as? String ?? "",
                type: d["type"] as? String ?? "",
                targetId: "\(d["id"] ?? "")",
                user: d["user"] as? String ?? "",
                status: d["status"] as? String ?? "",
                startTime: Self.asInt(d["starttime"])
            )
        }.sorted { $0.startTime > $1.startTime }
        return Array(tasks.prefix(limit))
    }

    func fetchClusterSnapshot() async throws -> PveClusterSnapshot {
        async let nodesTask = fetchNodes()
        async let guestsTask = fetchClusterGuests()
        async let storagesTask = fetchClusterStorages()
        async let tasksTask = fetchClusterTasks()

        return try await PveClusterSnapshot(
            nodes: nodesTask,
            guests: guestsTask,
            storages: storagesTask,
            tasks: tasksTask,
            fetchedAt: Date()
        )
    }

    func fetchTaskStatus(node: String, upid: String) async throws -> [String: Any] {
        let encoded = upid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? upid
        return try await getDict("/nodes/\(node)/tasks/\(encoded)/status")
    }

    func fetchTaskLog(node: String, upid: String, start: Int = 0, limit: Int = 200) async throws -> [String] {
        let encoded = upid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? upid
        let arr = try await getArray("/nodes/\(node)/tasks/\(encoded)/log?start=\(start)&limit=\(limit)")
        return arr.map { $0["t"] as? String ?? "" }
    }

    // MARK: - Low-level HTTP

    private func getArray(_ path: String) async throws -> [[String: Any]] {
        let raw = try await perform(method: "GET", path: path, form: nil)
        return raw as? [[String: Any]] ?? []
    }

    private func getDict(_ path: String) async throws -> [String: Any] {
        let raw = try await perform(method: "GET", path: path, form: nil)
        return raw as? [String: Any] ?? [:]
    }

    private func postFormDict(_ path: String, form: [String: String]) async throws -> [String: Any] {
        let raw = try await perform(method: "POST", path: path, form: form)
        return raw as? [String: Any] ?? [:]
    }

    private func postFormRaw(_ path: String, form: [String: String]) async throws -> Any? {
        try await perform(method: "POST", path: path, form: form)
    }

    private func perform(method: String, path: String, form: [String: String]?) async throws -> Any? {
        guard bridge.isStarted,
              let url = URL(string: "\(bridge.baseURLString)/_bridge/pve/api2/json\(path)") else {
            throw BridgeError.notStarted
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(bridge.token, forHTTPHeaderField: "X-Bridge-Token")
        if let form, !form.isEmpty {
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let encoded = form.map { k, v in
                let ek = k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? k
                let ev = v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v
                return "\(ek)=\(ev)"
            }.joined(separator: "&")
            req.httpBody = encoded.data(using: .utf8)
        }

        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        guard (200..<300).contains(status) else {
            let detail = (obj?["error"] as? String)
                ?? (obj?["message"] as? String)
                ?? HTTPURLResponse.localizedString(forStatusCode: status)
            AppLogger.shared.error("pve", "\(method) \(path) -> HTTP \(status): \(detail)")
            throw PveAPIError(statusCode: status, message: detail)
        }
        return obj?["data"]
    }

    private func parseRrd(_ arr: [[String: Any]]) -> [PveRrdPoint] {
        arr.compactMap { d in
            let t = Self.asInt(d["time"])
            guard t > 0 else { return nil }
            let cpu = min(100, max(0, Self.asDouble(d["cpu"]) * 100))
            let memUsed = Self.asDouble(d["memused"] ?? d["mem"])
            let memTotal = Self.asDouble(d["memtotal"] ?? d["maxmem"])
            let memPct = memTotal > 0 ? min(100, max(0, (memUsed / memTotal) * 100)) : 0
            return PveRrdPoint(
                time: t,
                cpuPercent: cpu,
                memPercent: memPct,
                netIn: Self.asDouble(d["netin"]),
                netOut: Self.asDouble(d["netout"])
            )
        }
    }

    private static func asDouble(_ val: Any?) -> Double {
        if let n = val as? NSNumber { return n.doubleValue }
        if let s = val as? String { return Double(s) ?? 0 }
        return 0
    }

    private static func asInt(_ val: Any?) -> Int {
        if let n = val as? NSNumber { return n.intValue }
        if let s = val as? String { return Int(s) ?? 0 }
        return 0
    }

    private static func asInt64(_ val: Any?) -> Int64 {
        if let n = val as? NSNumber { return n.int64Value }
        if let s = val as? String { return Int64(s) ?? 0 }
        return 0
    }
}
