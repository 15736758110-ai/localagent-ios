import Foundation
import Darwin
import llama

enum LlamaEngineError: LocalizedError {
    case modelLoadFailed(String, detail: String?)
    case contextCreateFailed
    case notLoaded
    case decodeFailed(Int32, detail: String? = nil)

    var errorDescription: String? {
        switch self {
        case .modelLoadFailed(let path, let detail):
            var text = "模型加载失败：" + path
            if let detail = detail, !detail.isEmpty {
                text += "（" + detail + "）"
            }
            return text
        case .contextCreateFailed:
            return "推理上下文创建失败（内存不足或量化不受支持）"
        case .notLoaded:
            return "尚未加载模型"
        case .decodeFailed(let code, let detail):
            var text = "推理执行失败，错误码 " + String(code)
            if let detail = detail, !detail.isEmpty {
                text += "（" + detail + "）"
            }
            return text
        }
    }
}

/// 捕获 llama.cpp 回调里的最近几行日志，加载失败时回传给界面，
/// 否则只能看到一句笼统的“模型加载失败”，定位不到真实原因。
private final class EngineLogCapture {
    static let shared = EngineLogCapture()
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ text: String) {
        lock.lock()
        lines.append(text)
        if lines.count > 16 { lines.removeFirst(lines.count - 16) }
        lock.unlock()
    }

    func clear() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }

    func recent() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}

private let engineLogCallback: ggml_log_callback = { level, text, userData in
    guard let text = text else { return }
    let line = String(cString: text)
    guard let ctx = userData else { return }
    // DEBUG 太吵，INFO/WARN/ERROR/CONT 都保留。
    if level.rawValue < 2 { return }
    let capture = Unmanaged<EngineLogCapture>.fromOpaque(ctx).takeUnretainedValue()
    capture.append(line)
}

/// 端侧推理引擎。加载一次模型，之后按轮次流式生成。
/// 全部重活跑在私有串行队列上，回调统一切回主线程。
final class LlamaEngine {

    private var model: OpaquePointer?
    private var ctx: OpaquePointer?
    private var vocab: OpaquePointer?
    private let queue = DispatchQueue(label: "localagent.llama.engine", qos: .userInitiated)
    private let stateLock = NSLock()
    private var cancelFlag = false
    private var nCtxValue: Int32 = 4096

    private(set) var currentPath: String?

    var isLoaded: Bool {
        stateLock.lock()
        let value = (ctx != nil)
        stateLock.unlock()
        return value
    }

    init() {
        let ctx = Unmanaged.passUnretained(EngineLogCapture.shared).toOpaque()
        llama_log_set(engineLogCallback, ctx)
    }

    /// A15 六个核心，留两个给系统，避免整机卡顿。
    static func recommendedThreads() -> Int32 {
        let n = ProcessInfo.processInfo.activeProcessorCount
        let usable = max(2, min(6, n - 2))
        return Int32(usable)
    }

    // MARK: - 生命周期

