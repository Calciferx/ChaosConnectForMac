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

    func testNshExecParserHandlesEchoChunksAndExitCodes() {
        let token = "a1b2c3"
        XCTAssertEqual(
            NshExecParser.wrapCommand("insmod /data/nws_remote.ko nws_remote", token: token),
            "echo _B  a1b2c3; insmod /data/nws_remote.ko nws_remote\necho _E  a1b2c3 $?\n"
        )
        XCTAssertEqual(
            NshExecParser.wrapCommand("ls /data;  ", token: token),
            "echo _B  a1b2c3; ls /data\necho _E  a1b2c3 $?\n"
        )
        XCTAssertEqual(
            NshExecParser.wrapCommand("foo &", token: token),
            "echo _B  a1b2c3; foo &\necho _E  a1b2c3 $?\n"
        )

        // 1. Exact reproduction of real device CLE echo + silent command (successful insmod)
        do {
            var parser = NshExecParser(token: token)
            let stream = Data(
                ("NuttShell (NSH)\r\n" +
                 "ap> \u{1B}[Kecho _B  \(token); insmod /data/nws_remote.ko nws_remote\r\n" +
                 "_B \(token)\r\n" +
                 "ap> \u{1B}[Kecho _E  \(token) $?\r\n" +
                 "_E \(token) 0\r\n" +
                 "ap> \u{1B}[K").utf8
            )
            var out = Data()
            for byte in stream {
                out.append(parser.feed(Data([byte])))
            }
            XCTAssertTrue(parser.started)
            XCTAssertTrue(parser.finished)
            XCTAssertEqual(parser.exitCode, 0)
            XCTAssertEqual(String(bytes: out, encoding: .utf8), "")
        }

        // 2. Failing command (insmod missing argument) where NSH aborts Line 1 and executes Line 2
        do {
            var parser = NshExecParser(token: token)
            let stream = Data(
                ("ap> \u{1B}[Kecho _B  \(token); insmod /data/nws_remote.ko\r\n" +
                 "_B \(token)\r\n" +
                 "nsh: insmod: missing required argument(s)\r\n" +
                 "ap> \u{1B}[Kecho _E  \(token) $?\r\n" +
                 "_E \(token) 1\r\n" +
                 "ap> \u{1B}[K").utf8
            )
            var out = Data()
            for byte in stream {
                out.append(parser.feed(Data([byte])))
            }
            XCTAssertTrue(parser.finished)
            XCTAssertEqual(parser.exitCode, 1)
            XCTAssertEqual(String(bytes: out, encoding: .utf8), "nsh: insmod: missing required argument(s)\n")
        }

        // 3. Output without trailing newline + CLE prompt + literal $? fallback
        do {
            var parser = NshExecParser(token: token)
            let stream = Data(
                ("nsh> _B \(token)\r\n" +
                 "no-newline-payloadap> \u{1B}[Kecho _E  \(token) $?\r\n" +
                 "_E \(token) $?\r\n").utf8
            )
            let out = parser.feed(stream)
            XCTAssertTrue(parser.finished)
            XCTAssertEqual(parser.exitCode, 0)
            XCTAssertEqual(String(bytes: out, encoding: .utf8), "no-newline-payload")
        }

        // 4. Per-character CLE ANSI escape sequences inside echoed Line 2
        do {
            var parser = NshExecParser(token: token)
            let echoedLine2 = "echo _E  \(token) $?".map { "\u{1B}[K\($0)" }.joined()
            let stream = Data(
                ("ap> _B \(token)\r\n" +
                 "line1\r\nline2\r\n" +
                 "ap> \(echoedLine2)\r\n" +
                 "_E \(token) 0\r\n").utf8
            )
            let out = parser.feed(stream)
            XCTAssertTrue(parser.finished)
            XCTAssertEqual(parser.exitCode, 0)
            XCTAssertEqual(String(bytes: out, encoding: .utf8), "line1\nline2\n")
        }
    }

    func testMockTerminalExecRoundtrip() throws {
        final class MockNshTransport: ChaosTransport {
            let maximumPacketBytes = CcnCodec.maxWire
            var onPacket: ((Data) -> Void)?
            var onClosed: ((String) -> Void)?

            private let lock = NSLock()
            private var lease: UInt32 = 42
            private var outputChunks: [Data] = []
            var closedGracefully = false

            func send(_ packet: Data) throws {
                let unwrapped = try WearEnvelope.unwrap(packet)
                let req = unwrapped.frame
                let replyPayload: Data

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
                case Op.nshOpen:
                    let w = WireWriter()
                    w.u32(lease).u8(2).u32(0).bytes(Data("NuttShell (NSH)\r\nnsh> ".utf8))
                    replyPayload = w.build()
                case Op.nshWrite:
                    var r = WireReader(req.payload)
                    _ = try r.u32()
                    let text = try r.text(r.remaining)
                    lock.lock()
                    if text.contains("exit") {
                        closedGracefully = true
                    } else if text.contains("echo _B  deadbe") {
                        // Simulate NSH echoing Line 1, executing command, then prompting & echoing Line 2
                        outputChunks.append(Data("ap> \u{1B}[Kecho _B  deadbe; insmod /data/nws_remote.ko nws_remote\r\n".utf8))
                        outputChunks.append(Data("_B deadbe\r\n".utf8))
                        outputChunks.append(Data("module loaded ok\r\n".utf8))
                        outputChunks.append(Data("ap> \u{1B}[Kecho _E  deadbe $?\r\n".utf8))
                        outputChunks.append(Data("_E deadbe 0\r\nap> \u{1B}[K".utf8))
                    }
                    lock.unlock()
                    replyPayload = Data()
                case Op.nshRead:
                    var r = WireReader(req.payload)
                    let token = try r.u32()
                    _ = try r.u16()
                    lock.lock()
                    let chunk = outputChunks.isEmpty ? Data() : outputChunks.removeFirst()
                    lock.unlock()
                    let w = WireWriter()
                    w.u32(token).u8(2).u32(0).bytes(chunk)
                    replyPayload = w.build()
                case Op.nshClose, Op.disconnect:
                    replyPayload = Data()
                default:
                    replyPayload = Data()
                }

                let respFrame = try CcnCodec.encode(
                    CcnCodec.Frame(flags: CcnCodec.flagResponse, opcode: req.opcode, status: 0, requestId: req.requestId, payload: replyPayload)
                )
                let respWire = try WearEnvelope.wrap(frame: respFrame, packetId: unwrapped.packetId)
                DispatchQueue.global().async { [weak self] in
                    self?.onPacket?(respWire)
                }
            }

            func close(dropACL: Bool) {}
        }

        let transport = MockNshTransport()
        let session = ChaosSession(transport: transport, deviceName: "TestBand", deviceAddress: "00-11-22-33-44-55")
        _ = try session.connect()

        let term = ChaosTerminal(session: session)
        var captured = Data()
        let exitCode = try term.exec("insmod /data/nws_remote.ko nws_remote", timeout: 5.0, token: "deadbe") { chunk in
            captured.append(chunk)
        }

        XCTAssertEqual(exitCode, 0)
        XCTAssertEqual(String(bytes: captured, encoding: .utf8), "module loaded ok\n")
        XCTAssertTrue(transport.closedGracefully)

        session.close(sendDisconnect: true, dropACL: false)
    }

    private func makeTestWatchfaceBin(id: String, name: String) -> Data {
        let previewOff = 0x180
        var buf = Data(count: previewOff + 16)
        func putU32(_ off: Int, _ v: UInt32) {
            buf[off] = UInt8(v & 0xFF)
            buf[off + 1] = UInt8((v >> 8) & 0xFF)
            buf[off + 2] = UInt8((v >> 16) & 0xFF)
            buf[off + 3] = UInt8((v >> 24) & 0xFF)
        }
        func putU16(_ off: Int, _ v: UInt16) {
            buf[off] = UInt8(v & 0xFF)
            buf[off + 1] = UInt8((v >> 8) & 0xFF)
        }
        putU32(0x00, 0x1234A55A)
        putU32(0x04, 0x00010000)
        putU32(0x20, UInt32(previewOff))
        let idBytes = Array(id.utf8)
        for (i, b) in idBytes.enumerated() { buf[0x28 + i] = b }
        let nameBytes = Array(name.utf8)
        for (i, b) in nameBytes.enumerated() { buf[0x68 + i] = b }
        for (i, b) in nameBytes.enumerated() { buf[0x100 + i] = b }
        putU16(previewOff + 4, 336)
        putU16(previewOff + 6, 480)
        return buf
    }

    func testWatchfacePackageParserAndListEditor() throws {
        let bin = makeTestWatchfaceBin(id: "979820261227", name: "测试表盘")
        let info = try WatchfacePackageParser.inspect(data: bin)
        XCTAssertEqual(info.id, "979820261227")
        XCTAssertEqual(info.name, "测试表盘")
        XCTAssertEqual(info.version, 0x00010000)
        XCTAssertEqual(info.previewWidth, 336)
        XCTAssertEqual(info.previewHeight, 480)

        var badMagic = bin
        badMagic[0] = 0
        XCTAssertThrowsError(try WatchfacePackageParser.inspect(data: badMagic))
        XCTAssertThrowsError(try WatchfacePackageParser.validateWatchfaceID("../bad"))

        let sampleJSON = Data("""
        {
          "update_info": { "firmware_version": "3.101.043", "update_complete": 1 },
          "watchface_list": [
            { "id": "100001", "type": 0, "wf_version": 1, "is_delete": 0, "editable": 1, "name_translation": [{"lang": "zh-CN", "name": "内置表盘"}] },
            { "id": "979820261227", "type": 1, "wf_version": 65536, "is_delete": 0, "editable": 0, "name_translation": [{"lang": "en-US", "name": "Demo"}] }
          ]
        }
        """.utf8)
        let entries = WatchfaceListEditor.parseEntries(from: sampleJSON)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].source, "builtin")
        XCTAssertEqual(entries[0].name, "内置表盘")
        XCTAssertEqual(entries[1].source, "market")

        let patched = try WatchfaceListEditor.markNeedsReload(jsonData: sampleJSON, removeId: "979820261227")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: patched) as? [String: Any])
        let upd = try XCTUnwrap(obj["update_info"] as? [String: Any])
        XCTAssertEqual((upd["update_complete"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual(upd["firmware_version"] as? String, "3.101.043")
        let remaining = WatchfaceListEditor.parseEntries(from: patched)
        XCTAssertEqual(remaining.map(\.id), ["100001"])
    }

    func testWatchfaceHotInstallAndRebootFallbackRoundtrip() throws {
        final class MockWatchfaceTransport: ChaosTransport {
            let maximumPacketBytes = CcnCodec.maxWire
            var onPacket: ((Data) -> Void)?
            var onClosed: ((String) -> Void)?

            var supportHotOp: Bool
            var files: [String: Data] = [:]
            var dirs: Set<String> = ["/data", "/data/app", "/data/app/watchface", "/data/app/watchface/market"]
            var installedIds: Set<String> = []
            var activeId: String?

            private var writePath: String?
            private var writeBuf = Data()
            private var writeCrc = CRC32()
            private var readBuf = Data()

            init(supportHotOp: Bool) {
                self.supportHotOp = supportHotOp
                self.files["/data/app/watchface/watchface_list.json"] = Data("""
                {"update_info":{"firmware_version":"3.101.043","update_complete":1},"watchface_list":[]}
                """.utf8)
            }

            func send(_ packet: Data) throws {
                let unwrapped = try WearEnvelope.unwrap(packet)
                let req = unwrapped.frame
                var status: UInt8 = 0
                var replyPayload = Data()

                switch req.opcode {
                case Op.hello:
                    let w = WireWriter()
                    let caps: UInt8 = supportHotOp ? 0x5F : 0xFF // Simulate ChaosConnect (0x5F) or Chaos-Module (0xFF without 0x80)
                    w.u8(1).u16(512).u8(caps).u8(0).u16(255).u32(4)
                    replyPayload = w.build()
                case Op.ping:
                    let w = WireWriter()
                    w.u8(1).u8(0).u8(0).u8(2).u32(0)
                    replyPayload = w.build()
                case Op.getAccess:
                    let w = WireWriter()
                    w.u8(1).u8(1).u8(0).u8(2).u32(0x2F).u32(1).u8(1).u8(0).u8(0).u8(0)
                    replyPayload = w.build()
                case Op.stat:
                    var r = WireReader(req.payload)
                    let p = try r.text(Int(try r.u16()))
                    if dirs.contains(p) {
                        let w = WireWriter(); w.u8(1).u32(0).u32(0); replyPayload = w.build()
                    } else if let d = files[p] {
                        let w = WireWriter(); w.u8(0).u32(UInt32(d.count)).u32(0); replyPayload = w.build()
                    } else {
                        status = 2
                    }
                case Op.mkdir:
                    var r = WireReader(req.payload)
                    let p = try r.text(Int(try r.u16()))
                    dirs.insert(p)
                case Op.openWrite:
                    var r = WireReader(req.payload)
                    let p = try r.text(Int(try r.u16()))
                    _ = try r.u32()
                    let ov = try r.u8()
                    if files[p] != nil && ov == 0 { status = 4 }
                    else { writePath = p; writeBuf = Data(); writeCrc = CRC32() }
                case Op.write:
                    var r = WireReader(req.payload)
                    _ = try r.u32()
                    let chunk = try r.bytes(r.remaining)
                    writeBuf.append(chunk)
                    writeCrc.update(chunk)
                    let w = WireWriter(); w.u32(UInt32(writeBuf.count)).u32(writeCrc.value); replyPayload = w.build()
                case Op.commit:
                    if let p = writePath { files[p] = writeBuf }
                    writePath = nil
                case Op.openRead:
                    var r = WireReader(req.payload)
                    let p = try r.text(Int(try r.u16()))
                    if let d = files[p] {
                        readBuf = d
                        let w = WireWriter(); w.u32(UInt32(d.count)); replyPayload = w.build()
                    } else { status = 2 }
                case Op.read:
                    var r = WireReader(req.payload)
                    let off = Int(try r.u32())
                    let len = Int(try r.u16())
                    replyPayload = readBuf.subdata(in: off..<(off + len))
                case Op.rename:
                    var r = WireReader(req.payload)
                    let from = try r.text(Int(try r.u16()))
                    let to = try r.text(Int(try r.u16()))
                    if let d = files.removeValue(forKey: from) { files[to] = d } else { status = 2 }
                case Op.remove:
                    var r = WireReader(req.payload)
                    let p = try r.text(Int(try r.u16()))
                    if files.removeValue(forKey: p) == nil { status = 2 }
                case Op.wfInstall:
                    if !supportHotOp {
                        status = 12
                    } else {
                        var r = WireReader(req.payload)
                        let p = try r.text(Int(try r.u16()))
                        let flags = try r.u8()
                        if let raw = files[p], let info = try? WatchfacePackageParser.inspect(data: raw) {
                            if installedIds.contains(info.id) && (flags & 1) == 0 {
                                status = 4
                            } else {
                                installedIds.insert(info.id)
                                files.removeValue(forKey: p)
                                if (flags & 2) != 0 { activeId = info.id }
                                let idBytes = Data(info.id.utf8)
                                let w = WireWriter(); w.u8(UInt8(idBytes.count)).bytes(idBytes)
                                replyPayload = w.build()
                            }
                        } else {
                            status = 1
                        }
                    }
                case Op.wfSelect:
                    var r = WireReader(req.payload)
                    let id = try r.text(Int(try r.u8()))
                    if installedIds.contains(id) { activeId = id } else { status = 2 }
                case Op.wfDelete:
                    var r = WireReader(req.payload)
                    let id = try r.text(Int(try r.u8()))
                    if installedIds.remove(id) != nil {
                        if activeId == id { activeId = nil }
                    } else { status = 2 }
                default:
                    break
                }

                let respFrame = try CcnCodec.encode(
                    CcnCodec.Frame(flags: CcnCodec.flagResponse, opcode: req.opcode, status: status, requestId: req.requestId, payload: replyPayload)
                )
                let respWire = try WearEnvelope.wrap(frame: respFrame, packetId: unwrapped.packetId)
                DispatchQueue.global().async { [weak self] in self?.onPacket?(respWire) }
            }

            func close(dropACL: Bool) {}
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let wfURL = tmpDir.appendingPathComponent("demo.bin")
        let wfBin = makeTestWatchfaceBin(id: "979820261227", name: "热装测试")
        try wfBin.write(to: wfURL)

        // 1. Scheme 2 (hot install + select + delete)
        do {
            let t = MockWatchfaceTransport(supportHotOp: true)
            let s = ChaosSession(transport: t)
            _ = try s.connect()
            let wf = ChaosWatchface(session: s, files: ChaosFiles(session: s))
            let res = try wf.install(localURL: wfURL, mode: .auto, overwrite: false, select: true, autoReboot: false)
            XCTAssertEqual(res.modeUsed, "hot")
            XCTAssertEqual(res.id, "979820261227")
            XCTAssertTrue(res.selected)
            XCTAssertFalse(res.rebooted)
            XCTAssertEqual(t.activeId, "979820261227")

            try wf.select(id: "979820261227")
            let rmRes = try wf.remove(id: "979820261227", mode: .hot, autoReboot: false)
            XCTAssertEqual(rmRes.modeUsed, "hot")
            XCTAssertNil(t.activeId)
            s.close(sendDisconnect: true, dropACL: false)
        }

        // 2. Auto fallback to Scheme 1 (reboot) when band returns UNSUPPORTED (12)
        do {
            let t = MockWatchfaceTransport(supportHotOp: false)
            let s = ChaosSession(transport: t)
            _ = try s.connect()
            let wf = ChaosWatchface(session: s, files: ChaosFiles(session: s))
            let res = try wf.install(localURL: wfURL, mode: .auto, overwrite: false, select: true, autoReboot: false)
            XCTAssertEqual(res.modeUsed, "reboot")
            XCTAssertEqual(t.files["/data/app/watchface/market/979820261227/resource.bin"], wfBin)
            let idxRaw = try XCTUnwrap(t.files["/data/app/watchface/watchface_list.json"])
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: idxRaw) as? [String: Any])
            let upd = try XCTUnwrap(obj["update_info"] as? [String: Any])
            XCTAssertEqual((upd["update_complete"] as? NSNumber)?.intValue, 0)
            s.close(sendDisconnect: true, dropACL: false)
        }
    }
}
