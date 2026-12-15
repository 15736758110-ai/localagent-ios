import Foundation

/// 一次决策的留痕：模型在第几步选了哪个工具、参数是什么、执行结果如何。
/// 小模型最容易出的问题就是"选错工具 / 参数填歪"，把这串日志留下来才能复盘。
struct AgentLogEntry: Identifiable, Codable {
    let id: UUID
    let time: Date
    let step: Int
    let tool: String
    let args: [String: String]
    var result: String?
    var outcome: String

    init(id: UUID = UUID(),
         time: Date = Date(),
         step: Int,
         tool: String,
         args: [String: String],
         result: String? = nil,
         outcome: String) {
        self.id = id
        self.time = time
        self.step = step
        self.tool = tool
        self.args = args
        self.result = result
        self.outcome = outcome
    }

    var argText: String {
        if args.isEmpty { return "（无参数）" }
        return args.keys.sorted().map { $0 + "=" + (args[$0] ?? "") }.joined(separator: "  ")
    }
}

/// 日志落盘：Documents/agent-log.json，最多留 200 条，防止无限膨胀。
final class AgentLogStore: ObservableObject {

    static let shared = AgentLogStore()

    @Published private(set) var entries: [AgentLogEntry] = []

    private let maxEntries = 200
    private let queue = DispatchQueue(label: "localagent.agentlog")
    private var dirty = true

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("agent-log.json")
    }

    private init() {
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([AgentLogEntry].self, from: data) {
            entries = decoded
        }
    }

    /// 记录"模型决定调用某工具"这一步，结果稍后由 setResult 回填。
    @discardableResult
    func recordCall(step: Int, tool: String, args: [String: String]) -> UUID {
        let entry = AgentLogEntry(step: step, tool: tool, args: args, outcome: "已下发")
        entries.append(entry)
        trim()
        dirty = true
        persist()
        return entry.id
    }

    func recordResult(id: UUID, result: String, ok: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].result = result
        entries[index].outcome = ok ? "成功" : "失败"
        dirty = true
        persist()
    }

    /// 模型直接给出回答，或格式不合格降级，也记一笔，方便对照。
    func recordNote(step: Int, note: String) {
        let entry = AgentLogEntry(step: step, tool: "(无工具)", args: [:], outcome: note)
        entries.append(entry)
        trim()
        dirty = true
        persist()
    }

    func clear() {
        entries = []
        dirty = true
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// 导出成可直接分享的 json 文件。
    func exportFile() -> URL {
        if dirty || !FileManager.default.fileExists(atPath: exportURL.path) {
            writeExport()
        }
        return exportURL
    }

    private var exportURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("agent-log-export.json")
    }

    func writeExport() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(entries) {
            try? data.write(to: exportURL)
            dirty = false
        }
    }

    private func trim() {
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    private func persist() {
        let snapshot = entries
        let url = fileURL
        queue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(snapshot) {
                try? data.write(to: url)
            }
        }
    }
}