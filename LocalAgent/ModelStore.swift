import Foundation
import Combine

/// 可下载的模型条目。只放经过验证、手机端真能跑起来的。
struct ModelEntry: Identifiable {
    let id: String
    let title: String
    let fileName: String
    let mirrors: [String]
    let approxBytes: Int64
    let note: String

    var urls: [URL] {
        mirrors.compactMap { URL(string: $0) }
    }

    /// 只取主机名，用来在界面上说明当前在从哪个源下。
    var mirrorHosts: [String] {
        urls.map { $0.host ?? "未知源" }
    }
}

enum ModelCatalog {

    /// hf-mirror.com 放第一位：国内直连可达，支持 Range 断点续传，实测取到的是原始 GGUF 字节。
    /// huggingface.co 只作最后兜底（国内多数网络解析不了这个域名）。
    static let entries: [ModelEntry] = [
        ModelEntry(
            id: "qwen3-1.7b-q4km",
            title: "Qwen3 1.7B（Q4_K_M）",
            fileName: "Qwen3-1.7B-Q4_K_M.gguf",
            mirrors: [
                "https://hf-mirror.com/unsloth/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf",
                "https://huggingface.co/unsloth/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf"
            ],
            approxBytes: 1_107_409_472,
            note: "推荐：6GB 内存可跑，能推理，也能做单步工具调用"
        ),
        ModelEntry(
            id: "qwen3-0.6b-q8",
            title: "Qwen3 0.6B（Q8_0）",
            fileName: "Qwen3-0.6B-Q8_0.gguf",
            mirrors: [
                "https://hf-mirror.com/unsloth/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf",
                "https://huggingface.co/unsloth/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf"
            ],
            approxBytes: 639_447_744,
            note: "最小可用：出字快、占内存少，逻辑能力弱，适合先验证链路"
        )
    ]
}

/// 已落在沙盒里的模型文件。
struct InstalledModel: Identifiable {
    let url: URL
    let bytes: Int64
    let info: GGUFInfo?

    var id: String { url.path }

