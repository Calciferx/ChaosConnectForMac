import Foundation
import Darwin
import MachO
import ChaosCore

final class ChaosClient {
    private static func openDaemonConnection() -> LineSocket? {
        guard let fd = connectUnixSocket(path: DaemonIPC.socketPath) else {
            return nil
        }
        return LineSocket(fd: fd)
    }

    private static func requireConnection() -> LineSocket? {
        if let conn = openDaemonConnection() {
            return conn
        }
        fputs("错误：未检测到运行中的 chaos 守护进程。\n请先执行 `chaos connect`（或 `chaos connect -d` 后台运行）连接手环。\n", stderr)
        return nil
    }

    private static func currentExecutableURL() -> URL {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        if size > 0 {
            var buf = [CChar](repeating: 0, count: Int(size))
            if _NSGetExecutablePath(&buf, &size) == 0 {
                return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath()
            }
        }
        if let bundleExe = Bundle.main.executableURL {
            return bundleExe.resolvingSymlinksInPath()
        }
        return URL(fileURLWithPath: CommandLine.arguments[0])
    }

    static func startDaemonBackground(address: String?, waitForBand: Bool) -> Int32 {
        if let existing = openDaemonConnection() {
            existing.close()
            print("chaos 守护进程已在运行，使用 `chaos status` 查看连接状态。")
            return 0
        }

        let exeURL = currentExecutableURL()
        var args = ["_daemon"]
        if let addr = address { args += ["--address", addr] }
        if !waitForBand { args.append("--no-wait") }

        let logURL = URL(fileURLWithPath: DaemonIPC.logPath)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let logHandle = try? FileHandle(forWritingTo: logURL) else {
            fputs("错误：无法打开日志文件 \(DaemonIPC.logPath)\n", stderr)
            return 1
        }
        try? logHandle.truncate(atOffset: 0)

        let proc = Process()
        proc.executableURL = exeURL
        proc.arguments = args
        proc.standardOutput = logHandle
        proc.standardError = logHandle
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            fputs("错误：无法启动后台守护进程：\(error.localizedDescription)\n", stderr)
            return 1
        }

        // Wait up to 4s for Unix socket to come up
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if let conn = openDaemonConnection() {
                conn.close()
                print("chaos 守护进程已后台启动 (PID \(proc.processIdentifier))")
                print("日志文件：\(DaemonIPC.logPath)")
                _ = printStatus()
                return 0
            }
            if !proc.isRunning {
                fputs("守护进程启动失败，日志如下：\n", stderr)
                if let logText = try? String(contentsOf: logURL, encoding: .utf8) {
                    fputs(logText, stderr)
                }
                return proc.terminationStatus
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        print("守护进程已启动 (PID \(proc.processIdentifier))，正在连接中，日志：\(DaemonIPC.logPath)")
        return 0
    }

    static func printDevices() -> Int32 {
        let list = BluetoothDiscovery.pairedDevices()
        if list.isEmpty {
            print("未发现已配对蓝牙设备。")
            return 0
        }
        print("已配对蓝牙设备（* 为手环设备）：")
        for d in list {
            let mark = d.isChaosBand ? "*" : " "
            let state = d.connected ? "已连接" : "未连接"
            print(" \(mark) \(d.address)  [\(state)]  \(d.name)")
        }
        return 0
    }