    func loadAsync(url: URL, threads: Int32, completion: @escaping (Error?) -> Void) {
        queue.async {
            var result: Error?
            do {
                try self.loadSync(url: url, threads: threads)
            } catch {
                result = error
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func loadSync(url: URL, threads: Int32) throws {
        unloadSync()
        EngineLogCapture.shared.clear()

        // iOS 上 Metal 首次解码有可能直接 abort 进程（加载能过、一推理就闪退），
        // 先用纯 CPU 保证链路不崩；0.6B/1.7B 在 A15 上 CPU 也能出字。
        var loadedModel = loadModel(path: url.path, gpuLayers: 0)
        guard let modelPtr = loadedModel else {
            throw LlamaEngineError.modelLoadFailed(url.lastPathComponent, detail: EngineLogCapture.shared.recent())
        }

        guard let vocabPtr = llama_model_get_vocab(modelPtr) else {
            llama_model_free(modelPtr)
            throw LlamaEngineError.modelLoadFailed(url.lastPathComponent, detail: EngineLogCapture.shared.recent())
        }

        var cparams = llama_context_default_params()
        cparams.n_ctx = UInt32(nCtxValue)
        // n_batch 是单次 decode 能接收的逻辑上限；上下文长了提示词会超过 512，
        // 报 "n_tokens exceeds n_batch"。放到与上下文同宽，内部再按 n_ubatch 拆成小片。
        cparams.n_batch = UInt32(nCtxValue)
        cparams.n_ubatch = 512
        cparams.n_threads = threads
        cparams.n_threads_batch = threads
        // 不用量化 KV：V cache 量化要求开 Flash Attention，CPU 回退路径上会直接初始化失败，
        // 用 F16 换稳定性，2048 上下文常驻约 230MB。

        var contextPtr = llama_init_from_model(modelPtr, cparams)
        if contextPtr == nil {
            // GPU 路径可能因为显存不足失败，退回 CPU 重建。
            llama_model_free(modelPtr)
            guard let cpuModel = loadModel(path: url.path, gpuLayers: 0) else {
                throw LlamaEngineError.contextCreateFailed
            }
            guard let cpuVocab = llama_model_get_vocab(cpuModel) else {
                llama_model_free(cpuModel)
                throw LlamaEngineError.contextCreateFailed
            }
            contextPtr = llama_init_from_model(cpuModel, cparams)
            guard let finalCtx = contextPtr else {
                llama_model_free(cpuModel)
                throw LlamaEngineError.contextCreateFailed
            }
            stateLock.lock()
            model = cpuModel
            vocab = cpuVocab
            ctx = finalCtx
            currentPath = url.path
            stateLock.unlock()
            return
        }

        stateLock.lock()
        model = modelPtr
        vocab = vocabPtr
        ctx = contextPtr
        currentPath = url.path
        stateLock.unlock()
    }

    private func loadModel(path: String, gpuLayers: Int32) -> OpaquePointer? {
        _ = LlamaRuntime.isLinked
        var mparams = llama_model_default_params()
        mparams.n_gpu_layers = gpuLayers
        errno = 0
        let loaded = path.withCString { cpath -> OpaquePointer? in
            llama_model_load_from_file(cpath, mparams)
        }
        if loaded == nil {
            let reason = String(cString: strerror(errno))
            EngineLogCapture.shared.append("open errno=\(errno) \(reason)")
        }
        return loaded
    }

    func unload() {
        queue.async {
            self.unloadSync()
        }
    }

    private func unloadSync() {
        stateLock.lock()
        let oldCtx = ctx
        let oldModel = model
        ctx = nil
        model = nil
        vocab = nil
        currentPath = nil
        stateLock.unlock()

        if let c = oldCtx { llama_free(c) }
        if let m = oldModel { llama_model_free(m) }
    }

    func cancelGeneration() {
        stateLock.lock()
        cancelFlag = true
        stateLock.unlock()
    }

    /// 自检：拿真实词表试建一个 grammar 采样器，能建出来才说明约束采样可用。
    func checkGrammar(_ grammar: String) -> Bool {
        stateLock.lock()
        let localVocab = vocab
        stateLock.unlock()
        guard let vocabPtr = localVocab else { return false }

        let sampler = grammar.withCString { grammarCString in
            "root".withCString { rootCString in
                llama_sampler_init_grammar(vocabPtr, grammarCString, rootCString)
            }
        }
        guard let sampler = sampler else { return false }
        llama_sampler_free(sampler)
        return true
    }

    private var isCancelled: Bool {
        stateLock.lock()
        let value = cancelFlag
        stateLock.unlock()
        return value
    }

    func describeModel() -> String {
        stateLock.lock()
        let m = model
        stateLock.unlock()
        guard let modelPtr = m else { return "未加载" }

        var buf = [CChar](repeating: 0, count: 256)
        let n = buf.withUnsafeMutableBufferPointer { p in
            llama_model_desc(modelPtr, p.baseAddress, 256)
        }
        let desc = n > 0 ? String(cString: buf) : "GGUF 模型"
        let size = llama_model_size(modelPtr)
        let params = llama_model_n_params(modelPtr)
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        let paramText = String(format: "%.2f", Double(params) / 1_000_000_000.0)
        return desc + " · " + sizeText + " · " + paramText + "B 参数"
    }

    // MARK: - 生成

    /// 单轮流式生成。onToken 逐片回调，onDone 收尾给出全文。
    func generate(prompt: String,
                  maxTokens: Int,
                  temperature: Float,
                  topK: Int32,
                  topP: Float,
                  grammar: String? = nil,
                  onToken: @escaping (String) -> Void,
                  onDone: @escaping (String) -> Void,
                  onError: @escaping (Error) -> Void) {

        queue.async {
            self.stateLock.lock()
            self.cancelFlag = false
            let localCtx = self.ctx
            let localVocab = self.vocab
            let limit = Int(self.nCtxValue)
            self.stateLock.unlock()

            guard let contextPtr = localCtx, let vocabPtr = localVocab else {
                DispatchQueue.main.async { onError(LlamaEngineError.notLoaded) }
                return
            }

            // 每轮都从干净的 KV 开始：完整对话提示词已经在 prompt 里，
            // 不清空的话上一轮的缓存会让新一批 token 位置续接错位，报无效批次。
            if let mem = llama_get_memory(contextPtr) {
                llama_memory_clear(mem, true)
            }

            var allTokens = self.tokenize(prompt, vocab: vocabPtr, addSpecial: true)
            if allTokens.isEmpty {
                DispatchQueue.main.async {
                    onError(LlamaEngineError.decodeFailed(-1, detail: "分词结果为空"))
                }
                return
            }

            // 提示词过长时保留尾部（最近的对话），把开头切掉。
            let budget = limit - maxTokens - 8
            if budget > 0 && allTokens.count > budget {
                allTokens = Array(allTokens.suffix(budget))
            }

            // 提示词一次性喂入；n_batch 已放到上下文同宽，内部按 n_ubatch 自动拆片续接 KV。
            let rc: Int32 = allTokens.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                let batch = llama_batch_get_one(base, Int32(buf.count))
                return llama_decode(contextPtr, batch)
            }
            if rc != 0 {
                DispatchQueue.main.async {
                    onError(LlamaEngineError.decodeFailed(rc, detail: EngineLogCapture.shared.recent()))
                }
                return
            }

            let sparams = llama_sampler_chain_default_params()
            guard let chain = llama_sampler_chain_init(sparams) else {
                DispatchQueue.main.async { onError(LlamaEngineError.decodeFailed(-2)) }
                return
            }
            llama_sampler_chain_add(chain, llama_sampler_init_top_k(topK))
            llama_sampler_chain_add(chain, llama_sampler_init_top_p(topP, 1))
            llama_sampler_chain_add(chain, llama_sampler_init_temp(temperature))
            // grammar 采样器接在温度之后、抽样之前，把输出形态焊死。
            if let grammarText = grammar {
                let grammarSampler = grammarText.withCString { grammarCString in
                    "root".withCString { rootCString in
                        llama_sampler_init_grammar(vocabPtr, grammarCString, rootCString)
                    }
                }
                if let grammarSampler = grammarSampler {
                    llama_sampler_chain_add(chain, grammarSampler)
                }
            }
            llama_sampler_chain_add(chain, llama_sampler_init_dist(UInt32.random(in: 0...UInt32.max)))
            defer { llama_sampler_free(chain) }

            var output = ""
            var pendingBytes: [UInt8] = []
            var generated = 0
            var occupied = allTokens.count

            while generated < maxTokens {
                if self.isCancelled { break }
                if occupied >= limit - 1 { break }

                let tokenID = llama_sampler_sample(chain, contextPtr, -1)
                if llama_vocab_is_eog(vocabPtr, tokenID) { break }
                llama_sampler_accept(chain, tokenID)

                let bytes = self.pieceBytes(token: tokenID, vocab: vocabPtr)
                pendingBytes.append(contentsOf: bytes)

                if let text = String(bytes: pendingBytes, encoding: .utf8) {
                    pendingBytes.removeAll()
                    if !text.isEmpty {
                        output += text
                        DispatchQueue.main.async { onToken(text) }
                    }
                } else if pendingBytes.count > 8 {
                    // 卡住的非法字节，按替换字符吐出去，别让界面停住。
                    let text = String(decoding: pendingBytes, as: UTF8.self)
                    pendingBytes.removeAll()
                    output += text
                    DispatchQueue.main.async { onToken(text) }
                }

                var next = [tokenID]
                let rc: Int32 = next.withUnsafeMutableBufferPointer { buf -> Int32 in
                    guard let base = buf.baseAddress else { return -1 }
                    let batch = llama_batch_get_one(base, 1)
                    return llama_decode(contextPtr, batch)
                }
                if rc != 0 { break }

                generated += 1
                occupied += 1
            }

            let finalText = self.stripThink(output)
            DispatchQueue.main.async { onDone(finalText) }
        }
    }

    // MARK: - 编解码

    private func tokenize(_ text: String, vocab: OpaquePointer, addSpecial: Bool) -> [llama_token] {
        var cText = Array(text.utf8CString)
        if cText.isEmpty { return [] }
        let textLength = Int32(cText.count - 1)
        var capacity = cText.count + 32
        var tokens = [llama_token](repeating: 0, count: capacity)
        var produced: Int32 = 0

        cText.withUnsafeBufferPointer { src in
            tokens.withUnsafeMutableBufferPointer { dst in
                produced = llama_tokenize(vocab,
                                          src.baseAddress,
                                          textLength,
                                          dst.baseAddress,
                                          Int32(capacity),
                                          addSpecial,
                                          true)
            }
        }

        if produced < 0 {
            capacity = Int(-produced) + 8
            tokens = [llama_token](repeating: 0, count: capacity)
            cText.withUnsafeBufferPointer { src in
                tokens.withUnsafeMutableBufferPointer { dst in
                    produced = llama_tokenize(vocab,
                                              src.baseAddress,
                                              textLength,
                                              dst.baseAddress,
                                              Int32(capacity),
                                              addSpecial,
                                              true)
                }
            }
        }

        if produced <= 0 { return [] }
        return Array(tokens.prefix(Int(produced)))
    }

    /// 去掉 Qwen3 思考段 `<think>...</think>`，以及没闭合的半截 `<think>` / 残留 `</think>`。
    private func stripThink(_ text: String) -> String {
        var result = text
        if let regex = try? NSRegularExpression(pattern: "<think>[\\s\\S]*?</think>", options: []) {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
        }
        if let openRange = result.range(of: "<think>") {
            result = String(result[openRange.upperBound...])
        }
        // 上一段没闭合时，结尾可能单独留下 `</think>`，一并清掉。
        result = result.replacingOccurrences(of: "</think>", with: "")
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func pieceBytes(token: llama_token, vocab: OpaquePointer) -> [UInt8] {
        var buf = [CChar](repeating: 0, count: 512)
        let n = buf.withUnsafeMutableBufferPointer { p -> Int32 in
            llama_token_to_piece(vocab, token, p.baseAddress, 512, 0, false)
        }
        if n <= 0 { return [] }
        return buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }
    }
}