import Foundation
import Combine
import Darwin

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
                "https://modelscope.cn/models/ggml-org/Qwen3-1.7B-GGUF/resolve/master/Qwen3-1.7B-Q4_K_M.gguf",
                "https://hf-mirror.com/unsloth/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf",
                "https://huggingface.co/unsloth/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf"
            ],
            approxBytes: 1_282_439_264,
            note: "推荐：6GB 内存可跑，能推理，也能做单步工具调用"
        ),
        ModelEntry(
            id: "qwen3-0.6b-q8",
            title: "Qwen3 0.6B（Q8_0）",
            fileName: "Qwen3-0.6B-Q8_0.gguf",
            mirrors: [
                "https://modelscope.cn/models/Qwen/Qwen3-0.6B-GGUF/resolve/master/Qwen3-0.6B-Q8_0.gguf",
                "https://hf-mirror.com/unsloth/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf",
                "https://huggingface.co/unsloth/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf"
            ],
            approxBytes: 639_446_688,
            note: "最小可用：出字快、占内存少，逻辑能力弱，适合先验证链路"
        )
    ]

    static func entry(withID id: String) -> ModelEntry? {
        for entry in entries where entry.id == id {
            return entry
        }
        return nil
    }
}

/// 已落在沙盒里的模型文件。
struct InstalledModel: Identifiable {
    let url: URL
    let bytes: Int64
    let info: GGUFInfo?
    /// 还原序号后的规范文件名，如 Qwen3-0.6B-Q8_0.gguf。
    let normalizedName: String
    /// 是否为重名副本（文件名带 ` 2`、` 3` 序号）。
    let isDuplicate: Bool

    var id: String { url.path }