    static func printStatus() -> Int32 {
        guard let conn = openDaemonConnection() else {
            print("状态：未运行守护进程（请执行 `chaos connect`）")
            return 1
        }
        defer { conn.close() }
        do {
            try conn.sendJSON(DaemonRequest(cmd: "status"))
            guard let line = conn.readLine() else {
                fputs("错误：守护进程无响应\n", stderr)
                return 1
            }
            let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
            if let snap = evt.snapshot {
                print("状态：\(snap.phase.rawValue)")
                if !snap.deviceName.isEmpty {
                    print("设备：\(snap.deviceName) [\(snap.deviceAddress)]")
                }
                print("说明：\(snap.message)")
                if let neg = snap.negotiation {
                    print("协议：CCN1 v1  chunk=\(neg.chunk)  window=\(neg.window)  maxPath=\(neg.maximumPath)  caps=0x\(String(neg.capabilities, radix: 16))")
                }
                if let acc = snap.access {
                    print("权限：\(MobilePermission.labels(mask: acc.permissions)) (mask=0x\(String(acc.permissions, radix: 16)), granted=\(acc.granted))")
                }
                return snap.phase == .connected ? 0 : 2
            }
            fputs("错误：\(evt.message ?? "未知响应")\n", stderr)
            return 1
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func disconnect(dropBT: Bool) -> Int32 {
        guard let conn = openDaemonConnection() else {
            print("没有运行中的 chaos 守护进程。")
            return 0
        }
        defer { conn.close() }
        do {
            try conn.sendJSON(DaemonRequest(cmd: "disconnect", dropBT: dropBT))
            if let line = conn.readLine(),
               let evt = try? JSONDecoder().decode(DaemonEvent.self, from: line),
               let msg = evt.message {
                print(msg)
            }
            return 0
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func ls(path: String) -> Int32 {
        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        do {
            try conn.sendJSON(DaemonRequest(cmd: "ls", path: path))
            guard let line = conn.readLine() else {
                fputs("错误：守护进程无响应\n", stderr)
                return 1
            }
            let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
            if evt.type == "error" {
                fputs("错误：\(evt.message ?? "读取目录失败")\n", stderr)
                return 1
            }
            let entries = (evt.entries ?? []).sorted {
                if $0.directory != $1.directory { return $0.directory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            if entries.isEmpty {
                print("(空目录)")
                return 0
            }
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd HH:mm"
            for e in entries {
                let kind = e.directory ? "d" : "-"
                let sizeStr = e.directory ? "-" : formatBytes(UInt64(e.size))
                let dateStr = e.modifiedAt > 0 ? df.string(from: Date(timeIntervalSince1970: TimeInterval(e.modifiedAt))) : "---- -- -- --:--"
                let suffix = e.directory ? "/" : ""
                print(String(format: "%@ %10@  %@  %@%@", kind, (sizeStr as NSString), dateStr, e.name, suffix))
            }
            return 0
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func stat(path: String) -> Int32 {
        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        do {
            try conn.sendJSON(DaemonRequest(cmd: "stat", path: path))
            guard let line = conn.readLine() else { return 1 }
            let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
            if evt.type == "error" {
                fputs("错误：\(evt.message ?? "获取信息失败")\n", stderr)
                return 1
            }
            if let st = evt.stat {
                let df = DateFormatter()
                df.dateFormat = "yyyy-MM-dd HH:mm:ss"
                let mtime = st.modifiedAt > 0 ? df.string(from: Date(timeIntervalSince1970: TimeInterval(st.modifiedAt))) : "-"
                print("路径：\(path)")
                print("类型：\(st.directory ? "目录" : "文件")")
                print("大小：\(st.size) 字节 (\(formatBytes(UInt64(st.size))))")
                print("修改时间：\(mtime)")
            }
            return 0
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func simpleFileOp(_ req: DaemonRequest) -> Int32 {
        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        do {
            try conn.sendJSON(req)
            guard let line = conn.readLine() else { return 1 }
            let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
            if evt.type == "error" {
                fputs("错误：\(evt.message ?? "操作失败")\n", stderr)
                return 1
            }
            if let msg = evt.message { print(msg) }
            return 0
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func remoteIsDirectory(_ remotePath: String) -> Bool {
        guard let conn = openDaemonConnection() else { return false }
        defer { conn.close() }
        try? conn.sendJSON(DaemonRequest(cmd: "stat", path: remotePath))
        guard let line = conn.readLine(),
              let evt = try? JSONDecoder().decode(DaemonEvent.self, from: line),
              evt.type == "stat", let st = evt.stat else {
            return false
        }
        return st.directory
    }

    static func push(localPath: String, remotePath: String, force: Bool) -> Int32 {
        let localURL = URL(fileURLWithPath: localPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDir), !isDir.boolValue else {
            fputs("错误：本地文件不存在或是目录：\(localURL.path)\n", stderr)
            return 1
        }

        var finalRemote = remotePath
        if finalRemote.hasSuffix("/") || remoteIsDirectory(finalRemote) {
            let trimmed = finalRemote == "/" ? "" : finalRemote.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            finalRemote = "/\(trimmed.isEmpty ? "" : trimmed + "/")\(localURL.lastPathComponent)"
        }

        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        let start = Date()
        do {
            try conn.sendJSON(DaemonRequest(cmd: "push", path: finalRemote, localPath: localURL.path, overwrite: force))
            while let line = conn.readLine() {
                let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
                switch evt.type {
                case "progress":
                    renderProgress(label: "上传", completed: evt.completed ?? 0, total: evt.total ?? 0, start: start)
                case "ok":
                    fputs("\n", stderr)
                    print(evt.message ?? "上传完成")
                    return 0
                case "error":
                    fputs("\n", stderr)
                    if evt.code == 4 && !force {
                        fputs("错误：手环已存在同名文件 \(finalRemote)。如需覆盖，请加 `-f` 参数重试。\n", stderr)
                    } else {
                        fputs("错误：\(evt.message ?? "上传失败")\n", stderr)
                    }
                    return 1
                default:
                    break
                }
            }
            fputs("\n错误：连接意外中断\n", stderr)
            return 1
        } catch {
            fputs("\n错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func pull(remotePath: String, localArg: String?) -> Int32 {
        let remoteName = URL(fileURLWithPath: remotePath).lastPathComponent
        let localURL: URL
        if let arg = localArg {
            var isDir: ObjCBool = false
            let candidate = URL(fileURLWithPath: arg).standardizedFileURL
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                localURL = candidate.appendingPathComponent(remoteName)
            } else if arg.hasSuffix("/") {
                localURL = candidate.appendingPathComponent(remoteName)
            } else {
                localURL = candidate
            }
        } else {
            localURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(remoteName)
        }

        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        let start = Date()
        do {
            try conn.sendJSON(DaemonRequest(cmd: "pull", path: remotePath, localPath: localURL.path))
            while let line = conn.readLine() {
                let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
                switch evt.type {
                case "progress":
                    renderProgress(label: "下载", completed: evt.completed ?? 0, total: evt.total ?? 0, start: start)
                case "ok":
                    fputs("\n", stderr)
                    print(evt.message ?? "下载完成")
                    return 0
                case "error":
                    fputs("\n错误：\(evt.message ?? "下载失败")\n", stderr)
                    return 1
                default:
                    break
                }
            }
            fputs("\n错误：连接意外中断\n", stderr)
            return 1
        } catch {
            fputs("\n错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func renderProgress(label: String, completed: UInt64, total: UInt64, start: Date) {
        let elapsed = max(0.05, Date().timeIntervalSince(start))
        let speed = Double(completed) / elapsed / 1024.0
        let pct = total > 0 ? Int(min(100, (completed * 100) / total)) : 100
        let barWidth = 24
        let filled = (pct * barWidth) / 100
        let bar = String(repeating: "#", count: filled) + String(repeating: "-", count: barWidth - filled)
        fputs(String(format: "\r%@ [%@] %3d%%  %@ / %@  (%.1f KiB/s)   ", label, bar, pct, formatBytes(completed), formatBytes(total), speed), stderr)
        fflush(stderr)
    }

    static func execCommand(_ command: String, timeout: Double? = nil) -> Int32 {
        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        do {
            try conn.sendJSON(DaemonRequest(cmd: "exec", command: command, timeoutSeconds: timeout))
            while let line = conn.readLine() {
                let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
                switch evt.type {
                case "nsh_out":
                    if let b64 = evt.dataBase64, let raw = Data(base64Encoded: b64) {
                        FileHandle.standardOutput.write(raw)
                    }
                case "ok":
                    let code = evt.exitCode ?? 0
                    if code != 0 && (code & 0xFF) == 0 {
                        return 1
                    }
                    return code
                case "error":
                    fputs("错误：\(evt.message ?? "执行失败")\n", stderr)
                    return 1
                default:
                    break
                }
            }
            return 0
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func shell() -> Int32 {
        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }

        do {
            try conn.sendJSON(DaemonRequest(cmd: "nsh"))
            guard let firstLine = conn.readLine() else {
                fputs("错误：无法打开 NSH 终端\n", stderr)
                return 1
            }
            let firstEvt = try JSONDecoder().decode(DaemonEvent.self, from: firstLine)
            if firstEvt.type == "error" {
                fputs("错误：\(firstEvt.message ?? "无法打开 NSH 终端")\n", stderr)
                return 1
            }
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }

        let isTTY = isatty(STDIN_FILENO) != 0
        var origTerm = termios()
        if isTTY {
            tcgetattr(STDIN_FILENO, &origTerm)
            var raw = origTerm
            raw.c_iflag &= ~UInt(IXON | ICRNL | INLCR | IGNCR)
            raw.c_lflag &= ~UInt(ECHO | ICANON | ISIG | IEXTEN)
            raw.c_cc.16 = 1 // VMIN
            raw.c_cc.17 = 0 // VTIME
            tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        }
        defer {
            if isTTY {
                tcsetattr(STDIN_FILENO, TCSANOW, &origTerm)
            }
            fputs("\r\n[NSH 已退出，蓝牙会话保持连接]\r\n", stderr)
        }

        fputs("[已进入手环 NSH 终端；Ctrl+C 发送中断给手环，按 Ctrl+] 或 Ctrl+D 退出终端]\r\n", stderr)

        let lock = NSLock()
        var finished = false
        func isFinished() -> Bool { lock.lock(); defer { lock.unlock() }; return finished }
        func markFinished() { lock.lock(); finished = true; lock.unlock() }

        // Background thread: read from daemon socket -> write to stdout
        let outGroup = DispatchGroup()
        outGroup.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            defer { outGroup.leave() }
            while let line = conn.readLine() {
                guard let evt = try? JSONDecoder().decode(DaemonEvent.self, from: line) else { continue }
                switch evt.type {
                case "nsh_out":
                    if let b64 = evt.dataBase64, let raw = Data(base64Encoded: b64) {
                        FileHandle.standardOutput.write(raw)
                    }
                case "nsh_exit":
                    markFinished()
                    return
                case "error":
                    fputs("\r\n[错误] \(evt.message ?? "NSH 异常")\r\n", stderr)
                    markFinished()
                    return
                default:
                    break
                }
            }
            markFinished()
        }

        // Main thread: poll stdin with short timeout so we exit promptly when remote closes
        var buf = [UInt8](repeating: 0, count: 256)
        while !isFinished() {
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 100)
            if pr <= 0 { continue }
            let n = Darwin.read(STDIN_FILENO, &buf, buf.count)
            if n <= 0 { break }

            var payload = Data()
            var exitRequested = false
            for i in 0..<n {
                let b = buf[i]
                if b == 0x1D || b == 0x04 { // Ctrl+] or Ctrl+D exits local shell cleanly
                    exitRequested = true
                    break
                }
                if b == 0x0D { // CR -> LF for NSH line editor
                    payload.append(0x0A)
                } else if b != 0x00 {
                    payload.append(b)
                }
            }
            if !payload.isEmpty {
                do {
                    try conn.sendJSON(DaemonRequest(cmd: "nsh_write", dataBase64: payload.base64EncodedString()))
                } catch {
                    break
                }
            }
            if exitRequested {
                try? conn.sendJSON(DaemonRequest(cmd: "nsh_close"))
                markFinished()
                break
            }
        }

        try? conn.sendJSON(DaemonRequest(cmd: "nsh_close"))
        conn.close()
        outGroup.wait()
        return 0
    }

    static func watchfaceInspect(localPath: String) -> Int32 {
        let url = URL(fileURLWithPath: localPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            fputs("错误：本地表盘文件不存在或是目录：\(url.path)\n", stderr)
            return 1
        }
        do {
            let info = try WatchfacePackageParser.inspect(url: url)
            print("文件：\(url.path)")
            print("表盘 ID：\(info.id)")
            print("名称：\(info.name.isEmpty ? "-" : info.name)")
            if !info.styleName.isEmpty && info.styleName != info.name {
                print("样式名：\(info.styleName)")
            }
            print("版本：0x\(String(format: "%08X", info.version))")
            if info.previewWidth > 0 && info.previewHeight > 0 {
                print("预览图：\(info.previewWidth)x\(info.previewHeight)")
            }
            print("大小：\(info.fileSize) 字节 (\(formatBytes(info.fileSize)))")
            return 0
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func watchfaceList() -> Int32 {
        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        do {
            try conn.sendJSON(DaemonRequest(cmd: "wf_list"))
            guard let line = conn.readLine() else {
                fputs("错误：守护进程无响应\n", stderr)
                return 1
            }
            let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
            if evt.type == "error" {
                fputs("错误：\(evt.message ?? "读取表盘列表失败")\n", stderr)
                return 1
            }
            let list = evt.watchfaces ?? []
            if list.isEmpty {
                print("(未找到表盘记录)")
                return 0
            }
            print("手环表盘列表（共 \(list.count) 个）：")
            for w in list {
                let tag: String
                switch w.source {
                case "builtin": tag = "内置"
                case "market": tag = "市场"
                case "aod": tag = "息屏"
                case "pending": tag = "待重启"
                default: tag = w.source
                }
                let hiddenMark = w.hidden ? " [已隐藏]" : ""
                let verStr = w.version > 0 ? String(format: "v0x%llx", w.version) : "-"
                let nameStr = w.name.isEmpty ? "-" : w.name
                print(String(format: "  [%@]  %-16@  %-10@  %@%@", tag, (w.id as NSString), (verStr as NSString), nameStr, hiddenMark))
            }
            return 0
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func watchfaceInstall(
        localPath: String,
        mode: WatchfaceInstallMode,
        force: Bool,
        select: Bool,
        reboot: Bool
    ) -> Int32 {
        let localURL = URL(fileURLWithPath: localPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDir), !isDir.boolValue else {
            fputs("错误：本地表盘文件不存在或是目录：\(localURL.path)\n", stderr)
            return 1
        }
        // Fail fast locally before connecting to daemon
        do {
            let info = try WatchfacePackageParser.inspect(url: localURL)
            let label = info.name.isEmpty ? info.id : "\(info.name) (\(info.id))"
            fputs("表盘：\(label)，大小 \(formatBytes(info.fileSize))，模式 \(mode.rawValue)\n", stderr)
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }

        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        let start = Date()
        var drewProgress = false
        do {
            try conn.sendJSON(DaemonRequest(
                cmd: "wf_install",
                localPath: localURL.path,
                overwrite: force,
                wfMode: mode.rawValue,
                wfSelect: select,
                wfReboot: reboot
            ))
            while let line = conn.readLine() {
                let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
                switch evt.type {
                case "progress":
                    drewProgress = true
                    renderProgress(label: "上传表盘", completed: evt.completed ?? 0, total: evt.total ?? 0, start: start)
                case "status_msg":
                    if drewProgress {
                        fputs("\n", stderr)
                        drewProgress = false
                    }
                    if let msg = evt.message {
                        fputs("\(msg)\n", stderr)
                    }
                case "wf_result", "ok":
                    if drewProgress { fputs("\n", stderr) }
                    print(evt.message ?? evt.watchfaceResult?.message ?? "表盘安装完成")
                    return 0
                case "error":
                    if drewProgress { fputs("\n", stderr) }
                    if evt.code == 4 && !force {
                        fputs("错误：手环已存在同 ID 表盘。如需覆盖重装，请加 `-f` 参数重试。\n", stderr)
                    } else if (evt.code == 12 || evt.code == 1) && mode == .hot {
                        fputs("错误：当前手环端未支持热安装协议（0x80）。请更新手环端 ChaosConnect 模块，或改用 `--mode reboot`。\n", stderr)
                    } else {
                        fputs("错误：\(evt.message ?? "表盘安装失败")\n", stderr)
                    }
                    return 1
                default:
                    break
                }
            }
            if drewProgress { fputs("\n", stderr) }
            fputs("错误：连接意外中断\n", stderr)
            return 1
        } catch {
            if drewProgress { fputs("\n", stderr) }
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func watchfaceSelect(id: String) -> Int32 {
        do {
            try WatchfacePackageParser.validateWatchfaceID(id)
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        do {
            try conn.sendJSON(DaemonRequest(cmd: "wf_select", wfId: id))
            guard let line = conn.readLine() else {
                fputs("错误：守护进程无响应\n", stderr)
                return 1
            }
            let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
            if evt.type == "error" {
                if evt.code == 12 || evt.code == 1 {
                    fputs("错误：当前手环端未支持热切换协议（0x81），请更新手环端 ChaosConnect 模块。\n", stderr)
                } else {
                    fputs("错误：\(evt.message ?? "表盘切换失败")\n", stderr)
                }
                return 1
            }
            print(evt.message ?? "已切换到表盘：\(id)")
            return 0
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func watchfaceRemove(id: String, mode: WatchfaceInstallMode, reboot: Bool) -> Int32 {
        do {
            try WatchfacePackageParser.validateWatchfaceID(id)
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
        guard let conn = requireConnection() else { return 1 }
        defer { conn.close() }
        do {
            try conn.sendJSON(DaemonRequest(
                cmd: "wf_rm",
                wfId: id,
                wfMode: mode.rawValue,
                wfReboot: reboot
            ))
            while let line = conn.readLine() {
                let evt = try JSONDecoder().decode(DaemonEvent.self, from: line)
                switch evt.type {
                case "status_msg":
                    if let msg = evt.message { fputs("\(msg)\n", stderr) }
                case "wf_result", "ok":
                    print(evt.message ?? evt.watchfaceResult?.message ?? "表盘卸载完成")
                    return 0
                case "error":
                    if (evt.code == 12 || evt.code == 1) && mode == .hot {
                        fputs("错误：当前手环端未支持热卸载协议（0x82）。请更新手环端 ChaosConnect 模块，或改用 `--mode reboot`。\n", stderr)
                    } else {
                        fputs("错误：\(evt.message ?? "表盘卸载失败")\n", stderr)
                    }
                    return 1
                default:
                    break
                }
            }
            fputs("错误：连接意外中断\n", stderr)
            return 1
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
