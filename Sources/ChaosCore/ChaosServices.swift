import Foundation

public struct FileProgress: Codable, Equatable {
    public let completed: UInt64
    public let total: UInt64
}

public final class ChaosFiles {
    public static let maxUploadBytes: UInt64 = 32 * 1024 * 1024

    private let session: ChaosSession
    private let opLock = NSLock()

    public init(session: ChaosSession) {
        self.session = session
    }

    private func requireNegotiation() throws -> Negotiation {
        guard let neg = session.negotiation else {
            throw ChaosError.protocolError("请先完成 HELLO 握手")
        }
        return neg
    }

    private func encodePath(_ value: String) throws -> Data {
        let neg = try requireNegotiation()
        let w = WireWriter()
        try w.path(value)
        let bytes = w.build()
        guard bytes.count - 2 <= neg.maximumPath else {
            throw ChaosError.protocolError("路径超过设备协商上限 (\(neg.maximumPath) 字节)")
        }
        return bytes
    }

    private func empty(opcode: UInt8, payload: Data) throws {
        let reply = try session.request(opcode: opcode, payload: payload)
        let r = WireReader(reply.payload)
        try r.end()
    }

    public func list(path: String, offset: Int = 0, limit: Int = 16) throws -> DirectoryPage {
        opLock.lock()
        defer { opLock.unlock() }
        guard (0...65535).contains(offset) && (1...16).contains(limit) else {
            throw ChaosError.protocolError("目录分页参数越界")
        }
        let req = WireWriter()
        req.bytes(try encodePath(path)).u32(UInt32(offset)).u8(UInt8(limit))
        let reply = try session.request(opcode: Op.list, payload: req.build())
        var r = WireReader(reply.payload)
        let total = Int(try r.u16())
        let actual = Int(try r.u16())
        let count = Int(try r.u16())
        guard actual == offset && count <= limit && (count > 0 || offset >= total) else {
            throw ChaosError.protocolError("目录分页参数无效")
        }
        var entries: [RemoteEntry] = []
        entries.reserveCapacity(count)
        for _ in 0..<count {
            let nameLen = Int(try r.u8())
            let name = try r.text(nameLen)
            let dir = try r.u8()
            let size = try r.u32()
            let mtime = try r.u32()
            guard !name.isEmpty && name != "." && name != ".." &&
                  !name.unicodeScalars.contains(where: { $0 == "/" || $0.value < 32 }) &&
                  dir <= 1 else {
                throw ChaosError.protocolError("目录条目无效")
            }
            entries.append(RemoteEntry(name: name, directory: dir == 1, size: size, modifiedAt: mtime))
        }
        try r.end()
        return DirectoryPage(total: total, offset: actual, entries: entries)
    }

    public func listAll(path: String) throws -> [RemoteEntry] {
        var all: [RemoteEntry] = []
        var offset = 0
        while true {
            let page = try list(path: path, offset: offset, limit: 16)
            all.append(contentsOf: page.entries)
            if !page.hasMore || page.entries.isEmpty { break }
            offset += page.entries.count
        }
        return all
    }

    public func stat(path: String) throws -> RemoteStat {
        opLock.lock()
        defer { opLock.unlock() }
        let reply = try session.request(opcode: Op.stat, payload: try encodePath(path))
        var r = WireReader(reply.payload)
        let kind = try r.u8()
        let size = try r.u32()
        let mtime = try r.u32()
        try r.end()
        guard kind <= 1 else { throw ChaosError.protocolError("文件类型无效") }
        return RemoteStat(directory: kind == 1, size: size, modifiedAt: mtime)
    }

    public func mkdir(path: String) throws {
        opLock.lock()
        defer { opLock.unlock() }
        try empty(opcode: Op.mkdir, payload: try encodePath(path))
    }

    public func remove(path: String, directory: Bool = false) throws {
        opLock.lock()
        defer { opLock.unlock() }
        try empty(opcode: directory ? Op.rmdir : Op.remove, payload: try encodePath(path))
    }

    public func rename(from: String, to: String) throws {
        opLock.lock()
        defer { opLock.unlock() }
        let payload = try encodePath(from) + encodePath(to)
        try empty(opcode: Op.rename, payload: payload)
    }

    public func copy(from: String, to: String, overwrite: Bool = false) throws {
        opLock.lock()
        defer { opLock.unlock() }
        var payload = try encodePath(from) + encodePath(to)
        payload.append(overwrite ? 1 : 0)
        try empty(opcode: Op.copy, payload: payload)
    }

