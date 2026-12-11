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

// MARK: - Native Swift Charts RRD Card

struct RrdChartCard: View {
    let title: String
    let points: [PveRrdPoint]
    @Binding var timeframe: String
    let isLoading: Bool
    let onReload: () -> Void

    private let timeframes: [(String, String)] = [
        ("hour", "1时"),
        ("day", "24时"),
        ("week", "7天"),
        ("month", "30天")
    ]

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
                .frame(maxWidth: 210)
                .onChange(of: timeframe) { _ in onReload() }
            }

            HStack(spacing: 16) {
                Label("CPU %", systemImage: "circle.fill")
                    .font(.caption)
                    .foregroundStyle(.blue)
                Label("内存 %", systemImage: "circle.fill")
                    .font(.caption)
                    .foregroundStyle(.teal)
            }

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 170)
            } else if points.isEmpty {
                Text("暂无历史监控数据")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 170)
            } else {
                Chart {
                    ForEach(points) { pt in
                        AreaMark(
                            x: .value("时间", pt.date),
                            y: .value("CPU", pt.cpuPercent)
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color.blue.opacity(0.28), Color.blue.opacity(0.02)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        LineMark(
                            x: .value("时间", pt.date),
                            y: .value("CPU", pt.cpuPercent)
                        )
                        .foregroundStyle(.blue)
                        .lineStyle(StrokeStyle(lineWidth: 2))

                        LineMark(
                            x: .value("时间", pt.date),
                            y: .value("内存", pt.memPercent)
                        )
                        .foregroundStyle(.teal)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                    }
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
                .frame(height: 180)
            }
        }
        .padding(.vertical, 6)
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
