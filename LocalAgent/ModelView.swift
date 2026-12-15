import SwiftUI

struct ModelView: View {

    @ObservedObject var store: LocalModelStore
    @ObservedObject var downloader: ModelDownloader

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("推荐模型")) {
                    ForEach(ModelCatalog.entries) { entry in
                        catalogRow(entry)
                    }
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

                Section(header: Text("运行状态")) {
                    StatusRow(title: "推理内核", detail: LlamaRuntime.isLinked ? "llama.cpp 已链接" : "未链接")
                    StatusRow(title: "当前模型", detail: store.loadedName ?? (store.isLoadingModel ? "加载中…" : "未加载"))
                    if let error = store.engineError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.red)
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

            if downloader.isDownloading {
                ProgressView(value: downloader.progress)
                Text(downloader.statusText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Button("取消下载") {
                    downloader.cancel()
                }
                .font(.caption)
                .foregroundColor(.red)
            } else if alreadyInstalled(entry) {
                Text("已下载")
                    .font(.caption)
                    .foregroundColor(.green)
            } else {
                Button("下载") {
                    store.download(entry)
                }
                .font(.caption)
                if let error = downloader.errorText {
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
                if let info = model.info {
                    Text(info.oneLineSummary)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    Text("元数据读取失败")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
            HStack(spacing: 14) {
                Button("加载") {
                    store.load(model: model.url)
                }
                .font(.caption)
                .disabled(store.isLoadingModel)

                Button("删除") {
                    store.delete(model)
                }
                .font(.caption)
                .foregroundColor(.red)
            }
        }
        .padding(.vertical, 2)
    }

    private func alreadyInstalled(_ entry: ModelEntry) -> Bool {
        store.installed.contains { $0.url.lastPathComponent == entry.fileName }
    }
}