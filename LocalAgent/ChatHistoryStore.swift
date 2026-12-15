import Foundation

/// 对话历史落盘用的轻量结构（和界面上的 ChatMessage 解耦，避免把 UI 状态写进磁盘）。
struct StoredMessage: Identifiable, Codable {
    let id: UUID
    let role: String
    let text: String
    let time: Date
}

/// Documents/chat-history.json，最多留 80 条，杀死 App 再回来还在。
final class ChatHistoryStore {

    static let shared = ChatHistoryStore()

    private let maxMessages = 80
    private let queue = DispatchQueue(label: "localagent.history")

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("chat-history.json")
    }

    private init() {}

    func load() -> [StoredMessage] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([StoredMessage].self, from: data)) ?? []
    }

    func save(_ messages: [StoredMessage]) {
        var trimmed = messages
        if trimmed.count > maxMessages {
            trimmed.removeFirst(trimmed.count - maxMessages)
        }
        let url = fileURL
        queue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(trimmed) {
                try? data.write(to: url)
            }
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}