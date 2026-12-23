import Foundation
import AVFoundation
import Observation

/// Simple AVPlayer-based audio/video-audio playback with accurate seeking, used to replay
/// recordings from a transcript position.
@MainActor
@Observable
final class AudioPlaybackManager {
    var isPlaying: Bool = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var loadedURL: URL?
    var errorMessage: String?

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var failObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var durationTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var seekToken = 0

    init() {}

    // MARK: Public API

    func play(url: URL, at seconds: TimeInterval) {
        errorMessage = nil
        if url != loadedURL || player == nil {
            load(url: url)
        }
        seekAndPlay(to: seconds)
    }

    func togglePlayPause() {
        guard player != nil else { return }
        if isPlaying {
            pause()
        } else {
            if duration > 0, currentTime >= duration - 0.05 {
                seekAndPlay(to: 0)
            } else {
                player?.play()
                isPlaying = true
            }
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func seek(to seconds: TimeInterval) {
        guard player != nil else { return }
        let target = clamped(seconds)
        currentTime = target
        performSeek(to: target)
    }

    func stop() {
        generation += 1
        durationTask?.cancel()
        durationTask = nil
        player?.pause()
        teardownObservers()
        player?.replaceCurrentItem(with: nil)
        player = nil
        loadedURL = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    // MARK: Loading

    private func load(url: URL) {
        stop()
        errorMessage = nil
        generation += 1
        let gen = generation
        loadedURL = url

        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "找不到音频文件：\(url.lastPathComponent)"
            return
        }

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.actionAtItemEnd = .pause
        player = newPlayer

        timeObserver = newPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                let t = time.seconds
                if t.isFinite { self.currentTime = self.clamped(t) }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.isPlaying = false
                if self.duration > 0 { self.currentTime = self.duration }
            }
        }

        failObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let msg = err?.localizedDescription
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.isPlaying = false
                self.errorMessage = "音频播放失败" + (msg.map { "：\($0)" } ?? "")
            }
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let msg = item.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                self.isPlaying = false
                self.errorMessage = "无法播放该音频文件" + (msg.map { "：\($0)" } ?? "")
            }
        }

        durationTask = Task { [weak self] in
            do {
                let d = try await asset.load(.duration)
                guard !Task.isCancelled else { return }
                let secs = d.isNumeric ? d.seconds : 0
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.duration = secs.isFinite ? max(0, secs) : 0
                }
            } catch {
                guard !Task.isCancelled else { return }
                let msg = error.localizedDescription
                await MainActor.run {
                    guard let self, self.generation == gen else { return }
                    self.isPlaying = false
                    self.errorMessage = "无法读取该音频文件：\(msg)"
                }
            }
        }
    }

    private func teardownObservers() {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
    }

    // MARK: Helpers

    private func seekAndPlay(to seconds: TimeInterval) {
        guard player != nil else { return }
        let target = clamped(seconds)
        currentTime = target
        isPlaying = true
        performSeek(to: target)
    }

    /// Accurate seek; resumes playback afterwards if `isPlaying` is still true.
    private func performSeek(to target: TimeInterval) {
        guard let player else { return }
        seekToken += 1
        let token = seekToken
        player.seek(to: Self.cmTime(target), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, finished, self.seekToken == token, self.isPlaying else { return }
                self.player?.play()
            }
        }
    }

    private func clamped(_ t: TimeInterval) -> TimeInterval {
        var v = t.isFinite ? max(0, t) : 0
        if duration > 0 { v = min(v, duration) }
        return v
    }

    private static func cmTime(_ s: TimeInterval) -> CMTime {
        CMTime(seconds: s, preferredTimescale: 600)
    }
}
