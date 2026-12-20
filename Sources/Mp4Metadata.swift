import Foundation

/// MP4（ISO BMFF）顶层 box 头解析：用于边下边播精确定位 moov。
/// 注意：这里只做纯数据解析，不访问文件/网络，便于单测与日志核对。
struct Mp4BoxHeader: Equatable {
    let offset: Int64
    let size: Int64
    let type: String
    let headerSize: Int
}

enum Mp4Metadata {
    /// 解析一个顶层 box 的 8/16 字节头。
    /// - Parameters:
    ///   - data: 从 absoluteOffset 开始的至少 8 字节（大 box 需要 16 字节）
    ///   - absoluteOffset: 该 box 在文件内的绝对偏移
    ///   - fileSize: 文件大小（用于 size==0 延伸到 EOF 的情况）
    static func parseBoxHeader(_ data: Data, absoluteOffset: Int64, fileSize: Int64) -> Mp4BoxHeader? {
        let bytes = [UInt8](data)
        guard bytes.count >= 8, absoluteOffset >= 0, absoluteOffset < fileSize else { return nil }
        let size32 = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
        guard let type = String(bytes: bytes[4..<8], encoding: .ascii) else { return nil }
        var boxSize = Int64(size32)
        var headerSize = 8
        if size32 == 1 {
            guard bytes.count >= 16 else { return nil }
            var large: UInt64 = 0
            for i in 8..<16 { large = (large << 8) | UInt64(bytes[i]) }
            guard large <= UInt64(Int64.max) else { return nil }
            boxSize = Int64(large)
            headerSize = 16
        } else if size32 == 0 {
            boxSize = fileSize - absoluteOffset
        }
        guard boxSize >= Int64(headerSize) else { return nil }
        guard boxSize <= fileSize - absoluteOffset else { return nil }
        return Mp4BoxHeader(offset: absoluteOffset, size: boxSize, type: type, headerSize: headerSize)
    }

    /// 尾部兜底扫描：在给定尾部数据里倒序寻找 "moov" 四字节 + 合法 box size。
    /// 仅作为 box 链解析失败时的后备；正常 MP4 应优先靠顶层 box 链精确定位。
    static func findMoovInTail(_ data: Data, tailStart: Int64, fileSize: Int64) -> (Int64, Int64)? {
        let bytes = [UInt8](data)
        guard bytes.count > 12 else { return nil }
        let m0: UInt8 = 0x6d, m1: UInt8 = 0x6f, m2: UInt8 = 0x6f, m3: UInt8 = 0x76
        var i = bytes.count - 8
        while i >= 4 {
            if bytes[i] == m0, bytes[i + 1] == m1, bytes[i + 2] == m2, bytes[i + 3] == m3 {
                let sizePos = i - 4
                if sizePos >= 0 {
                    let size32 = (UInt32(bytes[sizePos]) << 24) | (UInt32(bytes[sizePos + 1]) << 16)
                        | (UInt32(bytes[sizePos + 2]) << 8) | UInt32(bytes[sizePos + 3])
                    var boxSize = Int64(size32)
                    if size32 == 1, sizePos >= 8 {
                        var large: UInt64 = 0
                        for j in (sizePos - 8)..<sizePos { large = (large << 8) | UInt64(bytes[j]) }
                        if large <= UInt64(Int64.max) { boxSize = Int64(large) }
                    } else if size32 == 0 {
                        boxSize = fileSize - (tailStart + Int64(sizePos))
                    }
                    if boxSize >= 8 {
                        let absStart = tailStart + Int64(sizePos)
                        if absStart >= 0, boxSize <= fileSize - absStart {
                            return (absStart, boxSize)
                        }
                    }
                }
            }
            i -= 1
        }
        return nil
    }
}