    var displayName: String {
        let base = url.deletingPathExtension().lastPathComponent
        if let arch = info?.architecture, let q = info?.quantization {
            return base + "（" + arch + " / " + q + "）"
        }
        return base
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// 自己发 Range 请求、边收边写 .part 文件的下载器。
/// 不用 URLSessionDownloadTask 的 resumeData：那个要服务端配合 ETag，hf-mirror 走 302 到 CDN 时经常失效。
/// 这里续传的依据就是磁盘上已经写好的字节数，杀掉 App 再进来也能接着下。
final class ModelDownloader: NSObject, ObservableObject {

    @Published private(set) var isDownloading = false
    @Published private(set) var activeEntryID: String?
    @Published private(set) var progress: Double = 0
    @Published private(set) var receivedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var statusText: String = ""
    @Published private(set) var errorText: String?
    @Published private(set) var currentHost: String = ""

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var partURL: URL?
    private var finalURL: URL?
    private var entry: ModelEntry?
    private var mirrorIndex: Int = 0
    private var triedHosts: [String] = []
    private var finishedHandler: ((URL) -> Void)?

    /// 已写入磁盘的字节数（等于续传起点 + 本次已收）。
    private var offset: Int64 = 0
    private var expectedTotal: Int64 = 0
    private var incompleteRetries: Int = 0
    private var finishing: Bool = false

    // MARK: - 对外

    func start(entry: ModelEntry, destination: URL, onFinish: @escaping (URL) -> Void) {
        cancel()
        self.entry = entry
        self.finalURL = destination
        self.partURL = destination.appendingPathExtension("part")
        self.finishedHandler = onFinish
        self.mirrorIndex = 0
        self.triedHosts = []
        self.incompleteRetries = 0
        self.finishing = false
        self.errorText = nil
        self.progress = 0
        self.receivedBytes = 0
        self.totalBytes = entry.approxBytes
        self.activeEntryID = entry.id
        self.isDownloading = true
        beginMirror()
    }

    func cancel() {
        finishing = true
        task?.cancel()
        task = nil
        try? handle?.close()
        handle = nil
        session?.invalidateAndCancel()
        session = nil
        isDownloading = false
        activeEntryID = nil
        statusText = ""
        currentHost = ""
        progress = 0
    }

    /// 磁盘上已有的半成品大小，用于界面显示「继续下载（已 X）」。
    static func partialBytes(of destination: URL) -> Int64 {
        let part = destination.appendingPathExtension("part")
        let attributes = try? FileManager.default.attributesOfItem(atPath: part.path)
        let size = attributes?[.size] as? NSNumber
        return size?.int64Value ?? 0
    }

    // MARK: - 内部

    private func beginMirror() {
        guard let entry = entry, let part = partURL else { return }
        let urls = entry.urls
        guard mirrorIndex < urls.count else {
            fail("所有下载地址都失败：" + triedHosts.joined(separator: "、"))
            return
        }

        let url = urls[mirrorIndex]
        let host = url.host ?? "未知源"
        currentHost = host
        triedHosts.append(host)

        try? FileManager.default.createDirectory(at: part.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: nil)
        if !FileManager.default.fileExists(atPath: part.path) {
            FileManager.default.createFile(atPath: part.path, contents: nil)
        }

        var resumeFrom = ModelDownloader.partialBytes(of: finalURL ?? part)
        // 半成品比整份还大，说明上次写坏了，重头来。
        if entry.approxBytes > 0 && resumeFrom > entry.approxBytes {
            try? FileManager.default.removeItem(at: part)
            FileManager.default.createFile(atPath: part.path, contents: nil)
            resumeFrom = 0
        }

        offset = resumeFrom
        expectedTotal = entry.approxBytes

        guard let fileHandle = try? FileHandle(forWritingTo: part) else {
            fail("无法写入下载文件")
            return
        }
        fileHandle.seekToEndOfFile()
        handle = fileHandle

        statusText = resumeFrom > 0
            ? "续传中：已有 " + ByteCountFormatter.string(fromByteCount: resumeFrom, countStyle: .file) + "（" + host + "）"
            : "正在连接 " + host + " …"

        var request = URLRequest(url: url)
        request.setValue("LocalAgent/0.4", forHTTPHeaderField: "User-Agent")
        if resumeFrom > 0 {
            request.setValue("bytes=" + String(resumeFrom) + "-", forHTTPHeaderField: "Range")
        }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 6
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let newSession = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        session = newSession

        let newTask = newSession.dataTask(with: request)
        task = newTask
        publishProgress()
        newTask.resume()
    }

    private func publishProgress() {
        let total = expectedTotal > 0 ? expectedTotal : (entry?.approxBytes ?? 0)
        let done = offset
        let ratio = total > 0 ? Double(done) / Double(total) : 0
        let host = currentHost
        DispatchQueue.main.async {
            self.receivedBytes = done
            self.totalBytes = total
            self.progress = min(max(ratio, 0), 1)
            self.statusText = "已下载 " + ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
                + " / " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                + (host.isEmpty ? "" : "（" + host + "）")
        }
    }

    private func fail(_ message: String) {
        finishing = true
        try? handle?.close()
        handle = nil
        session?.invalidateAndCancel()
        session = nil
        DispatchQueue.main.async {
            self.isDownloading = false
            self.activeEntryID = nil
            self.errorText = message
        }
    }

    private func finishSuccess() {
        guard !finishing else { return }
        finishing = true
        try? handle?.close()
        handle = nil
        session?.invalidateAndCancel()
        session = nil

        guard let part = partURL, let dest = finalURL else { return }
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: part, to: dest)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = dest
            try? mutable.setResourceValues(values)
        } catch {
            DispatchQueue.main.async {
                self.isDownloading = false
                self.activeEntryID = nil
                self.errorText = "保存失败：" + error.localizedDescription
            }
            return
        }

        let handler = finishedHandler
        let doneBytes = offset
        DispatchQueue.main.async {
            self.isDownloading = false
            self.activeEntryID = nil
            self.progress = 1
            self.statusText = "下载完成，共 " + ByteCountFormatter.string(fromByteCount: doneBytes, countStyle: .file)
        }
        handler?(dest)
    }

