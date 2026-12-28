import Foundation
import Darwin
import ChaosCore

enum DaemonIPC {
    static var socketPath: String {
        "/tmp/chaosconnect-mac-\(getuid()).sock"
    }

    static var logPath: String {
        "/tmp/chaosconnect-mac-\(getuid()).log"
    }
}

struct DaemonRequest: Codable {
    let cmd: String
    var path: String?
    var dest: String?
    var localPath: String?
    var overwrite: Bool?
    var directory: Bool?
    var dropBT: Bool?
    var dataBase64: String?
    var command: String?
    var timeoutSeconds: Double?
    var wfId: String?
    var wfMode: String?
    var wfSelect: Bool?
    var wfReboot: Bool?
}

struct DaemonEvent: Codable {
    let type: String // "ok", "error", "progress", "status", "status_msg", "ls", "stat", "nsh_ready", "nsh_out", "nsh_exit", "wf_list", "wf_result"
    var message: String?
    var code: Int?
    var snapshot: SessionSnapshot?
    var entries: [RemoteEntry]?
    var stat: RemoteStat?
    var completed: UInt64?
    var total: UInt64?
    var dataBase64: String?
    var nshState: Int?
    var nshError: Int32?
    var exitCode: Int32?
    var watchfaces: [WatchfaceEntry]?
    var watchfaceResult: WatchfaceInstallResult?
}

final class LineSocket {
    let fd: Int32
    private let writeLock = NSLock()
    private var readBuf = Data()
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    func sendJSON<T: Encodable>(_ obj: T) throws {
        var data = try JSONEncoder().encode(obj)
        data.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !closed else { throw ChaosError.disconnected("本地连接已关闭") }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 {
                    if errno == EINTR { continue }
                    throw ChaosError.disconnected("本地 IPC 写入失败")
                }
                sent += n
            }
        }
    }

    func readLine() -> Data? {
        while true {
            if let nl = readBuf.firstIndex(of: 0x0A) {
                let line = readBuf.subdata(in: readBuf.startIndex..<nl)
                readBuf.removeSubrange(readBuf.startIndex...nl)
                return line
            }
            var tmp = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            readBuf.append(contentsOf: tmp[0..<n])
        }
    }

    func close() {
        writeLock.lock()
        if !closed {
            closed = true
            Darwin.close(fd)
        }
        writeLock.unlock()
    }

    deinit {
        close()
    }
}

func connectUnixSocket(path: String) -> Int32? {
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

func formatBytes(_ bytes: UInt64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return String(format: "%.1f KiB", Double(bytes) / 1024.0) }
    return String(format: "%.2f MiB", Double(bytes) / (1024.0 * 1024.0))
}
