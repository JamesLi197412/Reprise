import CryptoKit
import Foundation
import PlaybackCore

/// Fast read-only content fingerprint derived from file size plus up to 64 KB from the head and tail.
/// Never modifies the original media file.
public enum FileFingerprinter {
    private static let sampleBytes = 64 * 1024

    public static func compute(for url: URL) throws -> MediaFingerprint {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        var leSize = fileSize.littleEndian
        withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }

        if let head = try handle.read(upToCount: sampleBytes), !head.isEmpty {
            hasher.update(data: head)
        }
        if fileSize > UInt64(sampleBytes) {
            let tailOffset = fileSize - UInt64(sampleBytes)
            try handle.seek(toOffset: tailOffset)
            if let tail = try handle.read(upToCount: sampleBytes), !tail.isEmpty {
                hasher.update(data: tail)
            }
        }

        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return MediaFingerprint(rawValue: hex)
    }
}
