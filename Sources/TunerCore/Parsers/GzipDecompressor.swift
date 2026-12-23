import Foundation
#if canImport(Compression)
import Compression
#endif

public enum GzipDecompressor {
    public static func isGzipped(_ data: Data) -> Bool {
        data.count >= 2 && data[data.startIndex] == 0x1F && data[data.startIndex + 1] == 0x8B
    }

    public static func decompressIfGzipped(_ data: Data) -> Data {
        guard isGzipped(data) else { return data }
        return decompress(data) ?? data
    }

    public static func decompress(_ data: Data) -> Data? {
        #if canImport(Compression)
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 0x08 else {
            return nil
        }

        let flags = bytes[3]
        var offset = 10

        if (flags & 0x04) != 0 {
            guard offset + 2 <= bytes.count else { return nil }
            let extraLen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + extraLen
        }
        if (flags & 0x08) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x10) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x02) != 0 {
            offset += 2
        }

        let trailerSize = 8
        guard offset < bytes.count - trailerSize else { return nil }
        let payloadCount = bytes.count - trailerSize - offset

        return bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return nil }
            let srcPtr = base.advanced(by: offset)
            let chunkSize = 65_536
            let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { dstBuffer.deallocate() }

            var stream = compression_stream(
                dst_ptr: dstBuffer,
                dst_size: chunkSize,
                src_ptr: srcPtr,
                src_size: payloadCount,
                state: nil
            )
            let status = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            guard status == COMPRESSION_STATUS_OK else { return nil }
            defer { compression_stream_destroy(&stream) }

            var output = Data()
            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize
                let step = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    output.append(dstBuffer, count: produced)
                }
                if step == COMPRESSION_STATUS_END {
                    return output
                } else if step == COMPRESSION_STATUS_ERROR {
                    return nil
                }
            }
        }
        #else
        return nil
        #endif
    }
}
