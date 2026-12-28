import Foundation

public enum ChaosError: Error, LocalizedError, CustomStringConvertible {
    case protocolError(String)
    case deviceStatus(code: Int, opcode: UInt8)
    case bluetooth(String)
    case disconnected(String)
    case timeout(String)
    case cancelled

    public var description: String {
        switch self {
        case .protocolError(let msg): return msg
        case .deviceStatus(let code, _): return ChaosStatus.text(code)
        case .bluetooth(let msg): return msg
        case .disconnected(let msg): return msg
        case .timeout(let msg): return msg
        case .cancelled: return "操作已取消"
        }
    }

    public var errorDescription: String? { description }
}

public enum ChaosStatus {
    private static let labels: [String] = [
        "成功", "请求格式错误", "路径不存在", "没有权限", "目标已存在",
        "不是目录", "是目录", "空间不足", "设备忙或目录非空", "读写失败",
        "CRC 校验失败", "偏移顺序错误", "不支持", "超出大小限制", "等待手环授权",
    ]

    public static func text(_ code: Int) -> String {
        if code >= 0 && code < labels.count { return labels[code] }
        return "设备错误 \(code)"
    }
}

public enum Op {
    public static let hello: UInt8 = 1
    public static let list: UInt8 = 2
    public static let stat: UInt8 = 3
    public static let mkdir: UInt8 = 4
    public static let remove: UInt8 = 5
    public static let rmdir: UInt8 = 6
    public static let rename: UInt8 = 7
    public static let copy: UInt8 = 8
    public static let openRead: UInt8 = 0x10
    public static let read: UInt8 = 0x11
    public static let closeRead: UInt8 = 0x12
    public static let openWrite: UInt8 = 0x20
    public static let write: UInt8 = 0x21
    public static let commit: UInt8 = 0x22
    public static let abort: UInt8 = 0x23
    public static let ping: UInt8 = 0x30
    public static let echo: UInt8 = 0x31
    public static let setDev: UInt8 = 0x40
    public static let getDev: UInt8 = 0x41
    public static let getAccess: UInt8 = 0x42
    public static let disconnect: UInt8 = 0x43
    public static let nshOpen: UInt8 = 0x50
    public static let nshWrite: UInt8 = 0x51
    public static let nshRead: UInt8 = 0x52
    public static let nshClose: UInt8 = 0x53
    public static let settingsList: UInt8 = 0x70
    public static let settingsWrite: UInt8 = 0x71
    public static let settingsResult: UInt8 = 0x72
    public static let settingsApply: UInt8 = 0x73
    public static let wfInstall: UInt8 = 0x80
    public static let wfSelect: UInt8 = 0x81
    public static let wfDelete: UInt8 = 0x82
}

public enum MobilePermission {
    public static let read: UInt32 = 1
    public static let write: UInt32 = 2
    public static let manage: UInt32 = 4
    public static let developer: UInt32 = 8
    public static let control: UInt32 = 16
    public static let nsh: UInt32 = 32

    public static func required(op: UInt8, payload: Data) -> UInt32 {
        switch op {
        case Op.list, Op.stat, Op.openRead, Op.read:
            return read
        case Op.mkdir, Op.openWrite, Op.write, Op.commit:
            return write
        case Op.remove, Op.rmdir, Op.rename:
            return manage
        case Op.copy:
            return read | write
        case Op.nshOpen, Op.nshWrite, Op.nshRead, Op.nshClose:
            return nsh
        case Op.settingsList, Op.settingsWrite, Op.settingsResult, Op.settingsApply:
            return control
        case Op.wfInstall:
            if let flags = payload.last, (flags & 0x01) != 0 {
                return write | manage
            }
            return write
        case Op.wfSelect:
            return write
        case Op.wfDelete:
            return manage
        case Op.setDev:
            return payload.first == 1 ? developer : 0
        default:
            return 0
        }
    }

