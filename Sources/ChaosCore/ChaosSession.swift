import Foundation

public enum SessionPhase: String, Codable, Sendable {
    case disconnected = "DISCONNECTED"
    case handshaking = "HANDSHAKING"
    case awaitingApproval = "AWAITING_APPROVAL"
    case connected = "CONNECTED"
}

public struct SessionSnapshot: Codable, Equatable, Sendable {
    public let phase: SessionPhase
    public let deviceName: String
    public let deviceAddress: String
    public let negotiation: Negotiation?
    public let permission: DevicePermission?
    public let access: AndroidAccess?
    public let message: String
    public let rejectedPackets: UInt64

    public init(
        phase: SessionPhase,
        deviceName: String,
        deviceAddress: String,
        negotiation: Negotiation?,
        permission: DevicePermission?,
        access: AndroidAccess?,
        message: String,
        rejectedPackets: UInt64
    ) {
        self.phase = phase
        self.deviceName = deviceName
        self.deviceAddress = deviceAddress
        self.negotiation = negotiation
        self.permission = permission
        self.access = access
        self.message = message
        self.rejectedPackets = rejectedPackets
    }
}

public final class PendingRequest {
    fileprivate let opcode: UInt8
    private let sem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: Result<CcnCodec.Frame, Error>?

    fileprivate init(opcode: UInt8) {
        self.opcode = opcode
    }

    fileprivate func complete(_ res: Result<CcnCodec.Frame, Error>) {
        lock.lock()
        let already = result != nil
        if !already { result = res }
        lock.unlock()
        if !already { sem.signal() }
    }

    public func wait(timeout: TimeInterval) throws -> CcnCodec.Frame {
        let waitRes = sem.wait(timeout: .now() + timeout)
        if waitRes == .timedOut {
            complete(.failure(ChaosError.timeout("请求超时")))
            throw ChaosError.timeout("请求超时")
        }
        lock.lock()
        let res = result
        lock.unlock()
        switch res {
        case .success(let frame):
            if frame.status != 0 {
                throw ChaosError.deviceStatus(code: Int(frame.status), opcode: frame.opcode)
            }
            return frame
        case .failure(let err):
            throw err
        case .none:
            throw ChaosError.timeout("请求未返回")
        }
    }
}

public final class ChaosSession: @unchecked Sendable {
    public let transport: ChaosTransport
    public let deviceName: String
    public let deviceAddress: String
    public var onStateChanged: ((SessionSnapshot) -> Void)?

    private let prefix: UInt16
    private let lock = NSLock()
    private let sendLock = NSLock()
    private let requestTimeout: TimeInterval
    private var slots = DispatchSemaphore(value: 8)
    private var nextId: UInt16 = 1
    private var nextPollingId: UInt16 = 65528
    private var pending: [UInt16: PendingRequest] = [:]
    private var started = false
    private var closed = false
    private var heartbeatQueue: DispatchQueue?
    private var heartbeatCancelled = false

    private var phase: SessionPhase = .disconnected
    private var negotiationValue: Negotiation?
    private var permissionValue: DevicePermission?
    private var accessValue: AndroidAccess?
    private var statusMessage: String = "未连接"
    private var rejectedPackets: UInt64 = 0

    public init(
        transport: ChaosTransport,
        deviceName: String = "",
        deviceAddress: String = "",
        prefix: UInt16 = UInt16.random(in: 1...65535),
        requestTimeout: TimeInterval = 15.0
    ) {
        self.transport = transport
        self.deviceName = deviceName
        self.deviceAddress = deviceAddress
        self.prefix = prefix
        self.requestTimeout = requestTimeout
    }

