import SwiftUI
import UIKit

struct TailscaleView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.openURL) private var openURL
    @State private var busy = false
    @State private var showLogoutConfirm = false
    @State private var copiedBanner: String?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                heroCard
                configCard
                peersCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("Tailscale")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await appState.refreshTailscaleStatus() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .confirmationDialog("确认注销并重置内置节点？", isPresented: $showLogoutConfirm, titleVisibility: .visible) {
            Button("确认注销", role: .destructive) {
                Task {
                    busy = true
                    await appState.logoutTailscale()
                    busy = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除本地 Tailscale 密钥与设备状态，下次连接需重新登录。")
        }
        .alert("提示", isPresented: Binding(get: { copiedBanner != nil }, set: { if !$0 { copiedBanner = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(copiedBanner ?? "")
        }
    }

    private var heroCard: some View {
        let ts = appState.tsStatus
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("EMBEDDED TSNET NODE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.7))
                    .tracking(0.8)
                Spacer()
                Text("● \(ts.backendState)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(ts.isRunning ? Color(red: 0.53, green: 0.94, blue: 0.67) : .white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background((ts.isRunning ? Color.green : Color.white).opacity(0.2), in: Capsule())
            }

            if ts.isRunning {
                Text(ts.selfIps.first ?? "已连接")
                    .font(.title2.bold().monospaced())
                    .foregroundStyle(.white)
                Text("\(ts.selfDnsName.isEmpty ? ts.selfHostname : ts.selfDnsName) · 子网路由: \(ts.acceptRoutes ? "已接收" : "未开启")")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
                if !ts.subnetRoutes.isEmpty {
                    Text("已发现内网网段：\(ts.subnetRoutes.joined(separator: ", "))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color(red: 0.53, green: 0.94, blue: 0.67))
                }
            } else {
                Text("内置 Tailscale 节点")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Text("不依赖系统 VPN 和官方 App，在进程内直接打通 Tailnet 隧道。")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
            }

            if !ts.lastError.isEmpty {
                Text(ts.lastError)
                    .font(.caption)
                    .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.72))
            }

            if !ts.authUrl.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Label("需要完成网页授权登录", systemImage: "safari.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.yellow)
                    HStack(spacing: 8) {
                        Button("打开 Safari 授权") {
                            if let url = URL(string: ts.authUrl) { openURL(url) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button("复制链接") {
                            UIPasteboard.general.string = ts.authUrl
                            copiedBanner = "已复制授权链接"
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
            }

            HStack(spacing: 10) {
                if !ts.started {
                    Button {
                        Task {
                            busy = true
                            await appState.startTailscale()
                            busy = false
                        }
                    } label: {
                        Label(busy ? "正在启动…" : "启动内置节点", systemImage: "play.fill")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(busy || !appState.bridgeReady)
                } else {
                    Button {
                        Task {
                            busy = true
                            await appState.stopTailscale()
                            busy = false
                        }
                    } label: {
                        Label("停止节点", systemImage: "stop.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .disabled(busy)
                }

                Button(role: .destructive) {
                    showLogoutConfirm = true
                } label: {
                    Text("注销重置")
                        .font(.subheadline.weight(.semibold))
                        .padding(.vertical, 6)
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(busy)
            }
        }
        .padding(18)
        .background(AppTheme.tailscaleGradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.22), radius: 14, y: 8)
    }

    private var configCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("节点与控制服务器配置")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.secondary)

            styledField("本机节点名", text: $appState.tsHostname, placeholder: "pveclient-ios")
            styledSecureField("Auth Key（留空走网页登录）", text: $appState.tsAuthKey, placeholder: "tskey-auth-...")
            styledField("Headscale URL（可选）", text: $appState.tsControlUrl, placeholder: "留空使用官方 Tailscale")

            Toggle("接收已发布的内网子网路由 (--accept-routes)", isOn: $appState.tsAcceptRoutes)
                .font(.subheadline)
                .onChange(of: appState.tsAcceptRoutes) { _ in
                    appState.saveTailscaleSettings()
                    if appState.tsStatus.started {
                        Task { await appState.startTailscale() }
                    }
                }

            Toggle("启动 App 时自动连接 Tailscale", isOn: $appState.tsAutoStart)
                .font(.subheadline)
                .onChange(of: appState.tsAutoStart) { _ in
                    appState.saveTailscaleSettings()
                }
        }
        .pveCard()
    }

    private var peersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tailnet 设备列表 (\(appState.tsStatus.peers.count))")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if appState.tsStatus.peers.isEmpty {
                Text("连接 Tailnet 后自动列出你的设备，点击右侧按钮可一键复制 :8006 地址。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ForEach(Array(appState.tsStatus.peers.enumerated()), id: \.element.id) { idx, peer in
                    if idx > 0 { Divider() }
                    HStack(spacing: 10) {
                        Circle()
                            .fill(peer.online ? Color.green : Color.secondary.opacity(0.5))
                            .frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.hostName)
                                .font(.subheadline.weight(.semibold))
                            Text("\(peer.ips.joined(separator: ", ")) · \(peer.os)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("复制 :8006") {
                            UIPasteboard.general.string = peer.suggestedPveUrl
                            copiedBanner = "已复制 \(peer.suggestedPveUrl)"
                        }
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(AppTheme.cardElevated, in: Capsule())
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .pveCard()
    }

    private func styledField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11))
        }
    }

    private func styledSecureField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            SecureField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11))
        }
    }
}
