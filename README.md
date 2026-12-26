# ChaosConnectForMac (`chaos`)

原生 macOS 蓝牙调试工具，直接通过经典蓝牙 SPP/RFCOMM（UUID `43434e31-0001-4a10-8000-4348414f5301`，RFCOMM Channel 19）与小米手环 10 Pro 的 **Chaos-Module（CCN1 v1）** 通信，**无需安卓手机中转，不依赖小米私有认证或苹果 MFi**。

采用类似 `adb` 的 **长连接守护进程 + 命令行工具** 架构：一次连接授权后由守护进程持续维持蓝牙会话与心跳，可在任意 Mac 终端或构建脚本中零延迟执行 NSH 终端与完整文件管理命令。

## 设计背景与实测要点

1. **为什么选择 Mac 原生蓝牙直连而非手机代理**
   - 手环 `Chaos-Module` 暴露的是标准经典蓝牙 RFCOMM/SPP 服务，协议栈完全公开且不依赖手机私有通道。
   - **iPhone 限制**：未越狱的 iOS 对第三方 App 封禁经典蓝牙 SPP/RFCOMM（需 MFi 硬件认证），因此 iPhone 无法直接运行或代理该链路；而 macOS 原生 `IOBluetooth` 框架可直接访问任意自定义 SPP UUID。
2. **为什么采用长连接守护进程（Daemon）架构**
   - **手环省电机制**：实测小米手环 10 Pro 断连后默认关闭经典蓝牙 Page Scan，Mac 主动发起冷连接会超时（`0xe00002d6 / kIOReturnTimeout`），需要由手环开启「发起蓝牙配对」或在系统蓝牙连接一次。
   - **避免反复弹窗**：手环默认连接策略为“询问”（`policy=2`）。使用守护进程维持单次已授权会话 + 3 秒心跳保活（防止手环 15 秒空闲断连），整个调试期间只需在手环点一次 **允许**，之后所有 `ls` / `push` / `pull` / `shell` 均零延迟复用同一会话。
   - **保留底层 ACL**：`chaos disconnect` 默认只关闭 RFCOMM 通道而不主动断开底层蓝牙 ACL（如需彻底断连省电可加 `--drop-bt`）。
3. **协议与链路关键参数（实机验证：Xiaomi Smart Band 10 Pro / 3.101.043）**
   - 线缆格式：`u32LE 长度 + WearPacket (Protobuf) + CCN1 v1 (16B Header + CRC32 + Payload)`；
   - 实测 RFCOMM MTU 为 `666` 字节，而 CCN1 单帧最大约 `2.3 KiB`，发送层按 `channel.getMTU()` 自动切片写入 `writeSync`；
   - 协商参数：`chunk = 2048`、`window = 8`、`maxPath = 255`、`caps = 0xff`，上传与下载均启用 8 块并发流水线与滚动 CRC32 校验；
   - 后台守护启动通过 macOS `_NSGetExecutablePath` 解析真实二进制路径，支持通过 `$PATH` 软链在任意目录直接运行 `chaos connect -d`。
4. **NSH 防卡死与 `BUSY` 处理**
   - 上游 `Chaos-Module` 的 CCN1 远程 NSH 引擎（`connect_nsh.rs`）设置了 `ABANDON_ON_TIMEOUT = false`：若某次 NSH 停止时子进程未退出，状态会停留在 `State::Stopping`，后续 `NSH_OPEN` 会返回 `-EBUSY`（状态码 `8`）。
   - 本工具退出 `chaos shell` / `chaos exec` 时会先主动发送 `\nexit\n` 并短暂等待，再调用 `NSH_CLOSE`，尽量让手环侧 shell 正常退出；打开 NSH 遇到短时 `BUSY` 时自动重试等待 2.5 秒，持续占用时给出明确恢复指引。

## 功能概览

- **连接与状态管理**：`devices`、`connect`（支持 `-d` 后台守护与 `--wait` 自动等待连接）、`status`、`disconnect [--drop-bt]`
- **NSH 终端**：
  - `chaos shell`：Mac 原生终端 raw 模式交互式 NSH（`Ctrl+C` 转发中断给手环，`Ctrl+]` 或 `Ctrl+D` 安全退出并保持蓝牙不断连）
  - `chaos exec <command>`：非交互执行单条 NSH 命令并直接输出结果，便于脚本化调试
- **完整文件管理**：`ls`、`stat`、`push`（上传，支持自动拼接目录名、`-f` 覆盖、进度条与传输速度）、`pull`（下载，支持进度条）、`mkdir`、`rm [-r]`、`mv`、`cp [-f]`

## 环境要求

- macOS 13+（Apple Silicon 或 Intel）
- Swift 5.10+ / Xcode Command Line Tools
- 小米手环 10 Pro 已安装支持 ChaosConnect SPP 的 Chaos-Module，并按需在手环 **ChaosConnect → 权限设置 → Android端权限** 中开启对应权限：
  - 读取文件（`0x01`）：`ls` / `stat` / `pull` / `cp`
  - 写入文件（`0x02`）：`push` / `mkdir` / `cp`
  - 删除和重命名（`0x04`）：`rm` / `mv`
  - NSH 终端（`0x20`）：`shell` / `exec`

