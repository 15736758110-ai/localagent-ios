import SwiftUI

/// 决策日志页：看清模型每一步到底选了什么工具、参数填歪没有、执行成功没。
struct AgentLogView: View {

    @ObservedObject var logStore = AgentLogStore.shared

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        List {
            if logStore.entries.isEmpty {
                Text("还没有记录。回对话页用 Agent 模式问一句，这里就会出现模型每一步的决策。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            ForEach(logStore.entries.reversed()) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("第 " + String(entry.step) + " 步")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text(entry.tool)
                            .font(.caption)
                            .bold()
                        Spacer()
                        Text(entry.outcome)
                            .font(.caption2)
                            .foregroundColor(color(for: entry.outcome))
                    }
                    if !entry.args.isEmpty {
                        Text(entry.argText)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    if let result = entry.result, !result.isEmpty {
                        Text(result)
                            .font(.caption2)
                            .foregroundColor(.primary)
                            .lineLimit(4)
                    }
                    Text(AgentLogView.formatter.string(from: entry.time))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
        .listStyle(.plain)
        .navigationTitle("决策日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                ShareLink(item: logStore.exportFile()) {
                    Image(systemName: "square.and.arrow.up")
                }
            }
            ToolbarItem(placement: .navigationBarLeading) {
                Button("清空") {
                    logStore.clear()
                }
                .disabled(logStore.entries.isEmpty)
            }
        }
    }

    private func color(for outcome: String) -> Color {
        if outcome == "成功" { return .green }
        if outcome == "失败" { return .red }
        return .secondary
    }
}