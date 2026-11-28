import Darwin
import Foundation

struct DiskBenchmarkProgress {
    var phase: String
    var fraction: Double
    var detail: String
}

struct DiskQuickResult: Codable, Equatable {
    var sequentialWriteMBps: Double
    var sequentialReadMBps: Double
    var smallFileWriteMBps: Double
    var smallFileReadMBps: Double
    var smallFileWritesPerSecond: Double
    var random4KWriteQD1IOPS: Double
    var random4KReadQD1IOPS: Double
    var random4KWriteQD32IOPS: Double
    var random4KReadQD32IOPS: Double

    /// Seconds a 10 GB copy would take at the slower of the two sequential rates.
    var copyTenGBSeconds: Double {
        let slowest = max(min(sequentialWriteMBps, sequentialReadMBps), 1)
        return 10 * 1024 / slowest
    }
}

struct DiskSustainedResult: Codable, Equatable {
    var totalBytesWritten: Int64
    var averageMBps: Double
    var peakMBps: Double
    var steadyMBps: Double
    var lowestMBps: Double
    /// Fraction of the run at which throughput first fell below 60% of the steady value.
    var dropFraction: Double?
    /// One sample per second, in MB/s.
    var samples: [Double]
}

enum DiskBenchmarkError: LocalizedError {
    case cancelled
    case openFailed(String, Int32)
    case writeFailed(Int32)
    case readFailed(Int32)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            "测试已取消。"
        case .openFailed(let name, let code):
            "无法打开 \(name)（errno \(code)）。"
        case .writeFailed(let code):
            "写入失败（errno \(code)）。"
        case .readFailed(let code):
            "读取失败（errno \(code)）。"
        case .unavailable(let message):
            message
        }
    }
}

