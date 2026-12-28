import Foundation
import IOBluetooth

public struct BluetoothDeviceInfo: Codable, Equatable {
    public let address: String
    public let name: String
    public let paired: Bool
    public let connected: Bool
    public let isChaosBand: Bool
}

public protocol ChaosTransport: AnyObject {
    var maximumPacketBytes: Int { get }
    var onPacket: ((Data) -> Void)? { get set }
    var onClosed: ((String) -> Void)? { get set }
    func send(_ packet: Data) throws
    func close(dropACL: Bool)
}

public final class BluetoothDiscovery {
    public static let chaosUUIDBytes: [UInt8] = [
        0x43, 0x43, 0x4E, 0x31, 0x00, 0x01, 0x4A, 0x10,
        0x80, 0x00, 0x43, 0x48, 0x41, 0x4F, 0x53, 0x01,
    ]

    public static func isChaosBandName(_ name: String?) -> Bool {
        guard let n = name else { return false }
        return n.hasPrefix("Xiaomi Smart Band") || n == "Chaos-Module"
    }

    public static func pairedDevices() -> [BluetoothDeviceInfo] {
        let raw = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return raw.map { d in
            let name = d.name ?? ""
            return BluetoothDeviceInfo(
                address: d.addressString ?? "",
                name: name,
                paired: d.isPaired(),
                connected: d.isConnected(),
                isChaosBand: isChaosBandName(name)
            )
        }
    }

    public static func findTarget(address: String? = nil) -> IOBluetoothDevice? {
        if let addr = address, !addr.isEmpty {
            let normalized = addr.lowercased().replacingOccurrences(of: ":", with: "-")
            let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
            if let existing = paired.first(where: { ($0.addressString ?? "").lowercased() == normalized }) {
                return existing
            }
            return IOBluetoothDevice(addressString: normalized)
        }
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        if let connected = paired.first(where: { isChaosBandName($0.name) && $0.isConnected() }) {
            return connected
        }
        return paired.first(where: { isChaosBandName($0.name) })
    }
}

private final class RFCOMMDelegateProxy: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var onOpenComplete: ((IOReturn) -> Void)?
    var onData: ((Data) -> Void)?
    var onClosed: (() -> Void)?

    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        onOpenComplete?(error)
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataLength > 0 else { return }
        onData?(Data(bytes: dataPointer, count: dataLength))
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        onClosed?()
    }
}

private final class DeviceAsyncProxy: NSObject {
    var onConnectionComplete: ((IOReturn) -> Void)?
    var onSDPComplete: ((IOReturn) -> Void)?

    @objc func connectionComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        onConnectionComplete?(status)
    }

    @objc func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        onSDPComplete?(status)
    }
}

public final class MacBluetoothTransport: ChaosTransport, @unchecked Sendable {
    public let maximumPacketBytes: Int = CcnCodec.maxWire
    public let device: IOBluetoothDevice
    public let deviceName: String
    public let deviceAddress: String
    public let channelID: BluetoothRFCOMMChannelID
    public let mtu: Int

    public var onPacket: ((Data) -> Void)?
    public var onClosed: ((String) -> Void)?

    private let channel: IOBluetoothRFCOMMChannel
    private let delegateProxy: RFCOMMDelegateProxy
    private let sendLock = NSLock()
    private let stateLock = NSLock()
    private var rxBuffer = Data()
    private var closed = false

    private init(
        device: IOBluetoothDevice,
        channel: IOBluetoothRFCOMMChannel,
        channelID: BluetoothRFCOMMChannelID,
        delegateProxy: RFCOMMDelegateProxy
    ) {
        self.device = device
        self.deviceName = device.name ?? "Xiaomi Smart Band"
        self.deviceAddress = device.addressString ?? ""
        self.channel = channel
        self.channelID = channelID
        self.mtu = max(128, Int(channel.getMTU()))
        self.delegateProxy = delegateProxy

        self.delegateProxy.onData = { [weak self] chunk in
            self?.handleIncoming(chunk)
        }
        self.delegateProxy.onClosed = { [weak self] in
            self?.handleRemoteClose("蓝牙 RFCOMM 通道已关闭")
        }
    }

