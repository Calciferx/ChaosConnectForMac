import SwiftUI
import ChaosCore

struct MainView: View {
    @ObservedObject var model: AppViewModel

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(SidebarSection.allCases, selection: $model.selection) { section in
                    Label(section.rawValue, systemImage: section.icon)
                        .tag(section)
                }
                .listStyle(.sidebar)

                Divider()

                sidebarStatusFooter
                    .padding(12)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 250)
        } detail: {
            VSplitView {
                activeDetailView
                    .frame(minHeight: 320, maxHeight: .infinity)

                if model.showLogDrawer {
                    LiveLogPanelView(model: model)
                        .frame(minHeight: 170, idealHeight: 230, maxHeight: 480)
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    statusPill

                    if model.isConnected {
                        Button {
                            model.disconnect(dropACL: false)
                        } label: {
                            Label("断开", systemImage: "bolt.slash")
                        }
                        .help("断开 CCN1 会话（保留底层蓝牙连接）")
                    } else if model.cliDaemonDetected {
                        Button {
                            model.takeoverCLIDaemonAndConnect()
                        } label: {
                            Label("接管连接", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .help("断开后台命令行守护进程并由图形界面接管连接")
                    } else {
                        Button {
                            model.connectSelectedDevice()
                        } label: {
                            Label(model.isConnecting ? "连接中…" : "连接手环", systemImage: "bolt.horizontal.fill")
                        }
                        .disabled(model.isConnecting)
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            model.showLogDrawer.toggle()
                        }
                    } label: {
                        Label("实时日志", systemImage: model.showLogDrawer ? "text.alignleft" : "rectangle.bottomthird.inset.filled")
                    }
                    .help("展开或收起底部实时执行日志面板")
                }
            }
        }
    }

    @ViewBuilder
    private var activeDetailView: some View {
        switch model.selection {
        case .dashboard:
            DashboardView(model: model)
        case .files:
            FileManagerView(model: model)
        case .watchfaces:
            WatchfaceView(model: model)
        case .terminal:
            TerminalView(model: model)
        }
    }

    private var statusColor: Color {
        switch model.snapshot.phase {
        case .connected: return .green
        case .awaitingApproval, .handshaking: return .orange
        case .disconnected: return model.isConnecting ? .orange : .gray
        }
    }

    private var statusText: String {
        if model.isConnecting && model.snapshot.phase == .disconnected {
            return "正在连接…"
        }
        switch model.snapshot.phase {
        case .connected: return "已连接"
        case .awaitingApproval: return "等待手环授权"
        case .handshaking: return "正在握手…"
        case .disconnected: return "未连接"
        }
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(statusColor.opacity(0.14), in: Capsule())
    }

    private var sidebarStatusFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .font(.caption.weight(.semibold))
                Spacer()
                if model.snapshot.negotiation?.supportsWatchfaceHotInstall == true {
                    Text("热装")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.blue.opacity(0.18), in: Capsule())
                        .foregroundColor(.blue)
                }
            }
            if !model.snapshot.deviceName.isEmpty {
                Text(model.snapshot.deviceName)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            if model.transfer.active {
                VStack(alignment: .leading, spacing: 3) {
                    ProgressView(value: model.transfer.fraction)
                        .progressViewStyle(.linear)
                    Text("\(model.transfer.label) · \(Int(model.transfer.fraction * 100))%")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}
