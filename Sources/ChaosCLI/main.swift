import Foundation
import ChaosCore

func printUsage() {
    let text = """
    chaos - ChaosConnect macOS 原生蓝牙调试工具（CCN1 v1 over SPP）

    用法:
      chaos devices                                 列出已配对蓝牙设备
      chaos connect [-d] [--address MAC] [--no-wait] 连接手环并启动本地保活守护进程
      chaos status                                  查看当前连接、协议参数与手环授权权限
      chaos disconnect [--drop-bt]                  断开 CCN1 会话（--drop-bt 同时断开底层蓝牙）

    NSH 终端:
      chaos shell                                   进入交互式手环 NSH 终端（Ctrl+] 或 Ctrl+D 退出）
      chaos exec <command>                          在手环 NSH 执行单条命令并输出结果

    文件管理:
      chaos ls [remote_path]                        列出目录（默认 /data）
      chaos stat <remote_path>                      查看文件或目录详情
      chaos push <local_file> <remote_path> [-f]    上传本地文件到手环（-f 覆盖同名文件）
      chaos pull <remote_file> [local_path]         从手环下载文件到本地
      chaos mkdir <remote_path>                     创建目录
      chaos rm <remote_path> [-r]                   删除文件（-r 删除空目录）
      chaos mv <from> <to>                          重命名或移动
      chaos cp <from> <to> [-f]                     手环端复制文件（-f 覆盖）

    典型工作流:
      1. 手环打开「ChaosConnect → 发起蓝牙配对」（或先在 Mac 蓝牙连上手环）
      2. 运行 `chaos connect -d`（手环弹窗点一次“允许”）
      3. 随后随时运行 `chaos shell`、`chaos ls /data`、`chaos push a.bin /data/`、`chaos pull ...`
      4. 用完运行 `chaos disconnect`
    """
    print(text)
}

func runCLI() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first else {
        printUsage()
        return 0
    }
    let rest = Array(args.dropFirst())

    switch cmd {
    case "-h", "--help", "help":
        printUsage()
        return 0

    case "devices":
        return ChaosClient.printDevices()

    case "connect":
        var background = false
        var waitForBand = true
        var address: String?
        var i = 0
        while i < rest.count {
            switch rest[i] {
            case "-d", "--daemon", "--bg":
                background = true
            case "--no-wait":
                waitForBand = false
            case "--wait":
                waitForBand = true
            case "--address", "-a":
                if i + 1 < rest.count {
                    address = rest[i + 1]
                    i += 1
                }
            default:
                fputs("未知参数：\(rest[i])\n", stderr)
                return 1
            }
            i += 1
        }
        if background {
            return ChaosClient.startDaemonBackground(address: address, waitForBand: waitForBand)
        } else {
            return ChaosDaemon(targetAddress: address, waitForBand: waitForBand).run()
        }

    case "_daemon":
        var waitForBand = true
        var address: String?
        var i = 0
        while i < rest.count {
            switch rest[i] {
            case "--no-wait": waitForBand = false
            case "--address":
                if i + 1 < rest.count { address = rest[i + 1]; i += 1 }
            default: break
            }
            i += 1
        }
        return ChaosDaemon(targetAddress: address, waitForBand: waitForBand).run()

    case "status":
        return ChaosClient.printStatus()

    case "disconnect":
        let dropBT = rest.contains("--drop-bt")
        return ChaosClient.disconnect(dropBT: dropBT)

    case "ls":
        let path = rest.first ?? "/data"
        return ChaosClient.ls(path: path)

    case "stat":
        guard let path = rest.first else {
            fputs("用法：chaos stat <remote_path>\n", stderr)
            return 1
        }
        return ChaosClient.stat(path: path)

    case "mkdir":
        guard let path = rest.first else {
            fputs("用法：chaos mkdir <remote_path>\n", stderr)
            return 1
        }
        return ChaosClient.simpleFileOp(DaemonRequest(cmd: "mkdir", path: path))

    case "rm":
        let isDir = rest.contains("-r") || rest.contains("--dir")
        let pos = rest.filter { !$0.hasPrefix("-") }
        guard let path = pos.first else {
            fputs("用法：chaos rm <remote_path> [-r]\n", stderr)
            return 1
        }
        return ChaosClient.simpleFileOp(DaemonRequest(cmd: "rm", path: path, directory: isDir))

    case "mv":
        guard rest.count >= 2 else {
            fputs("用法：chaos mv <from> <to>\n", stderr)
            return 1
        }
        return ChaosClient.simpleFileOp(DaemonRequest(cmd: "mv", path: rest[0], dest: rest[1]))

    case "cp":
        let force = rest.contains("-f") || rest.contains("--force")
        let pos = rest.filter { !$0.hasPrefix("-") }
        guard pos.count >= 2 else {
            fputs("用法：chaos cp <from> <to> [-f]\n", stderr)
            return 1
        }
        return ChaosClient.simpleFileOp(DaemonRequest(cmd: "cp", path: pos[0], dest: pos[1], overwrite: force))

    case "push":
        let force = rest.contains("-f") || rest.contains("--force")
        let pos = rest.filter { !$0.hasPrefix("-") }
        guard pos.count >= 2 else {
            fputs("用法：chaos push <local_file> <remote_path> [-f]\n", stderr)
            return 1
        }
        return ChaosClient.push(localPath: pos[0], remotePath: pos[1], force: force)

    case "pull":
        guard !rest.isEmpty else {
            fputs("用法：chaos pull <remote_file> [local_path]\n", stderr)
            return 1
        }
        return ChaosClient.pull(remotePath: rest[0], localArg: rest.count >= 2 ? rest[1] : nil)

    case "shell", "nsh":
        return ChaosClient.shell()

    case "exec":
        guard !rest.isEmpty else {
            fputs("用法：chaos exec <command>\n", stderr)
            return 1
        }
        return ChaosClient.execCommand(rest.joined(separator: " "))

    default:
        fputs("未知命令：\(cmd)\n", stderr)
        printUsage()
        return 1
    }
}

exit(runCLI())
