import Foundation

/// Agent 主循环：模型只负责选一步动作，执行和回填都在这里。
/// 全部回调都在主线程，界面直接改 @State 就行。
final class AgentRunner {

    private let engine: LlamaEngine
    private var scratch: String = ""
    private var stepCount: Int = 0
    private var parseFailures: Int = 0
    private(set) var isRunning: Bool = false
    /// 当前这一笔日志的 id，用来回填执行结果。
    private var currentLogID: UUID?

    var onAssistantText: ((String) -> Void)?
    var onToolCall: ((AgentToolSpec, [String: String]) -> Void)?
    var onToolResult: ((String) -> Void)?
    var onFinish: (() -> Void)?
    var onFailure: ((String) -> Void)?
    /// 需要用户点头的动作，交给界面弹确认。
    var confirm: ((AgentToolSpec, [String: String], @escaping (Bool) -> Void) -> Void)?

    private let maxSteps = 6

    init(engine: LlamaEngine) {
        self.engine = engine
    }

    func cancel() {
        isRunning = false
        engine.cancelGeneration()
    }

    func run(userMessage: String, history: [ChatMessage], deepThinking: Bool) {
        isRunning = true
        engine.cancelGeneration()
        stepCount = 0
        parseFailures = 0

        scratch = ""
        for message in history.suffix(6) {
            if message.isStreaming { continue }
            if message.text.isEmpty { continue }
            if message.role == .user {
                scratch += "用户：" + message.text + "\n"
            } else if message.role == .assistant {
                scratch += "助手：" + message.text + "\n"
            }
        }
        scratch += "用户：" + userMessage + "\n"
        if !deepThinking {
            // Qwen3 关思考开关挂在最后一条用户消息尾巴上。
            scratch += "（本轮不要展开思考）\n"
        }
        performStep()
    }

    // MARK: - 循环

    private func performStep() {
        guard isRunning else { return }
        if stepCount >= maxSteps {
            fallbackToChat(reason: "步数到上限")
            return
        }
        stepCount += 1

        let prompt = buildDecisionPrompt()
        engine.generate(prompt: prompt,
                        maxTokens: 160,
                        temperature: 0.2,
                        topK: 40,
                        topP: 0.9,
                        grammar: AgentGrammar.json,
                        onToken: { _ in },
                        onDone: { [weak self] text in
                            self?.handleDecision(text)
                        },
                        onError: { [weak self] error in
                            self?.fail(error.localizedDescription)
                        })
    }

    private func handleDecision(_ raw: String) {
        guard isRunning else { return }

        guard let decision = AgentDecision.parse(raw) else {
            parseFailures += 1
            AgentLogStore.shared.recordNote(step: stepCount, note: "输出不是合法 JSON")
            if parseFailures >= 2 {
                fallbackToChat(reason: "输出不是合法 JSON")
                return
            }
            scratch += "系统：上一步输出不符合格式，请只输出一个 JSON 对象。\n"
            performStep()
            return
        }

        if decision.tool == "final_answer" {
            let text = decision.args["text"] ?? "我想不出该怎么回答。"
            AgentLogStore.shared.recordNote(step: stepCount, note: "直接回答")
            onAssistantText?(text)
            finish()
            return
        }

        guard let tool = AgentToolbox.tool(named: decision.tool) else {
            AgentLogStore.shared.recordNote(step: stepCount, note: "选了不存在的工具 " + decision.tool)
            scratch += "系统：没有名为 " + decision.tool + " 的工具，请重新选择。\n"
            performStep()
            return
        }

        onToolCall?(tool.spec, decision.args)
        currentLogID = AgentLogStore.shared.recordCall(step: stepCount,
                                                       tool: tool.spec.name,
                                                       args: decision.args)

        if tool.spec.requiresConfirmation {
            confirm?(tool.spec, decision.args) { [weak self] approved in
                guard let self = self else { return }
                if approved {
                    self.execute(tool: tool, args: decision.args)
                } else {
                    self.scratch += "用户：拒绝了 " + tool.spec.name + " 这次操作。\n"
                    self.performStep()
                }
            }
        } else {
            execute(tool: tool, args: decision.args)
        }
    }

    private func execute(tool: AgentTool, args: [String: String]) {
        tool.run(args: args) { [weak self] result in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard self.isRunning else { return }
                switch result {
                case .success(let message):
                    self.onToolResult?(message)
                    self.scratch += "工具 " + tool.spec.name + " 返回：" + message + "\n"
                    if let logID = self.currentLogID {
                        AgentLogStore.shared.recordResult(id: logID, result: message, ok: true)
                    }
                case .failure(let error):
                    let message = "失败：" + error.localizedDescription
                    self.onToolResult?(message)
                    self.scratch += "工具 " + tool.spec.name + " 返回：" + message + "\n"
                    if let logID = self.currentLogID {
                        AgentLogStore.shared.recordResult(id: logID, result: message, ok: false)
                    }
                }
                self.performStep()
            }
        }
    }

    /// 决策走不通时，退回纯聊天，至少给用户一个回答。
    private func fallbackToChat(reason: String) {
        AgentLogStore.shared.recordNote(step: stepCount, note: "降级为聊天：" + reason)
        let prompt = buildChatPrompt()
        engine.generate(prompt: prompt,
                        maxTokens: 400,
                        temperature: 0.6,
                        topK: 40,
                        topP: 0.95,
                        grammar: nil,
                        onToken: { [weak self] piece in
                            self?.onAssistantText?(piece)
                        },
                        onDone: { [weak self] text in
                            guard let self = self else { return }
                            if text.isEmpty {
                                self.onAssistantText?("（没能给出回答：" + reason + "）")
                            }
                            self.finish()
                        },
                        onError: { [weak self] error in
                            self?.fail(error.localizedDescription)
                        })
    }

    private func finish() {
        isRunning = false
        onFinish?()
    }

    private func fail(_ message: String) {
        isRunning = false
        onFailure?(message)
        onFinish?()
    }

    // MARK: - 提示词

    private func systemPrompt() -> String {
        var text = "你是运行在 iPhone 本地的小型智能体。你只能输出一个 JSON 对象，不能输出解释，不能输出 Markdown。\n\n"
        text += "可选动作：\n"
        text += AgentToolbox.promptDescription
        text += "\n\n规则：\n"
        text += "1. 需要系统能力时选对应动作，一次只选一个。\n"
        text += "2. 参数不全就先用 final_answer 追问用户。\n"
        text += "3. 拿到工具结果后再决定下一步。\n"
        text += "4. 不需要工具时直接用 final_answer 回答，text 里不要放双引号和换行。\n"
        text += "5. 时间统一用 ISO8601，例如 2026-12-20T09:00:00+08:00。\n"
        return text
    }

    private func buildDecisionPrompt() -> String {
        var prompt = "<|im_start|>system\n" + systemPrompt() + "<|im_end|>\n"
        prompt += scratch
        prompt += "<|im_start|>assistant\n"
        return prompt
    }

    private func buildChatPrompt() -> String {
        var prompt = "<|im_start|>system\n你是运行在 iPhone 本地的助手，用中文简洁回答，不要输出 JSON。\n<|im_end|>\n"
        prompt += scratch
        prompt += "<|im_start|>assistant\n"
        return prompt
    }
}