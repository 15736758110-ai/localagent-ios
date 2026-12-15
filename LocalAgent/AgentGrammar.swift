import Foundation

/// 约束模型只能吐固定形状的 JSON。没有 grammar，1.7B 一定会夹解释、少括号。
enum AgentGrammar {

    /// 顶层就是 {"tool": <枚举>, "args": {...}}，args 的键是全部工具参数键的并集。
    /// text 字段不允许出现双引号和换行，逼模型直接给纯文本，省掉转义失败。
    static let json = #"""
    root ::= obj

    obj ::= "{" ws "\"tool\"" ws ":" ws tool ws "," ws "\"args\"" ws ":" ws args ws "}"

    tool ::= "\"open.url\"" | "\"shortcut.run\"" | "\"calendar.create\"" | "\"reminder.create\"" | "\"final_answer\""

    args ::= "{" ws ( pair ( ws "," ws pair )* )? ws "}"
    pair ::= key ws ":" ws str

    key ::= "\"url\"" | "\"name\"" | "\"title\"" | "\"start\"" | "\"note\"" | "\"text\""

    str ::= "\"" plain "\""
    plain ::= [^"\\\x0A\x0D]*

    ws ::= [ \t\x0A\x0D]*
    """#
}

/// 模型吐出来的一次决策。
struct AgentDecision {
    let tool: String
    let args: [String: String]

    static func parse(_ raw: String) -> AgentDecision? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}") {
            text = String(text[first...last])
        }
        guard let data = text.data(using: .utf8) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return nil
        }
        guard let tool = object["tool"] as? String else { return nil }
        var args: [String: String] = [:]
        if let rawArgs = object["args"] as? [String: Any] {
            for (key, value) in rawArgs {
                if let string = value as? String {
                    args[key] = string
                } else if let number = value as? NSNumber {
                    args[key] = number.stringValue
                }
            }
        }
        return AgentDecision(tool: tool, args: args)
    }
}