    var displayName: String {
        let base = (normalizedName as NSString).deletingPathExtension
        if let arch = info?.architecture, let q = info?.quantization {
            return base + "（" + arch + " / " + q + "）"
        }
        return base
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// 诊断用：Documents 下真实落盘的每个文件，含半成品 .part，便于定位文件到底落在哪个目录。
struct DiskFile: Identifiable {
    let id: String
    let name: String
    let relative: String
    let bytes: Int64
    let isDirectory: Bool
    let isSymlink: Bool

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var kindText: String {
        if isSymlink { return "替身/软链" }
        if isDirectory { return "目录" }
        return "文件"
    }
}


/// 后台可续的模型下载器。
///
/// 关键点：用「后台 URLSession 的 downloadTask」，任务由系统进程托管，
/// App 被挂起甚至被系统杀掉，下载仍在继续；任务完成时系统会唤醒 App 把文件交回来。
/// 每片只请求 16MB（Range 分片），下完立刻追加进 .part，所以：
///   1. 进度是真落盘的，杀进程也不会白下；
///   2. 用户手动暂停最多损失正在下的那一片，不会退回 0；
///   3. 断网/切 WiFi 后重新按 .part 大小发下一段。
final class ModelDownloader: NSObject, ObservableObject {

    /// 全局单例：后台事件可能在 App 重启后才送达，必须能接回同一个实例。
    static let shared = ModelDownloader()
    static let backgroundSessionID = "com.localagent.background.download"
    /// 单片大小，兼顾「暂停损失的字节」和「后台任务调度开销」。
    static let chunkBytes: Int64 = 16 * 1024 * 1024

    @Published private(set) var isDownloading = false
    @Published private(set) var activeEntryID: String?
    @Published private(set) var progress: Double = 0
    @Published private(set) var receivedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var statusText: String = ""
    @Published private(set) var errorText: String?
    @Published private(set) var currentHost: String = ""
    /// 下载真正完成时抛出目标 URL，界面据此刷新并加载模型。
    @Published private(set) var finishedURL: URL?

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var entry: ModelEntry?
    private var finalURL: URL?
    private var partURL: URL?

    /// 已确认落到 .part 的字节数，等于下一次 Range 的起点。
    private var offset: Int64 = 0
    private var expectedTotal: Int64 = 0
    private var mirrorIndex: Int = 0
    private var triedHosts: [String] = []
    private var emptyRounds: Int = 0
    private var finishing: Bool = false
    /// 系统交给我们的后台收尾回调，事件处理完必须调用，否则 App 会被强杀。
    private var pendingBackgroundHandler: (() -> Void)?

    private override init() {
        super.init()
        restoreState()
        DispatchQueue.main.async { [weak self] in
            self?.resumeBackgroundTaskIfAny()
        }
    }

    /// 冷启动后接回系统后台会话里仍在跑的下载任务。
    ///
    /// App 被系统杀掉时，后台 URLSession 的任务由系统托管、仍然存在；
    /// 重新进入 App 时先把任务捞回来，界面继续显示进度，不重新下载。
    /// 若是用户主动暂停（任务已取消），这里不会自动起新任务，保留手动「继续下载」。
    private func resumeBackgroundTaskIfAny() {
        guard let dest = finalURL, entry != nil else { return }
        guard ModelDownloader.partialBytes(of: dest) > 0 else { return }
        ensureSession().getTasksWithCompletionHandler { _, _, downloads in
            guard let existing = downloads.first else { return }
            DispatchQueue.main.async {
                self.task = existing
                self.isDownloading = true
                self.activeEntryID = self.entry?.id
                if self.statusText.isEmpty {
                    self.statusText = "后台下载进行中…"
                }
            }
        }
    }

    // MARK: - 对外

    func start(entry: ModelEntry, destination: URL) {
        cancel()
        self.entry = entry
        self.finalURL = destination
        self.partURL = destination.appendingPathExtension("part")
        self.mirrorIndex = 0
        self.triedHosts = []
        self.emptyRounds = 0
        self.finishing = false
        self.errorText = nil
        self.finishedURL = nil
        self.progress = 0
        self.receivedBytes = ModelDownloader.partialBytes(of: destination)
        self.totalBytes = entry.approxBytes
        self.activeEntryID = entry.id
        self.isDownloading = true
        saveState()
        beginChunk()
    }

    /// 暂停：已完成的片都留在 .part 里，最多损失正在下的一片。
    func cancel() {
        finishing = true
        task?.cancel()
        task = nil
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

    /// App 被后台事件唤醒时调用，重新接上会话。
    func adoptBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == ModelDownloader.backgroundSessionID else {
            completionHandler()
            return
        }
        pendingBackgroundHandler = completionHandler
        restoreState()
        let currentSession = ensureSession()
        currentSession.getTasksWithCompletionHandler { _, _, downloads in
            guard let first = downloads.first else { return }
            self.task = first
            DispatchQueue.main.async {
                self.isDownloading = true
                if self.statusText.isEmpty {
                    self.statusText = "后台下载进行中…"
                }
            }
        }
    }

    // MARK: - 会话

    private func ensureSession() -> URLSession {
        if let existing = session { return existing }
        let config = URLSessionConfiguration.background(withIdentifier: ModelDownloader.backgroundSessionID)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 6
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 1
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let created = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        session = created
        return created
    }

    // MARK: - 分片下载

    private func beginChunk() {
        guard let entry = entry, let dest = finalURL else { return }
        guard !finishing else { return }

        let urls = entry.urls
        guard mirrorIndex < urls.count else {
            fail("所有下载地址都失败：" + triedHosts.joined(separator: "、"))
            return
        }

        let url = urls[mirrorIndex]
        let host = url.host ?? "未知源"
        currentHost = host
        if !triedHosts.contains(host) {
            triedHosts.append(host)
        }

        // 起点永远是磁盘上真实写完的字节数，不信任内存状态。
        var resumeFrom = ModelDownloader.partialBytes(of: dest)
        if entry.approxBytes > 0 && resumeFrom > entry.approxBytes {
            try? FileManager.default.removeItem(at: dest.appendingPathExtension("part"))
            resumeFrom = 0
        }
        offset = resumeFrom
        expectedTotal = entry.approxBytes

        if expectedTotal > 0 && offset >= expectedTotal {
            finalizeDownload()
            return
        }

        var request = URLRequest(url: url)
        request.setValue("LocalAgent/0.6", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 60
        if resumeFrom > 0 {
            let end = resumeFrom + ModelDownloader.chunkBytes - 1
            let range = "bytes=" + String(resumeFrom) + "-" + String(end)
            request.setValue(range, forHTTPHeaderField: "Range")
        } else {
            request.setValue("bytes=0-" + String(ModelDownloader.chunkBytes - 1),
                             forHTTPHeaderField: "Range")
        }

        let currentSession = ensureSession()
        let newTask = currentSession.downloadTask(with: request)
        newTask.taskDescription = ModelDownloader.backgroundSessionID
        task = newTask
        publishProgress(done: offset, total: expectedTotal, host: host, resuming: resumeFrom > 0)
        newTask.resume()
    }

    private func publishProgress(done: Int64, total: Int64, host: String, resuming: Bool) {
        let totalValue = total > 0 ? total : (entry?.approxBytes ?? 0)
        let ratio = totalValue > 0 ? Double(done) / Double(totalValue) : 0
        let text: String
        if done <= 0 && totalValue <= 0 {
            text = "正在连接 " + host + " …"
        } else {
            text = (resuming ? "续传中 " : "已下载 ")
                + ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
                + " / " + ByteCountFormatter.string(fromByteCount: totalValue, countStyle: .file)
                + (host.isEmpty ? "" : "（" + host + "）")
        }
        DispatchQueue.main.async {
            self.receivedBytes = done
            self.totalBytes = totalValue
            self.progress = min(max(ratio, 0), 1)
            self.statusText = text
        }
    }

    // MARK: - 收尾

    private func appendChunk(at location: URL) -> Bool {
        guard let part = partURL else { return false }
        let fm = FileManager.default
        try? fm.createDirectory(at: part.deletingLastPathComponent(),
                                withIntermediateDirectories: true,
                                attributes: nil)
        if !fm.fileExists(atPath: part.path) {
            fm.createFile(atPath: part.path, contents: nil)
        }
        do {
            let reader = try FileHandle(forReadingFrom: location)
            let writer = try FileHandle(forWritingTo: part)
            writer.seekToEndOfFile()
            while true {
                let chunk = reader.readData(ofLength: 1 << 20)
                if chunk.isEmpty { break }
                writer.write(chunk)
                offset += Int64(chunk.count)
            }
            try? reader.close()
            try? writer.close()
        } catch {
            fail("写入失败：" + error.localizedDescription)
            return false
        }
        try? fm.removeItem(at: location)
        return true
    }

    private func finalizeDownload() {
        guard !finishing else { return }
        finishing = true
        task = nil
        guard let part = partURL, let dest = finalURL else {
            finishWithError("内部状态异常，请重新下载")
            return
        }
        do {
            // 收尾前核对真实落盘字节数：分片追加一旦有错位，文件看起来满了但内容是坏的。
            let partSize = (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value ?? 0
            if expectedTotal > 0 && partSize != expectedTotal {
                finishing = false
                finishWithError("下载不完整：已 \(partSize) / \(expectedTotal) 字节，已保留进度，点继续接着下")
                return
            }
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: part, to: dest)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = dest
            try? mutable.setResourceValues(values)
        } catch {
            finishWithError("保存失败：" + error.localizedDescription)
            return
        }
        clearState()
        let done = offset
        DispatchQueue.main.async {
            self.isDownloading = false
            self.activeEntryID = nil
            self.progress = 1
            self.statusText = "下载完成，共 " + ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
            self.finishedURL = dest
        }
    }

    private func finishWithError(_ message: String) {
        DispatchQueue.main.async {
            self.isDownloading = false
            self.activeEntryID = nil
            self.errorText = message
        }
    }

    private func fail(_ message: String) {
        finishing = true
        task?.cancel()
        task = nil
        finishWithError(message)
    }

    private func handleError(_ error: Error) {
        let reason = friendlyMessage(for: error)
        let host = currentHost
        guard let entry = entry else {
            finishWithError("下载中断：" + reason + "，点继续接着下")
            return
        }
        if mirrorIndex + 1 < entry.urls.count {
            DispatchQueue.main.async {
                self.statusText = host + " 失败（" + reason + "），换下一个源…"
            }
            mirrorIndex += 1
            finishing = false
            beginChunk()
            return
        }
        finishWithError("下载中断：" + reason + "，已保留进度，点继续接着下")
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
            return "网络中断"
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
            return "TLS 握手失败"
        default:
            return error.localizedDescription
        }
    }

    // MARK: - 状态持久化（App 被杀后靠它恢复）

    private var stateURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("download-state.json")
    }

    private func saveState() {
        guard let entry = entry else { return }
        let dict: [String: String] = ["entryID": entry.id, "fileName": entry.fileName]
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: []) {
            try? data.write(to: stateURL)
        }
    }

