import Foundation
import Observation

/// The newest finished disk run, persisted so the pane reports something after a relaunch.
struct DiskTestSnapshot: Codable, Equatable {
    var date: Date
    var volumeName: String
    var quick: DiskQuickResult?
    var sustained: DiskSustainedResult?
}

/// Owns the volume list and the two disk jobs.
@Observable
@MainActor
final class DiskSpeedTestService {
    enum Phase: Equatable {
        case idle
        case running
        case finished
        case failed(String)
    }

    enum Job: Equatable {
        case quick
        case sustained
    }

    private(set) var volumes: [DiskVolume] = []
    private(set) var isRefreshing = false
    private(set) var selectedVolumeID: String?
    private(set) var phase: Phase = .idle
    private(set) var job: Job?
    private(set) var progress: Double = 0
    private(set) var phaseText = ""
    private(set) var progressDetail = ""
    private(set) var quickResult: DiskQuickResult?
    private(set) var sustainedResult: DiskSustainedResult?
    private(set) var lastSnapshot: DiskTestSnapshot?

    var sustainedSizeGB: Int {
        didSet {
            UserDefaults.standard.set(sustainedSizeGB, forKey: PreferenceKey.speedTestSustainedSize)
        }
    }

    @ObservationIgnored private var benchmark: DiskBenchmark?
    @ObservationIgnored private var worker: Task<Void, Never>?

    var isRunning: Bool { phase == .running }

    var selectedVolume: DiskVolume? {
        volumes.first { $0.mountPath == selectedVolumeID }
    }

    init() {
        let defaults = UserDefaults.standard
        let storedSize = defaults.integer(forKey: PreferenceKey.speedTestSustainedSize)
        sustainedSizeGB = storedSize == 16 ? 16 : 8
        selectedVolumeID = defaults.string(forKey: PreferenceKey.speedTestVolume)

        if let data = defaults.data(forKey: PreferenceKey.speedTestDiskResult),
           let snapshot = try? JSONDecoder().decode(DiskTestSnapshot.self, from: data) {
            lastSnapshot = snapshot
            quickResult = snapshot.quick
            sustainedResult = snapshot.sustained
        }
    }

    func refreshVolumes() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                DiskVolumeCatalog.load()
            }.value
            volumes = loaded
            isRefreshing = false
            reconcileSelection()
        }
    }

    /// Keeps the current choice when the volume is still attached, otherwise prefers an external
    /// writable drive — the common case for this tool.
    func reconcileSelection() {
        if let selectedVolumeID, volumes.contains(where: { $0.mountPath == selectedVolumeID }) {
            return
        }
        let stored = UserDefaults.standard.string(forKey: PreferenceKey.speedTestVolume)
        if let stored, volumes.contains(where: { $0.mountPath == stored }) {
            selectedVolumeID = stored
            return
        }
        let preferred = volumes.first { !$0.isInternal && $0.isWritable }
            ?? volumes.first { $0.isWritable }
            ?? volumes.first
        selectedVolumeID = preferred?.mountPath
    }

    func selectVolume(_ id: String) {
        selectedVolumeID = id
        UserDefaults.standard.set(id, forKey: PreferenceKey.speedTestVolume)
    }

    func runQuick() {
        guard let volume = selectedVolume else { return }
        guard begin(volume: volume, requiredBytes: 8_000_000_000) else { return }

        let benchmark = DiskBenchmark()
        self.benchmark = benchmark
        job = .quick
        phase = .running
        progress = 0
        phaseText = "准备测试"
        progressDetail = ""
        quickResult = nil

        let includeRandom = volume.isSolidState
        let baseURL = volume.testBaseURL
        worker = Task.detached(priority: .userInitiated) { [self] in
            do {
                let result = try benchmark.runQuick(in: baseURL, includeRandom: includeRandom) { update in
                    Task { @MainActor in self.apply(update) }
                }
                await MainActor.run { self.finishQuick(result, volume: volume) }
            } catch {
                await MainActor.run { self.finish(with: error) }
            }
        }
    }

    func runSustained() {
        guard let volume = selectedVolume else { return }
        let gigabytes = sustainedSizeGB
        let required = Int64(gigabytes) * 1_073_741_824 + 1_073_741_824
        guard begin(volume: volume, requiredBytes: required) else { return }

        let benchmark = DiskBenchmark()
        self.benchmark = benchmark
        job = .sustained
        phase = .running
        progress = 0
        phaseText = "持续写入"
        progressDetail = ""
        sustainedResult = nil

        let baseURL = volume.testBaseURL
        worker = Task.detached(priority: .userInitiated) { [self] in
            do {
                let result = try benchmark.runSustained(in: baseURL, gigabytes: gigabytes) { update in
                    Task { @MainActor in self.apply(update) }
                }
                await MainActor.run { self.finishSustained(result, volume: volume) }
            } catch {
                await MainActor.run { self.finish(with: error) }
            }
        }
    }

    func cancel() {
        guard isRunning else { return }
        benchmark?.cancel()
        worker?.cancel()
        worker = nil
        benchmark = nil
        job = nil
        phase = .idle
        progress = 0
        phaseText = "已取消"
        progressDetail = ""
    }

    private func begin(volume: DiskVolume, requiredBytes: Int64) -> Bool {
        guard !isRunning else { return false }
        guard volume.isWritable else {
            phase = .failed("所选磁盘为只读卷，无法写入测试数据。")
            return false
        }
        guard volume.freeBytes >= requiredBytes else {
            let needed = ByteCountFormatter.string(fromByteCount: requiredBytes, countStyle: .file)
            phase = .failed("可用空间不足，至少需要 \(needed) 空余空间。")
            return false
        }
        return true
    }

    private func apply(_ update: DiskBenchmarkProgress) {
        guard isRunning else { return }
        progress = min(max(update.fraction, 0), 1)
        phaseText = update.phase
        progressDetail = update.detail
    }

    private func finishQuick(_ result: DiskQuickResult, volume: DiskVolume) {
        guard isRunning else { return }
        quickResult = result
        phase = .finished
        job = nil
        progress = 1
        phaseText = "快速测试完成"
        progressDetail = ""
        worker = nil
        benchmark = nil
        store(volume: volume, quick: result, sustained: sustainedResult)
    }

    private func finishSustained(_ result: DiskSustainedResult, volume: DiskVolume) {
        guard isRunning else { return }
        sustainedResult = result
        phase = .finished
        job = nil
        progress = 1
        phaseText = "持续写入完成"
        progressDetail = ""
        worker = nil
        benchmark = nil
        store(volume: volume, quick: quickResult, sustained: result)
    }

    private func finish(with error: Error) {
        worker = nil
        benchmark = nil
        job = nil
        if case DiskBenchmarkError.cancelled = error {
            phase = .idle
            phaseText = "已取消"
        } else {
            phase = .failed(error.localizedDescription)
            phaseText = ""
        }
        progress = 0
        progressDetail = ""
    }

    private func store(volume: DiskVolume, quick: DiskQuickResult?, sustained: DiskSustainedResult?) {
        let snapshot = DiskTestSnapshot(
            date: Date(),
            volumeName: volume.name,
            quick: quick,
            sustained: sustained
        )
        lastSnapshot = snapshot
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: PreferenceKey.speedTestDiskResult)
        }
    }
}