    public static func labels(mask: UInt32) -> String {
        let items: [(UInt32, String)] = [
            (read, "读取文件"),
            (write, "写入文件"),
            (manage, "删除和重命名"),
            (developer, "开发者模式"),
            (control, "设备控制"),
            (nsh, "NSH终端"),
        ]
        let names = items.filter { (mask & $0.0) != 0 }.map { $0.1 }
        return names.isEmpty ? "无文件或控制权限" : names.joined(separator: "、")
    }
}

public struct CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    public private(set) var value: UInt32 = 0
    private var state: UInt32 = 0xFFFFFFFF

    public init() {}

    public mutating func update(_ data: Data) {
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            var c = state
            for i in 0..<ptr.count {
                c = Self.table[Int((c ^ UInt32(ptr[i])) & 0xFF)] ^ (c >> 8)
            }
            state = c
            value = ~c
        }
    }

    public static func compute(_ parts: Data...) -> UInt32 {
        var crc = CRC32()
        for part in parts { crc.update(part) }
        return crc.value
    }
}

public final class WireWriter {
    private var data = Data()

    public init() {}

    @discardableResult
    public func u8(_ value: UInt8) -> WireWriter {
        data.append(value)
        return self
    }

    @discardableResult
    public func u16(_ value: UInt16) -> WireWriter {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        return self
    }

    @discardableResult
    public func u32(_ value: UInt32) -> WireWriter {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
        return self
    }

    @discardableResult
    public func bytes(_ value: Data) -> WireWriter {
        data.append(value)
        return self
    }

    @discardableResult
    public func path(_ value: String) throws -> WireWriter {
        let normalized = try Self.normalizePath(value)
        let raw = Data(normalized.utf8)
        guard raw.count >= 1 && raw.count <= 255 else {
            throw ChaosError.protocolError("路径不能超过 255 个 UTF-8 字节")
        }
        u16(UInt16(raw.count))
        bytes(raw)
        return self
    }

    public static func normalizePath(_ value: String) throws -> String {
        guard value.hasPrefix("/"),
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0x7F }) else {
            throw ChaosError.protocolError("路径必须是绝对路径且不含控制字符")
        }
        var stack: [Substring] = []
        for part in value.split(separator: "/", omittingEmptySubsequences: false) {
            switch part {
            case "", ".":
                continue
            case "..":
                guard !stack.isEmpty else {
                    throw ChaosError.protocolError("路径越界（超出根目录）")
                }
                stack.removeLast()
            default:
                stack.append(part)
            }
        }
        return "/" + stack.joined(separator: "/")
    }

    public func build() -> Data { data }
}

public struct WireReader {
    private let data: Data
    private var at: Int = 0

    public init(_ data: Data) {
        self.data = data
    }

    public var remaining: Int { data.count - at }

    public mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw ChaosError.protocolError("载荷截断") }
        let v = data[data.startIndex + at]
        at += 1
        return v
    }

    public mutating func u16() throws -> UInt16 {
        let lo = UInt16(try u8())
        let hi = UInt16(try u8())
        return lo | (hi << 8)
    }

    public mutating func u32() throws -> UInt32 {
        let b0 = UInt32(try u8())
        let b1 = UInt32(try u8())
        let b2 = UInt32(try u8())
        let b3 = UInt32(try u8())
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    public mutating func bytes(_ size: Int) throws -> Data {
        guard size >= 0 && size <= remaining else { throw ChaosError.protocolError("载荷截断") }
        let start = data.startIndex + at
        let slice = data.subdata(in: start..<(start + size))
        at += size
        return slice
    }

    public mutating func text(_ size: Int) throws -> String {
        let raw = try bytes(size)
        guard let str = String(bytes: raw, encoding: .utf8) else {
            throw ChaosError.protocolError("文件名 UTF-8 无效")
        }
        return str
    }

    public func end() throws {
        guard remaining == 0 else { throw ChaosError.protocolError("载荷有多余数据") }
    }
}

public enum CcnCodec {
    public static let headerSize = 16
    public static let maxChunk = 2048
    public static let maxPayload = 2304
    public static let maxFrame = headerSize + maxPayload
    public static let maxWire = maxFrame + 96

