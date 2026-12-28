import SwiftUI
import ChaosCore

struct DashboardView: View {
    @ObservedObject var model: AppViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                connectionCard
                if model.cliDaemonDetected && !model.isConnected {
                    daemonConflictBanner
                }
                HStack(alignment: .top, spacing: 16) {
                    protocolCard
                    permissionsCard
                }
                quickActionsCard
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var connectionCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("小米手环 10 Pro · ChaosConnect 蓝牙调试桥")
                            .font(.title3.weight(.semibold))
                        Text(model.snapshot.message)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if model.isConnecting {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 4)
                    }
                }

                HStack(spacing: 10) {
                    Picker("蓝牙设备", selection: $model.selectedDeviceAddress) {
                        if model.pairedDevices.isEmpty {
                            Text("未发现已配对蓝牙设备").tag("")
                        } else {
                            ForEach(model.pairedDevices, id: \.address) { dev in
                                Text("\(dev.isChaosBand ? "★ " : "")\(dev.name) [\(dev.address)]\(dev.connected ? " · 已连蓝牙" : "")")
                                    .tag(dev.address)
                            }
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 460)
                    .disabled(model.isConnected || model.isConnecting)

                    Button {
                        model.refreshPairedDevices()
                        model.checkCLIDaemon()
                    } label: {
                        Label("刷新设备", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isConnecting)

                    Spacer()

                    if model.isConnected {
                        Button("断开会话") {
                            model.disconnect(dropACL: false)
                        }
                        Button("彻底断连蓝牙") {
                            model.disconnect(dropACL: true)
                        }
                        .foregroundColor(.red)
                    } else {
                        Button {
                            model.connectSelectedDevice()
                        } label: {
                            Label(model.isConnecting ? "正在连接…" : "连接手环", systemImage: "bolt.horizontal.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isConnecting || model.pairedDevices.isEmpty)
                    }
                }
            }
            .padding(6)
        }
    }

    private var daemonConflictBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("检测到命令行后台守护进程（chaos connect -d）正在运行")
                    .font(.subheadline.weight(.semibold))
                Text("RFCOMM Channel 19 同一时间仅支持单个客户端。你可以直接由图形界面接管连接。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button("断开守护进程并连接") {
                model.takeoverCLIDaemonAndConnect()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private var protocolCard: some View {
        GroupBox("CCN1 协议参数") {
            VStack(alignment: .leading, spacing: 8) {
                if let neg = model.snapshot.negotiation {
                    infoRow("协议版本", "CCN1 v1 over SPP (Ch 19)")
                    infoRow("分块大小 (chunk)", "\(neg.chunk) B")
                    infoRow("并发窗口 (window)", "\(neg.window)")
                    infoRow("最大路径 (maxPath)", "\(neg.maximumPath) B")
                    infoRow("能力掩码 (caps)", String(format: "0x%02X", neg.capabilities))
                    infoRow("表盘热安装 (0x80)", neg.supportsWatchfaceHotInstall ? "支持（免重启）" : "未声明（自动回退方案1）")
                } else {
                    Text("连接手环后显示协商参数")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                }
            }
            .padding(6)
        }
        .frame(maxWidth: .infinity)
    }

    private var permissionsCard: some View {
        GroupBox("手环授权权限") {
            VStack(alignment: .leading, spacing: 10) {
                if let acc = model.snapshot.access {
                    infoRow("授权状态", acc.granted ? "已授权" : (acc.waiting ? "等待手环确认" : "未授权"))
                    infoRow("权限掩码", String(format: "0x%02X", acc.permissions))
                    Divider()
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 8)], alignment: .leading, spacing: 8) {
                        permBadge("读取文件", granted: acc.allows(MobilePermission.read))
                        permBadge("写入文件", granted: acc.allows(MobilePermission.write))
                        permBadge("删除/重命名", granted: acc.allows(MobilePermission.manage))
                        permBadge("开发者模式", granted: acc.allows(MobilePermission.developer))
                        permBadge("NSH 终端", granted: acc.allows(MobilePermission.nsh))
                    }
                } else {
                    Text("连接手环后实时同步权限（每 3 秒心跳刷新）")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                }
            }
            .padding(6)
        }
        .frame(maxWidth: .infinity)
    }

    private var quickActionsCard: some View {
        GroupBox("快捷入口") {
            HStack(spacing: 12) {
                quickTile("浏览手环文件", subtitle: "上传 / 下载 / 拖拽传输", icon: "folder.fill", color: .blue) {
                    model.selection = .files
                }
                quickTile("安装与切换表盘", subtitle: "支持免重启热装与落盘重启", icon: "applewatch.watchface", color: .purple) {
                    model.selection = .watchfaces
                }
                quickTile("NSH 调试终端", subtitle: "单条命令 Exec 与交互终端", icon: "terminal.fill", color: .green) {
                    model.selection = .terminal
                }
                quickTile("导出执行日志", subtitle: "保存完整实时日志到本地", icon: "doc.text.fill", color: .orange) {
                    model.exportLogsWithSavePanel()
                }
            }
            .padding(6)
        }
    }

    private func infoRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(.body, design: .monospaced))
        }
        .font(.subheadline)
    }

    private func permBadge(_ label: String, granted: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundColor(granted ? .green : .secondary)
            Text(label)
                .font(.caption)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background((granted ? Color.green : Color.gray).opacity(0.12), in: Capsule())
    }

    private func quickTile(_ title: String, subtitle: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundColor(color)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Text(subtitle).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}
