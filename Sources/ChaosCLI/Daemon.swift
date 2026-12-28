import Foundation
import Darwin
import IOBluetooth
import ChaosCore

final class ChaosDaemon {
    private let targetAddress: String?
    private let waitForBand: Bool
    private let lock = NSLock()

    private var serverFD: Int32 = -1
    private var transport: MacBluetoothTransport?
    private var session: ChaosSession?
    private var files: ChaosFiles?
    private var shouldStop = false
    private var dropBTOnExit = false
    private var lastStatus = "正在初始化…"

    init(targetAddress: String?, waitForBand: Bool) {
        self.targetAddress = targetAddress
        self.waitForBand = waitForBand
    }

    private func log(_ msg: String) {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withTime, .withColonSeparatorInTime]
        let line = "[\(df.string(from: Date()))] \(msg)\n"
        fputs(line, stderr)
        fflush(stderr)
    }

    func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        if let existing = connectUnixSocket(path: DaemonIPC.socketPath) {
            Darwin.close(existing)
            log("已有运行中的 chaos 守护进程（可使用 `chaos status` 查看，或 `chaos disconnect` 停止）")
            return 1
        }
        unlink(DaemonIPC.socketPath)

        guard let fd = startUnixServer(path: DaemonIPC.socketPath) else {
            log("无法创建本地 Socket: \(DaemonIPC.socketPath)")
            return 1
        }
        serverFD = fd

        // Handle Ctrl+C / SIGTERM cleanly
        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigInt.setEventHandler { [weak self] in
            self?.log("收到中断信号，正在断开…")
            self?.requestShutdown(dropBT: false)
        }
        sigInt.resume()
        signal(SIGINT, SIG_IGN)

        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigTerm.setEventHandler { [weak self] in
            self?.log("收到终止信号，正在断开…")
            self?.requestShutdown(dropBT: false)
        }
        sigTerm.resume()
        signal(SIGTERM, SIG_IGN)

        // Start accept loop on background queue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }

        // Establish Bluetooth + CCN1 session on main thread (RunLoop.main pumps IOBluetooth)
        guard establishConnectionOnMainThread() else {
            cleanup()
            return 2
        }

        // Pump main RunLoop until shutdown or Bluetooth disconnect
        while !isStopped() {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        cleanup()
        return 0
    }

    private func establishConnectionOnMainThread() -> Bool {
        var attempt = 0
        while !isStopped() {
            attempt += 1
            guard let dev = BluetoothDiscovery.findTarget(address: targetAddress) else {
                setLastStatus("未找到已配对的 Xiaomi Smart Band / Chaos-Module，请先在系统蓝牙配对")
                if attempt == 1 { log(currentStatusMessage()) }
                if !waitForBand { return false }
                pumpMain(seconds: 2.0)
                continue
            }

            let name = dev.name ?? "Xiaomi Smart Band"
            let addr = dev.addressString ?? ""

            if !dev.isConnected() {
                if attempt == 1 {
                    log("目标设备：\(name) [\(addr)]（当前未连接）")
                    if waitForBand {
                        log("等待手环连接…请在手环开启「ChaosConnect → 发起蓝牙配对」或在 Mac 系统蓝牙中点击连接")
                    }
                }
                setLastStatus("等待手环蓝牙连接：\(name) [\(addr)]")
            }

            do {
                let bt = try MacBluetoothTransport.connect(device: dev, timeoutSeconds: 12.0)
                log("RFCOMM 通道 \(bt.channelID) 已建立（MTU=\(bt.mtu)），正在协商 CCN1…")
                let sess = ChaosSession(transport: bt, deviceName: bt.deviceName, deviceAddress: bt.deviceAddress)
                sess.onStateChanged = { [weak self] snap in
                    self?.log("状态变化：\(snap.phase.rawValue) - \(snap.message)")
                    if snap.phase == .disconnected {
                        self?.requestShutdown(dropBT: false)
                    }
                }

                // Connect/HELLO runs on background thread so RunLoop.main continues pumping IOBluetooth data!
                var connectError: Error?
                var connectDone = false
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let neg = try sess.connect()
                        self.log("CCN1 握手成功：chunk=\(neg.chunk) window=\(neg.window) maxPath=\(neg.maximumPath) caps=0x\(String(neg.capabilities, radix: 16))")
                    } catch {
                        connectError = error
                    }
                    connectDone = true
                }
                while !connectDone && !isStopped() {
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
                }
                if let err = connectError {
                    bt.close(dropACL: false)
                    throw err
                }
                if isStopped() {
                    sess.close(reason: "已取消", sendDisconnect: true, dropACL: false)
                    return false
                }

                let fileClient = ChaosFiles(session: sess)
                lock.lock()
                transport = bt
                session = sess
                files = fileClient
                lock.unlock()

                let snap = sess.snapshot
                if snap.phase == .awaitingApproval {
                    log("请在手环屏幕上点「允许」确认本次连接…（守护进程已就绪，授权后即可执行 chaos 命令）")
                } else if snap.phase == .connected {
                    log("连接已授权就绪！现在可以在任意终端使用 `chaos ls` / `chaos push` / `chaos pull` / `chaos shell`。")
                }
                return true
            } catch {
                setLastStatus("连接失败：\(error.localizedDescription)")
                if !waitForBand {
                    log("连接失败：\(error.localizedDescription)")
                    return false
                }
                if attempt == 1 || attempt % 5 == 0 {
                    log("仍在等待手环连接（第 \(attempt) 次尝试）：\(error.localizedDescription)")
                }
                pumpMain(seconds: 2.0)
            }
        }
        return false
    }

    private func pumpMain(seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end && !isStopped() {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
    }

    private func setLastStatus(_ s: String) {
        lock.lock()
        lastStatus = s
        lock.unlock()
    }

    private func currentStatusMessage() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lastStatus
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return shouldStop
    }

    private func requestShutdown(dropBT: Bool) {
        lock.lock()
        shouldStop = true
        if dropBT { dropBTOnExit = true }
        let fd = serverFD
        serverFD = -1
        lock.unlock()
        if fd >= 0 { Darwin.close(fd) }
    }

    private func cleanup() {
        lock.lock()
        let sess = session
        let bt = transport
        let drop = dropBTOnExit
        let fd = serverFD
        session = nil
        files = nil
        transport = nil
        serverFD = -1
        lock.unlock()

        if let s = sess {
            s.close(reason: "用户主动断开", sendDisconnect: true, dropACL: drop)
        } else if let b = bt {
            b.close(dropACL: drop)
        }
        if fd >= 0 { Darwin.close(fd) }
        unlink(DaemonIPC.socketPath)
        log("chaos 守护进程已退出（dropBT=\(drop)）")
    }

    private func startUnixServer(path: String) -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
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
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(fd, sptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            return nil
        }
        chmod(path, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            unlink(path)
            return nil
        }
        return fd
    }

    private func acceptLoop() {
        while !isStopped() {
            lock.lock()
            let fd = serverFD
            lock.unlock()
            if fd < 0 { break }

            let clientFD = Darwin.accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            let conn = LineSocket(fd: clientFD)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(conn)
            }
        }
    }

    private func getActiveSession() -> (ChaosSession, ChaosFiles)? {
        lock.lock()
        defer { lock.unlock() }
        if let s = session, let f = files {
            return (s, f)
        }
        return nil
    }

    private func handleClient(_ conn: LineSocket) {
        defer { conn.close() }
        guard let line = conn.readLine(),
              let req = try? JSONDecoder().decode(DaemonRequest.self, from: line) else {
            return
        }

        if req.cmd == "status" {
            let snap: SessionSnapshot
            if let (sess, _) = getActiveSession() {
                snap = sess.snapshot
            } else {
                snap = SessionSnapshot(
                    phase: .disconnected,
                    deviceName: "",
                    deviceAddress: targetAddress ?? "",
                    negotiation: nil,
                    permission: nil,
                    access: nil,
                    message: currentStatusMessage(),
                    rejectedPackets: 0
                )
            }
            try? conn.sendJSON(DaemonEvent(type: "status", snapshot: snap))
            return
        }

        if req.cmd == "disconnect" {
            let drop = req.dropBT ?? false
            try? conn.sendJSON(DaemonEvent(type: "ok", message: drop ? "正在断开会话并断开蓝牙连接" : "正在断开会话"))
            requestShutdown(dropBT: drop)
            return
        }

        guard let (sess, fileClient) = getActiveSession() else {
            try? conn.sendJSON(DaemonEvent(type: "error", message: currentStatusMessage()))
            return
        }

        let snap = sess.snapshot
        if snap.phase == .awaitingApproval {
            try? conn.sendJSON(DaemonEvent(type: "error", message: "正在等待手环确认连接，请先在手环屏幕上点「允许」"))
            return
        }
        if snap.phase != .connected {
            try? conn.sendJSON(DaemonEvent(type: "error", message: snap.message))
            return
        }

        do {
            switch req.cmd {
            case "ls":
                let targetPath = req.path ?? "/data"
                let entries = try fileClient.listAll(path: targetPath)
                try conn.sendJSON(DaemonEvent(type: "ls", entries: entries))

            case "stat":
                guard let path = req.path else { throw ChaosError.protocolError("缺少路径参数") }
                let st = try fileClient.stat(path: path)
                try conn.sendJSON(DaemonEvent(type: "stat", stat: st))

            case "mkdir":
                guard let path = req.path else { throw ChaosError.protocolError("缺少路径参数") }
                try fileClient.mkdir(path: path)
                try conn.sendJSON(DaemonEvent(type: "ok", message: "已创建目录：\(path)"))

            case "rm":
                guard let path = req.path else { throw ChaosError.protocolError("缺少路径参数") }
                try fileClient.remove(path: path, directory: req.directory ?? false)
                try conn.sendJSON(DaemonEvent(type: "ok", message: "已删除：\(path)"))

            case "mv":
                guard let from = req.path, let to = req.dest else { throw ChaosError.protocolError("缺少源路径或目标路径") }
                try fileClient.rename(from: from, to: to)
                try conn.sendJSON(DaemonEvent(type: "ok", message: "已移动：\(from) -> \(to)"))

            case "cp":
                guard let from = req.path, let to = req.dest else { throw ChaosError.protocolError("缺少源路径或目标路径") }
                try fileClient.copy(from: from, to: to, overwrite: req.overwrite ?? false)
                try conn.sendJSON(DaemonEvent(type: "ok", message: "已复制：\(from) -> \(to)"))

            case "push":
                guard let local = req.localPath, let remote = req.path else {
                    throw ChaosError.protocolError("缺少本地文件或目标路径")
                }
                let localURL = URL(fileURLWithPath: local)
                guard FileManager.default.fileExists(atPath: localURL.path) else {
                    throw ChaosError.protocolError("本地文件不存在：\(local)")
                }
                var cancelled = false
                try fileClient.upload(
                    localURL: localURL,
                    remotePath: remote,
                    overwrite: req.overwrite ?? false,
                    shouldCancel: { cancelled },
                    onProgress: { prog in
                        do {
                            try conn.sendJSON(DaemonEvent(type: "progress", completed: prog.completed, total: prog.total))
                        } catch {
                            cancelled = true
                        }
                    }
                )
                try conn.sendJSON(DaemonEvent(type: "ok", message: "上传完成：\(remote)"))

            case "pull":
                guard let remote = req.path, let local = req.localPath else {
                    throw ChaosError.protocolError("缺少远程路径或本地路径")
                }
                var cancelled = false
                let total = try fileClient.download(
                    remotePath: remote,
                    localURL: URL(fileURLWithPath: local),
                    shouldCancel: { cancelled },
                    onProgress: { prog in
                        do {
                            try conn.sendJSON(DaemonEvent(type: "progress", completed: prog.completed, total: prog.total))
                        } catch {
                            cancelled = true
                        }
                    }
                )
                try conn.sendJSON(DaemonEvent(type: "ok", message: "下载完成：\(local)（\(formatBytes(total))）"))

            case "nsh":
                handleNSHSession(conn: conn, session: sess)

            case "exec":
                guard let command = req.command else { throw ChaosError.protocolError("缺少要执行的命令") }
                try handleSingleExec(conn: conn, session: sess, command: command, timeout: req.timeoutSeconds ?? 30.0)

            case "wf_list":
                let wf = ChaosWatchface(session: sess, files: fileClient)
                let items = try wf.list()
                try conn.sendJSON(DaemonEvent(type: "wf_list", watchfaces: items))

            case "wf_install":
                guard let local = req.localPath else {
                    throw ChaosError.protocolError("缺少本地表盘文件路径")
                }
                let localURL = URL(fileURLWithPath: local)
                guard FileManager.default.fileExists(atPath: localURL.path) else {
                    throw ChaosError.protocolError("本地表盘文件不存在：\(local)")
                }
                let mode = WatchfaceInstallMode(rawValue: req.wfMode ?? "auto") ?? .auto
                let wf = ChaosWatchface(session: sess, files: fileClient)
                var cancelled = false
                let res = try wf.install(
                    localURL: localURL,
                    mode: mode,
                    overwrite: req.overwrite ?? false,
                    select: req.wfSelect ?? true,
                    autoReboot: req.wfReboot ?? true,
                    shouldCancel: { cancelled },
                    onProgress: { prog in
                        do {
                            try conn.sendJSON(DaemonEvent(type: "progress", completed: prog.completed, total: prog.total))
                        } catch {
                            cancelled = true
                        }
                    },
                    onStatus: { text in
                        try? conn.sendJSON(DaemonEvent(type: "status_msg", message: text))
                    }
                )
                try conn.sendJSON(DaemonEvent(type: "wf_result", message: res.message, watchfaceResult: res))

            case "wf_select":
                guard let id = req.wfId else { throw ChaosError.protocolError("缺少表盘 ID") }
                let wf = ChaosWatchface(session: sess, files: fileClient)
                try wf.select(id: id)
                try conn.sendJSON(DaemonEvent(type: "ok", message: "已切换到表盘：\(id)"))

            case "wf_rm":
                guard let id = req.wfId else { throw ChaosError.protocolError("缺少表盘 ID") }
                let mode = WatchfaceInstallMode(rawValue: req.wfMode ?? "auto") ?? .auto
                let wf = ChaosWatchface(session: sess, files: fileClient)
                let res = try wf.remove(
                    id: id,
                    mode: mode,
                    autoReboot: req.wfReboot ?? true,
                    onStatus: { text in
                        try? conn.sendJSON(DaemonEvent(type: "status_msg", message: text))
                    }
                )
                try conn.sendJSON(DaemonEvent(type: "wf_result", message: res.message, watchfaceResult: res))

            default:
                throw ChaosError.protocolError("未知命令：\(req.cmd)")
            }
        } catch let err as ChaosError {
            if case .deviceStatus(let code, _) = err {
                try? conn.sendJSON(DaemonEvent(type: "error", message: err.description, code: code))
            } else {
                try? conn.sendJSON(DaemonEvent(type: "error", message: err.description))
            }
        } catch {
            try? conn.sendJSON(DaemonEvent(type: "error", message: error.localizedDescription))
        }
    }

    private func handleNSHSession(conn: LineSocket, session: ChaosSession) {
        let term = ChaosTerminal(session: session)
        let stopLock = NSLock()
        var stop = false

        func isDone() -> Bool {
            stopLock.lock()
            defer { stopLock.unlock() }
            return stop
        }
        func markDone() {
            stopLock.lock()
            stop = true
            stopLock.unlock()
        }

        do {
            let openPkt = try term.open()
            try conn.sendJSON(DaemonEvent(type: "nsh_ready", nshState: openPkt.state, nshError: openPkt.error))
        } catch {
            try? conn.sendJSON(DaemonEvent(type: "error", message: error.localizedDescription))
            return
        }

        defer {
            markDone()
            term.close()
        }

        // Poll NSH_READ in background thread and push output to CLI
        let readerGroup = DispatchGroup()
        readerGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { readerGroup.leave() }
            while !isDone() {
                do {
                    let pkt = try term.read()
                    if !pkt.bytes.isEmpty {
                        try conn.sendJSON(DaemonEvent(type: "nsh_out", dataBase64: pkt.bytes.base64EncodedString(), nshState: pkt.state, nshError: pkt.error))
                    }
                    if pkt.state == 3 || pkt.state == 4 || pkt.state == 0 {
                        try? conn.sendJSON(DaemonEvent(type: "nsh_exit", message: "NSH 已退出 (state=\(pkt.state), error=\(pkt.error))", nshState: pkt.state, nshError: pkt.error))
                        markDone()
                        break
                    }
                    Thread.sleep(forTimeInterval: pkt.bytes.isEmpty ? 0.12 : 0.03)
                } catch {
                    if !isDone() {
                        try? conn.sendJSON(DaemonEvent(type: "error", message: error.localizedDescription))
                        markDone()
                    }
                    break
                }
            }
        }

        // Read client input lines until EOF or nsh_close
        while !isDone(), let line = conn.readLine() {
            guard let msg = try? JSONDecoder().decode(DaemonRequest.self, from: line) else { continue }
            if msg.cmd == "nsh_close" {
                markDone()
                break
            }
            if msg.cmd == "nsh_write", let b64 = msg.dataBase64, let raw = Data(base64Encoded: b64) {
                do {
                    try term.send(raw)
                } catch {
                    try? conn.sendJSON(DaemonEvent(type: "error", message: error.localizedDescription))
                    markDone()
                    break
                }
            }
        }

        markDone()
        readerGroup.wait()
    }

    private func handleSingleExec(conn: LineSocket, session: ChaosSession, command: String, timeout: TimeInterval) throws {
        let term = ChaosTerminal(session: session)
        let exitCode = try term.exec(command, timeout: timeout) { chunk in
            try conn.sendJSON(DaemonEvent(type: "nsh_out", dataBase64: chunk.base64EncodedString()))
        }
        try conn.sendJSON(DaemonEvent(type: "ok", exitCode: exitCode))
    }
}
