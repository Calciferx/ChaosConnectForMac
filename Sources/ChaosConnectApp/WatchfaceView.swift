import SwiftUI
import UniformTypeIdentifiers
import ChaosCore

struct WatchfaceView: View {
    @ObservedObject var model: AppViewModel
    @State private var isDropTargeted = false
    @State private var deleteConfirmId: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                installCard
                installedListCard
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if model.isConnected && model.watchfaces.isEmpty {
                model.refreshWatchfaces()
            }
        }
        .alert("确认卸载表盘？", isPresented: Binding(
            get: { deleteConfirmId != nil },
            set: { if !$0 { deleteConfirmId = nil } }
        )) {
            Button("取消", role: .cancel) { deleteConfirmId = nil }
            Button("卸载", role: .destructive) {
                if let id = deleteConfirmId {
                    model.deleteWatchface(id: id)
                }
                deleteConfirmId = nil
            }
        } message: {
            if let id = deleteConfirmId {
                Text("确认从手环卸载表盘 \(id)？（当前模式：\(modeLabel(model.wfInstallMode))）")
            }
        }
    }

    private var installCard: some View {
        GroupBox("安装表盘（.bin）") {
            VStack(alignment: .leading, spacing: 14) {
                // Dropzone
                HStack(spacing: 14) {
                    Image(systemName: model.stagedWatchfaceInfo != nil ? "applewatch.watchface" : "square.and.arrow.down")
                        .font(.system(size: 32))
                        .foregroundColor(model.stagedWatchfaceError != nil ? .red : .accentColor)
                        .frame(width: 44)

                    VStack(alignment: .leading, spacing: 4) {
                        if let info = model.stagedWatchfaceInfo {
                            Text("\(info.name.isEmpty ? "未命名表盘" : info.name)  ·  ID: \(info.id)")
                                .font(.headline)
                            Text("版本 0x\(String(format: "%08X", info.version))  ·  预览图 \(info.previewWidth)x\(info.previewHeight)  ·  \(formatByteCount(info.fileSize))")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                            if let url = model.stagedWatchfaceURL {
                                Text(url.path)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        } else if let err = model.stagedWatchfaceError {
                            Text("表盘文件校验失败")
                                .font(.headline)
                                .foregroundColor(.red)
                            Text(err)
                                .font(.caption)
                                .foregroundColor(.red)
                        } else {
                            Text("拖拽小米手环 10 Pro 表盘 .bin 文件到此处，或点击右侧选择")
                                .font(.subheadline.weight(.medium))
                            Text("自动校验 0x1234A55A 魔数、提取表盘 ID 与预览图信息")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Spacer()

                    Button("选择 .bin 文件…") {
                        model.pickWatchfaceFileWithOpenPanel()
                    }
                    .disabled(model.isBusyWatchface)
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(isDropTargeted ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.25),
                            style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [6])
                        )
                )
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleWatchfaceDrop(providers)
                }

                // Mode & options
                HStack(spacing: 16) {
                    Picker("安装模式", selection: $model.wfInstallMode) {
                        Text("自动（优先热装）").tag(WatchfaceInstallMode.auto)
                        Text("方案 2：免重启热装").tag(WatchfaceInstallMode.hot)
                        Text("方案 1：落盘+重启").tag(WatchfaceInstallMode.reboot)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 420)

                    Toggle("覆盖同 ID", isOn: $model.wfOverwrite)
                    Toggle("热装后立即切换", isOn: $model.wfSelectAfterHot)
                        .disabled(model.wfInstallMode == .reboot)
                    Toggle("方案1自动重启", isOn: $model.wfAutoReboot)
                        .disabled(model.wfInstallMode == .hot)
                }
                .font(.caption)

                HStack(spacing: 12) {
                    Button {
                        model.installStagedWatchface()
                    } label: {
                        Label(model.isBusyWatchface ? "正在安装…" : "安装到手环", systemImage: "arrow.up.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isConnected || model.stagedWatchfaceInfo == nil || model.isBusyWatchface)

                    if model.transfer.active {
                        ProgressView(value: model.transfer.fraction)
                            .frame(width: 180)
                        Text("\(Int(model.transfer.fraction * 100))% (\(String(format: "%.1f KiB/s", model.transfer.speedKBps)))")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                        Button("取消") { model.cancelActiveTransfer() }
                            .controlSize(.small)
                    } else if !model.watchfaceStatusMessage.isEmpty {
                        Text(model.watchfaceStatusMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()
                }
            }
            .padding(6)
        }
    }

    private var installedListCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("手环表盘列表（共 \(model.watchfaces.count) 个）")
                        .font(.headline)
                    Spacer()
                    Button {
                        model.refreshWatchfaces()
                    } label: {
                        Label("刷新列表", systemImage: "arrow.clockwise")
                    }
                    .disabled(!model.isConnected || model.isLoadingWatchfaces)
                }

                if !model.isConnected {
                    Text("连接手环后可查看、热切换与卸载表盘")
                        .foregroundColor(.secondary)
                        .padding(.vertical, 14)
                } else if model.isLoadingWatchfaces && model.watchfaces.isEmpty {
                    ProgressView("正在读取 watchface_list.json…")
                        .padding(.vertical, 14)
                } else if model.watchfaces.isEmpty {
                    Text("未读取到表盘条目")
                        .foregroundColor(.secondary)
                        .padding(.vertical, 14)
                } else {
                    VStack(spacing: 0) {
                        ForEach(model.watchfaces, id: \.id) { wf in
                            HStack(spacing: 10) {
                                sourceBadge(wf.source)
                                Text(wf.id)
                                    .font(.system(.body, design: .monospaced))
                                    .frame(width: 145, alignment: .leading)
                                Text(wf.name.isEmpty ? "-" : wf.name)
                                    .lineLimit(1)
                                if wf.hidden {
                                    Text("已隐藏")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                }
                                Spacer()
                                Text(wf.version > 0 ? String(format: "v0x%llX", wf.version) : "-")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.secondary)

                                Button("立即切换") {
                                    model.selectWatchface(id: wf.id)
                                }
                                .controlSize(.small)
                                .disabled(model.isBusyWatchface || wf.source == "pending")

                                if wf.source == "market" || wf.source == "pending" {
                                    Button("卸载") {
                                        deleteConfirmId = wf.id
                                    }
                                    .controlSize(.small)
                                    .foregroundColor(.red)
                                    .disabled(model.isBusyWatchface)
                                }
                            }
                            .padding(.vertical, 7)
                            .padding(.horizontal, 6)
                            Divider()
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private func sourceBadge(_ source: String) -> some View {
        let (label, color): (String, Color) = {
            switch source {
            case "builtin": return ("内置", .gray)
            case "market": return ("市场", .blue)
            case "aod": return ("息屏", .purple)
            case "pending": return ("待重启", .orange)
            default: return (source, .secondary)
            }
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundColor(color)
            .frame(width: 54)
    }

    private func modeLabel(_ mode: WatchfaceInstallMode) -> String {
        switch mode {
        case .auto: return "自动"
        case .hot: return "免重启热卸载"
        case .reboot: return "删除目录 + 重启"
        }
    }

    private func handleWatchfaceDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let first = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) else {
            return false
        }
        _ = first.loadObject(ofClass: URL.self) { url, _ in
            guard let url = url else { return }
            Task { @MainActor in
                model.stageWatchfaceFile(url)
            }
        }
        return true
    }
}
