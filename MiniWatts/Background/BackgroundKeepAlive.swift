import AVFoundation
import Foundation

/// Opt-in background keep-alive (Settings › Recording, off by default).
///
/// While MiniWatts is off screen with this on, a silent buffer loops through an
/// `AVAudioPlayer` in a `.playback` session mixed with others. `UIBackgroundModes =
/// audio` (already declared for the floating meter) then keeps the process running,
/// so `PowerMonitor`'s one-second tick keeps reading the sensors, the charge session
/// keeps recording, and the tick keeps feeding the live activity and the widget.
///
/// Nothing is audible: the samples are zero and the session mixes, so whatever the
/// phone is already playing keeps playing. The system can still end the process
/// under memory pressure; this only stops it being suspended.
///
/// A phone call, Siri or an alarm interrupts the session and stops the player; a
/// route change can stop it; a media-services reset invalidates it outright. Each
/// of those restarts it, as long as it is still wanted.
@MainActor
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()

    /// True from `start()` until `stop()`, whether or not the player is playing at
    /// this instant (an interruption may have paused it).
    private(set) var isWanted = false
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []

    var isPlaying: Bool { player?.isPlaying == true }

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            MainActor.assumeIsolated {
                // Resume on `.ended` regardless of `shouldResume`: there is nothing
                // to hear, so there is no one to annoy by coming back.
                if type == .ended {
                    BackgroundKeepAlive.shared.restart()
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: nil, queue: .main) { note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated {
                // Category changes (the floating meter setting its session) are harmless.
                guard reason != .categoryChange else { return }
                let keepAlive = BackgroundKeepAlive.shared
                if keepAlive.isWanted, !keepAlive.isPlaying {
                    keepAlive.restart()
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                BackgroundKeepAlive.shared.restart()
            }
        })
    }

    /// Starts the silent loop, or does nothing if it is already playing.
    func start() {
        isWanted = true
        if let player {
            if player.isPlaying { return }
            // Stopped by an interruption we did not see end; build it again.
            player.stop()
            self.player = nil
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.silentWAV)
            player.numberOfLoops = -1
            player.volume = 0
            player.prepareToPlay()
            player.play()
            self.player = player
        } catch {
            // Nothing to show: the app simply gets suspended as it would without
            // this setting. The next background transition tries again.
            player = nil
        }
    }

    /// Stops the loop. The session is released only when nothing else needs it:
    /// the floating meter shares it, and deactivating it under a running Picture in
    /// Picture window would stop that too.
    func stop(releaseSession: Bool) {
        isWanted = false
        guard let player else { return }
        player.stop()
        self.player = nil
        if releaseSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    private func restart() {
        guard isWanted else { return }
        player?.stop()
        player = nil
        start()
    }

    /// One second of 8 kHz mono 16-bit silence, as a WAV file in memory.
    private static let silentWAV: Data = {
        let sampleRate: UInt32 = 8000
        let dataSize = sampleRate * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))          // fmt chunk size
        append(UInt16(1))           // PCM
        append(UInt16(1))           // mono
        append(sampleRate)
        append(sampleRate * 2)      // byte rate
        append(UInt16(2))           // block align
        append(UInt16(16))          // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }()
}