    public static let flagRequest: UInt8 = 0
    public static let flagResponse: UInt8 = 1
    public static let flagEvent: UInt8 = 2

    public static let helloVector = "43434e310100010034120000d0f4a6ad"
    public static let packetVector = "080010b4a4d09101b201264a240a100a0c4368616f73436f6e6e6563741200121043434e310100010034120000d0f4a6ad"

    public struct Frame: Equatable {
        public let flags: UInt8
        public let opcode: UInt8
        public let status: UInt8
        public let requestId: UInt16
        public let payload: Data

        public init(flags: UInt8, opcode: UInt8, status: UInt8 = 0, requestId: UInt16, payload: Data = Data()) {
            self.flags = flags
            self.opcode = opcode
            self.status = status
            self.requestId = requestId
            self.payload = payload
        }
    }

    public static func encode(_ frame: Frame) throws -> Data {
        guard frame.flags <= 2 else { throw ChaosError.protocolError("无效帧标志") }
        guard frame.payload.count <= maxPayload else { throw ChaosError.protocolError("载荷超过上限") }
        let head = WireWriter()
        head.bytes(Data([67, 67, 78, 49])) // "CCN1"
            .u8(1)
            .u8(frame.flags)
            .u8(frame.opcode)
            .u8(frame.status)
            .u16(frame.requestId)
            .u16(UInt16(frame.payload.count))
        let prefix12 = head.build()
        let crc = CRC32.compute(prefix12, frame.payload)
        let full = WireWriter()
        full.bytes(prefix12).u32(crc).bytes(frame.payload)
        return full.build()
    }

    public static func decode(_ bytes: Data) throws -> Frame {
        guard bytes.count >= headerSize && bytes.count <= maxFrame else {
            throw ChaosError.protocolError("帧长度无效")
        }
        var r = WireReader(bytes)
        let magic = try r.bytes(4)
        let version = try r.u8()
        guard magic == Data([67, 67, 78, 49]) && version == 1 else {
            throw ChaosError.protocolError("不是 CCN1 v1")
        }
        let flags = try r.u8()
        let opcode = try r.u8()
        let status = try r.u8()
        let reqId = try r.u16()
        let length = Int(try r.u16())
        let expectedCrc = try r.u32()
        guard flags <= 2 && length == r.remaining else {
            throw ChaosError.protocolError("标志或载荷长度无效")
        }
        let payload = try r.bytes(length)
        let prefix12 = bytes.subdata(in: bytes.startIndex..<(bytes.startIndex + 12))
        let actualCrc = CRC32.compute(prefix12, payload)
        guard actualCrc == expectedCrc else {
            throw ChaosError.protocolError("CRC32 校验失败")
        }
        return Frame(flags: flags, opcode: opcode, status: status, requestId: reqId, payload: payload)
    }

    public static func selfCheck() -> Bool {
        guard let hello = try? encode(Frame(flags: flagRequest, opcode: Op.hello, status: 0, requestId: 0x1234)),
              let wrapped = try? WearEnvelope.wrap(frame: hello, packetId: 0x12341234) else {
            return false
        }
        return hello.hexString == helloVector && wrapped.hexString == packetVector
    }
}

public enum WearEnvelope {
    public static let packageName = "ChaosConnect"

    public struct Unwrapped {
        public let packetId: UInt32
        public let frame: CcnCodec.Frame
    }

