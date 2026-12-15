import SwiftUI

struct ChatMessage: Identifiable {
    enum Role {
        case user
        case assistant
    }

    let id = UUID()
    let role: Role
    var text: String
    var isStreaming: Bool = false
}

struct ChatView: View {

    @ObservedObject var store: LocalModelStore

    @State private var messages: [ChatMessage] = []
    @State private var input: String = ""
    @State private var isGenerating: Bool = false
    @State private var errorText: String?
    @State private var deepThinking: Bool = false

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
    }

    // MARK: - 片段

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(modelReady ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(modelReady ? (store.loadedName ?? "模型已加载") : "未加载模型")
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            if isGenerating {
                Button("停止") {
                    store.engine.cancelGeneration()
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
                LazyVStack(alignment: .leading, spacing: 12) {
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
                 ? "直接提问，模型在你的手机 CPU/GPU 上逐字生成。"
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
                Text(message.text.isEmpty ? "…" : message.text)
                    .font(.body)
                    .textSelection(.enabled)
                if message.isStreaming {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .frame(width: 60)
                }
            }
            .padding(10)
            .background(message.role == .user ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12))
            .cornerRadius(10)
            if message.role == .assistant { Spacer(minLength: 40) }
        }
    }

    private var inputBar: some View {
        VStack(spacing: 6) {
            HStack {
                Toggle("深度思考", isOn: $deepThinking)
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

    private var canSend: Bool {
        modelReady && !isGenerating && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func scrollToBottom(proxy: ScrollViewProxy) {
        guard let last = messages.last else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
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
        messages.append(ChatMessage(role: .user, text: text))
        messages.append(ChatMessage(role: .assistant, text: "", isStreaming: true))
        let assistantID = messages[messages.count - 1].id
        isGenerating = true

        let prompt = buildPrompt()
        store.engine.generate(prompt: prompt,
                              maxTokens: 512,
                              temperature: 0.7,
                              topK: 40,
                              topP: 0.95,
                              onToken: { piece in
            appendToMessage(id: assistantID, piece: piece)
        }, onDone: { _ in
            finishMessage(id: assistantID)
        }, onError: { error in
            errorText = error.localizedDescription
            finishMessage(id: assistantID)
        })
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
    }

    /// Qwen3 用 ChatML 模板，这里手写，避免依赖 llama_chat_apply_template 的行为差异。
    private func buildPrompt() -> String {
        var prompt = ""
        prompt += "<|im_start|>system\n" + systemPrompt + "<|im_end|>\n"

        // 只带最近 8 轮，控制上下文长度。
        let recent = Array(messages.suffix(16))
        let lastUserID = recent.last(where: { $0.role == .user })?.id
        for message in recent {
            if message.isStreaming { continue }
            if message.text.isEmpty { continue }
            let role = message.role == .user ? "user" : "assistant"
            var content = message.text
            // Qwen3 的关闭思考开关要挂在用户消息末尾，写在 system 里不生效。
            if !deepThinking && message.id == lastUserID {
                content += " /no_think"
            }
            prompt += "<|im_start|>" + role + "\n" + content + "<|im_end|>\n"
        }
        prompt += "<|im_start|>assistant\n"
        return prompt
    }
}