    private func clearState() {
        try? FileManager.default.removeItem(at: stateURL)
    }

    private func restoreState() {
        guard entry == nil else { return }
        guard let data = try? Data(contentsOf: stateURL) else { return }
        guard let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: String] else { return }
        guard let id = dict["entryID"] else { return }
        guard let restored = ModelCatalog.entry(withID: id) else { return }
        entry = restored
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let models = base.appendingPathComponent("Models", isDirectory: true)
        let destination = models.appendingPathComponent(restored.fileName)
        finalURL = destination
        partURL = destination.appendingPathExtension("part")
        activeEntryID = restored.id
        expectedTotal = restored.approxBytes
        totalBytes = restored.approxBytes
        offset = ModelDownloader.partialBytes(of: destination)
        receivedBytes = offset
    }
}

extension ModelDownloader: URLSessionDownloadDelegate {

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        var total = expectedTotal
        if offset + totalBytesExpectedToWrite > total {
            total = offset + totalBytesExpectedToWrite
        }
        publishProgress(done: offset + totalBytesWritten,
                        total: total,
                        host: currentHost,
                        resuming: offset > 0)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard !finishing else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0

        if status == 416 {
            // 服务端认为本地已经拿满：直接收尾。
            if let dest = finalURL {
                offset = ModelDownloader.partialBytes(of: dest)
            }
            finalizeDownload()
            return
        }

