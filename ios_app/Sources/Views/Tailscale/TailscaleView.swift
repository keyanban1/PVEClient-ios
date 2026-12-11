import SwiftUI
import UIKit

struct TailscaleView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.openURL) private var openURL
    @State private var busy = false
    @State private var showLogoutConfirm = false
    @State private var copiedBanner: String?

    private var statusColor: Color {
        if appState.tsStatus.isRunning { return .green }
        if appState.tsStatus.needsLogin { return .orange }
        if appState.tsStatus.started { return .blue }
        return .secondary
    }

    var body: some View {
        NavigationStack {
            List {
                Section("内置节点状态 (tsnet)") {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(statusColor.opacity(0.16))
                                .frame(width: 44, height: 44)
                            Image(systemName: "network.badge.shield.half.filled")
                                .font(.title3)
                                .foregroundStyle(statusColor)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("状态：\(appState.tsStatus.backendState)")
                                .font(.headline)
                            if appState.tsStatus.isRunning {
                                Text("\(appState.tsStatus.selfDnsName.isEmpty ? appState.tsStatus.selfHostname : appState.tsStatus.selfDnsName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if !appState.tsStatus.selfIps.isEmpty {
                                    Text(appState.tsStatus.selfIps.joined(separator: ", "))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Text("无需安装官方 Tailscale App，进程内直连 Tailnet")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    if !appState.tsStatus.lastError.isEmpty {
                        Text(appState.tsStatus.lastError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if !appState.tsStatus.authUrl.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("需要完成 Tailscale 网页授权登录", systemImage: "safari.fill")
                                .font(.subheadline.bold())
                                .foregroundStyle(.orange)
                            HStack {
                                Button("打开 Safari 登录") {
                                    if let url = URL(string: appState.tsStatus.authUrl) {
                                        openURL(url)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("复制链接") {
                                    UIPasteboard.general.string = appState.tsStatus.authUrl
                                    copiedBanner = "已复制授权链接"
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    HStack(spacing: 12) {
                        if !appState.tsStatus.started {
                            Button {
                                Task {
                                    busy = true
                                    await appState.startTailscale()
                                    busy = false
                                }
                            } label: {
                                Label("启动内置节点", systemImage: "play.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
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
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        }

                        Button(role: .destructive) {
                            showLogoutConfirm = true
                        } label: {
                            Label("注销重置", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                    }
                    .padding(.vertical, 4)
                }

                Section("接入配置") {
                    TextField("本机节点名 (如 pveclient-ios)", text: $appState.tsHostname)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Auth Key（可选，留空走网页登录）", text: $appState.tsAuthKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("自定义 Headscale URL（可选）", text: $appState.tsControlUrl)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("启动 App 时自动连接 Tailscale", isOn: $appState.tsAutoStart)
                        .onChange(of: appState.tsAutoStart) { _ in
                            appState.saveTailscaleSettings()
                        }
                }

                Section("Tailnet 设备列表 (\(appState.tsStatus.peers.count))") {
                    if appState.tsStatus.peers.isEmpty {
                        Text("连接 Tailnet 后将自动发现所有设备，方便一键填入 PVE 地址")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.tsStatus.peers) { peer in
                            HStack {
                                Circle()
                                    .fill(peer.online ? Color.green : Color.secondary)
                                    .frame(width: 9, height: 9)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.hostName)
                                        .font(.body.weight(.medium))
                                    Text(peer.ips.joined(separator: ", "))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    if !peer.dnsName.isEmpty {
                                        Text(peer.dnsName)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button {
                                    UIPasteboard.general.string = peer.suggestedPveUrl
                                    copiedBanner = "已复制 \(peer.suggestedPveUrl)"
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Tailscale")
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
    }
}
