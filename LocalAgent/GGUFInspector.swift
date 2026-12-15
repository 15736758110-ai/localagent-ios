import Foundation

/// GGUF 头部解析结果。只读文件开头几 MB，不载入权重。
struct GGUFInfo {
    var version: UInt32 = 0
    var tensorCount: UInt64 = 0
    var metadataCount: UInt64 = 0
    var architecture: String?
    var name: String?
    var contextLength: Int?
    var fileTypeID: Int?
    var quantization: String?

    /// 界面上的一行摘要。
    var oneLineSummary: String {
        var parts: [String] = []
        if let arch = architecture { parts.append(arch) }
        if let q = quantization { parts.append(q) }
        if let ctx = contextLength { parts.append("ctx " + String(ctx)) }
        parts.append("v" + String(version))
        return parts.joined(separator: " · ")
    }
}

enum GGUFError: LocalizedError {
    case cannotOpen
    case tooSmall
    case badMagic
    case unsupportedVersion(UInt32)
    case truncated

    var errorDescription: String? {
        switch self {
        case .cannotOpen:
            return "无法读取该文件"
        case .tooSmall:
            return "文件太小，不是有效的 GGUF"
        case .badMagic:
            return "文件头不是 GGUF，可能是别的格式或没下载完整"
        case .unsupportedVersion(let v):
            return "不支持的 GGUF 版本：" + String(v)
        case .truncated:
            return "元数据区被截断，文件可能不完整"
        }
    }
}

/// 顺序读取器，只在头部缓冲区内游走。
private final class ByteCursor {
    private let bytes: [UInt8]
    private var offset: Int = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    var position: Int { offset }
    var isAtEnd: Bool { offset >= bytes.count }
    var remaining: Int { bytes.count - offset }

    func require(_ n: Int) throws {
        if offset + n > bytes.count {
            throw GGUFError.truncated
        }
    }

    func u8() throws -> UInt8 {
        try require(1)
        let v = bytes[offset]
        offset += 1
        return v
    }

    func u32() throws -> UInt32 {
        try require(4)
        var v: UInt32 = 0
        for i in 0..<4 {
            v |= UInt32(bytes[offset + i]) << (8 * UInt32(i))
        }
        offset += 4
        return v
    }

    func u64() throws -> UInt64 {
        try require(8)
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(bytes[offset + i]) << (8 * UInt64(i))
        }
        offset += 8
        return v
    }

    func skip(_ n: Int) throws {
        try require(n)
        offset += n
    }

    func string() throws -> String {
        let len = try u64()
        if len > UInt64(Int.max) { throw GGUFError.truncated }
        let n = Int(len)
        try require(n)
        let slice = bytes[offset..<(offset + n)]
        offset += n
        return String(decoding: slice, as: UTF8.self)
    }
}

enum GGUFInspector {

    /// GGUF 元数据类型编号。
    private enum ValueType: UInt32 {
        case uint8 = 0
        case int8 = 1
        case uint16 = 2
        case int16 = 3
        case uint32 = 4
        case int32 = 5
        case float32 = 6
        case bool = 7
        case string = 8
        case array = 9
        case uint64 = 10
        case int64 = 11
        case float64 = 12
    }

    /// 最多读 32MB 头部；GGUF 的 KV 区通常远小于这个量。
    private static let headBytes = 32 * 1024 * 1024

    static func inspect(url: URL) throws -> GGUFInfo {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw GGUFError.cannotOpen
        }
        defer { try? handle.close() }

        let data: Data
        do {
            data = try handle.read(upToCount: headBytes) ?? Data()
        } catch {
            throw GGUFError.cannotOpen
        }
        if data.count < 24 { throw GGUFError.tooSmall }

        let cursor = ByteCursor(bytes: [UInt8](data))

        let magic = [try cursor.u8(), try cursor.u8(), try cursor.u8(), try cursor.u8()]
        if magic != [0x47, 0x47, 0x55, 0x46] {   // "GGUF"
            throw GGUFError.badMagic
        }

