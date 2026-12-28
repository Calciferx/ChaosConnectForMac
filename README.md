# ChaosConnectForMac (`chaos` / `ChaosConnect.app`)

原生 macOS 蓝牙调试工具（同时提供 **命令行工具 `chaos`** 与 **原生 SwiftUI 图形界面 `ChaosConnect.app`**），直接通过经典蓝牙 SPP/RFCOMM（UUID `43434e31-0001-4a10-8000-4348414f5301`，RFCOMM Channel 19）与小米手环 10 Pro 的 **ChaosConnect / Chaos-Module（CCN1 v1）** 通信，**无需安卓手机中转，不依赖小米私有认证或苹果 MFi**。

- **CLI 模式（`chaos`）**：采用类似 `adb` 的 **长连接守护进程 + 命令行工具** 架构：一次连接授权后由守护进程持续维持蓝牙会话与心跳，可在任意 Mac 终端或构建脚本中零延迟执行 NSH 终端、表盘管理与完整文件操作。
- **GUI 模式（`ChaosConnect.app`）**：原生 macOS SwiftUI 应用，直接复用 `ChaosCore` 与非阻塞异步 `IOBluetooth` 连接，提供可视化连接概览、文件拖拽传输、表盘安装与切换、NSH 终端以及**底部常驻可筛选/可导出的实时执行日志面板**。

## 设计背景与实测要点

1. **为什么选择 Mac 原生蓝牙直连而非手机代理**
   - 手环 `ChaosConnect` / `Chaos-Module` 暴露的是标准经典蓝牙 RFCOMM/SPP 服务，协议栈完全公开且不依赖手机私有通道。
   - **iPhone 限制**：未越狱的 iOS 对第三方 App 封禁经典蓝牙 SPP/RFCOMM（需 MFi 硬件认证），因此 iPhone 无法直接运行或代理该链路；而 macOS 原生 `IOBluetooth` 框架可直接访问任意自定义 SPP UUID。
2. **长连接守护进程（CLI）与非阻塞异步连接（GUI）**
   - **手环省电机制**：实测小米手环 10 Pro 断连后默认关闭经典蓝牙 Page Scan，Mac 主动发起冷连接会超时（`0xe00002d6 / kIOReturnTimeout`），需要由手环开启「发起蓝牙配对」（或使用开启自动保活窗口的独立 `ChaosConnect` 模块）或在系统蓝牙连接一次。
   - **避免反复弹窗**：CLI 使用守护进程维持单次已授权会话 + 3 秒心跳保活（防止手环 15 秒空闲断连），整个调试期间只需授权一次，之后所有命令均零延迟复用同一会话；GUI 则自动检测本地 CLI 守护进程占用，支持一键接管连接。
   - **保留底层 ACL**：断开会话默认只关闭 RFCOMM 通道而不主动断开底层蓝牙 ACL（如需彻底断连省电可在 CLI 加 `--drop-bt` 或在 GUI 点击「彻底断连蓝牙」）。
3. **协议与链路关键参数（实机验证：Xiaomi Smart Band 10 Pro / 3.101.043）**
   - 线缆格式：`u32LE 长度 + WearPacket (Protobuf) + CCN1 v1 (16B Header + CRC32 + Payload)`；
   - 实测 RFCOMM MTU 为 `666` 字节，而 CCN1 单帧最大约 `2.3 KiB`，发送层按 `channel.getMTU()` 自动切片写入；
   - 协商参数：`chunk = 2048`、`window = 8`、`maxPath = 255`，上传与下载均启用 8 块并发流水线与滚动 CRC32 校验；
   - 后台守护启动通过 macOS `_NSGetExecutablePath` 解析真实二进制路径，支持通过 `$PATH` 软链在任意目录直接运行 `chaos connect -d`。
4. **NSH 单条执行防卡死与准确退出码**
   - `chaos exec` 采用**两行双空格标记封装**（`echo _B  <tok>; <cmd>\necho _E  <tok> $?\n`）：既彻底隔离 NuttX NSH 回显与 `cle` ANSI 清行控制符（`\x1b[K`），又能避免命令报错导致同行 `;` 后续语句被跳过而超时，准确流式输出真实内容并透传远端退出码 `$?`。
   - 退出 `chaos shell` / `chaos exec` 时会先主动发送 `\nexit\n` 并短暂等待再调用 `NSH_CLOSE`，尽量让手环侧 shell 正常退出；打开 NSH 遇到短时 `BUSY` 时自动重试等待 2.5 秒。
5. **表盘安装双方案兼容**
   - **方案 2（`hot`，免重启热装/热切换/热卸载）**：手环端使用支持 CCN1 表盘扩展（`0x80`–`0x82`，能力位 `0x40`）的独立 `ChaosConnect` 模块时，上传临时 `.bin` 后直接调用固件表盘管理器热入库、立即切换并刷新界面，无需重启。
   - **方案 1（`reboot`，纯 Mac 端落盘 + 重建索引 + 重启）**：直接上传至 `/data/app/watchface/market/<id>/resource.bin`，将 `/data/app/watchface/watchface_list.json` 的 `update_complete` 置为 `0` 并触发重启，由固件开机自动扫描重建预览图与索引，不依赖手环端额外 opcode（兼容 `Chaos-Module`）。
   - **默认 `auto` 模式**：优先尝试方案 2；若手环端不支持，自动复用已上传的临时文件通过 `rename` 回退到方案 1，无需二次传输。

