import Foundation

enum PNGOptimizer {
    enum Failure: LocalizedError {
        case invalidPNG
        case memoryUnavailable
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .invalidPNG: return "PNG 文件结构或校验失败，未更改原图。"
            case .memoryUnavailable: return "内存不足，未更改原图。"
            case .verificationFailed: return "压缩结果无法通过无损校验，未更改原图。"
            }
        }
    }

    static func optimize(_ input: Data, preset: String) throws -> Data {
        try optimizeWithStatus(input, preset: preset).data
    }

    static func optimizeWithStatus(_ input: Data, preset: String) throws -> (data: Data, skipReason: String?) {
        let mode: Int32 = preset == "fast" ? 0 : preset == "balanced" ? 1 : 2
        var bytes: UnsafeMutablePointer<UInt8>?
        var count = 0
        let status = input.withUnsafeBytes { raw in
            png_optimize(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, mode, &bytes, &count)
        }
        switch Int(status) {
        case 1:
            guard let bytes, count > 0, count < input.count else {
                if let bytes { free(bytes) }
                throw Failure.verificationFailed
            }
            return (Data(bytesNoCopy: bytes, count: count, deallocator: .free), nil)
        case 0: return (input, "未找到更小且可验证的无损结果。")
        case 2: return (input, "此文件含动画、签名或无法安全保留的特殊数据，已跳过。")
        case 3: return (input, "图片超过设备端处理的内存或尺寸上限，已跳过。")
        case -1: throw Failure.invalidPNG
        case -2: throw Failure.memoryUnavailable
        default: throw Failure.verificationFailed
        }
    }
}
