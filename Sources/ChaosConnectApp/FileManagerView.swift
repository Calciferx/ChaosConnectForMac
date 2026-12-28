import SwiftUI
import UniformTypeIdentifiers
import ChaosCore

struct FileManagerView: View {
    @ObservedObject var model: AppViewModel
    @State private var pathInput: String = "/data"
    @State private var isDropTargeted = false
    @State private var showNewFolderSheet = false
    @State private var newFolderName = ""
    @State private var renameTarget: RemoteEntry?
    @State private var renameText = ""
    @State private var deleteTarget: RemoteEntry?

    private let bookmarks = [
        "/data",
        "/data/app/watchface/market",
        "/data/chaosconnect",
        "/data/rc.d",
        "/",
    ]

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    var body: some View {
        VStack(spacing: 0) {
            toolbarHeader
            Divider()

            if model.transfer.active {
                transferBanner
                Divider()
            }

            if !model.isConnected {
                disconnectedPlaceholder
            } else {
                fileListContent
            }
        }
        .onAppear {
            pathInput = model.currentPath
            if model.isConnected && model.fileEntries.isEmpty {
                model.refreshCurrentDirectory()
            }
        }
        .onChange(of: model.currentPath) { newVal in
            pathInput = newVal
        }
        .sheet(isPresented: $showNewFolderSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("新建文件夹").font(.headline)
                Text("目标目录：\(model.currentPath)").font(.caption).foregroundColor(.secondary)
                TextField("文件夹名称", text: $newFolderName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitNewFolder() }
                HStack {
                    Spacer()
                    Button("取消") { showNewFolderSheet = false }
                    Button("创建") { commitNewFolder() }
                        .buttonStyle(.borderedProminent)
                        .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .sheet(item: $renameTarget) { entry in
            VStack(alignment: .leading, spacing: 14) {
                Text("重命名").font(.headline)
                Text("原名称：\(entry.name)").font(.caption).foregroundColor(.secondary)
                TextField("新名称", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitRename(entry) }
                HStack {
                    Spacer()
                    Button("取消") { renameTarget = nil }
                    Button("确定") { commitRename(entry) }
                        .buttonStyle(.borderedProminent)
                        .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
        .alert("确认删除？", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )) {
            Button("取消", role: .cancel) { deleteTarget = nil }
            Button("删除", role: .destructive) {
                if let target = deleteTarget {
                    model.deleteEntry(target)
                }
                deleteTarget = nil
            }
        } message: {
            if let target = deleteTarget {
                Text("将从手环删除 \(model.joinRemotePath(model.currentPath, target.name))\(target.directory ? "（空目录）" : "")。")
            }
        }
    }

    private var toolbarHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    model.navigateUp()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!model.isConnected || model.currentPath == "/")
                .help("返回上一级目录")

                TextField("远程路径", text: $pathInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit { model.navigateTo(pathInput) }
                    .disabled(!model.isConnected)

                Button {
                    model.navigateTo(pathInput)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(!model.isConnected || model.isLoadingFiles)
                .help("刷新当前目录")

                Divider().frame(height: 18)

                Toggle("覆盖同名", isOn: $model.fileUploadOverwrite)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Button {
                    model.uploadWithOpenPanel()
                } label: {
                    Label("上传文件", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isConnected || model.transfer.active)

                Button {
                    newFolderName = ""
                    showNewFolderSheet = true
                } label: {
                    Label("新建文件夹", systemImage: "folder.badge.plus")
                }
                .disabled(!model.isConnected)
            }

            HStack(spacing: 6) {
                Text("快捷路径：")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ForEach(bookmarks, id: \.self) { bm in
                    Button(bm) {
                        model.navigateTo(bm)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!model.isConnected)
                }
                Spacer()
                Text("支持直接拖拽本地文件到列表上传")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var transferBanner: some View {
        HStack(spacing: 12) {
            ProgressView(value: model.transfer.fraction)
                .frame(width: 180)
            Text(model.transfer.label)
                .font(.caption.weight(.medium))
            Text("\(formatByteCount(model.transfer.completed)) / \(formatByteCount(model.transfer.total)) (\(String(format: "%.1f KiB/s", model.transfer.speedKBps)))")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
            Spacer()
            Button("取消") {
                model.cancelActiveTransfer()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
    }

    private var disconnectedPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 38))
                .foregroundColor(.secondary)
            Text("连接手环后即可浏览与管理文件")
                .foregroundColor(.secondary)
            Button("前往连接") {
                model.selection = .dashboard
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fileListContent: some View {
        ZStack {
            if model.isLoadingFiles && model.fileEntries.isEmpty {
                ProgressView("正在读取目录…")
            } else if model.fileEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("空目录（可拖拽本地文件到此处上传）")
                        .foregroundColor(.secondary)
                }
            } else {
                List {
                    ForEach(model.fileEntries, id: \.name) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: entry.directory ? "folder.fill" : "doc.fill")
                                .foregroundColor(entry.directory ? .accentColor : .secondary)
                                .frame(width: 18)

                            Text(entry.name)
                                .font(.system(.body, design: .monospaced))
                                .lineLimit(1)

                            Spacer()

                            Text(entry.directory ? "-" : formatByteCount(UInt64(entry.size)))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                                .frame(width: 84, alignment: .trailing)

                            Text(formatMtime(entry.modifiedAt))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                                .frame(width: 120, alignment: .trailing)

                            HStack(spacing: 6) {
                                if !entry.directory {
                                    Button {
                                        model.downloadEntry(entry)
                                    } label: {
                                        Image(systemName: "arrow.down.circle")
                                    }
                                    .buttonStyle(.borderless)
                                    .help("下载到本地")
                                }
                                Button {
                                    renameTarget = entry
                                    renameText = entry.name
                                } label: {
                                    Image(systemName: "pencil")
                                }
                                .buttonStyle(.borderless)
                                .help("重命名")

                                Button {
                                    deleteTarget = entry
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.borderless)
                                .help("删除")
                            }
                            .frame(width: 78, alignment: .trailing)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            if entry.directory {
                                model.navigateTo(model.joinRemotePath(model.currentPath, entry.name))
                            } else {
                                model.downloadEntry(entry)
                            }
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }

            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        Label("松开鼠标上传文件到 \(model.currentPath)", systemImage: "square.and.arrow.up.fill")
                            .font(.headline)
                            .foregroundColor(.accentColor)
                    )
                    .padding(10)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard model.isConnected else { return false }
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()
        for p in providers where p.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url = url {
                    lock.lock(); urls.append(url); lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            if !urls.isEmpty {
                model.uploadFiles(urls)
            }
        }
        return true
    }

    private func commitNewFolder() {
        let name = newFolderName
        showNewFolderSheet = false
        model.createDirectory(name: name)
    }

    private func commitRename(_ entry: RemoteEntry) {
        let name = renameText
        renameTarget = nil
        model.renameEntry(entry, newName: name)
    }

    private func formatMtime(_ ts: UInt32) -> String {
        guard ts > 0 else { return "-" }
        return Self.dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }
}

extension RemoteEntry: Identifiable {
    public var id: String { name }
}