## 功能概览

- **原生 macOS 图形界面（`ChaosConnect.app`）**：
  - **连接与概览**：蓝牙设备列表、一键连接/断开/彻底断连、CLI 守护进程冲突检测与一键接管、CCN1 协商参数与权限状态徽章；
  - **文件管理**：目录浏览、快捷路径书签、Finder 拖拽上传、下载/新建目录/重命名/删除、实时进度条与传输速率；
  - **表盘管理**：拖拽 `.bin` 自动校验魔数与预览图信息、支持 `auto` / `hot` / `reboot` 三种安装模式、手环表盘列表查看、一键热切换与卸载；
  - **NSH 终端**：支持单条命令（Exec，带退出码徽章与常用快捷命令）及交互式 Shell（带 `Ctrl+C` 中断），自动过滤 ANSI 控制序列；
  - **底部常驻实时执行日志**：毫秒级时间戳、按分类（蓝牙/协议/文件/表盘/NSH/系统）与等级筛选、关键字过滤、自动滚动、一键复制与导出日志。
- **连接与状态管理（CLI）**：`devices`、`connect`（支持 `-d` 后台守护与 `--wait` 自动等待连接）、`status`、`disconnect [--drop-bt]`
- **NSH 终端（CLI）**：
  - `chaos shell`：Mac 原生终端 raw 模式交互式 NSH（`Ctrl+C` 转发中断给手环，`Ctrl+]` 或 `Ctrl+D` 安全退出并保持蓝牙不断连）
  - `chaos exec [--timeout <sec>] <command>`：非交互执行单条 NSH 命令，实时输出结果并透传远端退出码
- **表盘管理（CLI，别名 `wf`）**：`watchface inspect`、`list`、`install`、`select`、`rm`
- **完整文件管理（CLI）**：`ls`、`stat`、`push`（上传，支持自动拼接目录名、`-f` 覆盖、进度条与传输速度）、`pull`（下载，支持进度条）、`mkdir`、`rm [-r]`、`mv`、`cp [-f]`

## 环境要求

- macOS 13+（Apple Silicon 或 Intel）
- Swift 5.10+ / Xcode Command Line Tools
- 小米手环 10 Pro 已安装 `ChaosConnect` 独立调试桥模块或支持 ChaosConnect SPP 的 `Chaos-Module`，并开启对应权限：
  - 读取文件（`0x01`）：`ls` / `stat` / `pull` / `cp` / `wf list`
  - 写入文件（`0x02`）：`push` / `mkdir` / `cp` / `wf install` / `wf select`
  - 删除和重命名（`0x04`）：`rm` / `mv` / `wf install -f` / `wf rm`
  - NSH 终端（`0x20`）：`shell` / `exec` / 方案 1 自动重启

> 说明：权限变更后心跳会在 3 秒内自动同步，无需重连。

## 编译与安装

```bash
git clone https://github.com/Calciferx/ChaosConnectForMac.git
cd ChaosConnectForMac
swift test
```

### 1. 编译并安装命令行工具 `chaos`
```bash
swift build -c release --product chaos
mkdir -p ~/.local/bin
ln -sf "$(pwd)/.build/release/chaos" ~/.local/bin/chaos
```

### 2. 编译并打开原生 macOS 图形界面 `ChaosConnect.app`
```bash
./scripts/build_app.sh
open dist/ChaosConnect.app

# 可选：拷贝到“应用程序”目录
cp -R dist/ChaosConnect.app /Applications/
```

## 快速上手

### 1. 首次配对（仅需一次）
1. 打开 Mac **系统设置 → 蓝牙**（保持该窗口打开使 Mac 可被发现）。
2. 在手环上进入 **ChaosConnect → 发起蓝牙配对**（60 秒窗口），在手环或 Mac 蓝牙列表中完成配对。

### 2. 使用图形界面（推荐）
直接打开 `dist/ChaosConnect.app`：
1. 在「连接与概览」页选择手环并点击 **「连接手环」**（若终端正在运行 `chaos connect -d`，点击顶部提示条的 **「断开守护进程并连接」** 即可无缝接管）。
2. 在左侧切换「文件管理」「表盘管理」「NSH 终端」，底部实时执行日志面板会同步展示每一步操作与命令输出（快捷键 `⇧⌘L` 展开/收起，`⇧⌘E` 导出日志）。

### 3. 命令行建立保活连接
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

