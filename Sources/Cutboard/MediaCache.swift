import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Persistent on-disk cache for compact clip posters and waveform amplitude peaks.
///
/// Stored on the local SSD under `~/Library/Application Support/Cutboard/Cache/`:
/// - `posters/<sha256>[_<timeMs>].jpg` (max 320x180 JPEG, quality 0.72)
/// - `waveforms/<sha256>.peaks` (compact binary header + 8-bit quantized peaks)
final class MediaCache: @unchecked Sendable {
    static let shared = MediaCache()

    private static let waveformMagic: [UInt8] = [0x43, 0x42, 0x57, 0x46] // "CBWF"
    private static let waveformVersion: UInt8 = 1
    private static let waveformHeaderSize = 13
    private static let maxPosterWidth = 320
    private static let maxPosterHeight = 180
    private static let posterJPEGQuality: CGFloat = 0.72

    private static let maxCacheBytes: Int64 = 250 * 1024 * 1024
    private static let targetCacheBytes: Int64 = 200 * 1024 * 1024
    private static let minPruneIntervalSeconds: CFAbsoluteTime = 300

    private let cacheRoot: URL
    private let postersDir: URL
    private let waveformsDir: URL

    private let keyLock = NSLock()
    private var keyMap: [String: String] = [:]

    private let pruneLock = NSLock()
    private var pruneScheduled = false
    private var lastPruneTime: CFAbsoluteTime = 0