    private static func appendVarint(_ out: inout Data, _ value: UInt32) {
        var v = value
        while true {
            if v < 0x80 {
                out.append(UInt8(v))
                break
            }
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
    }

    private static func fieldBytes(_ fieldNumber: UInt32, _ content: Data) -> Data {
        var out = Data()
        appendVarint(&out, (fieldNumber << 3) | 2)
        appendVarint(&out, UInt32(content.count))
        out.append(content)
        return out
    }

    private static func fieldVarint(_ fieldNumber: UInt32, _ value: UInt32) -> Data {
        var out = Data()
        appendVarint(&out, fieldNumber << 3)
        appendVarint(&out, value)
        return out
    }

    private static func readVarint(_ r: inout WireReader) throws -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<5 {
            let b = try r.u8()
            if i == 4 && (b & 0xF0) != 0 {
                throw ChaosError.protocolError("protobuf varint 溢出")
            }
            value |= UInt32(b & 0x7F) << (i * 7)
            if (b & 0x80) == 0 { return value }
        }
        throw ChaosError.protocolError("protobuf varint 未结束")
    }

    private static func fields(_ data: Data) throws -> [(field: UInt32, wire: UInt32, value: UInt32, bytes: Data)] {
        var r = WireReader(data)
        var result: [(UInt32, UInt32, UInt32, Data)] = []
        while r.remaining > 0 {
            let tag = try readVarint(&r)
            let field = tag >> 3
            let wire = tag & 7
            guard field > 0 else { throw ChaosError.protocolError("protobuf 字段号无效") }
            switch wire {
            case 0:
                result.append((field, 0, try readVarint(&r), Data()))
            case 2:
                let len = Int(try readVarint(&r))
                result.append((field, 2, 0, try r.bytes(len)))
            default:
                throw ChaosError.protocolError("不支持的 protobuf wire 类型")
            }
        }
        return result
    }

    public static func wrap(frame: Data, packetId: UInt32) throws -> Data {
        guard frame.count <= CcnCodec.maxFrame else {
            throw ChaosError.protocolError("CCN1 帧超长")
        }
        let appId = fieldBytes(1, Data(packageName.utf8)) + fieldBytes(2, Data())
        let messageContent = fieldBytes(1, appId) + fieldBytes(2, frame)
        let thirdParty = fieldBytes(9, messageContent)
        let packet = fieldVarint(1, 0) + fieldVarint(2, packetId) + fieldBytes(22, thirdParty)
        guard packet.count <= CcnCodec.maxWire else {
            throw ChaosError.protocolError("WearPacket 超长")
        }
        return packet
    }

    public static func unwrap(_ bytes: Data) throws -> Unwrapped {
        guard bytes.count >= 1 && bytes.count <= CcnCodec.maxWire else {
            throw ChaosError.protocolError("WearPacket 长度无效")
        }
        let top = try fields(bytes)
        let typeFields = top.filter { $0.field == 1 && $0.wire == 0 }
        let idFields = top.filter { $0.field == 2 && $0.wire == 0 }
        let thirdPartyFields = top.filter { $0.field == 22 && $0.wire == 2 }
        guard typeFields.count == 1, typeFields[0].value == 0,
              idFields.count == 1, thirdPartyFields.count == 1 else {
            throw ChaosError.protocolError("不是 ChaosConnect WearPacket")
        }

        let tp = try fields(thirdPartyFields[0].bytes)
        let contentFields = tp.filter { $0.field == 9 && $0.wire == 2 }
        guard contentFields.count == 1 else {
            throw ChaosError.protocolError("缺少 message_content")
        }

        let mc = try fields(contentFields[0].bytes)
        let appFields = mc.filter { $0.field == 1 && $0.wire == 2 }
        let payloadFields = mc.filter { $0.field == 2 && $0.wire == 2 }
        guard appFields.count == 1, payloadFields.count == 1 else {
            throw ChaosError.protocolError("message_content 缺少字段")
        }

        let app = try fields(appFields[0].bytes)
        let nameFields = app.filter { $0.field == 1 && $0.wire == 2 }
        guard nameFields.count == 1,
              String(bytes: nameFields[0].bytes, encoding: .utf8) == packageName else {
            throw ChaosError.protocolError("应用包名不是 ChaosConnect")
        }

        return Unwrapped(packetId: idFields[0].value, frame: try CcnCodec.decode(payloadFields[0].bytes))
    }
}

public extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

