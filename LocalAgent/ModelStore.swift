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
}

enum ModelCatalog {
    static let entries: [ModelEntry] = [
        ModelEntry(
            id: "qwen3-1.7b-q4km",
            title: "Qwen3 1.7B（Q4_K_M）",
            fileName: "Qwen3-1.7B-Q4_K_M.gguf",
            mirrors: [
                "https://huggingface.co/unsloth/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf",
                "https://hf-mirror.com/unsloth/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf"
            ],
            approxBytes: 1_100_000_000,
            note: "推荐：6GB 内存可跑，能推理，也能做单步工具调用"
        ),
        ModelEntry(
            id: "qwen3-0.6b-q8",
            title: "Qwen3 0.6B（Q8_0）",
            fileName: "Qwen3-0.6B-Q8_0.gguf",
            mirrors: [
                "https://huggingface.co/unsloth/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf",
                "https://hf-mirror.com/unsloth/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf"
            ],
            approxBytes: 640_000_000,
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

/// 负责下载 GGUF 到 App 沙盒，带进度与断点续传数据。
final class ModelDownloader: NSObject, ObservableObject {
    @Published private(set) var isDownloading = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var receivedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var statusText: String = ""
    @Published private(set) var errorText: String?

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var destination: URL?
    private var resumeData: Data?
    private var finishedHandler: ((URL) -> Void)?

    func start(entry: ModelEntry, destination: URL, onFinish: @escaping (URL) -> Void) {
        cancel()
        errorText = nil
        progress = 0
        receivedBytes = 0
        totalBytes = entry.approxBytes
        statusText = "正在连接…"
        self.destination = destination
        self.finishedHandler = onFinish

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 6
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        session = s

        var request: URLRequest?
        for url in entry.urls {
            var r = URLRequest(url: url)
            r.httpMethod = "GET"
            request = r
            break
        }
        guard let req = request else {
            errorText = "下载地址无效"
            return
        }

        let t: URLSessionDownloadTask
        if let data = resumeData {
            t = s.downloadTask(withResumeData: data)
        } else {
            t = s.downloadTask(with: req)
        }
        task = t
        isDownloading = true
        t.resume()
    }

    func cancel() {
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        isDownloading = false
        statusText = ""
        DispatchQueue.main.async {
            self.progress = 0
        }
    }

    private func fail(_ message: String) {
        DispatchQueue.main.async {
            self.isDownloading = false
            self.errorText = message
            self.statusText = ""
        }
    }
}

extension ModelDownloader: URLSessionDownloadDelegate {

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : self.totalBytes
        let ratio = expected > 0 ? Double(totalBytesWritten) / Double(expected) : 0
        DispatchQueue.main.async {
            self.receivedBytes = totalBytesWritten
            self.totalBytes = expected
            self.progress = min(max(ratio, 0), 1)
            self.statusText = "已下载 " + ByteCountFormatter.string(fromByteCount: totalBytesWritten, countStyle: .file)
                + " / " + ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let dest = destination else { return }
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: nil)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = dest
            try? mutable.setResourceValues(values)

            let handler = finishedHandler
            DispatchQueue.main.async {
                self.isDownloading = false
                self.progress = 1
                self.statusText = "下载完成"
            }
            handler?(dest)
        } catch {
            fail("保存失败：" + error.localizedDescription)
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error = error else { return }
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled {
            if let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                resumeData = data
            }
            return
        }
        fail("下载失败：" + error.localizedDescription)
    }
}

/// 全局模型与推理状态。
final class LocalModelStore: ObservableObject {

    @Published private(set) var installed: [InstalledModel] = []
    @Published private(set) var isLoadingModel = false
    @Published private(set) var loadedName: String?
    @Published private(set) var engineError: String?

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

    func download(_ entry: ModelEntry) {
        let dest = LocalModelStore.modelsDirectory.appendingPathComponent(entry.fileName)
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

    func load(model: URL) {
        isLoadingModel = true
        engineError = nil
        engine.loadAsync(url: model, threads: LlamaEngine.recommendedThreads()) { error in
            DispatchQueue.main.async {
                self.isLoadingModel = false
                if let error = error {
                    self.engineError = error.localizedDescription
                    self.loadedName = nil
                } else {
                    self.loadedName = self.engine.describeModel()
                }
            }
        }
    }

    /// 从「文件」App 拷进 Documents 的 GGUF 也会出现在这里，加载需要用户点一下。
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