    private func handleFailure(_ error: Error, status: Int?) {
        if finishing { return }
        try? handle?.close()
        handle = nil
        session?.invalidateAndCancel()
        session = nil

        let reason: String
        if let status = status {
            reason = "HTTP " + String(status)
        } else {
            reason = friendlyMessage(for: error)
        }
        let host = currentHost

        if let entry = entry, mirrorIndex + 1 < entry.urls.count {
            DispatchQueue.main.async {
                self.statusText = host + " 失败（" + reason + "），换下一个源…"
            }
            mirrorIndex += 1
            beginMirror()
            return
        }
        fail("下载失败：" + reason + (host.isEmpty ? "" : "（" + host + "）"))
    }

    private func friendlyMessage(for error: Error) -> String {
        let nsError = error as NSError
        switch nsError.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "域名解析失败（该源在当前网络不可达）"
        case NSURLErrorCannotConnectToHost:
            return "连不上服务器"
        case NSURLErrorNotConnectedToInternet:
            return "设备没有联网"
        case NSURLErrorTimedOut:
            return "连接超时"
        case NSURLErrorNetworkConnectionLost:
            return "网络中断，已保留进度，再点一次接着下"
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
            return "TLS 握手失败"
        default:
            return error.localizedDescription
        }
    }

    /// 从 Content-Range 里解析总长度，例如 "bytes 100-999/1107409472"。
    private static func totalFromContentRange(_ value: String?) -> Int64? {
        guard let value = value else { return nil }
        guard let slash = value.lastIndex(of: "/") else { return nil }
        let tail = value[value.index(after: slash)...]
        return Int64(tail.trimmingCharacters(in: .whitespaces))
    }
}

extension ModelDownloader: URLSessionDataDelegate {

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            handleFailure(ToolError.failed("响应异常"), status: nil)
            return
        }

        switch http.statusCode {
        case 206:
            if let total = ModelDownloader.totalFromContentRange(http.value(forHTTPHeaderField: "Content-Range")) {
                expectedTotal = total
            }
            // 服务端返回的起点如果不等于我们的偏移，说明 Range 没按预期生效。
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               range.count > 7,
               let dash = range.firstIndex(of: "-") {
                let startText = range[range.index(range.startIndex, offsetBy: 6)..<dash]
                if let start = Int64(startText.trimmingCharacters(in: .whitespaces)), start != offset {
                    offset = start
                    try? handle?.truncate(atOffset: UInt64(start))
                    try? handle?.seek(toOffset: UInt64(start))
                }
            }
        case 200:
            // 服务端忽略 Range，只能整份重下。
            offset = 0
            expectedTotal = http.expectedContentLength > 0 ? http.expectedContentLength : expectedTotal
            try? handle?.truncate(atOffset: 0)
            try? handle?.seek(toOffset: 0)
        case 416:
            // 本地已有字节数已经 >= 文件长度，直接收尾。
            completionHandler(.cancel)
            finishSuccess()
            return
        default:
            completionHandler(.cancel)
            handleFailure(ToolError.failed("HTTP " + String(http.statusCode)), status: http.statusCode)
            return
        }

        publishProgress()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finishing, let fileHandle = handle else { return }
        do {
            try fileHandle.write(contentsOf: data)
        } catch {
            handleFailure(error, status: nil)
            return
        }
        offset += Int64(data.count)
        publishProgress()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if finishing { return }

        if let error = error {
            let nsError = error as NSError
            if nsError.code == NSURLErrorCancelled { return }
            handleFailure(error, status: nil)
            return
        }

        let written = offset
        if expectedTotal > 0 && written < expectedTotal {
            // 连接被服务端提前关掉，但字节是连续的，续传接着来。
            if incompleteRetries < 2 {
                incompleteRetries += 1
                try? handle?.close()
                handle = nil
                self.session?.invalidateAndCancel()
                self.session = nil
                beginMirror()
                return
            }
            fail("下载不完整（"
                 + ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
                 + " / " + ByteCountFormatter.string(fromByteCount: expectedTotal, countStyle: .file)
                 + "），再点一次会接着下")
            return
        }

        finishSuccess()
    }
}