        if status == 200 && offset > 0 {
            // 服务端忽略了 Range，交回来的是整份文件，只能从 0 重来。
            offset = 0
            if let part = partURL {
                try? FileManager.default.removeItem(at: part)
            }
        }

        let before = offset
        guard appendChunk(at: location) else { return }
        let gained = offset - before
        publishProgress(done: offset, total: expectedTotal, host: currentHost, resuming: false)

        if expectedTotal > 0 && offset >= expectedTotal {
            finalizeDownload()
            return
        }

        if gained <= 0 {
            emptyRounds += 1
            if emptyRounds > 3 {
                fail("服务端没有返回新数据，已保留进度")
                return
            }
        } else {
            emptyRounds = 0
        }

        // 接着下下一片：后台被唤醒的那几十秒足够把下一个任务排进系统。
        finishing = false
        beginChunk()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finishing else { return }
        if let error = error {
            let nsError = error as NSError
            if nsError.code == NSURLErrorCancelled { return }
            handleError(error)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let handler = pendingBackgroundHandler {
            pendingBackgroundHandler = nil
            DispatchQueue.main.async {
                handler()
            }
        }
    }
}
/// 全局模型与推理状态。
final class LocalModelStore: ObservableObject {

    @Published private(set) var installed: [InstalledModel] = []
    /// Documents 下所有落盘文件（含 .part 半成品），用于排查文件落点。
    @Published private(set) var diskFiles: [DiskFile] = []
    @Published private(set) var isLoadingModel = false
    @Published private(set) var loadedName: String?
    @Published private(set) var engineError: String?
    /// 最近一次 POSIX 自检结果（fopen / 文件头），直接显示在模型页便于截图定位。
    @Published var preflightReport: String?
    /// grammar 约束采样是否真的可用，用真实词表试建采样器得到的结论。
    @Published private(set) var grammarReady: Bool?
    /// 因为系统内存告警被动卸载过模型，界面提示一句。
    @Published private(set) var autoUnloaded: Bool = false
    /// 文件删除留痕：哪一步、删了哪个文件，便于排查包为什么消失。
    @Published var auditLog: [String] = []

    let downloader = ModelDownloader.shared
    let engine = LlamaEngine()
    private var cancellables: Set<AnyCancellable> = []