    private let writeQueue = DispatchQueue(label: "app.cutboard.mediacache.write", qos: .utility)

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        cacheRoot = appSupport.appendingPathComponent("Cutboard/Cache", isDirectory: true)
        postersDir = cacheRoot.appendingPathComponent("posters", isDirectory: true)
        waveformsDir = cacheRoot.appendingPathComponent("waveforms", isDirectory: true)
    }

    // MARK: - Cache Key

    /// Clear all in-memory file path -> cache key mappings so subsequent lookups re-stat files on disk.
    func invalidateInMemoryKeys() {
        keyLock.lock()
        keyMap.removeAll()
        keyLock.unlock()
    }

    /// Remove in-memory cache keys for specific file URLs so overwritten/re-rendered files refresh.
    func invalidateInMemoryKeys(for urls: [URL]) {
        guard !urls.isEmpty else { return }
        keyLock.lock()
        for url in urls where url.isFileURL {
            let stdPath = url.standardizedFileURL.path
            if !stdPath.isEmpty {
                keyMap.removeValue(forKey: stdPath)
            }
        }
        keyLock.unlock()
    }

    /// Stable content-versioned SHA-256 key derived from standardized file path, byte size, and modification time.
    /// Cached in memory per session so repeated lookups avoid redundant `stat()` syscalls.
    func cacheKey(for url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let stdPath = url.standardizedFileURL.path
        guard !stdPath.isEmpty else { return nil }

        keyLock.lock()
        if let existing = keyMap[stdPath] {
            keyLock.unlock()
            return existing
        }
        keyLock.unlock()

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: stdPath),
              let sizeNum = attrs[.size] as? NSNumber,
              let mtime = attrs[.modificationDate] as? Date else {
            return nil
        }

        let size = sizeNum.int64Value
        let mtimeMs = Int64(mtime.timeIntervalSince1970 * 1000)
        let input = "\(stdPath)|\(size)|\(mtimeMs)"
        let digest = SHA256.hash(data: Data(input.utf8))
        let hex = Self.hexString(for: digest)

        keyLock.lock()
        keyMap[stdPath] = hex
        keyLock.unlock()
        return hex
    }

    // MARK: - Poster Cache

    func loadPoster(for url: URL, timeMs: Int64? = nil) -> CGImage? {
        guard let key = cacheKey(for: url) else { return nil }
        let fileURL = posterURL(forKey: key, timeMs: timeMs)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    func savePoster(_ image: CGImage, for url: URL, timeMs: Int64? = nil) {
        guard let key = cacheKey(for: url) else { return }
        let fileURL = posterURL(forKey: key, timeMs: timeMs)
        let dir = postersDir

        writeQueue.async { [self] in
            guard let scaled = Self.downscaleIfNeeded(image, maxWidth: Self.maxPosterWidth, maxHeight: Self.maxPosterHeight),
                  let jpegData = Self.encodeJPEG(scaled, quality: Self.posterJPEGQuality) else {
                return
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try jpegData.write(to: fileURL, options: .atomic)
                self.schedulePruneIfNeeded()
            } catch {
                // Best-effort cache write; ignore disk errors.
            }
        }
    }

    // MARK: - Waveform Cache

    func loadWaveform(for url: URL) -> [Float]? {
        guard let key = cacheKey(for: url) else { return nil }
        let fileURL = waveformURL(forKey: key)
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              data.count >= Self.waveformHeaderSize else {
            return nil
        }

        let expectedRate = UInt32((WaveformCache.rate * 100).rounded())

        return data.withUnsafeBytes { raw -> [Float]? in
            guard raw.count >= Self.waveformHeaderSize else { return nil }
            for i in 0..<4 where raw[i] != Self.waveformMagic[i] {
                return nil
            }
            guard raw[4] == Self.waveformVersion else { return nil }

            let rate100 = Self.readUInt32LE(raw, offset: 5)
            guard rate100 == expectedRate else { return nil }

            let count = Int(Self.readUInt32LE(raw, offset: 9))
            guard raw.count == Self.waveformHeaderSize + count else { return nil }

            var peaks = [Float](repeating: 0, count: count)
            for i in 0..<count {
                peaks[i] = Float(raw[Self.waveformHeaderSize + i]) / 255.0
            }
            return peaks
        }
    }

    func saveWaveform(_ peaks: [Float], for url: URL) {
        guard let key = cacheKey(for: url) else { return }
        let fileURL = waveformURL(forKey: key)
        let dir = waveformsDir

        writeQueue.async { [self] in
            let rate100 = UInt32((WaveformCache.rate * 100).rounded())
            let count = UInt32(clamping: peaks.count)
            var data = Data()
            data.reserveCapacity(Self.waveformHeaderSize + Int(count))
            data.append(contentsOf: Self.waveformMagic)
            data.append(Self.waveformVersion)
            Self.appendUInt32LE(rate100, to: &data)
            Self.appendUInt32LE(count, to: &data)
            for peak in peaks {
                let clamped = min(max(peak, 0), 1)
                let q = UInt8(clamped * 255.0 + 0.5)
                data.append(q)
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: fileURL, options: .atomic)
                self.schedulePruneIfNeeded()
            } catch {
                // Best-effort cache write; ignore disk errors.
            }
        }
    }

    // MARK: - Pruning

    private func schedulePruneIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        pruneLock.lock()
        if pruneScheduled || (lastPruneTime > 0 && (now - lastPruneTime) < Self.minPruneIntervalSeconds) {
            pruneLock.unlock()
            return
        }
        pruneScheduled = true
        pruneLock.unlock()

        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 2.0) { [self] in
            self.pruneCacheIfNeeded()
            self.pruneLock.lock()
            self.lastPruneTime = CFAbsoluteTimeGetCurrent()
            self.pruneScheduled = false
            self.pruneLock.unlock()
        }
    }

    private func pruneCacheIfNeeded() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var entries: [(url: URL, size: Int64, mtime: Date)] = []
        var totalBytes: Int64 = 0

        for dir in [postersDir, waveformsDir] {
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for fileURL in urls {
                guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true else {
                    continue
                }
                let size = Int64(values.fileSize ?? 0)
                let mtime = values.contentModificationDate ?? .distantPast
                totalBytes += size
                entries.append((fileURL, size, mtime))
            }
        }

        guard totalBytes > Self.maxCacheBytes else { return }

        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard totalBytes > Self.targetCacheBytes else { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
            }
        }
    }

    // MARK: - Helpers

    private func posterURL(forKey key: String, timeMs: Int64?) -> URL {
        let filename = timeMs.map { "\(key)_\($0).jpg" } ?? "\(key).jpg"
        return postersDir.appendingPathComponent(filename, isDirectory: false)
    }

    private func waveformURL(forKey key: String) -> URL {
        waveformsDir.appendingPathComponent("\(key).peaks", isDirectory: false)
    }

    private static func hexString(for digest: SHA256Digest) -> String {
        let alphabet: [UInt8] = Array("0123456789abcdef".utf8)
        var chars = [UInt8]()
        chars.reserveCapacity(64)
        for byte in digest {
            chars.append(alphabet[Int(byte >> 4)])
            chars.append(alphabet[Int(byte & 0x0F)])
        }
        return String(decoding: chars, as: UTF8.self)
    }

    private static func downscaleIfNeeded(_ image: CGImage, maxWidth: Int, maxHeight: Int) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        if w <= maxWidth && h <= maxHeight {
            return image
        }
        let scale = min(Double(maxWidth) / Double(w), Double(maxHeight) / Double(h))
        let targetW = max(1, Int((Double(w) * scale).rounded()))
        let targetH = max(1, Int((Double(h) * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func readUInt32LE(_ raw: UnsafeRawBufferPointer, offset: Int) -> UInt32 {
        UInt32(raw[offset])
            | (UInt32(raw[offset + 1]) << 8)
            | (UInt32(raw[offset + 2]) << 16)
            | (UInt32(raw[offset + 3]) << 24)
    }
}
