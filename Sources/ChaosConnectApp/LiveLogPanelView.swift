import SwiftUI

struct LiveLogPanelView: View {
    @ObservedObject var model: AppViewModel

    var body: some View {
        VStack(spacing: 0) {
            logHeaderBar
            Divider()
            logScrollList
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var logHeaderBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.isConnected ? Color.green : Color.secondary)
                    .frame(width: 7, height: 7)
                Text("实时执行日志")
                    .font(.caption.weight(.semibold))
                Text("\(model.filteredLogs.count)/\(model.logs.count)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }

            Picker("分类", selection: $model.logFilterCategory) {
                ForEach(LogCategory.allCases) { cat in
                    Text(cat.rawValue).tag(cat)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 82)

            Toggle("仅警告/错误", isOn: $model.logFilterMinErrorOnly)
                .toggleStyle(.checkbox)
                .font(.caption)

            TextField("过滤日志关键字…", text: $model.logSearchText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(maxWidth: 210)

            Spacer()

            Toggle("自动滚动", isOn: $model.logAutoScroll)
                .toggleStyle(.checkbox)
                .font(.caption)

            Button {
                model.copyLogsToPasteboard()
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("复制当前筛选日志")

            Button {
                model.exportLogsWithSavePanel()
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .help("导出全部日志到文件")

            Button {
                model.clearLogs()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("清空日志")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var logScrollList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.filteredLogs) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(entry.formattedTime)
                                .foregroundColor(.secondary)
                            Text(entry.level.rawValue)
                                .fontWeight(.semibold)
                                .foregroundColor(entry.level.color)
                                .frame(width: 36, alignment: .leading)
                            Text("[\(entry.category.rawValue)]")
                                .foregroundColor(.accentColor.opacity(0.85))
                                .frame(width: 44, alignment: .leading)
                            Text(entry.message)
                                .foregroundColor(entry.level == .error ? .red : (entry.level == .warning ? .orange : .primary))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.system(size: 11.5, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 1)
                        .id(entry.id)
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: model.filteredLogs.last?.id) { lastId in
                if model.logAutoScroll, let id = lastId {
                    proxy.scrollTo(id, anchor: .bottom)
                }
            }
        }
    }
}