public struct Negotiation: Codable, Equatable, Sendable {
    public let chunk: Int
    public let capabilities: UInt8
    public let maximumPath: Int
    public let window: Int

    public var supportsWatchfaceHotInstall: Bool {
        (capabilities & 0x40) != 0
    }
}

public struct DevicePermission: Codable, Equatable, Sendable {
    public let connected: Bool
    public let developer: Bool
    public let policy: Int
    public let authorization: Int
    public let token: UInt32

    public var waiting: Bool { authorization == 1 }

    public static func decode(_ bytes: Data) throws -> DevicePermission {
        var r = WireReader(bytes)
        let connected = try r.u8()
        let developer = try r.u8()
        let policy = try r.u8()
        let auth = try r.u8()
        let token = try r.u32()
        try r.end()
        guard connected <= 1 && developer <= 1 && policy <= 2 && auth <= 4 else {
            throw ChaosError.protocolError("权限状态无效")
        }
        guard auth != 1 || token != 0 else {
            throw ChaosError.protocolError("等待授权却没有 token")
        }
        return DevicePermission(
            connected: connected == 1,
            developer: developer == 1,
            policy: Int(policy),
            authorization: Int(auth),
            token: token
        )
    }
}

public struct AndroidAccess: Codable, Equatable, Sendable {
    public let android: Bool
    public let connectionPolicy: Int
    public let authorization: Int
    public let permissions: UInt32
    public let token: UInt32
    public let granted: Bool

    public var waiting: Bool { authorization == 1 }
    public func allows(_ mask: UInt32) -> Bool {
        granted && (permissions & mask) == mask
    }

    public static func decode(_ bytes: Data) throws -> AndroidAccess {
        var r = WireReader(bytes)
        let version = try r.u8()
        let kind = try r.u8()
        let policy = try r.u8()
        let auth = try r.u8()
        let mask = try r.u32()
        let token = try r.u32()
        let granted = try r.u8()
        let res0 = try r.u8()
        let res1 = try r.u8()
        let res2 = try r.u8()
        try r.end()
        guard version == 1 && kind <= 1 && policy <= 2 && auth <= 4 &&
              (mask & ~UInt32(0x3F)) == 0 && granted <= 1 &&
              res0 == 0 && res1 == 0 && res2 == 0 else {
            throw ChaosError.protocolError("Android授权状态无效")
        }
        guard auth != 1 || token != 0 else {
            throw ChaosError.protocolError("连接授权缺少 token")
        }
        guard granted == 0 || (auth == 2 && policy != 1) else {
            throw ChaosError.protocolError("授权状态相互矛盾")
        }
        return AndroidAccess(
            android: kind == 1,
            connectionPolicy: Int(policy),
            authorization: Int(auth),
            permissions: mask,
            token: token,
            granted: granted == 1
        )
    }
}

public struct RemoteEntry: Codable, Equatable, Sendable {
    public let name: String
    public let directory: Bool
    public let size: UInt32
    public let modifiedAt: UInt32
}

public struct DirectoryPage: Codable, Equatable {
    public let total: Int
    public let offset: Int
    public let entries: [RemoteEntry]
    public var hasMore: Bool { offset + entries.count < total }
}

public struct RemoteStat: Codable, Equatable, Sendable {
    public let directory: Bool
    public let size: UInt32
    public let modifiedAt: UInt32
}

public struct TerminalPacket: Equatable {
    public let lease: UInt32
    public let state: Int
    public let error: Int32
    public let bytes: Data

    public static func decode(_ payload: Data, expected: UInt32? = nil) throws -> TerminalPacket {
        var r = WireReader(payload)
        let lease = try r.u32()
        let state = Int(try r.u8())
        let error = Int32(bitPattern: try r.u32())
        let bytes = try r.bytes(r.remaining)
        guard lease != 0 && (0...5).contains(state) && (expected == nil || lease == expected) else {
            throw ChaosError.protocolError("NSH会话状态无效")
        }
        return TerminalPacket(lease: lease, state: state, error: error, bytes: bytes)
    }
}
