import Foundation
import SwiftUI
import AppKit
import Darwin
import IOBluetooth
import ChaosCore

enum SidebarSection: String, CaseIterable, Identifiable {
    case dashboard = "连接与概览"
    case files = "文件管理"
    case watchfaces = "表盘管理"
    case terminal = "NSH 终端"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .dashboard: return "antenna.radiowaves.left.and.right"
        case .files: return "folder"
        case .watchfaces: return "applewatch.watchface"
        case .terminal: return "terminal"
        }
    }
}

enum LogLevel: String, CaseIterable, Identifiable {
    case info = "INFO"
    case success = "OK"
    case warning = "WARN"
    case error = "ERR"
    case command = "CMD"
    case output = "OUT"

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .info: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        case .command: return .cyan
        case .output: return Color(nsColor: .labelColor)
        }
    }
}

enum LogCategory: String, CaseIterable, Identifiable {
    case all = "全部"
    case bluetooth = "蓝牙"
    case session = "协议"
    case files = "文件"
    case watchface = "表盘"
    case nsh = "NSH"
    case system = "系统"

    var id: String { rawValue }
}

struct LogEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let level: LogLevel
    let category: LogCategory
    let message: String

    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    var formattedTime: String {
        Self.formatter.string(from: timestamp)
    }

    var formattedLine: String {
        "[\(formattedTime)] [\(level.rawValue)] [\(category.rawValue)] \(message)"
    }
}

struct TransferState: Equatable {
    var active: Bool = false
    var label: String = ""
    var completed: UInt64 = 0
    var total: UInt64 = 0
    var speedKBps: Double = 0

    var fraction: Double {
        guard total > 0 else { return active ? 0 : 1 }
        return min(1.0, Double(completed) / Double(total))
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

func formatByteCount(_ bytes: UInt64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return String(format: "%.1f KiB", Double(bytes) / 1024.0) }
    return String(format: "%.2f MiB", Double(bytes) / (1024.0 * 1024.0))
}

enum LocalCLIDaemonHelper {
    static var socketPath: String {
        "/tmp/chaosconnect-mac-\(getuid()).sock"
    }

