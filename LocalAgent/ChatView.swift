import SwiftUI

struct ChatMessage: Identifiable {
    enum Role {
        case user
        case assistant
        case tool
    }

    let id = UUID()
    let role: Role
    var text: String
    var isStreaming: Bool = false
}

/// 待确认的工具调用。
struct PendingConfirm: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
}

struct ChatView: View {

    @ObservedObject var store: LocalModelStore

    @State private var messages: [ChatMessage] = []
    @State private var input: String = ""
    @State private var isGenerating: Bool = false
    @State private var errorText: String?
    @State private var deepThinking: Bool = false
    @State private var agentMode: Bool = true

    @State private var runner: AgentRunner?
    @State private var pendingConfirm: PendingConfirm?
    @State private var confirmCompletion: ((Bool) -> Void)?
    @State private var didLoadHistory = false

    private let systemPrompt = "你是一个运行在 iPhone 本地的小型智能体，回答简洁、直接，用中文。"

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            Divider()
            transcript
            Divider()
            inputBar
        }
        .navigationTitle("对话")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            restoreHistory()
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                NavigationLink(destination: AgentLogView()) {
                    Image(systemName: "list.bullet.rectangle")
                }
            }
            ToolbarItem(placement: .navigationBarLeading) {
                Button("清空") {
                    clearConversation()
                }
                .disabled(messages.isEmpty)
            }
        }
        .alert(item: $pendingConfirm) { item in
            Alert(title: Text("确认执行「" + item.title + "」"),
                  message: Text(item.detail),
                  primaryButton: .default(Text("执行")) {
                      answerConfirm(true)
                  },
                  secondaryButton: .cancel(Text("取消")) {
                      answerConfirm(false)
                  })
        }
    }

    // MARK: - 片段

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(modelReady ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            if isGenerating {
                Button("停止") {
                    runner?.cancel()
                    store.engine.cancelGeneration()
                    isGenerating = false
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if messages.isEmpty {
                        placeholder
                    }
                    ForEach(messages) { message in
                        bubble(message)
                            .id(message.id)
                    }
                    if let errorText = errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundColor(.red)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(14)
            }
            .onChange(of: messages.count) { _ in
                scrollToBottom(proxy: proxy)
            }
            .onChange(of: messages.last?.text) { _ in
                scrollToBottom(proxy: proxy)
            }
        }
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本地推理，不走网络")
                .font(.headline)
            Text(modelReady
                 ? "Agent 模式下它会调工具做事（日程、提醒、打开链接、跑快捷指令），聊天模式只回答问题。"
                 : "先到「模型」页下载或选中一个 GGUF，再回来提问。")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .padding(.top, 24)
    }

    private func bubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 4) {
                if message.role == .tool {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "wrench.and.screwdriver")
                            .font(.caption)
                        Text(message.text)
                            .font(.caption)
                    }
                    .foregroundColor(.secondary)
                } else {
                    Text(message.text.isEmpty ? "…" : message.text)
                        .font(.body)
                        .textSelection(.enabled)
                    if message.isStreaming {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .frame(width: 60)
                    }
                }
            }
            .padding(message.role == .tool ? 0 : 10)
            .background(background(for: message))
            .cornerRadius(10)
            if message.role != .user { Spacer(minLength: 40) }
        }
    }

    private func background(for message: ChatMessage) -> Color {
        switch message.role {
        case .user:
            return Color.accentColor.opacity(0.15)
        case .assistant:
            return Color.secondary.opacity(0.12)
        case .tool:
            return Color.clear
        }
    }

    private var inputBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Picker("", selection: $agentMode) {
                    Text("Agent").tag(true)
                    Text("聊天").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                .disabled(isGenerating)

                Toggle("深想", isOn: $deepThinking)
                    .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                    .font(.caption)
                    .disabled(!modelReady || isGenerating)
                Spacer()
            }
            .padding(.horizontal, 14)

            HStack(alignment: .bottom, spacing: 8) {
                TextEditor(text: $input)
                    .frame(minHeight: 38, maxHeight: 110)
                    .padding(6)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(8)

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                }
                .disabled(!canSend)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .padding(.top, 6)
    }

    // MARK: - 逻辑

    private var modelReady: Bool {
        store.engine.currentPath != nil
    }

    private var statusText: String {
        if modelReady {
            return store.loadedName ?? "模型已加载"
        }
        if store.autoUnloaded {
            return "内存紧张，已自动卸载模型"
        }
        return "未加载模型"
    }

    private var canSend: Bool {
        modelReady && !isGenerating && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func scrollToBottom(proxy: ScrollViewProxy) {
        guard let last = messages.last else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }

    private func answerConfirm(_ approved: Bool) {
        let completion = confirmCompletion
        confirmCompletion = nil
        pendingConfirm = nil
        completion?(approved)
    }

    // MARK: - 历史持久化

    private func restoreHistory() {
        guard !didLoadHistory else { return }
        didLoadHistory = true
        guard messages.isEmpty else { return }
        let stored = ChatHistoryStore.shared.load()
        guard !stored.isEmpty else { return }
        var restored: [ChatMessage] = []
        for item in stored {
            let role: ChatMessage.Role
            switch item.role {
            case "user":
                role = .user
            case "tool":
                role = .tool
            default:
                role = .assistant
            }
            restored.append(ChatMessage(role: role, text: item.text))
        }
        messages = restored
    }

    private func persistHistory() {
        var stored: [StoredMessage] = []
        for message in messages {
            if message.isStreaming { continue }
            if message.text.isEmpty { continue }
            let roleText: String
            switch message.role {
            case .user:
                roleText = "user"
            case .assistant:
                roleText = "assistant"
            case .tool:
                roleText = "tool"
            }
            stored.append(StoredMessage(id: message.id, role: roleText, text: message.text, time: Date()))
        }
        ChatHistoryStore.shared.save(stored)
    }

    private func clearConversation() {
        if isGenerating {
            runner?.cancel()
            store.engine.cancelGeneration()
            isGenerating = false
        }
        messages = []
        errorText = nil
        ChatHistoryStore.shared.clear()
    }

    private func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard modelReady else {
            errorText = "还没有加载模型"
            return
        }

        errorText = nil
        input = ""
        let history = messages
        messages.append(ChatMessage(role: .user, text: text))
        messages.append(ChatMessage(role: .assistant, text: "", isStreaming: true))
        let assistantID = messages[messages.count - 1].id
        isGenerating = true

        if agentMode {
            startAgent(userMessage: text, history: history, assistantID: assistantID)
        } else {
            startChat(assistantID: assistantID)
        }
    }

    private func startChat(assistantID: UUID) {
        let prompt = buildPlainPrompt()
        store.engine.generate(prompt: prompt,
                              maxTokens: 512,
                              temperature: 0.7,
                              topK: 40,
                              topP: 0.95,
                              grammar: nil,
                              onToken: { piece in
            appendToMessage(id: assistantID, piece: piece)
        }, onDone: { _ in
            finishMessage(id: assistantID)
        }, onError: { error in
            errorText = error.localizedDescription
            finishMessage(id: assistantID)
        })
    }

    private func startAgent(userMessage: String, history: [ChatMessage], assistantID: UUID) {
        let newRunner = AgentRunner(engine: store.engine)

        newRunner.onAssistantText = { piece in
            appendToMessage(id: assistantID, piece: piece)
        }
        newRunner.onToolCall = { spec, args in
            let argText = args.keys.sorted().map { $0 + "=" + (args[$0] ?? "") }.joined(separator: " ")
            messages.append(ChatMessage(role: .tool, text: "调用 " + spec.name + "（" + argText + "）"))
        }
        newRunner.onToolResult = { result in
            messages.append(ChatMessage(role: .tool, text: result))
        }
        newRunner.onFinish = {
            finishMessage(id: assistantID)
        }
        newRunner.onFailure = { message in
            errorText = message
            finishMessage(id: assistantID)
        }
        newRunner.confirm = { spec, args, completion in
            var lines: [String] = []
            for key in args.keys.sorted() {
                lines.append(key + "：" + (args[key] ?? ""))
            }
            pendingConfirm = PendingConfirm(title: spec.title,
                                            detail: lines.joined(separator: "\n"))
            confirmCompletion = completion
        }

        runner = newRunner
        newRunner.run(userMessage: userMessage, history: history, deepThinking: deepThinking)
    }

    private func appendToMessage(id: UUID, piece: String) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index].text += piece
    }

    private func finishMessage(id: UUID) {
        if let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index].isStreaming = false
            if messages[index].text.isEmpty {
                messages[index].text = "（没有输出，可能是上下文已满或被停止）"
            }
        }
        isGenerating = false
        persistHistory()
    }

    /// 纯聊天用的 ChatML 提示词。
    private func buildPlainPrompt() -> String {
        var prompt = ""
        prompt += "<|im_start|>system\n" + systemPrompt + "<|im_end|>\n"

        let recent = Array(messages.suffix(16))
        let lastUserID = recent.last(where: { $0.role == .user })?.id
        for message in recent {
            if message.role == .tool { continue }
            if message.isStreaming { continue }
            if message.text.isEmpty { continue }
            let role = message.role == .user ? "user" : "assistant"
            var content = message.text
            if !deepThinking && message.id == lastUserID {
                content += " /no_think"
            }
            prompt += "<|im_start|>" + role + "\n" + content + "<|im_end|>\n"
        }
        prompt += "<|im_start|>assistant\n"
        return prompt
    }
}