    private struct WriteAck {
        let pending: PendingRequest
        let offset: UInt32
        let crc: UInt32
    }

    public func upload(
        localURL: URL,
        remotePath: String,
        overwrite: Bool = false,
        shouldCancel: () -> Bool = { false },
        onProgress: (FileProgress) -> Void = { _ in }
    ) throws {
        opLock.lock()
        defer { opLock.unlock() }

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize <= Self.maxUploadBytes else {
            throw ChaosError.protocolError("文件超过 32 MiB 上传上限")
        }

        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }

        let neg = try requireNegotiation()
        let openPayload = WireWriter()
        openPayload.bytes(try encodePath(remotePath)).u32(UInt32(fileSize)).u8(overwrite ? 1 : 0)

        var opened = false
        var queue: [WriteAck] = []
        var crc = CRC32()

        func acknowledgeFirst() throws {
            let ack = queue.removeFirst()
            let reply = try ack.pending.wait(timeout: 20.0)
            var r = WireReader(reply.payload)
            let written = try r.u32()
            let checksum = try r.u32()
            try r.end()
            guard written == ack.offset && checksum == ack.crc else {
                throw ChaosError.protocolError("WRITE 回执偏移或 CRC32 不匹配")
            }
            onProgress(FileProgress(completed: UInt64(written), total: fileSize))
        }

        do {
            try empty(opcode: Op.openWrite, payload: openPayload.build())
            opened = true
            onProgress(FileProgress(completed: 0, total: fileSize))

            var offset: UInt64 = 0
            while offset < fileSize {
                if shouldCancel() { throw ChaosError.cancelled }
                let length = Int(min(UInt64(neg.chunk), fileSize - offset))
                let chunkData = try handle.read(upToCount: length) ?? Data()
                guard chunkData.count == length else {
                    throw ChaosError.protocolError("本地文件在声明大小之前结束")
                }
                crc.update(chunkData)
                let w = WireWriter()
                w.u32(UInt32(offset)).bytes(chunkData)
                let pending = try session.submit(opcode: Op.write, payload: w.build())
                offset += UInt64(length)
                queue.append(WriteAck(pending: pending, offset: UInt32(offset), crc: crc.value))
                if queue.count >= neg.window {
                    try acknowledgeFirst()
                }
            }
            while !queue.isEmpty {
                if shouldCancel() { throw ChaosError.cancelled }
                try acknowledgeFirst()
            }

            let commitPayload = WireWriter()
            commitPayload.u32(crc.value)
            try empty(opcode: Op.commit, payload: commitPayload.build())
            opened = false
            onProgress(FileProgress(completed: fileSize, total: fileSize))
        } catch {
            if opened {
                _ = try? session.request(opcode: Op.abort, timeout: 2.0)
            }
            throw error
        }
    }

    private struct ReadBlock {
        let pending: PendingRequest
        let offset: UInt32
        let length: Int
    }

    @discardableResult
    public func download(
        remotePath: String,
        localURL: URL,
        shouldCancel: () -> Bool = { false },
        onProgress: (FileProgress) -> Void = { _ in }
    ) throws -> UInt64 {
        opLock.lock()
        defer { opLock.unlock() }

        let neg = try requireNegotiation()
        let openReply = try session.request(opcode: Op.openRead, payload: try encodePath(remotePath))
        var r = WireReader(openReply.payload)
        let size = UInt64(try r.u32())
        try r.end()

        let tempURL = localURL.deletingLastPathComponent().appendingPathComponent(".\(localURL.lastPathComponent).chaos-part")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)

        var opened = true
        var queue: [ReadBlock] = []
        var completed: UInt64 = 0

        func consumeFirst() throws {
            let block = queue.removeFirst()
            let reply = try block.pending.wait(timeout: 20.0)
            guard UInt64(block.offset) == completed && reply.payload.count == block.length else {
                throw ChaosError.protocolError("READ 数据截断或顺序错误")
            }
            try handle.write(contentsOf: reply.payload)
            completed += UInt64(reply.payload.count)
            onProgress(FileProgress(completed: completed, total: size))
        }

        do {
            onProgress(FileProgress(completed: 0, total: size))
            var scheduled: UInt64 = 0
            while scheduled < size {
                if shouldCancel() { throw ChaosError.cancelled }
                let length = Int(min(UInt64(neg.chunk), size - scheduled))
                let w = WireWriter()
                w.u32(UInt32(scheduled)).u16(UInt16(length))
                let pending = try session.submit(opcode: Op.read, payload: w.build())
                queue.append(ReadBlock(pending: pending, offset: UInt32(scheduled), length: length))
                scheduled += UInt64(length)
                if queue.count >= neg.window {
                    try consumeFirst()
                }
            }
            while !queue.isEmpty {
                if shouldCancel() { throw ChaosError.cancelled }
                try consumeFirst()
            }
            try handle.close()
            try empty(opcode: Op.closeRead, payload: Data())
            opened = false
            if FileManager.default.fileExists(atPath: localURL.path) {
                try FileManager.default.removeItem(at: localURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: localURL)
            onProgress(FileProgress(completed: size, total: size))
            return size
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: tempURL)
            if opened {
                _ = try? session.request(opcode: Op.closeRead, timeout: 2.0)
            }
            throw error
        }
    }
}