    static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Models", isDirectory: true)
    }

    /// iOS「文件」App 重复拷入会给文件名追加 ` 2`、` 3` 这类序号，扩展名随之变成数字。
    /// 这里把 `xxx.gguf 2` 还原成 `xxx.gguf`；不是 GGUF 的返回 nil。
    static func normalizedGGUFName(_ component: String) -> String? {
        let lower = component.lowercased()
        if lower.hasSuffix(".gguf") {
            return component
        }
        guard let markerRange = component.range(of: ".gguf", options: .caseInsensitive) else {
            return nil
        }
        let after = component[markerRange.upperBound...]
        let trimmed = after.trimmingCharacters(in: .whitespaces)
        guard let seq = Int(trimmed), trimmed == String(seq) else {
            return nil
        }
        return String(component[..<markerRange.upperBound])
    }

    /// 把带重复序号的 GGUF 副本挪回 Models 目录并改回规范文件名；规范名已存在时不覆盖。
    private func repairDuplicates() {
        let fm = FileManager.default
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let modelsDir = LocalModelStore.modelsDirectory
        try? fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        guard let enumerator = fm.enumerator(at: base, includingPropertiesForKeys: [],
                                             options: [.skipsHiddenFiles]) else { return }
        for case let url as URL in enumerator {
            guard fm.fileExists(atPath: url.path) else { continue }
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let fileType = attrs?[.type] as? FileAttributeType
            guard fileType != .typeDirectory else { continue }
            guard let normalized = LocalModelStore.normalizedGGUFName(url.lastPathComponent) else {
                continue
            }
            let target = modelsDir.appendingPathComponent(normalized)
            guard url != target else { continue }
            guard !fm.fileExists(atPath: target.path) else { continue }
            try? fm.moveItem(at: url, to: target)
        }
    }

    init() {
        refresh()
        // 后台下载完成（包括 App 被杀后由系统唤醒的那次）要在这里落地：刷新列表并自动加载。
        downloader.$finishedURL
            .receive(on: DispatchQueue.main)
            .sink { url in
                guard let url = url else { return }
                self.refresh()
                self.load(model: url)
            }
            .store(in: &cancellables)
    }

    func refresh() {
        repairDuplicates()
        var installedResult: [InstalledModel] = []
        var diskResult: [DiskFile] = []
        let fm = FileManager.default
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let basePath = base.standardizedFileURL.path

        // 递归扫 Documents：模型可能在 Models 子目录，也可能被手动放到根目录；
        // 同时把 .part 半成品列出来，方便判断文件到底落在哪、下了多少。
        if let enumerator = fm.enumerator(at: base,
                                          includingPropertiesForKeys: [],
                                          options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                guard fm.fileExists(atPath: url.path) else { continue }
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let fileType = attrs?[.type] as? FileAttributeType
                let isDir = fileType == .typeDirectory
                let isSymlink = false

                var rel = url.path
                if let range = rel.range(of: basePath) {
                    rel = String(rel[range.upperBound...])
                }
                if rel.hasPrefix("/") { rel.removeFirst() }

                diskResult.append(DiskFile(id: url.path,
                                           name: url.lastPathComponent,
                                           relative: rel,
                                           bytes: Int64(size),
                                           isDirectory: isDir,
                                           isSymlink: isSymlink))
                // 只把普通文件当模型，目录和软链不进已安装列表。
                if !isDir, !isSymlink,
                   let normalized = LocalModelStore.normalizedGGUFName(url.lastPathComponent) {
                    let info = try? GGUFInspector.inspect(url: url)
                    let duplicate = url.lastPathComponent != normalized
                    let model = InstalledModel(url: url,
                                               bytes: Int64(size),
                                               info: info,
                                               normalizedName: normalized,
                                               isDuplicate: duplicate)
                    // 同名副本保留在列表里并标注，方便手动删除回收空间；规范文件排在前面。
                    installedResult.append(model)
                }
            }
        }
        installedResult.sort { a, b in
            if a.isDuplicate != b.isDuplicate { return !a.isDuplicate }
            return a.url.lastPathComponent < b.url.lastPathComponent
        }
        diskResult.sort { $0.relative < $1.relative }
        installed = installedResult
        diskFiles = diskResult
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
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true,
                                                 attributes: nil)
        downloader.start(entry: entry, destination: dest)
    }

    func delete(_ model: InstalledModel) {
        if engine.currentPath == model.url.path {
            engine.unload()
            loadedName = nil
        }
        engineError = nil
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
        auditLog.insert("[\(stamp)] 手动删除 \(model.url.lastPathComponent)（\(model.sizeText)）", at: 0)
        try? FileManager.default.removeItem(at: model.url)
        refresh()
    }

    /// 离开页面再回来时，清掉上一次遗留的红字报错。
    func dismissError() {
        engineError = nil
    }

    /// 丢掉一份下了一半的残留。
    func discardPartial(_ entry: ModelEntry) {
        try? FileManager.default.removeItem(at: destination(for: entry).appendingPathExtension("part"))
    }

    /// 绕过 FileManager，直接用 POSIX fopen 试开文件并读文件头。
    /// FileManager 能看到、但 fopen 打不开时，就能把真实 errno 和头字节留在屏幕上。
    func preflight(_ model: InstalledModel) {
        preflightReport = preflightOpen(model.url)
    }

    private func preflightOpen(_ url: URL) -> String {
        let fm = FileManager.default
        let resolved = url.resolvingSymlinksInPath()
        var report: [String] = []
        let path = resolved.path
        report.append("路径: \(path)")
        report.append("fileExists: \(fm.fileExists(atPath: path))")
        if let attrs = try? fm.attributesOfItem(atPath: path) {
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let type = attrs[.type] as? FileAttributeType
            report.append("大小: \(size) 字节")
            report.append("类型: \(type == .typeDirectory ? "目录" : "普通文件")")
        } else {
            report.append("读属性失败")
        }
        errno = 0
        guard let fp = fopen(path, "rb") else {
            report.append("fopen 失败 errno=\(errno) \(String(cString: strerror(errno)))")
            return report.joined(separator: "；")
        }
        var buf = [UInt8](repeating: 0, count: 4)
        let read = fread(&buf, 1, 4, fp)
        fclose(fp)
        let hex = buf.map { String(format: "%02x", $0) }.joined(separator: " ")
        let ascii = String(bytes: buf, encoding: .ascii) ?? "?"
        report.append("fopen 成功，读到 \(read) 字节，头 4 字节: \(hex)（\(ascii)）")
        return report.joined(separator: "；")
    }

    func load(model: URL) {
        isLoadingModel = true
        engineError = nil
        autoUnloaded = false

        let fm = FileManager.default
        let resolved = model.resolvingSymlinksInPath()

        // 文件已不在磁盘上（重装/被清理）时，不要把路径丢给 llama 去报“No such file”。
        guard fm.fileExists(atPath: resolved.path) else {
            refresh()
            DispatchQueue.main.async {
                self.isLoadingModel = false
                self.engineError = "模型文件已不存在，请在列表里重新下载"
            }
            return
        }

        let attrs = try? fm.attributesOfItem(atPath: resolved.path)
        let actualSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let fileType = attrs?[.type] as? FileAttributeType
        if fileType == .typeDirectory {
            DispatchQueue.main.async {
                self.isLoadingModel = false
                self.engineError = "选中的是目录，不是模型文件"
            }
            return
        }

        // 加载前先核对文件大小：下载不完整时 llama 只会报笼统的加载失败，
        // 这里先给出明确结论，并且不自动删除文件，让主人自己决定重下。
        let normalizedName = LocalModelStore.normalizedGGUFName(resolved.lastPathComponent) ?? resolved.lastPathComponent
        let expectedSize = ModelCatalog.entries.first(where: { $0.fileName == normalizedName })?.approxBytes ?? 0
        if expectedSize > 0, actualSize != expectedSize {
            DispatchQueue.main.async {
                self.isLoadingModel = false
                self.engineError = "文件大小不符：实际 \(actualSize) 字节，应为 \(expectedSize) 字节，可能下载不完整；可点删除后重新下载"
            }
            return
        }

        // 加载前先用 POSIX 自检：FileManager 看得到不代表 fopen 能打开，
        // 这里把 errno 和文件头字节留到屏幕上，避免内核只回一句笼统的失败。
        let report = preflightOpen(resolved)
        preflightReport = report
        if report.contains("fopen 失败") {
            DispatchQueue.main.async {
                self.isLoadingModel = false
                self.engineError = "自检未通过：" + report
            }
            return
        }

        engine.loadAsync(url: resolved, threads: LlamaEngine.recommendedThreads()) { error in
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
        return items.filter { LocalModelStore.normalizedGGUFName($0.lastPathComponent) != nil }
    }
}