/// 全局模型与推理状态。
final class LocalModelStore: ObservableObject {

    @Published private(set) var installed: [InstalledModel] = []
    @Published private(set) var isLoadingModel = false
    @Published private(set) var loadedName: String?
    @Published private(set) var engineError: String?
    /// grammar 约束采样是否真的可用，用真实词表试建采样器得到的结论。
    @Published private(set) var grammarReady: Bool?
    /// 因为系统内存告警被动卸载过模型，界面提示一句。
    @Published private(set) var autoUnloaded: Bool = false

    let downloader = ModelDownloader()
    let engine = LlamaEngine()

    static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Models", isDirectory: true)
    }

    init() {
        refresh()
    }

    func refresh() {
        var result: [InstalledModel] = []
        let fm = FileManager.default
        let dir = LocalModelStore.modelsDirectory
        if let items = try? fm.contentsOfDirectory(at: dir,
                                                   includingPropertiesForKeys: [.fileSizeKey],
                                                   options: [.skipsHiddenFiles]) {
            for url in items where url.pathExtension.lowercased() == "gguf" {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let info = try? GGUFInspector.inspect(url: url)
                result.append(InstalledModel(url: url, bytes: Int64(size), info: info))
            }
        }
        result.sort { $0.url.lastPathComponent < $1.url.lastPathComponent }
        installed = result
    }

    func destination(for entry: ModelEntry) -> URL {
        LocalModelStore.modelsDirectory.appendingPathComponent(entry.fileName)
    }

    /// 已经下了一半的字节数，0 表示没有半成品。
    func partialBytes(for entry: ModelEntry) -> Int64 {
        ModelDownloader.partialBytes(of: destination(for: entry))
    }

    func download(_ entry: ModelEntry) {
        guard !downloader.isDownloading else { return }
        let dest = destination(for: entry)
        downloader.start(entry: entry, destination: dest) { _ in
            DispatchQueue.main.async {
                self.refresh()
                self.load(model: dest)
            }
        }
    }

    func delete(_ model: InstalledModel) {
        if engine.currentPath == model.url.path {
            engine.unload()
            loadedName = nil
        }
        try? FileManager.default.removeItem(at: model.url)
        refresh()
    }

    /// 丢掉一份下了一半的残留。
    func discardPartial(_ entry: ModelEntry) {
        try? FileManager.default.removeItem(at: destination(for: entry).appendingPathExtension("part"))
    }

    func load(model: URL) {
        isLoadingModel = true
        engineError = nil
        autoUnloaded = false
        engine.loadAsync(url: model, threads: LlamaEngine.recommendedThreads()) { error in
            DispatchQueue.main.async {
                self.isLoadingModel = false
                if let error = error {
                    self.engineError = error.localizedDescription
                    self.loadedName = nil
                    self.grammarReady = nil
                } else {
                    self.loadedName = self.engine.describeModel()
                    self.grammarReady = self.engine.checkGrammar(AgentGrammar.json)
                }
            }
        }
    }

    /// 系统内存告警时主动卸载权重，别等被系统 kill 掉整个 App。
    func handleMemoryWarning() {
        guard engine.currentPath != nil else { return }
        engine.cancelGeneration()
        engine.unload()
        loadedName = nil
        grammarReady = nil
        autoUnloaded = true
    }

    /// 从「文件」App 拷进 Documents 的 GGUF 也会出现在这里。
    func importedFiles() -> [URL] {
        let fm = FileManager.default
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let items = try? fm.contentsOfDirectory(at: base,
                                                      includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles]) else {
            return []
        }
        return items.filter { $0.pathExtension.lowercased() == "gguf" }
    }
}