public final class ChaosTerminal {
    private let session: ChaosSession
    private let lock = NSLock()
    private var lease: UInt32 = 0

    public init(session: ChaosSession) {
        self.session = session
    }

    public func open(retryBusySeconds: TimeInterval = 2.5) throws -> TerminalPacket {
        guard let neg = session.negotiation, (neg.capabilities & 0x10) == 0x10 else {
            throw ChaosError.protocolError("手环尚未支持远程 NSH 终端，请更新模块")
        }
        let deadline = Date().addingTimeInterval(retryBusySeconds)
        while true {
            do {
                let reply = try session.request(opcode: Op.nshOpen)
                let pkt = try TerminalPacket.decode(reply.payload)
                lock.lock()
                lease = pkt.lease
                lock.unlock()
                return pkt
            } catch let ChaosError.deviceStatus(code, _) where code == 8 {
                if Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.4)
                    continue
                }
                throw ChaosError.protocolError("手环远程 NSH 正处于回收/占用状态（BUSY）。如果持续无法打开，通常是上一次 NSH 子进程未退出，请重启手环或重载 Chaos 模块后再试。")
            }
        }
    }

    public func read() throws -> TerminalPacket {
        lock.lock()
        let token = lease
        lock.unlock()
        guard token != 0 else { throw ChaosError.protocolError("NSH 尚未启动") }
        let chunk = UInt16(session.negotiation?.chunk ?? 256)
        let w = WireWriter()
        w.u32(token).u16(chunk)
        let reply = try session.request(opcode: Op.nshRead, payload: w.build())
        return try TerminalPacket.decode(reply.payload, expected: token)
    }

    public func send(_ raw: Data) throws {
        lock.lock()
        let token = lease
        lock.unlock()
        guard token != 0 else { throw ChaosError.protocolError("NSH 尚未启动") }
        let filtered = Data(raw.filter { $0 != 0 && $0 != 4 })
        guard !filtered.isEmpty else { return }
        let limit = max(1, (session.negotiation?.chunk ?? 256) - 4)
        var offset = 0
        while offset < filtered.count {
            let len = min(limit, filtered.count - offset)
            let piece = filtered.subdata(in: offset..<(offset + len))
            let w = WireWriter()
            w.u32(token).bytes(piece)
            let reply = try session.request(opcode: Op.nshWrite, payload: w.build())
            try WireReader(reply.payload).end()
            offset += len
        }
    }

    public func close(gracefulExit: Bool = true) {
        lock.lock()
        let token = lease
        lock.unlock()
        guard token != 0 else { return }

        if gracefulExit {
            // Ask NSH to exit cleanly first so Chaos-Module's connect_nsh doesn't stall in State::Stopping.
            let exitSeq = Data("\nexit\n".utf8)
            let wExit = WireWriter()
            wExit.u32(token).bytes(exitSeq)
            _ = try? session.request(opcode: Op.nshWrite, payload: wExit.build(), timeout: 1.5)
            Thread.sleep(forTimeInterval: 0.25)
        }

        lock.lock()
        let finalToken = lease
        lease = 0
        lock.unlock()
        guard finalToken != 0 else { return }
        let w = WireWriter()
        w.u32(finalToken)
        _ = try? session.request(opcode: Op.nshClose, payload: w.build(), timeout: 3.0)
    }
}
