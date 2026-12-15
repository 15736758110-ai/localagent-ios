import Foundation
import llama

/// llama.cpp 的 Swift 侧最小桥接层。
/// 目前只负责后端初始化与版本信息读取，后续的加载、推理、grammar 采样都挂在这一层上。
enum LlamaRuntime {

    private static let bootstrapped: Bool = {
        llama_backend_init()
        return true
    }()

    /// 是否已成功链接 C 层符号。调用一次即完成后端初始化。
    static var isLinked: Bool {
        bootstrapped
    }

    /// llama.cpp 输出的一行系统信息，含 CPU 特性与后端列表。
    static var systemInfo: String {
        _ = bootstrapped
        guard let raw = llama_print_system_info() else {
            return "不可用"
        }
        return String(cString: raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 供界面展示的短摘要，只取前两段，避免撑破布局。
    static var shortInfo: String {
        let parts = systemInfo
            .split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if parts.isEmpty { return "不可用" }
        return parts.prefix(2).joined(separator: " · ")
    }
}