import SwiftUI

struct ContentView: View {
    @State private var modelStatus: String = "未加载模型"

    private var kernelStatus: String {
        LlamaRuntime.isLinked ? "llama.cpp 已链接" : "未链接"
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return version + " (" + build + ")"
    }

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("运行状态")) {
                    StatusRow(title: "推理内核", detail: kernelStatus)
                    StatusRow(title: "模型", detail: modelStatus)
                    StatusRow(title: "应用版本", detail: appVersion)
                }

                Section(header: Text("内核信息")) {
                    Text(LlamaRuntime.shortInfo)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(4)
                }

                Section(header: Text("下一步")) {
                    Text("批次 2：模型下载、GGUF 元数据校验、mmap 加载与单轮流式问答。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("本地智能体")
        }
        .navigationViewStyle(.stack)
    }
}

struct StatusRow: View {
    let title: String
    let detail: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(detail)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}