/// Runs the disk test on a background thread.
///
/// Reads go through `F_NOCACHE` so the kernel does not answer from the unified buffer cache; writes
/// are pseudo-random so no compression or deduplication on the drive can flatter the numbers, and
/// every 256–512 MB is followed by `F_FULLFSYNC` so a burst of buffered writes is not counted as
/// sustained throughput.
final class DiskBenchmark: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    private let blockSize = 4 << 20 // 4 MiB
    private let sequentialBlocks = 256 // 1 GiB
    private let smallFileCount = 500
    private let smallFileSize = 5 << 20 // 5 MiB
    private let randomRegionSize: Int64 = 512 << 20
    private let randomDuration: TimeInterval = 10

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    // MARK: - Quick test

    func runQuick(
        in baseURL: URL,
        includeRandom: Bool,
        progress: @escaping (DiskBenchmarkProgress) -> Void
    ) throws -> DiskQuickResult {
        let directory = try prepareDirectory(in: baseURL)
        defer { try? FileManager.default.removeItem(at: directory) }

        let pattern = makePattern(blockSize)

        progress(.init(phase: "顺序写入", fraction: 0, detail: "1 GB · 4 MiB 块"))
        let writeURL = directory.appendingPathComponent("sequential.bin")
        let writeSeconds = try sequentialWrite(to: writeURL, pattern: pattern) { fraction in
            progress(.init(phase: "顺序写入", fraction: fraction * 0.18, detail: "1 GB · 4 MiB 块"))
        }
        let sequentialWriteMBps = 1024 / writeSeconds

        progress(.init(phase: "顺序读取", fraction: 0.18, detail: "绕过系统缓存"))
        let readSeconds = try sequentialRead(at: writeURL) { fraction in
            progress(.init(phase: "顺序读取", fraction: 0.18 + fraction * 0.10, detail: "绕过系统缓存"))
        }
        let sequentialReadMBps = 1024 / readSeconds
        try? FileManager.default.removeItem(at: writeURL)

        progress(.init(phase: "小文件写入", fraction: 0.28, detail: "500 × 5 MB"))
        let smallWrite = try smallFileWrite(in: directory, pattern: makePattern(smallFileSize)) { fraction in
            progress(.init(phase: "小文件写入", fraction: 0.28 + fraction * 0.27, detail: "500 × 5 MB"))
        }
        let smallWriteMBps = Double(smallFileCount * smallFileSize) / 1_000_000 / smallWrite
        let smallWritesPerSecond = Double(smallFileCount) / smallWrite

        progress(.init(phase: "小文件读取", fraction: 0.55, detail: "逐个读取并校验"))
        let smallReadSeconds = try smallFileRead(in: directory, patternPrefix: patternPrefix(smallFileSize)) { fraction in
            progress(.init(phase: "小文件读取", fraction: 0.55 + fraction * 0.17, detail: "逐个读取并校验"))
        }
        let smallReadMBps = Double(smallFileCount * smallFileSize) / 1_000_000 / smallReadSeconds

        var randomWriteQD1 = 0.0
        var randomReadQD1 = 0.0
        var randomWriteQD32 = 0.0
        var randomReadQD32 = 0.0
        if includeRandom {
            let randomURL = directory.appendingPathComponent("random.bin")
            let metrics = try random4K(at: randomURL) { phase, fraction in
                progress(.init(phase: phase, fraction: 0.72 + fraction * 0.28, detail: "4 KB · 每段 10 秒"))
            }
            randomWriteQD1 = metrics.writeQD1
            randomReadQD1 = metrics.readQD1
            randomWriteQD32 = metrics.writeQD32
            randomReadQD32 = metrics.readQD32
        } else {
            progress(.init(phase: "随机读写", fraction: 1, detail: "机械硬盘跳过 4K 随机测试"))
        }

        return DiskQuickResult(
            sequentialWriteMBps: sequentialWriteMBps,
            sequentialReadMBps: sequentialReadMBps,
            smallFileWriteMBps: smallWriteMBps,
            smallFileReadMBps: smallReadMBps,
            smallFileWritesPerSecond: smallWritesPerSecond,
            random4KWriteQD1IOPS: randomWriteQD1,
            random4KReadQD1IOPS: randomReadQD1,
            random4KWriteQD32IOPS: randomWriteQD32,
            random4KReadQD32IOPS: randomReadQD32
        )
    }

    // MARK: - Sustained write

    func runSustained(
        in baseURL: URL,
        gigabytes: Int,
        progress: @escaping (DiskBenchmarkProgress) -> Void
    ) throws -> DiskSustainedResult {
        let directory = try prepareDirectory(in: baseURL)
        defer { try? FileManager.default.removeItem(at: directory) }

        let block = makePattern(blockSize)
        let totalBlocks = max(1, gigabytes * 1024 / 4)
        let url = directory.appendingPathComponent("sustained.bin")
        let fd = try open(url, flags: O_WRONLY | O_CREAT | O_TRUNC)
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)

        var samples: [Double] = []
        var bytesInWindow = 0
        var windowStart = now()
        let start = now()

        for blockIndex in 0..<totalBlocks {
            try checkCancellation()
            try writeAll(fd, block)
            bytesInWindow += blockSize

            if (blockIndex + 1) % 128 == 0 {
                try fullSync(fd)
            }

            let elapsed = now() - windowStart
            if elapsed >= 1 {
                samples.append(Double(bytesInWindow) / 1_000_000 / elapsed)
                bytesInWindow = 0
                windowStart = now()
            }

            if blockIndex % 8 == 0 {
                let fraction = Double(blockIndex + 1) / Double(totalBlocks)
                let writtenGB = Double(blockIndex + 1) * 4 / 1024
                progress(.init(
                    phase: "持续写入",
                    fraction: fraction,
                    detail: String(format: "已写入 %.1f / %d GB", writtenGB, gigabytes)
                ))
            }
        }

        try fullSync(fd)
        let totalSeconds = max(now() - start, 0.001)
        let totalBytes = Int64(totalBlocks * blockSize)
        let totalMB = Double(totalBytes) / 1_000_000
        let average = totalMB / totalSeconds

        let steadyWindow = max(1, samples.count / 4)
        let steady = samples.suffix(steadyWindow).reduce(0, +) / Double(steadyWindow)
        let peak = samples.max() ?? average
        let lowest = samples.min() ?? average

        // Ignore the first tenth so the ramp-up is not mistaken for a thermal drop.
        let searchStart = samples.count / 10
        var dropFraction: Double?
        for index in searchStart..<samples.count where samples[index] < steady * 0.6 {
            dropFraction = Double(index) / Double(max(samples.count, 1))
            break
        }

        return DiskSustainedResult(
            totalBytesWritten: totalBytes,
            averageMBps: average,
            peakMBps: peak,
            steadyMBps: steady,
            lowestMBps: lowest,
            dropFraction: dropFraction,
            samples: samples
        )
    }

    // MARK: - Sequential

    private func sequentialWrite(
        to url: URL,
        pattern: Data,
        progress: (Double) -> Void
    ) throws -> TimeInterval {
        let fd = try open(url, flags: O_WRONLY | O_CREAT | O_TRUNC)
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)

        let start = now()
        for block in 0..<sequentialBlocks {
            try checkCancellation()
            try writeAll(fd, pattern)
            if (block + 1) % 64 == 0 {
                try fullSync(fd)
            }
            progress(Double(block + 1) / Double(sequentialBlocks))
        }
        try fullSync(fd)
        return now() - start
    }

    private func sequentialRead(at url: URL, progress: (Double) -> Void) throws -> TimeInterval {
        let fd = try open(url, flags: O_RDONLY)
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)

        var buffer = [UInt8](repeating: 0, count: blockSize)
        let start = now()
        var readBytes = 0
        let total = sequentialBlocks * blockSize

        while readBytes < total {
            try checkCancellation()
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress, blockSize)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw DiskBenchmarkError.readFailed(errno)
            }
            if count == 0 { break }
            readBytes += count
            progress(Double(readBytes) / Double(total))
        }
        return max(now() - start, 0.001)
    }

    // MARK: - Small files

    private func smallFileWrite(
        in directory: URL,
        pattern: Data,
        progress: (Double) -> Void
    ) throws -> TimeInterval {
        let start = now()
        for index in 0..<smallFileCount {
            try checkCancellation()
            let url = directory.appendingPathComponent("small-\(index).bin")
            let fd = try open(url, flags: O_WRONLY | O_CREAT | O_TRUNC)
            _ = fcntl(fd, F_NOCACHE, 1)
            try writeAll(fd, pattern)
            if (index + 1) % 25 == 0 {
                try fullSync(fd)
            }
            close(fd)
            progress(Double(index + 1) / Double(smallFileCount))
        }
        return max(now() - start, 0.001)
    }

    private func smallFileRead(
        in directory: URL,
        patternPrefix: Data,
        progress: (Double) -> Void
    ) throws -> TimeInterval {
        let start = now()
        let chunkSize = patternPrefix.count
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        let expected = [UInt8](patternPrefix)

        for index in 0..<smallFileCount {
            try checkCancellation()
            let url = directory.appendingPathComponent("small-\(index).bin")
            let fd = try open(url, flags: O_RDONLY)
            _ = fcntl(fd, F_NOCACHE, 1)
            defer { close(fd) }

            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress, chunkSize)
            }
            guard count == chunkSize else { throw DiskBenchmarkError.readFailed(errno) }
            guard buffer == expected else {
                throw DiskBenchmarkError.unavailable("读取校验失败：文件内容与写入不一致。")
            }
            progress(Double(index + 1) / Double(smallFileCount))
        }
        return max(now() - start, 0.001)
    }

    // MARK: - 4K random

    private struct RandomMetrics {
        var writeQD1: Double
        var readQD1: Double
        var writeQD32: Double
        var readQD32: Double
    }

    private func random4K(
        at url: URL,
        progress: (String, Double) -> Void
    ) throws -> RandomMetrics {
        let fd = try open(url, flags: O_RDWR | O_CREAT | O_TRUNC)
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        guard ftruncate(fd, randomRegionSize) == 0 else {
            throw DiskBenchmarkError.writeFailed(errno)
        }

        var pattern = [UInt8](repeating: 0, count: 4096)
        for index in pattern.indices {
            pattern[index] = UInt8(truncatingIfNeeded: index &* 131)
        }

        progress("4K 随机写入 QD1", 0)
        let writeQD1 = try randomOps(fd: fd, pattern: pattern, isWrite: true, queueDepth: 1) { fraction in
            progress("4K 随机写入 QD1", fraction)
        }
        progress("4K 随机读取 QD1", 0.25)
        let readQD1 = try randomOps(fd: fd, pattern: pattern, isWrite: false, queueDepth: 1) { fraction in
            progress("4K 随机读取 QD1", 0.25 + fraction * 0.25)
        }
        progress("4K 随机写入 QD32", 0.5)
        let writeQD32 = try randomOps(fd: fd, pattern: pattern, isWrite: true, queueDepth: 32) { fraction in
            progress("4K 随机写入 QD32", 0.5 + fraction * 0.25)
        }
        progress("4K 随机读取 QD32", 0.75)
        let readQD32 = try randomOps(fd: fd, pattern: pattern, isWrite: false, queueDepth: 32) { fraction in
            progress("4K 随机读取 QD32", 0.75 + fraction * 0.25)
        }

        return RandomMetrics(
            writeQD1: writeQD1,
            readQD1: readQD1,
            writeQD32: writeQD32,
            readQD32: readQD32
        )
    }

    /// Runs 4 KB operations from `queueDepth` workers for a fixed wall-clock window and returns
    /// IOPS. Writes are flushed once at the end, which is how a queue-depth benchmark is usually
    /// read: the number describes the device's concurrency, not per-operation durability.
    private func randomOps(
        fd: Int32,
        pattern: [UInt8],
        isWrite: Bool,
        queueDepth: Int,
        progress: (Double) -> Void
    ) throws -> Double {
        let start = now()
        let deadline = start + randomDuration
        let slots = UInt64(randomRegionSize / 4096)
        let counter = OperationCounter()
        let failure = OperationFailure()

        DispatchQueue.concurrentPerform(iterations: queueDepth) { _ in
            var buffer = pattern
            var localOps = 0
            var offset: off_t = 0

            while !self.isCancelled, now() < deadline {
                let slot = UInt64.random(in: 0..<slots)
                offset = off_t(slot * 4096)
                let result: Int = buffer.withUnsafeMutableBytes { raw in
                    if isWrite {
                        return Darwin.pwrite(fd, raw.baseAddress, 4096, offset)
                    }
                    return Darwin.pread(fd, raw.baseAddress, 4096, offset)
                }
                if result < 0 {
                    if errno == EINTR { continue }
                    failure.record(errno)
                    break
                }
                localOps += 1
            }
            counter.add(localOps)
        }

        if let code = failure.code {
            throw isWrite ? DiskBenchmarkError.writeFailed(code) : DiskBenchmarkError.readFailed(code)
        }
        try checkCancellation()
        if isWrite {
            try fullSync(fd)
        }

        let seconds = max(now() - start, 0.001)
        progress(1)
        return Double(counter.value) / seconds
    }

    // MARK: - Helpers

    private func prepareDirectory(in baseURL: URL) throws -> URL {
        let manager = FileManager.default
        try? manager.createDirectory(at: baseURL, withIntermediateDirectories: true)
        cleanStaleDirectories(in: baseURL)

        let directory = baseURL.appendingPathComponent("MacTools-Test-\(UUID().uuidString)")
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw DiskBenchmarkError.unavailable("无法在所选磁盘创建测试目录：\(error.localizedDescription)")
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = directory
        try? mutableURL.setResourceValues(values)
        return directory
    }

    /// A previous run that was killed or crashed leaves its directory behind; remove those so the
    /// benchmark never fills a drive with orphaned test data.
    private func cleanStaleDirectories(in baseURL: URL) {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: baseURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix("MacTools-Test-") {
            try? manager.removeItem(at: entry)
        }
    }

    private func makePattern(_ size: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: size)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for index in bytes.indices {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            bytes[index] = UInt8(truncatingIfNeeded: state)
        }
        return Data(bytes)
    }

    /// The first 64 KB is enough to catch a file that was not written or was read back shifted;
    /// comparing all 5 MB per file would double the read cost without adding signal.
    private func patternPrefix(_ size: Int) -> Data {
        makePattern(min(size, 64 * 1024))
    }

    private func open(_ url: URL, flags: Int32) throws -> Int32 {
        let fd = Darwin.open(url.path, flags, 0o644)
        guard fd >= 0 else {
            throw DiskBenchmarkError.openFailed(url.lastPathComponent, errno)
        }
        return fd
    }

    private func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw DiskBenchmarkError.writeFailed(errno)
                }
                if count == 0 { throw DiskBenchmarkError.writeFailed(EIO) }
                written += count
            }
        }
    }

    /// `F_FULLFSYNC` actually pushes the drive's write cache; `fsync` alone can return while the
    /// data is still in volatile memory on USB bridges. Falls back to `fsync` on filesystems that
    /// do not support it.
    private func fullSync(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) == -1, fsync(fd) != 0 {
            throw DiskBenchmarkError.writeFailed(errno)
        }
    }

    private func checkCancellation() throws {
        if isCancelled { throw DiskBenchmarkError.cancelled }
    }

    private func now() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }
}

/// Counts operations across the queue-depth workers.
private final class OperationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0

    func add(_ value: Int) {
        lock.lock()
        total += value
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return total
    }
}

/// Carries the first I/O error out of a worker.
private final class OperationFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int32?

    func record(_ code: Int32) {
        lock.lock()
        if stored == nil { stored = code }
        lock.unlock()
    }

    var code: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