    /// Must be called on the main thread (where RunLoop.main pumps IOBluetooth callbacks).
    public static func connect(
        device: IOBluetoothDevice,
        timeoutSeconds: TimeInterval = 15.0
    ) throws -> MacBluetoothTransport {
        precondition(Thread.isMainThread, "MacBluetoothTransport.connect must run on main thread")

        if !device.isConnected() {
            let connRes = device.openConnection(nil, withPageTimeout: 8000, authenticationRequired: true)
            guard connRes == kIOReturnSuccess else {
                throw ChaosError.bluetooth(
                    String(format: "无法建立蓝牙连接 (IOReturn=0x%08x)。请确认手环已在「ChaosConnect → 发起蓝牙配对」或已在系统蓝牙中连接。", UInt32(bitPattern: connRes))
                )
            }
        }

        let chaosUUID = IOBluetoothSDPUUID(bytes: BluetoothDiscovery.chaosUUIDBytes, length: 16)
        _ = device.performSDPQuery(nil, uuids: [chaosUUID])
        var chId: BluetoothRFCOMMChannelID = 19
        if let rec = device.getServiceRecord(for: chaosUUID) {
            var resolved: BluetoothRFCOMMChannelID = 0
            if rec.getRFCOMMChannelID(&resolved) == kIOReturnSuccess && resolved != 0 {
                chId = resolved
            }
        }

        let proxy = RFCOMMDelegateProxy()
        var openDone = false
        var openStatus: IOReturn = kIOReturnTimeout
        proxy.onOpenComplete = { status in
            openStatus = status
            openDone = true
        }

        var channelOpt: IOBluetoothRFCOMMChannel?
        let res = device.openRFCOMMChannelAsync(&channelOpt, withChannelID: chId, delegate: proxy)
        guard res == kIOReturnSuccess, let channel = channelOpt else {
            throw ChaosError.bluetooth(String(format: "打开 RFCOMM 通道 %d 失败 (0x%08x)", chId, UInt32(bitPattern: res)))
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !openDone && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        guard openDone && openStatus == kIOReturnSuccess else {
            channel.close()
            throw ChaosError.bluetooth(
                String(format: "RFCOMM 通道 %d 握手失败或超时 (0x%08x)", chId, UInt32(bitPattern: openStatus))
            )
        }

        return MacBluetoothTransport(device: device, channel: channel, channelID: chId, delegateProxy: proxy)
    }

    /// Non-blocking async connector safe for AppKit/SwiftUI `@MainActor` callers.
    /// Never nests `RunLoop.current.run()` inside a `DispatchQueue.main` / `@MainActor` task,
    /// avoiding starving `IOBluetooth` delegate callbacks (`rfcommChannelOpenComplete:`).
    @MainActor
    public static func connectAsync(
        device: IOBluetoothDevice,
        timeoutSeconds: TimeInterval = 15.0,
        onStep: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> MacBluetoothTransport {
        if !device.isConnected() {
            onStep("底层蓝牙未连接，正在建立 ACL 连接…")
            let aclStatus = try await openACLAsync(device: device, timeoutSeconds: min(10.0, timeoutSeconds))
            guard aclStatus == kIOReturnSuccess else {
                throw ChaosError.bluetooth(
                    String(format: "无法建立蓝牙连接 (IOReturn=0x%08x)。请确认手环已在「ChaosConnect → 发起蓝牙配对」或已在系统蓝牙中连接。", UInt32(bitPattern: aclStatus))
                )
            }
            onStep("底层蓝牙 ACL 连接已建立")
        }

        let chaosUUID = IOBluetoothSDPUUID(bytes: BluetoothDiscovery.chaosUUIDBytes, length: 16)
        onStep("正在查询 SPP 服务通道（SDP）…")
        _ = await performSDPAsync(device: device, uuids: [chaosUUID], timeoutSeconds: 4.0)

        var chId: BluetoothRFCOMMChannelID = 19
        if let rec = device.getServiceRecord(for: chaosUUID) {
            var resolved: BluetoothRFCOMMChannelID = 0
            if rec.getRFCOMMChannelID(&resolved) == kIOReturnSuccess && resolved != 0 {
                chId = resolved
            }
        }
        onStep("正在打开 RFCOMM 通道 \(chId)…")

        return try await openRFCOMMAsync(device: device, channelID: chId, timeoutSeconds: timeoutSeconds)
    }

    @MainActor
    private static func openACLAsync(device: IOBluetoothDevice, timeoutSeconds: TimeInterval) async throws -> IOReturn {
        try await withCheckedThrowingContinuation { continuation in
            let proxy = DeviceAsyncProxy()
            var finished = false
            func finish(_ status: IOReturn) {
                guard !finished else { return }
                finished = true
                proxy.onConnectionComplete = nil
                continuation.resume(returning: status)
            }
            proxy.onConnectionComplete = { status in
                finish(status)
            }
            let res = device.openConnection(proxy, withPageTimeout: 8000, authenticationRequired: true)
            if res != kIOReturnSuccess {
                finish(res)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) {
                _ = proxy // keep proxy retained until timeout
                finish(kIOReturnTimeout)
            }
        }
    }

    @MainActor
    private static func performSDPAsync(device: IOBluetoothDevice, uuids: [Any], timeoutSeconds: TimeInterval) async -> IOReturn {
        await withCheckedContinuation { continuation in
            let proxy = DeviceAsyncProxy()
            var finished = false
            func finish(_ status: IOReturn) {
                guard !finished else { return }
                finished = true
                proxy.onSDPComplete = nil
                continuation.resume(returning: status)
            }
            proxy.onSDPComplete = { status in
                finish(status)
            }
            let res = device.performSDPQuery(proxy, uuids: uuids)
            if res != kIOReturnSuccess {
                finish(res)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) {
                _ = proxy // keep proxy retained until timeout
                finish(kIOReturnTimeout)
            }
        }
    }

    @MainActor
    private static func openRFCOMMAsync(
        device: IOBluetoothDevice,
        channelID chId: BluetoothRFCOMMChannelID,
        timeoutSeconds: TimeInterval
    ) async throws -> MacBluetoothTransport {
        try await withCheckedThrowingContinuation { continuation in
            let proxy = RFCOMMDelegateProxy()
            var channelOpt: IOBluetoothRFCOMMChannel?
            var finished = false

            func finish(_ result: Result<MacBluetoothTransport, Error>) {
                guard !finished else { return }
                finished = true
                proxy.onOpenComplete = nil
                continuation.resume(with: result)
            }

            proxy.onOpenComplete = { status in
                if status == kIOReturnSuccess, let ch = channelOpt {
                    finish(.success(MacBluetoothTransport(device: device, channel: ch, channelID: chId, delegateProxy: proxy)))
                } else {
                    channelOpt?.setDelegate(nil)
                    channelOpt?.close()
                    finish(.failure(ChaosError.bluetooth(
                        String(format: "RFCOMM 通道 %d 握手失败或超时 (0x%08x)。请确认手环已启用 ChaosConnect 调试桥且未被其他设备/命令行进程占用。", chId, UInt32(bitPattern: status))
                    )))
                }
            }

            let res = device.openRFCOMMChannelAsync(&channelOpt, withChannelID: chId, delegate: proxy)
            guard res == kIOReturnSuccess, let channel = channelOpt else {
                finish(.failure(ChaosError.bluetooth(
                    String(format: "打开 RFCOMM 通道 %d 失败 (0x%08x)", chId, UInt32(bitPattern: res))
                )))
                return
            }

            if channel.isOpen() {
                finish(.success(MacBluetoothTransport(device: device, channel: channel, channelID: chId, delegateProxy: proxy)))
                return
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) {
                _ = proxy
                _ = channel
                if !finished {
                    channel.setDelegate(nil)
                    channel.close()
                    finish(.failure(ChaosError.bluetooth(
                        String(format: "RFCOMM 通道 %d 握手失败或超时 (0x%08x)。请确认手环已启用 ChaosConnect 调试桥且未被其他设备/命令行进程占用。", chId, UInt32(bitPattern: kIOReturnTimeout))
                    )))
                }
            }
        }
    }

    private func handleIncoming(_ chunk: Data) {
        var packets: [Data] = []
        var failure: String?

        stateLock.lock()
        if !closed {
            rxBuffer.append(chunk)
            while rxBuffer.count >= 4 {
                let len = Int(
                    UInt32(rxBuffer[rxBuffer.startIndex])
                        | (UInt32(rxBuffer[rxBuffer.startIndex + 1]) << 8)
                        | (UInt32(rxBuffer[rxBuffer.startIndex + 2]) << 16)
                        | (UInt32(rxBuffer[rxBuffer.startIndex + 3]) << 24)
                )
                if len < 16 || len > maximumPacketBytes {
                    failure = "蓝牙记录长度无效 (\(len))"
                    break
                }
                if rxBuffer.count < 4 + len { break }
                let pkt = rxBuffer.subdata(in: (rxBuffer.startIndex + 4)..<(rxBuffer.startIndex + 4 + len))
                rxBuffer.removeSubrange(rxBuffer.startIndex..<(rxBuffer.startIndex + 4 + len))
                packets.append(pkt)
            }
        }
        let callback = onPacket
        stateLock.unlock()

        if let err = failure {
            handleRemoteClose(err)
            return
        }
        for pkt in packets {
            callback?(pkt)
        }
    }

    private func handleRemoteClose(_ reason: String) {
        stateLock.lock()
        if closed {
            stateLock.unlock()
            return
        }
        closed = true
        let cb = onClosed
        stateLock.unlock()
        cb?(reason)
    }

    public func send(_ packet: Data) throws {
        guard packet.count <= maximumPacketBytes else {
            throw ChaosError.protocolError("蓝牙消息超过长度上限")
        }
        let record = WireWriter()
        record.u32(UInt32(packet.count)).bytes(packet)
        let wire = record.build()

        sendLock.lock()
        defer { sendLock.unlock() }

        stateLock.lock()
        let isClosed = closed
        stateLock.unlock()
        guard !isClosed else {
            throw ChaosError.disconnected("蓝牙连接已关闭")
        }

        let maxChunk = mtu
        var offset = 0
        while offset < wire.count {
            let len = min(maxChunk, wire.count - offset)
            var slice = [UInt8](wire.subdata(in: offset..<(offset + len)))
            var writeErr: IOReturn = kIOReturnSuccess

            if Thread.isMainThread {
                writeErr = channel.writeSync(&slice, length: UInt16(slice.count))
            } else {
                DispatchQueue.main.sync {
                    writeErr = self.channel.writeSync(&slice, length: UInt16(slice.count))
                }
            }
            guard writeErr == kIOReturnSuccess else {
                handleRemoteClose(String(format: "蓝牙写入失败 (0x%08x)", UInt32(bitPattern: writeErr)))
                throw ChaosError.disconnected(String(format: "蓝牙写入失败 (0x%08x)", UInt32(bitPattern: writeErr)))
            }
            offset += len
        }
    }

    public func close(dropACL: Bool = false) {
        stateLock.lock()
        let already = closed
        closed = true
        stateLock.unlock()

        let teardown = {
            if !already {
                self.channel.close()
            }
            if dropACL {
                self.device.closeConnection()
            }
        }
        if Thread.isMainThread {
            teardown()
        } else {
            DispatchQueue.main.sync(execute: teardown)
        }
    }
}