### 4. 表盘管理（`watchface` / `wf`）
```bash
# 本地校验并查看表盘 .bin 信息（魔数、ID、名称、版本、预览图尺寸）
chaos wf inspect ./my_watchface.bin

# 列出手环表盘列表
chaos wf list

# 安装表盘（默认 auto：优先方案 2 免重启热安装并立即切换；不支持则自动回退方案 1）
chaos wf install ./my_watchface.bin -f

# 显式指定方案 2（免重启热安装，--no-select 可安装后不立即切换）
chaos wf install ./my_watchface.bin --mode hot -f --no-select

# 显式指定方案 1（落盘 + 标记重建索引 + 重启；加 --no-reboot 可暂不重启）
chaos wf install ./my_watchface.bin --mode reboot -f

# 立即热切换到指定表盘 / 卸载指定表盘
chaos wf select 979820261225
chaos wf rm 979820261225              # 支持 --mode auto|hot|reboot 与 --no-reboot
```

### 5. NSH 终端调试
```bash
# 进入交互式 NSH 终端（Ctrl+C 发中断给手环，Ctrl+] 或 Ctrl+D 退出）
chaos shell

# 执行单条命令并输出结果与退出码（支持 --timeout 指定超时秒数）
chaos exec "ps"
chaos exec --timeout 60 "insmod /data/nws_remote.ko nws_remote"
```

### 6. 文件管理
```bash
# 查看目录（默认 /data）
chaos ls
chaos ls /data/app/watchface/market

# 查看文件/目录详情
chaos stat /data/chaosconnect/perm.cfg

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

### 7. 断开连接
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
├── scripts/
│   └── build_app.sh             # 编译并打包原生 macOS dist/ChaosConnect.app
├── Sources/
│   ├── ChaosCore/
│   │   ├── Protocol.swift       # CCN1 v1 帧、CRC32、WearEnvelope Protobuf、路径规范化与操作码（含表盘 0x80~0x82）
│   │   ├── BluetoothLink.swift  # macOS IOBluetooth RFCOMM Channel 19 承载（同步 CLI 与非阻塞异步 GUI 连接、MTU 分片写入）
│   │   ├── ChaosSession.swift   # 握手、8 块并发窗口、请求关联与 1s/3s 心跳保活
│   │   ├── ChaosServices.swift  # ChaosFiles 文件引擎、ChaosTerminal NSH 封装与两行标记 Exec 解析器
│   │   └── Watchface.swift      # 表盘 .bin 解析校验、watchface_list.json 索引维护与热装/落盘双方案引擎
│   ├── ChaosCLI/
│   │   ├── IPC.swift            # 本地 Unix Domain Socket (/tmp/chaosconnect-mac-<uid>.sock) NDJSON 协议
│   │   ├── Daemon.swift         # 主 RunLoop 蓝牙保活守护进程
│   │   ├── Client.swift         # CLI 客户端、进度条与 raw TTY 终端转发
│   │   └── main.swift           # 子命令解析（含 watchface / wf）与帮助
│   └── ChaosConnectApp/
│       ├── ChaosConnectApp.swift# macOS SwiftUI 应用入口与菜单栏快捷键
│       ├── AppViewModel.swift   # 全局状态管理、实时执行日志引擎与后台任务调度
│       ├── MainView.swift       # NavigationSplitView 主框架与底部日志分栏
│       ├── DashboardView.swift  # 蓝牙连接、CLI 守护进程接管、协议参数与权限展示
│       ├── FileManagerView.swift# 文件浏览、拖拽上传、下载与目录管理
│       ├── WatchfaceView.swift  # 表盘拖拽解析、双方案安装、表盘列表与热切换/卸载
│       ├── TerminalView.swift   # NSH 单条命令 Exec 与交互终端界面
│       └── LiveLogPanelView.swift# 底部常驻实时执行日志面板（筛选/搜索/复制/导出）
└── Tests/
    └── ChaosCoreTests/
        └── ProtocolTests.swift  # 固定互通向量、文件环回、NSH Exec 解析与表盘双方案安装单元测试
```

## 常见问题排查

- **`openConnection` 或 RFCOMM 通道 19 超时（`0xe00002d6`）**
  - 先确认没有其他客户端占用 RFCOMM Channel 19（例如 CLI `chaos connect -d` 与图形界面不能同时连同一手环；图形界面顶部提供一键接管按钮）。
  - 若手环断连后关闭了经典蓝牙 Page Scan，请先在手环点 **ChaosConnect → 发起蓝牙配对**（或开启独立 `ChaosConnect` 模块的「自动保持连接窗口」），或在 Mac 系统蓝牙里点击连接后再试。
- **`insmod` 提示 `missing required argument(s)`**
  - NuttX `insmod` 必须同时传入模块路径和模块名，例如：`insmod /data/nws_remote.ko nws_remote`。
- **`chaos shell` / `chaos exec` 持续提示 `BUSY`（处于回收/占用状态）**
  - 若手环运行的是未开启 `ABANDON_ON_TIMEOUT` 的旧版 `Chaos-Module`，前一次 NSH 子进程未退出会停在 `State::Stopping`。重启手环或在手环端重载模块即可恢复（独立精简版 `ChaosConnect` 已开启超时自动回收）。
- **提示「手环未授予 XXX 权限」**
  - 在手环进入 **ChaosConnect → 权限设置** 打开对应权限，等待约 3 秒心跳自动刷新后即可直接使用。
- **查看 CLI 后台守护进程日志**
  - `cat /tmp/chaosconnect-mac-$(id -u).log`