> 说明：手环侧会将所有原始 SPP 连接识别为 Android 权限组，权限变更后守护进程心跳会在 3 秒内自动同步，无需重连。

## 编译与安装

```bash
git clone https://github.com/Calciferx/ChaosConnectForMac.git
cd ChaosConnectForMac
swift test
swift build -c release
```

编译产物为单个无第三方依赖的原生可执行文件 `.build/release/chaos`，软链到 `PATH` 目录即可全局使用：

```bash
mkdir -p ~/.local/bin
ln -sf "$(pwd)/.build/release/chaos" ~/.local/bin/chaos
```

## 快速上手

### 1. 首次配对（仅需一次）
1. 打开 Mac **系统设置 → 蓝牙**（保持该窗口打开使 Mac 可被发现）。
2. 在手环上进入 **ChaosConnect → 发起蓝牙配对**（60 秒窗口），可在手环点击“扫描可配对手机”点选你的 Mac，或在 Mac 蓝牙列表中点击手环完成配对。

### 2. 建立保活连接
```bash
# 查看已配对设备（* 标记手环）
chaos devices

# 后台启动守护进程并自动等待手环连上（推荐）
chaos connect -d

# 或在前台运行实时查看日志
chaos connect

# 查看当前连接、协议协商参数与手环授予的权限
chaos status
```
若此时手环处于“未连接”状态，请在手环点击 **ChaosConnect → 发起蓝牙配对** 或在 Mac 系统蓝牙点击连接；连上后手环若弹出确认窗口，点一次 **允许** 即可。

### 3. NSH 终端调试
```bash
# 进入交互式 NSH 终端（Ctrl+C 发中断给手环，Ctrl+] 或 Ctrl+D 退出）
chaos shell

# 执行单条命令并输出
chaos exec "ps"
chaos exec "free"
```

### 4. 文件管理
```bash
# 查看目录（默认 /data）
chaos ls
chaos ls /data/chaos

# 查看文件/目录详情
chaos stat /data/chaos/connect-android.cfg

# 上传本地文件到手环（目标以 / 结尾或为已存在目录时自动使用本地文件名）
chaos push ./demo.bin /data/
chaos push ./demo.bin /data/custom.bin -f   # -f 覆盖同名文件

# 从手环下载文件到 Mac
chaos pull /data/demo.bin ./

# 目录/文件操作（rm / mv 需手环开启「删除和重命名」权限）
chaos mkdir /data/test
chaos cp /data/demo.bin /data/test/demo.bin -f
chaos mv /data/test/demo.bin /data/test/renamed.bin
chaos rm /data/test/renamed.bin
chaos rm /data/test -r
```

### 5. 断开连接
```bash
# 断开 CCN1 会话（默认保留底层蓝牙 ACL，便于快速重连）
chaos disconnect

# 同时断开底层蓝牙 ACL 连接（手环更省电）
chaos disconnect --drop-bt
```

## 工程结构

```text
ChaosConnectForMac/
├── Package.swift
├── README.md
├── Sources/
│   ├── ChaosCore/
│   │   ├── Protocol.swift       # CCN1 v1 帧、CRC32、WearEnvelope Protobuf、路径规范化与状态码
│   │   ├── BluetoothLink.swift  # macOS IOBluetooth RFCOMM Channel 19 承载（含 MTU 分片写入）
│   │   ├── ChaosSession.swift   # 握手、8 块并发窗口、请求关联与 1s/3s 心跳保活
│   │   └── ChaosServices.swift  # ChaosFiles 文件引擎与 ChaosTerminal NSH 封装
│   └── ChaosCLI/
│       ├── IPC.swift            # 本地 Unix Domain Socket (/tmp/chaosconnect-mac-<uid>.sock) NDJSON 协议
│       ├── Daemon.swift         # 主 RunLoop 蓝牙保活守护进程
│       ├── Client.swift         # CLI 客户端、进度条与 raw TTY 终端转发
│       └── main.swift           # 子命令解析与帮助
└── Tests/
    └── ChaosCoreTests/
        └── ProtocolTests.swift  # 固定互通向量、编解码与端到端上传/下载环回测试
```

## 常见问题排查

- **`openConnection` 超时（`0xe00002d6`）**
  - 手环断连后会关闭经典蓝牙 Page Scan 省电。请先在手环点 **ChaosConnect → 发起蓝牙配对**（或在 Mac 蓝牙设置里连接手环），再配合 `chaos connect -d`（默认带 `--wait` 轮询等待）建立会话。
- **`chaos shell` / `chaos exec` 持续提示 `BUSY`（处于回收/占用状态）**
  - 这是手环端 `Chaos-Module` 远程 NSH 引擎卡在 `State::Stopping`（前一次 NSH 子进程未退出且 `ABANDON_ON_TIMEOUT = false`）。**重启手环或在手环端卸载重载 Chaos 模块**即可恢复，随后重新 `chaos disconnect && chaos connect -d`。
- **提示「手环未授予 XXX 权限」**
  - 在手环进入 **ChaosConnect → 权限设置 → Android端权限** 打开对应权限，等待约 3 秒心跳自动刷新后即可直接使用。
- **查看后台守护进程日志**
  - `cat /tmp/chaosconnect-mac-$(id -u).log`