    public var snapshot: SessionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return makeSnapshotLocked()
    }

    public var negotiation: Negotiation? {
        lock.lock()
        defer { lock.unlock() }
        return negotiationValue
    }

    private func makeSnapshotLocked() -> SessionSnapshot {
        SessionSnapshot(
            phase: phase,
            deviceName: deviceName,
            deviceAddress: deviceAddress,
            negotiation: negotiationValue,
            permission: permissionValue,
            access: accessValue,
            message: statusMessage,
            rejectedPackets: rejectedPackets
        )
    }

    private func notifyState() {
        let snap = snapshot
        onStateChanged?(snap)
    }

    public func connect() throws -> Negotiation {
        lock.lock()
        guard !started && !closed else {
            lock.unlock()
            throw ChaosError.protocolError("会话已启动或已关闭")
        }
        started = true
        phase = .handshaking
        statusMessage = "正在协商 CCN1"
        lock.unlock()
        notifyState()

        transport.onPacket = { [weak self] data in
            self?.handleIncomingPacket(data)
        }
        transport.onClosed = { [weak self] reason in
            self?.close(reason: reason, sendDisconnect: false, dropACL: false)
        }

        do {
            let helloReply = try request(opcode: Op.hello, payload: Data("CCA1".utf8))
            var r = WireReader(helloReply.payload)
            let version = try r.u8()
            let chunk = Int(try r.u16())
            let flags = try r.u8()
            let dev = try r.u8()
            let maxPath = Int(try r.u16())
            let window = Int(try r.u32())
            try r.end()

            guard version == 1 && (1...2048).contains(chunk) && dev <= 1 &&
                  (1...255).contains(maxPath) && (1...8).contains(window) else {
                throw ChaosError.protocolError("HELLO 协商参数无效")
            }
            guard (flags & 12) == 12 else {
                throw ChaosError.protocolError("模块未提供连接授权能力，请更新 Chaos 模块")
            }
            let neg = Negotiation(chunk: chunk, capabilities: flags, maximumPath: maxPath, window: window)

            lock.lock()
            negotiationValue = neg
            slots = DispatchSemaphore(value: neg.window)
            lock.unlock()

            let presence = try ping(timeout: 10.0)
            guard presence.connected else {
                throw ChaosError.protocolError("设备没有建立 CCN1 会话")
            }

            startHeartbeat()
            return neg
        } catch {
            close(reason: "CCN1 协商失败: \(error.localizedDescription)", sendDisconnect: false, dropACL: false)
            throw error
        }
    }

    private func startHeartbeat() {
        let q = DispatchQueue(label: "chaos.session.heartbeat", qos: .utility)
        lock.lock()
        heartbeatQueue = q
        heartbeatCancelled = false
        lock.unlock()

        q.async { [weak self] in
            while let self = self {
                self.lock.lock()
                let stop = self.closed || self.heartbeatCancelled
                let waiting = (self.permissionValue?.waiting == true) || (self.accessValue?.waiting == true)
                self.lock.unlock()
                if stop { break }

                Thread.sleep(forTimeInterval: waiting ? 1.0 : 3.0)

                self.lock.lock()
                let stop2 = self.closed || self.heartbeatCancelled
                self.lock.unlock()
                if stop2 { break }

                do {
                    _ = try self.ping(timeout: 10.0)
                } catch {
                    self.close(reason: "心跳失败，CCN1 会话已断开", sendDisconnect: false, dropACL: false)
                    break
                }
            }
        }
    }

    @discardableResult
    public func ping(timeout: TimeInterval = 10.0) throws -> DevicePermission {
        let pingFrame = try request(opcode: Op.ping, timeout: timeout)
        let presence = try DevicePermission.decode(pingFrame.payload)
        let accessFrame = try request(opcode: Op.getAccess, timeout: timeout)
        let access = try AndroidAccess.decode(accessFrame.payload)

        lock.lock()
        let prevPhase = phase
        let prevMessage = statusMessage
        let prevMask = accessValue?.permissions
        permissionValue = presence
        accessValue = access
        if access.granted {
            phase = .connected
            statusMessage = "已连接（权限：\(MobilePermission.labels(mask: access.permissions))）"
        } else if access.waiting {
            phase = .awaitingApproval
            statusMessage = "请在手环屏幕上点「允许」确认本次连接"
        } else {
            phase = .disconnected
            switch access.authorization {
            case 3: statusMessage = "手环拒绝了本次连接"
            case 4: statusMessage = "等待手环确认超时"
            default: statusMessage = access.connectionPolicy == 1 ? "手环已禁用连接策略" : "未获得手环连接授权"
            }
        }
        let changed = (phase != prevPhase) || (statusMessage != prevMessage) || (access.permissions != prevMask)
        let shouldClose = !access.granted && !access.waiting
        let closeMsg = statusMessage
        lock.unlock()
        if changed {
            notifyState()
        }

        if shouldClose {
            close(reason: closeMsg, sendDisconnect: false, dropACL: false)
        }
        return presence
    }

    public func waitUntilAuthorized(timeout: TimeInterval = 65.0) throws -> SessionSnapshot {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let snap = snapshot
            switch snap.phase {
            case .connected:
                return snap
            case .disconnected:
                throw ChaosError.disconnected(snap.message)
            case .handshaking, .awaitingApproval:
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        throw ChaosError.timeout("等待手环授权超时")
    }

    public func submit(opcode: UInt8, payload: Data = Data(), timeout: TimeInterval? = nil) throws -> PendingRequest {
        let effectiveTimeout = timeout ?? requestTimeout
        guard slots.wait(timeout: .now() + effectiveTimeout) == .success else {
            throw ChaosError.timeout("等待并发窗口超时")
        }

        let req = PendingRequest(opcode: opcode)
        let reqId: UInt16
        let wirePacket: Data

        sendLock.lock()
        do {
            lock.lock()
            guard !closed && started else {
                lock.unlock()
                sendLock.unlock()
                slots.signal()
                throw ChaosError.disconnected("CCN1 尚未连接或已断开")
            }

            let isPolling = (opcode == Op.echo || opcode == Op.ping || opcode == Op.getAccess || opcode == Op.settingsResult)
            if !isPolling && nextId >= 65528 {
                lock.unlock()
                sendLock.unlock()
                slots.signal()
                throw ChaosError.protocolError("请求编号已用尽，请重新建立会话")
            }

            let isControl = (opcode == Op.hello || opcode == Op.ping || opcode == Op.getAccess || opcode == Op.disconnect)
            if phase != .connected && !isControl {
                let msg = phase == .awaitingApproval ? "请先在手环确认本次连接" : "尚未完成握手"
                lock.unlock()
                sendLock.unlock()
                slots.signal()
                throw ChaosError.protocolError(msg)
            }

            if let access = accessValue, !isControl {
                let needed = MobilePermission.required(op: opcode, payload: payload)
                if needed != 0 && !access.allows(needed) {
                    lock.unlock()
                    sendLock.unlock()
                    slots.signal()
                    throw ChaosError.protocolError("手环未授予「\(MobilePermission.labels(mask: needed))」权限")
                }
            }

            if isPolling {
                reqId = nextPollingId
                nextPollingId = nextPollingId == 65535 ? 65528 : (nextPollingId + 1)
            } else {
                reqId = nextId
                nextId += 1
            }

            pending[reqId] = req
            lock.unlock()

            let frame = try CcnCodec.encode(
                CcnCodec.Frame(flags: CcnCodec.flagRequest, opcode: opcode, status: 0, requestId: reqId, payload: payload)
            )
            let packetId = (UInt32(prefix) << 16) | UInt32(reqId)
            wirePacket = try WearEnvelope.wrap(frame: frame, packetId: packetId)
            try transport.send(wirePacket)
            sendLock.unlock()
        } catch {
            lock.lock()
            pending.removeValue(forKey: reqIdOrZero(req))
            lock.unlock()
            sendLock.unlock()
            slots.signal()
            throw error
        }

        // Wrapper that releases slot once reply finishes or times out
        let wrapped = PendingRequest(opcode: opcode)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { self?.slots.signal() }
            do {
                let frame = try req.wait(timeout: effectiveTimeout)
                wrapped.complete(.success(frame))
            } catch {
                if let self = self {
                    self.lock.lock()
                    for (k, v) in self.pending where v === req {
                        self.pending.removeValue(forKey: k)
                    }
                    self.lock.unlock()
                }
                wrapped.complete(.failure(error))
            }
        }
        return wrapped
    }

    private func reqIdOrZero(_ target: PendingRequest) -> UInt16 {
        for (k, v) in pending where v === target { return k }
        return 0
    }

    public func request(opcode: UInt8, payload: Data = Data(), timeout: TimeInterval? = nil) throws -> CcnCodec.Frame {
        let effectiveTimeout = timeout ?? requestTimeout
        let pendingReq = try submit(opcode: opcode, payload: payload, timeout: effectiveTimeout)
        return try pendingReq.wait(timeout: effectiveTimeout + 0.5)
    }

    private func handleIncomingPacket(_ bytes: Data) {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        if isClosed { return }

        guard let unwrapped = try? WearEnvelope.unwrap(bytes),
              (unwrapped.packetId >> 16) == UInt32(prefix) else {
            lock.lock()
            rejectedPackets += 1
            lock.unlock()
            return
        }

        let frame = unwrapped.frame
        if frame.flags == CcnCodec.flagEvent && frame.requestId == 0 && frame.status == 0 {
            if frame.opcode == 0xC2,
               let presence = try? DevicePermission.decode(frame.payload),
               !presence.connected && !presence.developer && presence.authorization == 0 && presence.token == 0 {
                close(reason: "手环已停用 ChaosConnect", sendDisconnect: false, dropACL: false)
            }
            return
        }

        guard frame.flags == CcnCodec.flagResponse else { return }

        lock.lock()
        let waiter = pending[frame.requestId]
        if let w = waiter, w.opcode == frame.opcode {
            pending.removeValue(forKey: frame.requestId)
            lock.unlock()
            w.complete(.success(frame))
        } else {
            lock.unlock()
        }
    }

    public func close(reason: String = "已断开连接", sendDisconnect: Bool = true, dropACL: Bool = false) {
        if sendDisconnect {
            _ = try? request(opcode: Op.disconnect, timeout: 1.5)
        }

        lock.lock()
        let wasClosed = closed
        closed = true
        heartbeatCancelled = true
        phase = .disconnected
        statusMessage = reason
        let waiters = Array(pending.values)
        pending.removeAll()
        lock.unlock()

        for w in waiters {
            w.complete(.failure(ChaosError.disconnected(reason)))
        }

        if !wasClosed {
            transport.close(dropACL: dropACL)
            notifyState()
        } else if dropACL {
            transport.close(dropACL: true)
        }
    }
}