    private static func connectSocket() -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count <= maxLen else {
            Darwin.close(fd)
            return nil
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<bytes.count { dst[i] = bytes[i] }
            }
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.connect(fd, sptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res != 0 {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    static func isRunning() -> Bool {
        guard let fd = connectSocket() else { return false }
        Darwin.close(fd)
        return true
    }

    static func requestDisconnect(dropBT: Bool = false) -> Bool {
        guard let fd = connectSocket() else { return false }
        defer { Darwin.close(fd) }
        let payload = Data("{\"cmd\":\"disconnect\",\"dropBT\":\(dropBT ? "true" : "false")}\n".utf8)
        let wrote = payload.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.write(fd, base, payload.count)
        }
        if wrote > 0 {
            var tmp = [UInt8](repeating: 0, count: 512)
            _ = Darwin.read(fd, &tmp, tmp.count)
            return true
        }
        return false
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    // Navigation & layout
    @Published var selection: SidebarSection = .dashboard
    @Published var showLogDrawer: Bool = true
    @Published var logAutoScroll: Bool = true
    @Published var logSearchText: String = ""
    @Published var logFilterCategory: LogCategory = .all
    @Published var logFilterMinErrorOnly: Bool = false

    // Real-time execution logs
    @Published private(set) var logs: [LogEntry] = []
    private let maxLogEntries = 5000

    // Bluetooth & session state
    @Published var pairedDevices: [BluetoothDeviceInfo] = []
    @Published var selectedDeviceAddress: String = ""
    @Published var isConnecting: Bool = false
    @Published var cliDaemonDetected: Bool = false
    @Published var snapshot: SessionSnapshot = SessionSnapshot(
        phase: .disconnected,
        deviceName: "",
        deviceAddress: "",
        negotiation: nil,
        permission: nil,
        access: nil,
        message: "尚未连接手环",
        rejectedPackets: 0
    )

    // File manager state
    @Published var currentPath: String = "/data"
    @Published var fileEntries: [RemoteEntry] = []
    @Published var selectedFileName: String?
    @Published var isLoadingFiles: Bool = false
    @Published var fileUploadOverwrite: Bool = true
    @Published var transfer: TransferState = TransferState()

    // Watchface manager state
    @Published var watchfaces: [WatchfaceEntry] = []
    @Published var isLoadingWatchfaces: Bool = false
    @Published var stagedWatchfaceURL: URL?
    @Published var stagedWatchfaceInfo: WatchfacePackageInfo?
    @Published var stagedWatchfaceError: String?
    @Published var wfInstallMode: WatchfaceInstallMode = .auto
    @Published var wfOverwrite: Bool = true
    @Published var wfSelectAfterHot: Bool = true
    @Published var wfAutoReboot: Bool = true
    @Published var isBusyWatchface: Bool = false
    @Published var watchfaceStatusMessage: String = ""

    // NSH exec & interactive terminal state
    @Published var execCommandText: String = ""
    @Published var execTimeoutSec: Double = 30
    @Published var isRunningExec: Bool = false
    @Published var lastExecExitCode: Int32?
    @Published var commandHistory: [String] = []

    @Published var terminalOutput: String = ""
    @Published var interactiveRunning: Bool = false
    @Published var interactiveInputText: String = ""

    // Non-UI core references (thread-safe ChaosCore objects accessed from background queues)
    private var transport: MacBluetoothTransport?
    private var session: ChaosSession?
    private var filesClient: ChaosFiles?
    private var activeCancelFlag: CancelFlag?
    private var interactiveTerm: ChaosTerminal?
    private var interactiveCancelFlag: CancelFlag?

    private let workQueue = DispatchQueue(label: "chaos.gui.worker", qos: .userInitiated)
    private let nshQueue = DispatchQueue(label: "chaos.gui.nsh", qos: .userInteractive)

    var isConnected: Bool { snapshot.phase == .connected }

    var filteredLogs: [LogEntry] {
        logs.filter { entry in
            if logFilterCategory != .all && entry.category != logFilterCategory {
                return false
            }
            if logFilterMinErrorOnly && entry.level != .error && entry.level != .warning {
                return false
            }
            if !logSearchText.isEmpty {
                let q = logSearchText.lowercased()
                return entry.message.lowercased().contains(q)
                    || entry.category.rawValue.lowercased().contains(q)
                    || entry.level.rawValue.lowercased().contains(q)
            }
            return true
        }
    }

    init() {
        log(.info, .system, "ChaosConnect macOS 图形界面已启动")
        refreshPairedDevices()
        checkCLIDaemon()
    }

    // MARK: - Real-time Logging

    func log(_ level: LogLevel, _ category: LogCategory, _ message: String) {
        let entry = LogEntry(timestamp: Date(), level: level, category: category, message: message)
        logs.append(entry)
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    nonisolated func logAsync(_ level: LogLevel, _ category: LogCategory, _ message: String) {
        Task { @MainActor [weak self] in
            self?.log(level, category, message)
        }
    }

    func clearLogs() {
        logs.removeAll()
        log(.info, .system, "日志已清空")
    }

    func copyLogsToPasteboard() {
        let text = filteredLogs.map(\.formattedLine).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        log(.info, .system, "已复制 \(filteredLogs.count) 条日志到剪贴板")
    }

    func exportLogsWithSavePanel() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "chaosconnect-log.txt"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            let text = logs.map(\.formattedLine).joined(separator: "\n") + "\n"
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                log(.success, .system, "日志已导出至：\(url.path)")
            } catch {
                log(.error, .system, "导出日志失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Bluetooth Discovery & Session

    func checkCLIDaemon() {
        cliDaemonDetected = LocalCLIDaemonHelper.isRunning()
    }

    func refreshPairedDevices() {
        let list = BluetoothDiscovery.pairedDevices()
        pairedDevices = list
        if selectedDeviceAddress.isEmpty || !list.contains(where: { $0.address == selectedDeviceAddress }) {
            if let preferred = list.first(where: { $0.isChaosBand && $0.connected })
                ?? list.first(where: { $0.isChaosBand })
                ?? list.first {
                selectedDeviceAddress = preferred.address
            }
        }
        let bands = list.filter(\.isChaosBand).count
        log(.info, .bluetooth, "已扫描到 \(list.count) 台已配对蓝牙设备（其中手环设备 \(bands) 台）")
    }

    func takeoverCLIDaemonAndConnect() {
        log(.warning, .bluetooth, "检测到命令行 chaos 守护进程正在占用蓝牙通道，正在断开守护进程…")
        let disconnected = LocalCLIDaemonHelper.requestDisconnect(dropBT: false)
        if disconnected {
            log(.info, .bluetooth, "已通知命令行守护进程释放 RFCOMM 通道，等待 0.6s 后建立图形界面连接…")
        }
        cliDaemonDetected = false
        Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            self.connectSelectedDevice()
        }
    }

    func connectSelectedDevice() {
        guard !isConnecting else { return }
        checkCLIDaemon()
        if cliDaemonDetected {
            log(.warning, .bluetooth, "检测到命令行守护进程正在运行（/tmp/chaosconnect-mac-\(getuid()).sock），请先点击「接管并连接」或运行 `chaos disconnect`")
            return
        }

        let targetAddr = selectedDeviceAddress.isEmpty ? nil : selectedDeviceAddress
        guard let dev = BluetoothDiscovery.findTarget(address: targetAddr) else {
            log(.error, .bluetooth, "未找到目标蓝牙设备，请先在 macOS 系统设置 → 蓝牙中配对手环")
            return
        }

        isConnecting = true
        let devName = dev.name ?? "Xiaomi Smart Band"
        let devAddr = dev.addressString ?? ""
        log(.command, .bluetooth, "开始连接蓝牙设备：\(devName) [\(devAddr)]（RFCOMM Channel 19）…")

        Task { @MainActor in
            do {
                let bt = try await MacBluetoothTransport.connectAsync(device: dev, timeoutSeconds: 12.0) { [weak self] step in
                    self?.logAsync(.info, .bluetooth, step)
                }
                self.transport = bt
                self.log(.success, .bluetooth, "RFCOMM 通道 \(bt.channelID) 已建立（MTU=\(bt.mtu)），开始 CCN1 握手…")

                let sess = ChaosSession(transport: bt, deviceName: bt.deviceName, deviceAddress: bt.deviceAddress)
                sess.onStateChanged = { [weak self] snap in
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        let prevPhase = self.snapshot.phase
                        self.snapshot = snap
                        if snap.phase != prevPhase {
                            switch snap.phase {
                            case .connected:
                                self.log(.success, .session, "会话已连接：\(snap.message)")
                                self.refreshCurrentDirectory()
                                self.refreshWatchfaces()
                            case .awaitingApproval:
                                self.log(.warning, .session, "请在手环屏幕上点击「允许」授权本次连接…")
                            case .disconnected:
                                self.log(.warning, .session, "会话已断开：\(snap.message)")
                                self.cleanupClosedSessionState()
                            case .handshaking:
                                self.log(.info, .session, "状态：\(snap.message)")
                            }
                        }
                    }
                }
                self.session = sess
                self.filesClient = ChaosFiles(session: sess)

                // Run CCN1 HELLO + PING handshake off the main thread so RunLoop.main pumps IOBluetooth!
                self.workQueue.async { [weak self] in
                    do {
                        let neg = try sess.connect()
                        let wfCap = neg.supportsWatchfaceHotInstall ? "支持热装(0x40)" : "不支持热装"
                        self?.logAsync(
                            .success,
                            .session,
                            "CCN1 握手成功：chunk=\(neg.chunk) window=\(neg.window) maxPath=\(neg.maximumPath) caps=0x\(String(neg.capabilities, radix: 16)) (\(wfCap))"
                        )
                        Task { @MainActor [weak self] in
                            self?.isConnecting = false
                            self?.snapshot = sess.snapshot
                        }
                    } catch {
                        bt.close(dropACL: false)
                        self?.logAsync(.error, .session, "CCN1 握手失败：\(error.localizedDescription)")
                        Task { @MainActor [weak self] in
                            self?.isConnecting = false
                            self?.cleanupClosedSessionState()
                        }
                    }
                }
            } catch {
                self.isConnecting = false
                self.log(.error, .bluetooth, "蓝牙连接失败：\(error.localizedDescription)")
            }
        }
    }

    func disconnect(dropACL: Bool) {
        stopInteractiveNSH()
        activeCancelFlag?.cancel()
        let sess = session
        let bt = transport
        cleanupClosedSessionState()
        log(.command, .bluetooth, dropACL ? "正在断开 CCN1 会话并断开底层蓝牙 ACL…" : "正在断开 CCN1 会话（保留底层蓝牙 ACL）…")
        workQueue.async {
            if let s = sess {
                s.close(reason: "用户主动断开", sendDisconnect: true, dropACL: dropACL)
            } else if let b = bt {
                b.close(dropACL: dropACL)
            }
        }
    }

    private func cleanupClosedSessionState() {
        stopInteractiveNSH()
        session = nil
        filesClient = nil
        transport = nil
        isConnecting = false
        transfer.active = false
        isLoadingFiles = false
        isLoadingWatchfaces = false
        isBusyWatchface = false
        isRunningExec = false
        if snapshot.phase != .disconnected {
            snapshot = SessionSnapshot(
                phase: .disconnected,
                deviceName: snapshot.deviceName,
                deviceAddress: snapshot.deviceAddress,
                negotiation: nil,
                permission: nil,
                access: nil,
                message: "已断开连接",
                rejectedPackets: snapshot.rejectedPackets
            )
        }
    }

    // MARK: - File Manager

    func navigateTo(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        currentPath = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        refreshCurrentDirectory()
    }

    func navigateUp() {
        guard currentPath != "/" else { return }
        let url = URL(fileURLWithPath: currentPath).deletingLastPathComponent()
        currentPath = url.path.isEmpty ? "/" : url.path
        refreshCurrentDirectory()
    }

    func refreshCurrentDirectory() {
        guard let files = filesClient, isConnected else { return }
        let target = currentPath
        isLoadingFiles = true
        log(.command, .files, "ls \(target)")
        workQueue.async { [weak self] in
            do {
                let items = try files.listAll(path: target).sorted {
                    if $0.directory != $1.directory { return $0.directory }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.fileEntries = items
                    self.isLoadingFiles = false
                    self.log(.success, .files, "已列出 \(target)（共 \(items.count) 项）")
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.isLoadingFiles = false
                    self?.log(.error, .files, "读取目录 \(target) 失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func joinRemotePath(_ dir: String, _ name: String) -> String {
        if dir == "/" { return "/\(name)" }
        let trimmed = dir.hasSuffix("/") ? String(dir.dropLast()) : dir
        return "\(trimmed)/\(name)"
    }

    func cancelActiveTransfer() {
        activeCancelFlag?.cancel()
        log(.warning, .files, "用户请求取消当前传输")
    }

    func uploadFiles(_ urls: [URL]) {
        guard let files = filesClient, isConnected, !urls.isEmpty else { return }
        let destDir = currentPath
        let overwrite = fileUploadOverwrite
        let cancel = CancelFlag()
        activeCancelFlag = cancel

        workQueue.async { [weak self] in
            for url in urls {
                if cancel.isCancelled() { break }
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                    self?.logAsync(.warning, .files, "跳过目录或不存在的路径：\(url.path)")
                    continue
                }
                let remotePath = (destDir == "/" ? "" : destDir.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
                let finalRemote = "/\(remotePath.isEmpty ? "" : remotePath + "/")\(url.lastPathComponent)"
                self?.logAsync(.command, .files, "push \(url.lastPathComponent) -> \(finalRemote) (overwrite=\(overwrite))")
                let start = Date()
                do {
                    try files.upload(
                        localURL: url,
                        remotePath: finalRemote,
                        overwrite: overwrite,
                        shouldCancel: { cancel.isCancelled() },
                        onProgress: { prog in
                            let elapsed = max(0.05, Date().timeIntervalSince(start))
                            let kbps = Double(prog.completed) / elapsed / 1024.0
                            Task { @MainActor [weak self] in
                                self?.transfer = TransferState(
                                    active: true,
                                    label: "上传 \(url.lastPathComponent)",
                                    completed: prog.completed,
                                    total: prog.total,
                                    speedKBps: kbps
                                )
                            }
                        }
                    )
                    self?.logAsync(.success, .files, "上传完成：\(finalRemote)")
                } catch {
                    self?.logAsync(.error, .files, "上传 \(url.lastPathComponent) 失败：\(error.localizedDescription)")
                }
            }
            Task { @MainActor [weak self] in
                self?.transfer.active = false
                self?.activeCancelFlag = nil
                self?.refreshCurrentDirectory()
            }
        }
    }

    func uploadWithOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "上传到手环"
        if panel.runModal() == .OK {
            uploadFiles(panel.urls)
        }
    }

    func downloadEntry(_ entry: RemoteEntry) {
        guard !entry.directory, let files = filesClient, isConnected else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        panel.canCreateDirectories = true
        panel.prompt = "保存到本地"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        let remotePath = joinRemotePath(currentPath, entry.name)
        let cancel = CancelFlag()
        activeCancelFlag = cancel
        log(.command, .files, "pull \(remotePath) -> \(destURL.path)")

        workQueue.async { [weak self] in
            let start = Date()
            do {
                let total = try files.download(
                    remotePath: remotePath,
                    localURL: destURL,
                    shouldCancel: { cancel.isCancelled() },
                    onProgress: { prog in
                        let elapsed = max(0.05, Date().timeIntervalSince(start))
                        let kbps = Double(prog.completed) / elapsed / 1024.0
                        Task { @MainActor [weak self] in
                            self?.transfer = TransferState(
                                active: true,
                                label: "下载 \(entry.name)",
                                completed: prog.completed,
                                total: prog.total,
                                speedKBps: kbps
                            )
                        }
                    }
                )
                self?.logAsync(.success, .files, "下载完成：\(destURL.path)（\(formatByteCount(total))）")
            } catch {
                self?.logAsync(.error, .files, "下载失败：\(error.localizedDescription)")
            }
            Task { @MainActor [weak self] in
                self?.transfer.active = false
                self?.activeCancelFlag = nil
            }
        }
    }

    func createDirectory(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let files = filesClient, isConnected else { return }
        let path = joinRemotePath(currentPath, trimmed)
        log(.command, .files, "mkdir \(path)")
        workQueue.async { [weak self] in
            do {
                try files.mkdir(path: path)
                self?.logAsync(.success, .files, "已创建目录：\(path)")
                Task { @MainActor [weak self] in self?.refreshCurrentDirectory() }
            } catch {
                self?.logAsync(.error, .files, "创建目录失败：\(error.localizedDescription)")
            }
        }
    }

    func renameEntry(_ entry: RemoteEntry, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.name, let files = filesClient, isConnected else { return }
        let from = joinRemotePath(currentPath, entry.name)
        let to = joinRemotePath(currentPath, trimmed)
        log(.command, .files, "mv \(from) -> \(to)")
        workQueue.async { [weak self] in
            do {
                try files.rename(from: from, to: to)
                self?.logAsync(.success, .files, "已重命名：\(from) -> \(to)")
                Task { @MainActor [weak self] in self?.refreshCurrentDirectory() }
            } catch {
                self?.logAsync(.error, .files, "重命名失败：\(error.localizedDescription)")
            }
        }
    }

    func deleteEntry(_ entry: RemoteEntry) {
        guard let files = filesClient, isConnected else { return }
        let path = joinRemotePath(currentPath, entry.name)
        log(.command, .files, "rm \(entry.directory ? "-r " : "")\(path)")
        workQueue.async { [weak self] in
            do {
                try files.remove(path: path, directory: entry.directory)
                self?.logAsync(.success, .files, "已删除：\(path)")
                Task { @MainActor [weak self] in self?.refreshCurrentDirectory() }
            } catch {
                self?.logAsync(.error, .files, "删除失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Watchface Manager

    func stageWatchfaceFile(_ url: URL) {
        stagedWatchfaceURL = url
        stagedWatchfaceError = nil
        do {
            let info = try WatchfacePackageParser.inspect(url: url)
            stagedWatchfaceInfo = info
            log(.info, .watchface, "已解析表盘：\(info.name.isEmpty ? info.id : info.name) [ID=\(info.id), \(info.previewWidth)x\(info.previewHeight), \(formatByteCount(info.fileSize))]")
        } catch {
            stagedWatchfaceInfo = nil
            stagedWatchfaceError = error.localizedDescription
            log(.error, .watchface, "表盘校验失败：\(error.localizedDescription)")
        }
    }

    func pickWatchfaceFileWithOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择表盘 .bin"
        if panel.runModal() == .OK, let url = panel.url {
            stageWatchfaceFile(url)
        }
    }

    func refreshWatchfaces() {
        guard let sess = session, let files = filesClient, isConnected else { return }
        isLoadingWatchfaces = true
        log(.command, .watchface, "watchface list")
        workQueue.async { [weak self] in
            do {
                let wf = ChaosWatchface(session: sess, files: files)
                let list = try wf.list()
                Task { @MainActor [weak self] in
                    self?.watchfaces = list
                    self?.isLoadingWatchfaces = false
                    self?.log(.success, .watchface, "已加载表盘列表（共 \(list.count) 个）")
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.isLoadingWatchfaces = false
                    self?.log(.error, .watchface, "读取表盘列表失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func installStagedWatchface() {
        guard let url = stagedWatchfaceURL, let sess = session, let files = filesClient, isConnected, !isBusyWatchface else {
            return
        }
        let mode = wfInstallMode
        let overwrite = wfOverwrite
        let select = wfSelectAfterHot
        let autoReboot = wfAutoReboot
        let cancel = CancelFlag()
        activeCancelFlag = cancel
        isBusyWatchface = true
        watchfaceStatusMessage = "准备安装表盘…"
        log(.command, .watchface, "watchface install \(url.lastPathComponent) --mode \(mode.rawValue)\(overwrite ? " -f" : "")")

        workQueue.async { [weak self] in
            let start = Date()
            do {
                let wf = ChaosWatchface(session: sess, files: files)
                let res = try wf.install(
                    localURL: url,
                    mode: mode,
                    overwrite: overwrite,
                    select: select,
                    autoReboot: autoReboot,
                    shouldCancel: { cancel.isCancelled() },
                    onProgress: { prog in
                        let elapsed = max(0.05, Date().timeIntervalSince(start))
                        let kbps = Double(prog.completed) / elapsed / 1024.0
                        Task { @MainActor [weak self] in
                            self?.transfer = TransferState(
                                active: true,
                                label: "上传表盘 \(url.lastPathComponent)",
                                completed: prog.completed,
                                total: prog.total,
                                speedKBps: kbps
                            )
                        }
                    },
                    onStatus: { text in
                        self?.logAsync(.info, .watchface, text)
                        Task { @MainActor [weak self] in
                            self?.watchfaceStatusMessage = text
                        }
                    }
                )
                self?.logAsync(.success, .watchface, res.message)
                Task { @MainActor [weak self] in
                    self?.transfer.active = false
                    self?.activeCancelFlag = nil
                    self?.isBusyWatchface = false
                    self?.watchfaceStatusMessage = res.message
                    if !res.rebooted {
                        self?.refreshWatchfaces()
                    }
                }
            } catch {
                self?.logAsync(.error, .watchface, "表盘安装失败：\(error.localizedDescription)")
                Task { @MainActor [weak self] in
                    self?.transfer.active = false
                    self?.activeCancelFlag = nil
                    self?.isBusyWatchface = false
                    self?.watchfaceStatusMessage = "安装失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func selectWatchface(id: String) {
        guard let sess = session, let files = filesClient, isConnected, !isBusyWatchface else { return }
        isBusyWatchface = true
        log(.command, .watchface, "watchface select \(id)")
        workQueue.async { [weak self] in
            do {
                let wf = ChaosWatchface(session: sess, files: files)
                try wf.select(id: id)
                self?.logAsync(.success, .watchface, "已热切换到表盘：\(id)")
                Task { @MainActor [weak self] in
                    self?.isBusyWatchface = false
                    self?.watchfaceStatusMessage = "已切换到表盘：\(id)"
                }
            } catch {
                self?.logAsync(.error, .watchface, "切换表盘失败：\(error.localizedDescription)")
                Task { @MainActor [weak self] in
                    self?.isBusyWatchface = false
                    self?.watchfaceStatusMessage = "切换失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func deleteWatchface(id: String) {
        guard let sess = session, let files = filesClient, isConnected, !isBusyWatchface else { return }
        let mode = wfInstallMode
        let autoReboot = wfAutoReboot
        isBusyWatchface = true
        log(.command, .watchface, "watchface rm \(id) --mode \(mode.rawValue)")
        workQueue.async { [weak self] in
            do {
                let wf = ChaosWatchface(session: sess, files: files)
                let res = try wf.remove(id: id, mode: mode, autoReboot: autoReboot) { status in
                    self?.logAsync(.info, .watchface, status)
                }
                self?.logAsync(.success, .watchface, res.message)
                Task { @MainActor [weak self] in
                    self?.isBusyWatchface = false
                    self?.watchfaceStatusMessage = res.message
                    if !res.rebooted {
                        self?.refreshWatchfaces()
                    }
                }
            } catch {
                self?.logAsync(.error, .watchface, "卸载表盘失败：\(error.localizedDescription)")
                Task { @MainActor [weak self] in
                    self?.isBusyWatchface = false
                    self?.watchfaceStatusMessage = "卸载失败：\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - NSH Single Exec & Interactive Terminal

    func runExecCommand(_ rawCommand: String? = nil) {
        let cmd = (rawCommand ?? execCommandText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty, let sess = session, isConnected, !isRunningExec, !interactiveRunning else { return }
        if rawCommand == nil {
            execCommandText = ""
        }
        if commandHistory.first != cmd {
            commandHistory.insert(cmd, at: 0)
            if commandHistory.count > 30 { commandHistory.removeLast() }
        }
        let timeout = max(3.0, execTimeoutSec)
        isRunningExec = true
        lastExecExitCode = nil
        appendTerminalText("$ \(cmd)\n")
        log(.command, .nsh, "exec: \(cmd)")

        nshQueue.async { [weak self] in
            let term = ChaosTerminal(session: sess)
            do {
                let exitCode = try term.exec(cmd, timeout: timeout) { chunk in
                    let rawText = String(bytes: chunk, encoding: .utf8) ?? String(decoding: chunk, as: UTF8.self)
                    let text = NshExecParser.stripANSICSI(rawText)
                    Task { @MainActor [weak self] in
                        self?.appendTerminalText(text)
                        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                            self?.log(.output, .nsh, String(line))
                        }
                    }
                }
                Task { @MainActor [weak self] in
                    self?.isRunningExec = false
                    self?.lastExecExitCode = exitCode
                    self?.appendTerminalText("[exit=\(exitCode)]\n\n")
                    self?.log(exitCode == 0 ? .success : .warning, .nsh, "命令完成（exit=\(exitCode)）：\(cmd)")
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.isRunningExec = false
                    self?.appendTerminalText("[错误] \(error.localizedDescription)\n\n")
                    self?.log(.error, .nsh, "执行失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func startInteractiveNSH() {
        guard let sess = session, isConnected, !interactiveRunning, !isRunningExec else { return }
        let term = ChaosTerminal(session: sess)
        let cancel = CancelFlag()
        interactiveTerm = term
        interactiveCancelFlag = cancel
        interactiveRunning = true
        log(.command, .nsh, "正在打开交互式 NSH 终端…")

        nshQueue.async { [weak self] in
            do {
                let openPkt = try term.open()
                if !openPkt.bytes.isEmpty {
                    let s = NshExecParser.stripANSICSI(
                        String(decoding: openPkt.bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
                    )
                    Task { @MainActor [weak self] in self?.appendTerminalText(s) }
                }
                self?.logAsync(.success, .nsh, "交互式 NSH 终端已连接 (lease=\(openPkt.lease))")

                while !cancel.isCancelled() {
                    let pkt = try term.read()
                    if !pkt.bytes.isEmpty {
                        let s = NshExecParser.stripANSICSI(
                            String(decoding: pkt.bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
                        )
                        Task { @MainActor [weak self] in
                            self?.appendTerminalText(s)
                        }
                    }
                    if pkt.state == 0 || pkt.state == 3 || pkt.state == 4 {
                        self?.logAsync(.warning, .nsh, "手环侧 NSH 已退出 (state=\(pkt.state), error=\(pkt.error))")
                        break
                    }
                    Thread.sleep(forTimeInterval: pkt.bytes.isEmpty ? 0.10 : 0.02)
                }
            } catch {
                if !cancel.isCancelled() {
                    self?.logAsync(.error, .nsh, "交互式 NSH 异常：\(error.localizedDescription)")
                }
            }
            term.close(gracefulExit: true)
            Task { @MainActor [weak self] in
                self?.interactiveTerm = nil
                self?.interactiveCancelFlag = nil
                self?.interactiveRunning = false
                self?.log(.info, .nsh, "交互式 NSH 会话已关闭")
            }
        }
    }

    func sendInteractiveLine() {
        guard interactiveRunning, let term = interactiveTerm else { return }
        let line = interactiveInputText
        interactiveInputText = ""
        log(.command, .nsh, "nsh> \(line)")
        let payload = Data("\(line)\n".utf8)
        workQueue.async { [weak self] in
            do {
                try term.send(payload)
            } catch {
                self?.logAsync(.error, .nsh, "NSH 写入失败：\(error.localizedDescription)")
            }
        }
    }

    func sendInteractiveCtrlC() {
        guard interactiveRunning, let term = interactiveTerm else { return }
        log(.warning, .nsh, "发送 Ctrl+C 中断信号给手环 NSH")
        workQueue.async { [weak self] in
            do {
                try term.send(Data([0x03]))
            } catch {
                self?.logAsync(.error, .nsh, "发送 Ctrl+C 失败：\(error.localizedDescription)")
            }
        }
    }

    func stopInteractiveNSH() {
        interactiveCancelFlag?.cancel()
    }

    func clearTerminalOutput() {
        terminalOutput = ""
    }

    private func appendTerminalText(_ text: String) {
        terminalOutput.append(text)
        if terminalOutput.count > 120_000 {
            terminalOutput = String(terminalOutput.suffix(100_000))
        }
    }
}
