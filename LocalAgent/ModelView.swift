import SwiftUI

struct ModelView: View {

    @ObservedObject var store: LocalModelStore
    @ObservedObject var downloader: ModelDownloader

    @State private var customURL: String = ""
    @State private var customError: String?
    @State private var pendingDelete: InstalledModel?

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("推荐模型")) {
                    ForEach(ModelCatalog.entries) { entry in
                        catalogRow(entry)
                    }
                }

                Section(header: Text("自定义下载地址")) {
                    TextField("https://某个镜像/xxx.gguf", text: $customURL)
                        .font(.footnote)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.URL)
                    if let error = customError {
                        Text(error)
                            .font(.caption2)
                            .foregroundColor(.red)
                    }
                    Button("用这个地址下载") {
                        startCustomDownload()
                    }
                    .font(.caption)
                    .disabled(customURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || downloader.isDownloading)
                    Text("不想用内置源时，自己粘一个直链，App 会按同样流程下载、校验、加载。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("已安装")) {
                    if store.installed.isEmpty {
                        Text("还没有模型文件")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(store.installed) { model in
                            installedRow(model)
                        }
                    }
                }

                Section(header: Text("磁盘文件（诊断）")) {
                    if store.diskFiles.isEmpty {
                        Text("Documents 目录下没有任何文件")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(store.diskFiles) { file in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.relative)
                                    .font(.caption)
                                    .lineLimit(2)
                                HStack {
                                    Text(file.sizeText)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                    Text(file.kindText)
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                    }
                }

                Section(header: Text("运行状态")) {
                    StatusRow(title: "推理内核", detail: LlamaRuntime.isLinked ? "llama.cpp 已链接" : "未链接")
                    StatusRow(title: "当前模型", detail: store.loadedName ?? (store.isLoadingModel ? "加载中…" : "未加载"))
                    StatusRow(title: "Agent 语法约束", detail: grammarStatus)
                    if let error = store.engineError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }

                Section(header: Text("文件删除留痕")) {
                    if store.auditLog.isEmpty {
                        Text("暂无删除记录")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(store.auditLog, id: \.self) { line in
                            Text(line).font(.caption)
                        }
                    }
                }

                Section(header: Text("内核信息")) {
                    Text(LlamaRuntime.shortInfo)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(4)
                }

                Section(header: Text("手动放模型")) {
                    Text("GGUF 也可以自己拷进来：用「文件」App 或电脑的文件共享，把 .gguf 放到「本地智能体」的 Documents/Models 目录，然后回到这一页点「加载」。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("模型")
            .onAppear {
                store.refresh()
                store.dismissError()
            }
            .alert(item: $pendingDelete) { model in
                Alert(title: Text("删除这个模型？"),
                      message: Text("将删除 " + model.displayName + "（" + model.sizeText + "），删除后需要重新下载。"),
                      primaryButton: .destructive(Text("删除")) {
                          store.delete(model)
                      },
                      secondaryButton: .cancel(Text("取消")))
            }
        }
        .navigationViewStyle(.stack)
    }

    private func catalogRow(_ entry: ModelEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.subheadline)
                    Text(entry.note)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: entry.approxBytes, countStyle: .file))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if isActiveDownload(entry) {
                Text("可切后台或退出 App，下载由系统继续")
                    .font(.caption2)
                    .foregroundColor(.green)
                ProgressView(value: downloader.progress)
                Text(downloader.statusText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Button("暂停（最多丢 16MB）") {
                    downloader.cancel()
                }
                .font(.caption)
                .foregroundColor(.red)
            } else if alreadyInstalled(entry) {
                Text("已下载")
                    .font(.caption)
                    .foregroundColor(.green)
            } else {
                if store.partialBytes(for: entry) > 0 {
                    Text("有半成品 " + ByteCountFormatter.string(fromByteCount: store.partialBytes(for: entry), countStyle: .file) + "，点继续接着下")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                HStack(spacing: 14) {
                    Button(store.partialBytes(for: entry) > 0 ? "继续下载" : "下载") {
                        store.download(entry)
                    }
                    .font(.caption)
                    .disabled(downloader.isDownloading)

                    if store.partialBytes(for: entry) > 0 {
                        Button("丢掉半成品") {
                            store.discardPartial(entry)
                        }
                        .font(.caption)
                        .foregroundColor(.red)
                    }
                }
                if !downloader.isDownloading, let error = downloader.errorText {
                    Text(error)
                        .font(.caption2)
                        .foregroundColor(.red)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func installedRow(_ model: InstalledModel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.displayName)
                .font(.subheadline)
                .lineLimit(2)
            HStack(spacing: 8) {
                Text(model.sizeText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                if model.isDuplicate {
                    Text("重复副本，可删除")
                        .font(.caption2)
                        .foregroundColor(.orange)
                } else if let info = model.info {
                    Text(info.oneLineSummary)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    Text("元数据读取失败")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
            HStack(spacing: 22) {
                Button(store.isLoadingModel ? "加载中…" : "加载") {
                    store.load(model: model.url)
                }
                .font(.caption)
                .disabled(store.isLoadingModel)

                Button("自检") {
                    store.preflight(model)
                }
                .font(.caption)

                Spacer()

                Button("删除") {
                    pendingDelete = model
                }
                .font(.caption)
                .foregroundColor(.red)
            }
            if let report = store.preflightReport {
                Text(report)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .lineLimit(4)
            }
            if store.isLoadingModel {
                ProgressView()
                    .progressViewStyle(.linear)
                Text("正在把模型载入内存，首次较慢，停在本页等待即可")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var grammarStatus: String {
        guard let ready = store.grammarReady else { return "待模型加载" }
        return ready ? "可用（JSON 已锁定）" : "不可用，会降级成自由输出"
    }

    private func alreadyInstalled(_ entry: ModelEntry) -> Bool {
        store.installed.contains {
            LocalModelStore.normalizedGGUFName($0.url.lastPathComponent) == entry.fileName
        }
    }

    private func isActiveDownload(_ entry: ModelEntry) -> Bool {
        downloader.isDownloading && downloader.activeEntryID == entry.id
    }

    private func startCustomDownload() {
        let trimmed = customURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            customError = "地址格式不对，要以 https:// 开头"
            return
        }
        var name = url.lastPathComponent
        if name.isEmpty || !name.lowercased().hasSuffix(".gguf") {
            name = "custom-" + String(Int(Date().timeIntervalSince1970)) + ".gguf"
            customError = "地址里看不出文件名，已按 " + name + " 保存"
        } else {
            customError = nil
        }
        let entry = ModelEntry(id: "custom",
                               title: name,
                               fileName: name,
                               mirrors: [trimmed],
                               approxBytes: 0,
                               note: "")
        store.download(entry)
    }
}