        var info = GGUFInfo()
        info.version = try cursor.u32()
        if info.version < 2 || info.version > 3 {
            throw GGUFError.unsupportedVersion(info.version)
        }
        info.tensorCount = try cursor.u64()
        info.metadataCount = try cursor.u64()

        var index: UInt64 = 0
        while index < info.metadataCount {
            if cursor.isAtEnd { break }
            let key = try cursor.string()
            let rawType = try cursor.u32()
            guard let type = ValueType(rawValue: rawType) else { break }

            if type == .string {
                let value = try cursor.string()
                applyString(key: key, value: value, info: &info)
            } else if type == .array {
                let elementType = try cursor.u32()
                let count = try cursor.u64()
                try skipArray(cursor: cursor, elementType: elementType, count: count, key: key, info: &info)
            } else if type == .uint32 || type == .int32 {
                let v = try cursor.u32()
                applyInteger(key: key, value: Int(v), info: &info)
            } else if type == .uint64 || type == .int64 {
                let v = try cursor.u64()
                applyInteger(key: key, value: Int(v), info: &info)
            } else {
                try skipScalar(cursor: cursor, type: type)
            }
            index += 1
        }

        return info
    }

    private static func skipScalar(cursor: ByteCursor, type: ValueType) throws {
        switch type {
        case .uint8, .int8, .bool:
            try cursor.skip(1)
        case .uint16, .int16:
            try cursor.skip(2)
        case .uint32, .int32, .float32:
            try cursor.skip(4)
        case .uint64, .int64, .float64:
            try cursor.skip(8)
        default:
            break
        }
    }

    private static func skipArray(cursor: ByteCursor,
                                  elementType: UInt32,
                                  count: UInt64,
                                  key: String,
                                  info: inout GGUFInfo) throws {
        guard let type = ValueType(rawValue: elementType) else { return }
        // 只对 token 列表这类大数组做整体跳过；字符串数组按元素跳过。
        if type != .string && type != .array {
            var width = 1
            switch type {
            case .uint16, .int16:
                width = 2
            case .uint32, .int32, .float32:
                width = 4
            case .uint64, .int64, .float64:
                width = 8
            default:
                width = 1
            }
            let total = Double(count) * Double(width)
            if total > Double(Int.max) { throw GGUFError.truncated }
            try cursor.skip(Int(total))
            return
        }
        var i: UInt64 = 0
        while i < count {
            if cursor.isAtEnd { return }
            if type == .string {
                _ = try cursor.string()
            }
            i += 1
        }
        _ = key
        _ = info
    }

    private static func applyString(key: String, value: String, info: inout GGUFInfo) {
        if key == "general.architecture" {
            info.architecture = value
        } else if key == "general.name" {
            info.name = value
        }
    }

    private static func applyInteger(key: String, value: Int, info: inout GGUFInfo) {
        if key == "general.file_type" {
            info.fileTypeID = value
            info.quantization = quantizationName(id: value)
        } else if key.hasSuffix(".context_length") {
            info.contextLength = value
        }
    }

    /// llama.cpp 的 file_type 编号映射，只覆盖常见量化。
    static func quantizationName(id: Int) -> String {
        switch id {
        case 0: return "F32"
        case 1: return "F16"
        case 2: return "Q4_0"
        case 3: return "Q4_1"
        case 7: return "Q8_0"
        case 8: return "Q5_0"
        case 9: return "Q5_1"
        case 10: return "Q2_K"
        case 11: return "Q3_K_S"
        case 12: return "Q3_K_M"
        case 13: return "Q3_K_L"
        case 14: return "Q4_K_S"
        case 15: return "Q4_K_M"
        case 16: return "Q5_K_S"
        case 17: return "Q5_K_M"
        case 18: return "Q6_K"
        case 19: return "IQ2_XXS"
        case 20: return "IQ2_XS"
        case 23: return "IQ3_XS"
        case 24: return "IQ3_XXS"
        case 25: return "IQ1_S"
        case 28: return "IQ4_NL"
        case 29: return "IQ3_S"
        case 30: return "IQ3_M"
        case 31: return "IQ2_S"
        case 32: return "IQ2_M"
        case 36: return "IQ4_XS"
        default: return "未知量化(" + String(id) + ")"
        }
    }
}