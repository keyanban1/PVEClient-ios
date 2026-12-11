import Charts
import SwiftUI
import WebKit

// MARK: - Metric Progress Row

struct MetricProgressView: View {
    let label: String
    let valueText: String
    let ratio: Double
    var tint: Color? = nil

    private var resolvedColor: Color {
        if let tint { return tint }
        if ratio > 0.85 { return .red }
        if ratio > 0.65 { return .orange }
        return .accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            ProgressView(value: min(1, max(0, ratio)))
                .tint(resolvedColor)
        }
    }
}

// MARK: - Route Status Pill & Sheet

struct RoutePillButton: View {
    @EnvironmentObject var appState: AppState
    @State private var showSheet = false

    private var routeColor: Color {
        switch appState.routeState.activeRoute {
        case "lan": return .green
        case "tailscale": return .purple
        case "public": return .blue
        default: return .secondary
        }
    }

    private var routeIcon: String {
        switch appState.routeState.activeRoute {
        case "lan": return "wifi"
        case "tailscale": return "network.badge.shield.half.filled"
        case "public": return "globe"
        default: return "icloud.slash"
        }
    }

    var body: some View {
        if appState.activeServer != nil {
            Button {
                showSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: routeIcon)
                        .font(.caption2.weight(.semibold))
                    Text(pillTitle)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(routeColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(routeColor.opacity(0.14), in: Capsule())
            }
            .sheet(isPresented: $showSheet) {
                RouteSelectionSheet()
                    .environmentObject(appState)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private var pillTitle: String {
        let base = appState.routeState.activeRouteLabel
        let ms = appState.routeState.latencyMs > 0 ? " \(appState.routeState.latencyMs)ms" : ""
        return "\(base)\(ms)"
    }
}

private struct RouteSelectionSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let profile = appState.activeServer {
                    Section("切换连接链路") {
                        routeRow(
                            mode: .auto,
                            title: "自动优先（推荐）",
                            subtitle: "内网直连 → Tailscale → 公网远程 自动探测",
                            icon: "sparkles",
                            enabled: true
                        )
                        routeRow(
                            mode: .lan,
                            title: "内网直连 (LAN)",
                            subtitle: probeSubtitle(profile.lanUrl, appState.routeState.probes["lan"]),
                            icon: "wifi",
                            enabled: !profile.lanUrl.isEmpty
                        )
                        routeRow(
                            mode: .tailscale,
                            title: "Tailscale 内置节点 (tsnet)",
                            subtitle: probeSubtitle(
                                profile.tailscaleUrl.isEmpty ? "\(profile.lanUrl) (经子网路由)" : profile.tailscaleUrl,
                                appState.routeState.probes["tailscale"]
                            ),
                            icon: "network.badge.shield.half.filled",
                            enabled: !profile.tailscaleUrl.isEmpty || !profile.lanUrl.isEmpty
                        )
                        routeRow(
                            mode: .public,
                            title: "公网远程 (Public)",
                            subtitle: probeSubtitle(profile.publicUrl, appState.routeState.probes["public"]),
                            icon: "globe",
                            enabled: !profile.publicUrl.isEmpty
                        )
                    }

                    if !appState.routeState.certFingerprint.isEmpty {
                        Section("服务器 TLS 证书指纹 (SHA-256)") {
                            Text(appState.routeState.certFingerprint)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("连接链路状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("重新测速") {
                        dismiss()
                        Task { await appState.reprobeRoutes() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func routeRow(mode: RouteMode, title: String, subtitle: String, icon: String, enabled: Bool) -> some View {
        Button {
            dismiss()
            Task { await appState.switchRouteMode(mode) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .frame(width: 22)
                    .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(enabled ? .primary : .secondary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if appState.routeState.mode == mode {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .disabled(!enabled)
    }

    private func probeSubtitle(_ url: String, _ probe: ProbeResult?) -> String {
        if url.isEmpty { return "未配置地址" }
        guard let probe else { return url }
        if probe.reachable { return "\(url) · 可达 (\(probe.latencyMs)ms)" }
        return "\(url) · 不可达 (\(probe.error ?? "超时"))"
    }
}

// MARK: - Interactive Multi-Metric Swift Charts RRD Card

enum RrdMetricKind: String, CaseIterable, Identifiable {
    case cpu
    case load
    case memory
    case network
    case diskIO

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: return "CPU 利用率"
        case .load: return "服务器负载"
        case .memory: return "内存使用率"
        case .network: return "网络流量"
        case .diskIO: return "磁盘 IO"
        }
    }
}

struct RrdChartCard: View {
    let title: String
    let points: [PveRrdPoint]
    let availableMetrics: [RrdMetricKind]
    @Binding var timeframe: String
    let isLoading: Bool
    let onReload: () -> Void

    @State private var selectedMetric: RrdMetricKind = .cpu

    private let timeframes: [(String, String)] = [
        ("hour", "1时"),
        ("day", "24时"),
        ("week", "7天"),
        ("month", "30天")
    ]

    init(
        title: String,
        points: [PveRrdPoint],
        availableMetrics: [RrdMetricKind] = [.cpu, .memory, .network, .diskIO],
        timeframe: Binding<String>,
        isLoading: Bool,
        onReload: @escaping () -> Void
    ) {
        self.title = title
        self.points = points
        self.availableMetrics = availableMetrics
        self._timeframe = timeframe
        self.isLoading = isLoading
        self.onReload = onReload
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                Picker("时间范围", selection: $timeframe) {
                    ForEach(timeframes, id: \.0) { key, label in
                        Text(label).tag(key)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
                .onChange(of: timeframe) { _ in onReload() }
            }

            // Clickable metric selector pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(availableMetrics) { metric in
                        let active = selectedMetric == metric
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                selectedMetric = metric
                            }
                        } label: {
                            Text(metric.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(active ? .white : .secondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    active ? Color.accentColor : AppTheme.cardElevated,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            legendRow

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 185)
            } else if points.isEmpty {
                Text("暂无历史监控数据")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 185)
            } else {
                chartBody
                    .frame(height: 185)
            }
        }
        .padding(.vertical, 4)
        .onAppear {
            if !availableMetrics.contains(selectedMetric), let first = availableMetrics.first {
                selectedMetric = first
            }
        }
    }

    @ViewBuilder
    private var legendRow: some View {
        let last = points.last
        HStack(spacing: 14) {
            switch selectedMetric {
            case .cpu:
                Label("CPU \(String(format: "%.1f%%", last?.cpuPercent ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.blue)
            case .load:
                Label("负载 \(String(format: "%.2f", last?.loadAvg ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.orange)
            case .memory:
                Label("内存 \(String(format: "%.1f%%", last?.memPercent ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.teal)
            case .network:
                Label("入 \(Formatters.rate(last?.netIn ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.blue)
                Label("出 \(Formatters.rate(last?.netOut ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.green)
            case .diskIO:
                Label("读 \(Formatters.rate(last?.diskRead ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.purple)
                Label("写 \(Formatters.rate(last?.diskWrite ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption.monospacedDigit().weight(.medium))
    }

    @ViewBuilder
    private var chartBody: some View {
        switch selectedMetric {
        case .cpu:
            percentChart(color: .blue) { $0.cpuPercent }
        case .memory:
            percentChart(color: .teal) { $0.memPercent }
        case .load:
            let peak = max(1.0, (points.map(\.loadAvg).max() ?? 1.0) * 1.2)
            Chart(points) { pt in
                AreaMark(x: .value("时间", pt.date), y: .value("负载", pt.loadAvg))
                    .foregroundStyle(
                        LinearGradient(colors: [Color.orange.opacity(0.28), Color.orange.opacity(0.02)], startPoint: .top, endPoint: .bottom)
                    )
                LineMark(x: .value("时间", pt.date), y: .value("负载", pt.loadAvg))
                    .foregroundStyle(.orange)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
            .chartYScale(domain: 0...peak)
        case .network:
            let maxRate = max(1024.0, (points.map { max($0.netIn, $0.netOut) }.max() ?? 1024.0) * 1.15)
            Chart(points) { pt in
                LineMark(x: .value("时间", pt.date), y: .value("速率", pt.netIn), series: .value("方向", "入站"))
                    .foregroundStyle(.blue)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                LineMark(x: .value("时间", pt.date), y: .value("速率", pt.netOut), series: .value("方向", "出站"))
                    .foregroundStyle(.green)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
            .chartYScale(domain: 0...maxRate)
            .chartYAxis {
                AxisMarks(position: .leading) { val in
                    AxisGridLine()
                    AxisValueLabel {
                        if let v = val.as(Double.self) {
                            Text(Formatters.rate(v)).font(.caption2)
                        }
                    }
                }
            }
        case .diskIO:
            let maxIO = max(1024.0, (points.map { max($0.diskRead, $0.diskWrite) }.max() ?? 1024.0) * 1.15)
            Chart(points) { pt in
                LineMark(x: .value("时间", pt.date), y: .value("速率", pt.diskRead), series: .value("操作", "读取"))
                    .foregroundStyle(.purple)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                LineMark(x: .value("时间", pt.date), y: .value("速率", pt.diskWrite), series: .value("操作", "写入"))
                    .foregroundStyle(.orange)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
            .chartYScale(domain: 0...maxIO)
            .chartYAxis {
                AxisMarks(position: .leading) { val in
                    AxisGridLine()
                    AxisValueLabel {
                        if let v = val.as(Double.self) {
                            Text(Formatters.rate(v)).font(.caption2)
                        }
                    }
                }
            }
        }
    }

    private func percentChart(color: Color, value: @escaping (PveRrdPoint) -> Double) -> some View {
        Chart(points) { pt in
            AreaMark(x: .value("时间", pt.date), y: .value("百分比", value(pt)))
                .foregroundStyle(
                    LinearGradient(colors: [color.opacity(0.28), color.opacity(0.02)], startPoint: .top, endPoint: .bottom)
                )
            LineMark(x: .value("时间", pt.date), y: .value("百分比", value(pt)))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 2))
        }
        .chartYScale(domain: 0...100)
        .chartYAxis {
            AxisMarks(values: [0, 25, 50, 75, 100]) { val in
                AxisGridLine()
                AxisValueLabel {
                    if let intVal = val.as(Int.self) {
                        Text("\(intVal)%").font(.caption2)
                    }
                }
            }
        }
    }
}

// MARK: - WKWebView Bridge for Offline noVNC & xterm.js

struct ConsoleWebView: UIViewRepresentable {
    let url: URL
    let coordinatorRef: WebViewBridgeHolder

    func makeCoordinator() -> Coordinator {
        Coordinator(holder: coordinatorRef)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.userContentController.add(context.coordinator, name: "pveConsole")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.navigationDelegate = context.coordinator

        coordinatorRef.webView = webView
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.url != url {
            uiView.load(URLRequest(url: url))
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "pveConsole")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let holder: WebViewBridgeHolder
        init(holder: WebViewBridgeHolder) { self.holder = holder }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let source = body["source"] as? String,
                  let msg = body["message"] as? String else { return }
            let lvlStr = (body["level"] as? String ?? "INFO").uppercased()
            let level = LogLevel(rawValue: lvlStr) ?? .info
            AppLogger.shared.log(level, category: source, msg)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            AppLogger.shared.error("webview", "Navigation failed: \(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            AppLogger.shared.error("webview", "Provisional load failed: \(error.localizedDescription)")
        }
    }
}

@MainActor
final class WebViewBridgeHolder: ObservableObject {
    weak var webView: WKWebView?

    func eval(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }
}
