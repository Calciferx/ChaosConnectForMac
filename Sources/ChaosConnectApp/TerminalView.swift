import SwiftUI

struct TerminalView: View {
    @ObservedObject var model: AppViewModel
    @State private var interactiveMode = false

    private let quickCommands = [
        "ps",
        "free",
        "ls /data",
        "ls /data/app/watchface/market",
        "uname -a",
        "reboot",
    ]

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            terminalConsole
            Divider()
            inputBar
        }
    }

    private var headerBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Picker("终端模式", selection: $interactiveMode) {
                    Text("单条命令 (Exec)").tag(false)
                    Text("交互终端 (Shell)").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
                .disabled(model.interactiveRunning || model.isRunningExec)

                if !interactiveMode {
                    HStack(spacing: 4) {
                        Text("超时:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("30", value: $model.execTimeoutSec, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 52)
                        Text("秒")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if let code = model.lastExecExitCode {
                        Text("exit=\(code)")
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((code == 0 ? Color.green : Color.red).opacity(0.16), in: Capsule())
                            .foregroundColor(code == 0 ? .green : .red)
                    }
                } else {
                    if model.interactiveRunning {
                        Button("发送 Ctrl+C") {
                            model.sendInteractiveCtrlC()
                        }
                        .controlSize(.small)

                        Button("关闭终端") {
                            model.stopInteractiveNSH()
                        }
                        .controlSize(.small)
                        .foregroundColor(.red)
                    } else {
                        Button("启动交互 NSH") {
                            model.startInteractiveNSH()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!model.isConnected)
                    }
                }

                Spacer()

                if model.isRunningExec {
                    ProgressView().controlSize(.small)
                }

                Button("清屏") {
                    model.clearTerminalOutput()
                }
                .controlSize(.small)
            }

            if !interactiveMode {
                HStack(spacing: 6) {
                    Text("常用命令：")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    ForEach(quickCommands, id: \.self) { cmd in
                        Button(cmd) {
                            model.runExecCommand(cmd)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!model.isConnected || model.isRunningExec || model.interactiveRunning)
                    }
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var terminalConsole: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.terminalOutput.isEmpty ? "NSH 输出将实时显示在这里（同时同步写入底部实时执行日志）…" : model.terminalOutput)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundColor(model.terminalOutput.isEmpty ? Color.gray : Color(red: 0.90, green: 0.94, blue: 0.92))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear
                        .frame(height: 1)
                        .id("terminal-bottom")
                }
            }
            .background(Color(red: 0.10, green: 0.11, blue: 0.13))
            .onChange(of: model.terminalOutput.count) { _ in
                proxy.scrollTo("terminal-bottom", anchor: .bottom)
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Text(interactiveMode ? "nsh>" : "$")
                .font(.system(.body, design: .monospaced).weight(.bold))
                .foregroundColor(.accentColor)

            if interactiveMode {
                TextField("输入命令回车发送到交互式 NSH…", text: $model.interactiveInputText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .disabled(!model.interactiveRunning)
                    .onSubmit { model.sendInteractiveLine() }

                Button("发送") {
                    model.sendInteractiveLine()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.interactiveRunning)
            } else {
                TextField("输入要执行的 NSH 命令（例如 insmod /data/nws_remote.ko nws_remote）", text: $model.execCommandText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .disabled(!model.isConnected || model.isRunningExec)
                    .onSubmit { model.runExecCommand() }

                Button("执行") {
                    model.runExecCommand()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isConnected || model.isRunningExec || model.execCommandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
