import Foundation

public enum WatchfaceInstallMode: String, Codable, Equatable, Sendable {
    case auto
    case hot
    case reboot
}

public struct WatchfacePackageInfo: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let styleName: String
    public let version: UInt32
    public let previewWidth: UInt16
    public let previewHeight: UInt16
    public let fileSize: UInt64
}

public struct WatchfaceEntry: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let version: UInt64
    public let source: String // "builtin", "market", "aod", "pending"
    public let hidden: Bool
    public let editable: Bool
}

public struct WatchfaceInstallResult: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let modeUsed: String // "hot" or "reboot"
    public let selected: Bool
    public let rebooted: Bool
    public let message: String
}

public enum WatchfacePackageParser {
    public static let magic: UInt32 = 0x1234A55A

    public static func inspect(url: URL) throws -> WatchfacePackageInfo {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard size >= 0xA8 else {
            throw ChaosError.protocolError("表盘文件过小（不足 168 字节），不是有效的表盘 .bin")
        }
        guard size <= ChaosFiles.maxUploadBytes else {
            throw ChaosError.protocolError("表盘文件超过 32 MiB 上传上限")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // Read header (first 512 bytes) plus preview header if referenced
        let head = try handle.read(upToCount: 512) ?? Data()
        var previewW: UInt16 = 0
        var previewH: UInt16 = 0
        if head.count >= 0x24 {
            let previewOff = readU32LE(head, at: 0x20)
            if UInt64(previewOff) + 8 <= size {
                try handle.seek(toOffset: UInt64(previewOff))
                if let phead = try handle.read(upToCount: 8), phead.count == 8 {
                    previewW = readU16LE(phead, at: 4)
                    previewH = readU16LE(phead, at: 6)
                }
            }
        }
        return try parseHeader(head, fileSize: size, previewWidth: previewW, previewHeight: previewH)
    }

    public static func inspect(data: Data) throws -> WatchfacePackageInfo {
        guard data.count >= 0xA8 else {
            throw ChaosError.protocolError("表盘数据过小（不足 168 字节），不是有效的表盘 .bin")
        }
        var previewW: UInt16 = 0
        var previewH: UInt16 = 0
        let previewOff = Int(readU32LE(data, at: 0x20))
        if previewOff >= 0 && previewOff + 8 <= data.count {
            previewW = readU16LE(data, at: previewOff + 4)
            previewH = readU16LE(data, at: previewOff + 6)
        }
        return try parseHeader(data, fileSize: UInt64(data.count), previewWidth: previewW, previewHeight: previewH)
    }

    private static func parseHeader(
        _ data: Data,
        fileSize: UInt64,
        previewWidth: UInt16,
        previewHeight: UInt16
    ) throws -> WatchfacePackageInfo {
        let m = readU32LE(data, at: 0)
        guard m == magic else {
            throw ChaosError.protocolError(String(format: "表盘魔数无效 (0x%08X，期望 0x1234A55A)", m))
        }
        let version = readU32LE(data, at: 4)
        let id = readCString(data, offset: 0x28, maxLen: 63)
        try validateWatchfaceID(id)
        let name = readCString(data, offset: 0x68, maxLen: 60)
        let styleName = data.count >= 0x148 ? readCString(data, offset: 0x100, maxLen: 72) : ""
        return WatchfacePackageInfo(
            id: id,
            name: name.isEmpty ? styleName : name,
            styleName: styleName,
            version: version,
            previewWidth: previewWidth,
            previewHeight: previewHeight,
            fileSize: fileSize
        )
    }

    public static func validateWatchfaceID(_ id: String) throws {
        let utf8 = Array(id.utf8)
        guard !utf8.isEmpty && utf8.count <= 63 else {
            throw ChaosError.protocolError("表盘 ID 长度无效（需 1~63 字节）")
        }
        guard id != "." && id != ".." else {
            throw ChaosError.protocolError("表盘 ID 非法：\(id)")
        }
        for b in utf8 {
            guard b >= 0x21 && b <= 0x7E && b != UInt8(ascii: "/") && b != UInt8(ascii: "\\") else {
                throw ChaosError.protocolError("表盘 ID 含非法字符：\(id)")
            }
        }
    }

    private static func readU16LE(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private static func readU32LE(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readCString(_ data: Data, offset: Int, maxLen: Int) -> String {
        guard offset < data.count else { return "" }
        let limit = min(data.count, offset + maxLen)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(limit - offset)
        for idx in offset..<limit {
            let b = data[data.startIndex + idx]
            if b == 0 { break }
            bytes.append(b)
        }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }
}

public enum WatchfaceListEditor {
    public static func parseEntries(from jsonData: Data) -> [WatchfaceEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let list = root["watchface_list"] as? [[String: Any]] else {
            return []
        }
        var entries: [WatchfaceEntry] = []
        for item in list {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let name = extractName(from: item)
            let ver = (item["wf_version"] as? NSNumber)?.uint64Value
                ?? (item["version"] as? NSNumber)?.uint64Value
                ?? 0
            let rawType = (item["type"] as? NSNumber)?.intValue ?? 1
            let source: String
            switch rawType {
            case 0: source = "builtin"
            case 1: source = "market"
            case 2: source = "aod"
            default: source = "type-\(rawType)"
            }
            let hidden = ((item["is_delete"] as? NSNumber)?.intValue ?? 0) != 0
            let editable = ((item["editable"] as? NSNumber)?.intValue ?? 0) != 0
            entries.append(WatchfaceEntry(
                id: id,
                name: name,
                version: ver,
                source: source,
                hidden: hidden,
                editable: editable
            ))
        }
        return entries
    }

    /// Marks `update_info.update_complete = 0` in `watchface_list.json` so
    /// `load_all_watchface` rescans `/data/app/watchface/market/` on next boot,
    /// while preserving all existing metadata & hidden flags.
    /// Optionally removes `removeId` from `watchface_list`.
    public static func markNeedsReload(jsonData: Data, removeId: String? = nil) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw ChaosError.protocolError("watchface_list.json 格式无效")
        }
        var updateInfo = (root["update_info"] as? [String: Any]) ?? [:]
        updateInfo["update_complete"] = 0
        root["update_info"] = updateInfo
        if let targetId = removeId, let list = root["watchface_list"] as? [[String: Any]] {
            root["watchface_list"] = list.filter { ($0["id"] as? String) != targetId }
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private static func extractName(from item: [String: Any]) -> String {
        if let trans = item["name_translation"] as? [[String: Any]] {
            for t in trans {
                if let lang = t["lang"] as? String, lang.lowercased().hasPrefix("zh"),
                   let n = t["name"] as? String, !n.isEmpty {
                    return n
                }
            }
            for t in trans {
                if let n = t["name"] as? String, !n.isEmpty { return n }
            }
        }
        if let name = item["name"] as? String, !name.isEmpty { return name }
        return ""
    }
}

public final class ChaosWatchface: @unchecked Sendable {
    public static let rootDir = "/data/app/watchface"
    public static let marketDir = "/data/app/watchface/market"
    public static let listJsonPath = "/data/app/watchface/watchface_list.json"

    private let session: ChaosSession
    private let files: ChaosFiles

    public init(session: ChaosSession, files: ChaosFiles) {
        self.session = session
        self.files = files
    }

    public func list() throws -> [WatchfaceEntry] {
        var entries: [WatchfaceEntry] = []
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("chaos-wflist-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        if (try? files.download(remotePath: Self.listJsonPath, localURL: tmp)) != nil,
           let data = try? Data(contentsOf: tmp) {
            entries = WatchfaceListEditor.parseEntries(from: data)
        }

        // Also check /data/app/watchface/market for any newly uploaded watchfaces awaiting reboot
        let knownIds = Set(entries.map(\.id))
        if let dirs = try? files.listAll(path: Self.marketDir) {
            for d in dirs where d.directory && !knownIds.contains(d.name) {
                let resPath = "\(Self.marketDir)/\(d.name)/resource.bin"
                if (try? files.stat(path: resPath)) != nil {
                    entries.append(WatchfaceEntry(
                        id: d.name,
                        name: "(待重启载入)",
                        version: 0,
                        source: "pending",
                        hidden: false,
                        editable: false
                    ))
                }
            }
        }
        return entries
    }

    /// Band-side CCN1 0x80 hot-install (zero reboot).
    public func hotInstall(remotePath: String, overwrite: Bool, select: Bool) throws -> String {
        let w = WireWriter()
        try w.path(remotePath)
        let flags: UInt8 = (overwrite ? 0x01 : 0x00) | (select ? 0x02 : 0x00)
        w.u8(flags)
        let reply = try session.request(opcode: Op.wfInstall, payload: w.build(), timeout: 30.0)
        var r = WireReader(reply.payload)
        let idLen = Int(try r.u8())
        let id = try r.text(idLen)
        try r.end()
        return id
    }

    /// Band-side CCN1 0x81 immediate watchface switch.
    public func select(id: String) throws {
        try WatchfacePackageParser.validateWatchfaceID(id)
        let raw = Data(id.utf8)
        let w = WireWriter()
        w.u8(UInt8(raw.count)).bytes(raw)
        let reply = try session.request(opcode: Op.wfSelect, payload: w.build(), timeout: 15.0)
        try WireReader(reply.payload).end()
    }

    /// Band-side CCN1 0x82 immediate watchface uninstall.
    public func hotDelete(id: String) throws {
        try WatchfacePackageParser.validateWatchfaceID(id)
        let raw = Data(id.utf8)
        let w = WireWriter()
        w.u8(UInt8(raw.count)).bytes(raw)
        let reply = try session.request(opcode: Op.wfDelete, payload: w.build(), timeout: 20.0)
        try WireReader(reply.payload).end()
    }

    /// Unified watchface installer supporting BOTH:
    /// - Scheme 2 (`hot`): upload temp `.bin` -> CCN1 0x80 hot-install (+ optional select), zero reboot.
    /// - Scheme 1 (`reboot`): upload to `/data/app/watchface/market/<id>/resource.bin`
    ///   -> mark `watchface_list.json` `update_complete = 0` -> reboot.
    /// - `auto`: prefers `hot` when supported by band, automatically falls back to `reboot` if unsupported.
    public func install(
        localURL: URL,
        mode: WatchfaceInstallMode = .auto,
        overwrite: Bool = false,
        select: Bool = true,
        autoReboot: Bool = true,
        shouldCancel: () -> Bool = { false },
        onProgress: (FileProgress) -> Void = { _ in },
        onStatus: (String) -> Void = { _ in }
    ) throws -> WatchfaceInstallResult {
        let pkg = try WatchfacePackageParser.inspect(url: localURL)
        let canTryHot: Bool
        switch mode {
        case .hot:
            canTryHot = true
        case .reboot:
            canTryHot = false
        case .auto:
            canTryHot = session.negotiation?.supportsWatchfaceHotInstall == true
        }

        if canTryHot {
            let stagingPath = "\(Self.rootDir)/.chaos-wf-\(pkg.id).bin"
            onStatus("正在上传表盘 \(pkg.id) 到临时路径…")
            try files.upload(
                localURL: localURL,
                remotePath: stagingPath,
                overwrite: true,
                shouldCancel: shouldCancel,
                onProgress: onProgress
            )
            onStatus("正在通过热安装接口注册表盘…")
            do {
                let installedId = try hotInstall(remotePath: stagingPath, overwrite: overwrite, select: select)
                let label = pkg.name.isEmpty ? installedId : "\(pkg.name) (\(installedId))"
                let msg = select
                    ? "表盘热安装成功并已立即切换：\(label)"
                    : "表盘热安装成功（免重启）：\(label)"
                return WatchfaceInstallResult(
                    id: installedId,
                    name: pkg.name,
                    modeUsed: "hot",
                    selected: select,
                    rebooted: false,
                    message: msg
                )
            } catch let ChaosError.deviceStatus(code, _) where (code == 12 || code == 1) && mode == .auto {
                // Band does not support CCN1 0x80 (e.g. Chaos-Module or older ChaosConnect):
                // reuse the already-uploaded staging file to complete Scheme 1 without re-uploading!
                onStatus("手环端不支持热安装接口，自动回退到方案 1（落盘 + 重建索引）…")
                return try finishRebootInstallFromStaged(
                    stagingPath: stagingPath,
                    pkg: pkg,
                    overwrite: overwrite,
                    autoReboot: autoReboot,
                    onStatus: onStatus
                )
            } catch {
                try? files.remove(path: stagingPath, directory: false)
                throw error
            }
        }

        // Scheme 1 (reboot): direct disk install + index invalidation + optional reboot
        try ensureDirectory(Self.rootDir)
        try ensureDirectory(Self.marketDir)
        let wfDir = "\(Self.marketDir)/\(pkg.id)"
        try ensureDirectory(wfDir)
        let resPath = "\(wfDir)/resource.bin"

        if !overwrite, (try? files.stat(path: resPath)) != nil {
            throw ChaosError.deviceStatus(code: 4, opcode: Op.openWrite)
        }

        onStatus("正在上传表盘到 \(resPath)…")
        try files.upload(
            localURL: localURL,
            remotePath: resPath,
            overwrite: overwrite,
            shouldCancel: shouldCancel,
            onProgress: onProgress
        )

        return try finalizeRebootIndex(pkg: pkg, autoReboot: autoReboot, onStatus: onStatus)
    }

    public func remove(
        id: String,
        mode: WatchfaceInstallMode = .auto,
        autoReboot: Bool = true,
        onStatus: (String) -> Void = { _ in }
    ) throws -> WatchfaceInstallResult {
        try WatchfacePackageParser.validateWatchfaceID(id)
        let canTryHot: Bool
        switch mode {
        case .hot: canTryHot = true
        case .reboot: canTryHot = false
        case .auto: canTryHot = session.negotiation?.supportsWatchfaceHotInstall == true
        }

        if canTryHot {
            do {
                onStatus("正在热卸载表盘 \(id)…")
                try hotDelete(id: id)
                return WatchfaceInstallResult(
                    id: id,
                    name: "",
                    modeUsed: "hot",
                    selected: false,
                    rebooted: false,
                    message: "表盘已热卸载（免重启）：\(id)"
                )
            } catch let ChaosError.deviceStatus(code, _) where (code == 12 || code == 1) && mode == .auto {
                onStatus("手环端不支持热卸载接口，自动回退到方案 1（删除目录 + 重建索引）…")
            }
        }

        let wfDir = "\(Self.marketDir)/\(id)"
        guard (try? files.stat(path: wfDir)) != nil else {
            throw ChaosError.deviceStatus(code: 2, opcode: Op.stat)
        }
        onStatus("正在删除表盘目录 \(wfDir)…")
        try removeDirectoryRecursive(wfDir)
        onStatus("正在标记表盘索引重建…")
        try invalidateWatchfaceIndex(removeId: id)

        var rebooted = false
        if autoReboot {
            onStatus("正在重启手环以刷新表盘列表…")
            rebooted = triggerRebootBestEffort()
        }
        let msg = rebooted
            ? "已删除表盘 \(id) 并触发重启刷新"
            : "已删除表盘 \(id) 并标记索引重建，请手动重启手环生效"
        return WatchfaceInstallResult(
            id: id,
            name: "",
            modeUsed: "reboot",
            selected: false,
            rebooted: rebooted,
            message: msg
        )
    }

    // MARK: - Private helpers for Scheme 1 (reboot)

    private func finishRebootInstallFromStaged(
        stagingPath: String,
        pkg: WatchfacePackageInfo,
        overwrite: Bool,
        autoReboot: Bool,
        onStatus: (String) -> Void
    ) throws -> WatchfaceInstallResult {
        try ensureDirectory(Self.rootDir)
        try ensureDirectory(Self.marketDir)
        let wfDir = "\(Self.marketDir)/\(pkg.id)"
        try ensureDirectory(wfDir)
        let resPath = "\(wfDir)/resource.bin"

        if (try? files.stat(path: resPath)) != nil {
            if !overwrite {
                try? files.remove(path: stagingPath, directory: false)
                throw ChaosError.deviceStatus(code: 4, opcode: Op.openWrite)
            }
            try files.remove(path: resPath, directory: false)
        }
        do {
            try files.rename(from: stagingPath, to: resPath)
        } catch {
            try? files.remove(path: stagingPath, directory: false)
            throw error
        }
        return try finalizeRebootIndex(pkg: pkg, autoReboot: autoReboot, onStatus: onStatus)
    }

    private func finalizeRebootIndex(
        pkg: WatchfacePackageInfo,
        autoReboot: Bool,
        onStatus: (String) -> Void
    ) throws -> WatchfaceInstallResult {
        onStatus("正在标记 watchface_list.json 开机重载…")
        try invalidateWatchfaceIndex(removeId: nil)

        var rebooted = false
        if autoReboot {
            onStatus("正在重启手环以载入新表盘…")
            rebooted = triggerRebootBestEffort()
        }
        let label = pkg.name.isEmpty ? pkg.id : "\(pkg.name) (\(pkg.id))"
        let msg = rebooted
            ? "表盘已写入并触发重启载入：\(label)（重启完成后即可在手环表盘列表切换）"
            : "表盘已写入并标记重建索引：\(label)（请重启手环完成载入）"
        return WatchfaceInstallResult(
            id: pkg.id,
            name: pkg.name,
            modeUsed: "reboot",
            selected: false,
            rebooted: rebooted,
            message: msg
        )
    }

    private func ensureDirectory(_ path: String) throws {
        if let st = try? files.stat(path: path) {
            if st.directory { return }
            throw ChaosError.protocolError("路径已存在但不是目录：\(path)")
        }
        do {
            try files.mkdir(path: path)
        } catch let ChaosError.deviceStatus(code, _) where code == 4 {
            return
        }
    }

    private func removeDirectoryRecursive(_ path: String) throws {
        let entries = (try? files.listAll(path: path)) ?? []
        for e in entries {
            let child = "\(path)/\(e.name)"
            if e.directory {
                try removeDirectoryRecursive(child)
            } else {
                try files.remove(path: child, directory: false)
            }
        }
        try files.remove(path: path, directory: true)
    }

    private func invalidateWatchfaceIndex(removeId: String?) throws {
        let tmpRead = FileManager.default.temporaryDirectory.appendingPathComponent("chaos-wflist-in-\(UUID().uuidString).json")
        let tmpWrite = FileManager.default.temporaryDirectory.appendingPathComponent("chaos-wflist-out-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tmpRead)
            try? FileManager.default.removeItem(at: tmpWrite)
        }
        do {
            _ = try files.download(remotePath: Self.listJsonPath, localURL: tmpRead)
            let raw = try Data(contentsOf: tmpRead)
            let patched = try WatchfaceListEditor.markNeedsReload(jsonData: raw, removeId: removeId)
            try patched.write(to: tmpWrite)
            try files.upload(localURL: tmpWrite, remotePath: Self.listJsonPath, overwrite: true)
        } catch let ChaosError.deviceStatus(code, _) where code == 2 {
            // watchface_list.json does not exist yet -> firmware will scan everything on boot.
            return
        } catch {
            // Fallback if existing JSON was unreadable/corrupt: delete it so firmware rebuilds it cleanly.
            try? files.remove(path: Self.listJsonPath, directory: false)
        }
    }

    private func triggerRebootBestEffort() -> Bool {
        let term = ChaosTerminal(session: session)
        do {
            _ = try term.open(retryBusySeconds: 2.0)
            // Send reboot directly; band resets immediately so NSH won't return an end marker.
            try term.send(Data("\nreboot\n".utf8))
            Thread.sleep(forTimeInterval: 0.25)
            term.close(gracefulExit: false)
            return true
        } catch {
            return false
        }
    }
}
