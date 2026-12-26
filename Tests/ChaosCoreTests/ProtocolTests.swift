import XCTest
@testable import ChaosCore

final class ProtocolTests: XCTestCase {
    func testFixedInteropVectorsMatchCAndAndroid() throws {
        XCTAssertTrue(CcnCodec.selfCheck())

        let frame = CcnCodec.Frame(flags: CcnCodec.flagRequest, opcode: Op.hello, status: 0, requestId: 0x1234)
        let encoded = try CcnCodec.encode(frame)
        XCTAssertEqual(encoded.hexString, CcnCodec.helloVector)

        let decoded = try CcnCodec.decode(encoded)
        XCTAssertEqual(decoded, frame)

        let wrapped = try WearEnvelope.wrap(frame: encoded, packetId: 0x12341234)
        XCTAssertEqual(wrapped.hexString, CcnCodec.packetVector)

        let unwrapped = try WearEnvelope.unwrap(wrapped)
        XCTAssertEqual(unwrapped.packetId, 0x12341234)
        XCTAssertEqual(unwrapped.frame, frame)
    }

    func testPathNormalizationAndValidation() throws {
        XCTAssertEqual(try WireWriter.normalizePath("/data/./sub/../a.bin"), "/data/a.bin")
        XCTAssertEqual(try WireWriter.normalizePath("/"), "/")
        XCTAssertThrowsError(try WireWriter.normalizePath("data/relative"))
        XCTAssertThrowsError(try WireWriter.normalizePath("/../escape"))
        XCTAssertThrowsError(try WireWriter.normalizePath("/data/\nnewline"))
    }

    func testAccessAndPermissionDecoding() throws {
        let w = WireWriter()
        w.u8(1).u8(1).u8(2).u8(2).u32(0x33).u32(7).u8(1).u8(0).u8(0).u8(0)
        let access = try AndroidAccess.decode(w.build())
        XCTAssertTrue(access.android)
        XCTAssertTrue(access.granted)
        XCTAssertTrue(access.allows(MobilePermission.read))
        XCTAssertTrue(access.allows(MobilePermission.write))
        XCTAssertTrue(access.allows(MobilePermission.nsh))
        XCTAssertFalse(access.allows(MobilePermission.manage))
    }

    func testMockSessionHandshakeAndFileUploadDownloadRoundtrip() throws {
        final class LoopbackTransport: ChaosTransport {
            let maximumPacketBytes = CcnCodec.maxWire
            var onPacket: ((Data) -> Void)?
            var onClosed: ((String) -> Void)?

            var storage: [String: Data] = [:]
            var pendingWritePath: String?
            var pendingWriteBuf = Data()
            var pendingWriteCrc = CRC32()
            var pendingReadData = Data()

            func send(_ packet: Data) throws {
                let unwrapped = try WearEnvelope.unwrap(packet)
                let req = unwrapped.frame
                let replyPayload: Data
                var status: UInt8 = 0

                switch req.opcode {
                case Op.hello:
                    let w = WireWriter()
                    w.u8(1).u16(512).u8(0xFF).u8(0).u16(255).u32(4)
                    replyPayload = w.build()
                case Op.ping:
                    let w = WireWriter()
                    w.u8(1).u8(0).u8(0).u8(2).u32(0)
                    replyPayload = w.build()
                case Op.getAccess:
                    let w = WireWriter()
                    w.u8(1).u8(1).u8(0).u8(2).u32(0x3F).u32(1).u8(1).u8(0).u8(0).u8(0)
                    replyPayload = w.build()
                case Op.openWrite:
                    var r = WireReader(req.payload)
                    let plen = Int(try r.u16())
                    let path = try r.text(plen)
                    _ = try r.u32()
                    let overwrite = try r.u8()
                    if storage[path] != nil && overwrite == 0 {
                        status = 4
                    } else {
                        pendingWritePath = path
                        pendingWriteBuf = Data()
                        pendingWriteCrc = CRC32()
                    }
                    replyPayload = Data()
                case Op.write:
                    var r = WireReader(req.payload)
                    let off = Int(try r.u32())
                    let chunk = try r.bytes(r.remaining)
                    XCTAssertEqual(off, pendingWriteBuf.count)
                    pendingWriteBuf.append(chunk)
                    pendingWriteCrc.update(chunk)
                    let w = WireWriter()
                    w.u32(UInt32(pendingWriteBuf.count)).u32(pendingWriteCrc.value)
                    replyPayload = w.build()
                case Op.commit:
                    var r = WireReader(req.payload)
                    let crc = try r.u32()
                    XCTAssertEqual(crc, pendingWriteCrc.value)
                    if let p = pendingWritePath {
                        storage[p] = pendingWriteBuf
                    }
                    pendingWritePath = nil
                    replyPayload = Data()
                case Op.openRead:
                    var r = WireReader(req.payload)
                    let plen = Int(try r.u16())
                    let path = try r.text(plen)
                    if let data = storage[path] {
                        pendingReadData = data
                        let w = WireWriter()
                        w.u32(UInt32(data.count))
                        replyPayload = w.build()
                    } else {
                        status = 2
                        replyPayload = Data()
                    }
                case Op.read:
                    var r = WireReader(req.payload)
                    let off = Int(try r.u32())
                    let len = Int(try r.u16())
                    replyPayload = pendingReadData.subdata(in: off..<(off + len))
                case Op.closeRead, Op.disconnect:
                    replyPayload = Data()
                default:
                    status = 12
                    replyPayload = Data()
                }

                let respFrame = try CcnCodec.encode(
                    CcnCodec.Frame(flags: CcnCodec.flagResponse, opcode: req.opcode, status: status, requestId: req.requestId, payload: replyPayload)
                )
                let respWire = try WearEnvelope.wrap(frame: respFrame, packetId: unwrapped.packetId)
                DispatchQueue.global().async { [weak self] in
                    self?.onPacket?(respWire)
                }
            }

            func close(dropACL: Bool) {}
        }

        let transport = LoopbackTransport()
        let session = ChaosSession(transport: transport, deviceName: "TestBand", deviceAddress: "00-11-22-33-44-55")
        let neg = try session.connect()
        XCTAssertEqual(neg.chunk, 512)
        XCTAssertEqual(session.snapshot.phase, .connected)

        let files = ChaosFiles(session: session)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let src = tmpDir.appendingPathComponent("payload.bin")
        let dst = tmpDir.appendingPathComponent("downloaded.bin")
        let payload = Data((0..<4096).map { UInt8($0 & 0xFF) })
        try payload.write(to: src)

        try files.upload(localURL: src, remotePath: "/data/payload.bin", overwrite: false)
        XCTAssertEqual(transport.storage["/data/payload.bin"], payload)

        // Second upload without overwrite must fail with status 4
        XCTAssertThrowsError(try files.upload(localURL: src, remotePath: "/data/payload.bin", overwrite: false)) { err in
            guard case ChaosError.deviceStatus(let code, _) = err else {
                XCTFail("Expected deviceStatus(4), got \(err)")
                return
            }
            XCTAssertEqual(code, 4)
        }

        let downloadedBytes = try files.download(remotePath: "/data/payload.bin", localURL: dst)
        XCTAssertEqual(downloadedBytes, UInt64(payload.count))
        XCTAssertEqual(try Data(contentsOf: dst), payload)

        session.close(sendDisconnect: true, dropACL: false)
    }
}
