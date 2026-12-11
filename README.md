# PVEClient-ios

纯原生 iOS **SwiftUI + Go (`tsnet`)** Proxmox VE 远程管理客户端：零第三方 Swift 依赖，内置独立 Tailscale 节点与三网智能路由，支持 Windows 编写代码 + GitHub Actions 自动构建免签名 `.ipa` 真机侧载安装。

## 核心特性

- **纯原生 iOS 体验**：SwiftUI + `NavigationStack` + `InsetGrouped` 列表 + SF Symbols + 原生 `Swift Charts` 历史趋势图 + iOS Keychain 安全存储。
- **内置 Tailscale (`tsnet`)**：无需安装官方 Tailscale App 或申请 Apple Network Extension 权限。支持 Safari 网页 OAuth 登录、Auth Key 快速接入、自建 Headscale 服务器以及 Tailnet 设备一键发现选择。
- **三网自动切换**：每个 PVE 服务器可同时配置「内网直连 / Tailscale / 公网远程」三条地址，默认按 `内网 → Tailscale → 公网` 并发探活自动切换，顶部状态胶囊支持随时测速与手动锁链。
- **Proxmox 全功能 V1**：
  - 集群/节点总览、CPU/内存/磁盘监控与 RRD 历史图表、节点 Shell 与重启/关机
  - VM (QEMU) / 容器 (LXC) 筛选搜索、详情监控、完整电源操作（开机/关机/重启/挂起/恢复/强制断电）
  - 远程控制台：原生 `WKWebView` 内嵌离线 **noVNC** 桌面与 **xterm.js** 终端（附带移动端快捷键栏）
  - 存储池容量监控、集群任务与实时流式 Task Log
  - 同时支持 **API Token** 与 **账号密码（PAM/PVE 域 + TOTP 二步验证）**，透明支持自签名 HTTPS 证书
- **真机诊断日志中心**：
  - 自动汇总 **iOS Swift 端** 与 **Go 内核（tsnet / 路由探活 / HTTP & WS 代理）** 日志并写入本地轮转文件
  - 自动脱敏 `PVEAPIToken`、`PVEAuthCookie`、`tskey-*`、`vncticket`、`password` 等敏感信息
  - 支持按来源/级别筛选搜索、**一键导出分享 `.log` 文件（系统 Share Sheet）**、一键复制及一键清空日志释放空间

## 仓库结构

```text
PVEClient-ios/
├── go_core/                # Go 核心（tsnet 节点、三网路由、HTTP/WS 反向代理、脱敏日志、离线 noVNC/xterm.js）
├── ios_app/                # 原生 iOS SwiftUI 客户端（XcodeGen project.yml，无第三方 SwiftPM 依赖）
├── scripts/                # iOS XCFramework 编译与离线前端资源打包脚本
└── .github/workflows/      # GitHub Actions 自动化单测与免签名 iOS IPA 打包
```

## 快速构建与真机安装

1. 推送代码到你的 GitHub 仓库：
   ```powershell
   git add .
   git commit -m "feat: native SwiftUI PVEClient-ios with embedded tsnet and diagnostic logs"
   git remote add origin https://github.com/<你的用户名>/<仓库名>.git
   git push -u origin main
   ```
2. 在 GitHub 仓库的 **Actions** 页面查看 **Build iOS Unsigned IPA** 运行结果，完成后下载 Artifact `PVEClient-ios-unsigned.ipa`。
3. 通过 **AltStore / SideStore / Sideloadly / TrollStore** 安装到 iPhone 即可真机测试。
4. 真机测试遇到任何问题，进入 App 底部 **「设置与日志」→「诊断日志收集与清理」**，点击 **分享日志文件** 或 **复制** 发给我即可快速定位。

## 本地验证 Go 核心（Windows）

```powershell
cd go_core
go vet ./internal/... ./cmd/pvebridge-cli
go test -v -race ./internal/...
```
