import Foundation
import AVFoundation
import MacAmpObjC

public enum PluginSourceError: LocalizedError, Equatable {
    case notRunning(String)
    /// A bookmark or a typed address keeps no length: MacAmp can only play the entry the plug-in added
    case noLength
    case ring

    public var errorDescription: String? {
        switch self {
        case .notRunning(let id): "plug-in \(id) isn't running"
        case .noLength: "the entry has no length, add it again from its plug-in"
        case .ring: "the plug-in's sound ring failed"
        }
    }
}

extension URL {
    /// A radio / web stream: no length, no seeking. Not a media server's file, nor a plug-in's own entry
    var isRadioStream: Bool { !isFileURL && !RemoteTrack.isTrack(self) && !PluginAudioSource.isEntry(self) }
}

/// `audio.source`: a playlist entry `plugin://<plug-in id>/<item>` whose sound a General Purpose plug-in makes itself.
/// For each run of the file player (start, seek) MacAmp makes a ring in the plug-in's cache folder and sends `source_play`;
/// the plug-in writes the sound there and MacAmp plays it like a file, through the EQ, DSP and visualizers. `source_stop`
/// ends the run. plugins/SDK.md has the protocol.
final class PluginAudioSource: FedSource {
    static let scheme = "plugin"
    /// Frames a ring holds (~3 s at 44.1 kHz)
    static let ringFrames = 1 << 17
    /// No new frames this long while the player plays and has nothing left: the plug-in is gone, the track ends
    static let silenceTimeout: TimeInterval = 10
    /// The same before a run's first frame: a source may first sign in or ask for permission
    static let firstFrameTimeout: TimeInterval = 60
    /// How often MacAmp looks for new frames while it waits; seldom while paused (near-zero CPU when idle)
    static let pollMicroseconds: useconds_t = 5_000
    static let pausedPollMicroseconds: useconds_t = 100_000

    let processingFormat: AVAudioFormat
    let length: AVAudioFramePosition
    let title: String
    let artist: String
    let bitrate = 0
    let url: URL
    private let folder: URL
    /// Sends an event to the plug-in; called on the main thread
    private let send: ([String: Any]) -> Void
    /// One run at a time, so a seek's `source_stop` always comes before the next `source_play`
    private let queue = DispatchQueue(label: "MacAmp.PluginAudioSource", qos: .userInitiated)
    private let lock = NSLock()
    private var playing = false

    /// The player plays this entry (the engine sets it on the main thread; runs read it on theirs)
    var isPlaying: Bool {
        get { lock.withLock { playing } }
        set { lock.withLock { playing = newValue } }
    }

    static func isEntry(_ url: URL) -> Bool { url.scheme?.lowercased() == scheme }

    /// The plug-in an entry belongs to: its host, percent-decoded
    static func pluginID(of url: URL) -> String? {
        guard isEntry(url) else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedHost?.removingPercentEncoding
    }

    /// A crossfade overlaps two runs: never two entries of one plug-in, which makes one sound at a time. An unknown next
    /// track (a new shuffle pass) may be one
    static func canCrossfade(from current: URL?, to next: URL?) -> Bool {
        guard let owner = current.flatMap(pluginID(of:)) else { return true }
        guard let next else { return false }
        return pluginID(of: next)?.caseInsensitiveCompare(owner) != .orderedSame
    }

    init?(url: URL, title: String, artist: String, duration: TimeInterval, rate: Double, folder: URL,
          send: @escaping ([String: Any]) -> Void) {
        guard duration > 0, rate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { return nil }
        self.processingFormat = format
        self.length = AVAudioFramePosition(duration * rate)
        self.title = title
        self.artist = artist
        self.url = url
        self.folder = folder
        self.send = send
    }

    func schedule(on node: AVAudioPlayerNode, from start: AVAudioFramePosition, frames: AVAudioFrameCount,
                  ready: @escaping () -> Void, starved: @escaping () -> Void,
                  done: @escaping () -> Void, failed: @escaping (Error) -> Void) -> RemoteAudioFile.Feed {
        let feed = RemoteAudioFile.Feed()
        let format = processingFormat
        queue.async { [self] in
            let ring = SourceRing(folder: folder, rate: format.sampleRate, channels: Int(format.channelCount), frames: Self.ringFrames)
            if let ring {
                let event: [String: Any] = ["event": "source_play", "url": url.absoluteString, "position": Double(start) / format.sampleRate,
                                            "path": ring.path, "rate": format.sampleRate, "channels": ring.channels,
                                            "format": "f32", "frames": ring.frames]
                // A run also starts while paused (a seek, a resumed session): a live source then waits for `state` playing
                DispatchQueue.main.async { [send] in send(event.merging(["paused": !self.isPlaying]) { $1 }) }
            }
            feed.run(on: node, format: format, frames: frames, read: { buffer in
                guard let ring else { throw PluginSourceError.ring }
                return try ring.read(into: buffer, feed: feed, playing: { self.isPlaying })
            }, ready: ready, starved: starved, done: done, failed: failed)
            if let ring {
                let event: [String: Any] = ["event": "source_stop", "url": url.absoluteString, "path": ring.path]
                DispatchQueue.main.async { [send] in send(event) }
            }
        }
        return feed
    }
}

/// The shared memory of one run (layout: `MacAmpSourceRing…` in MacAmpDSPUnit.h). The plug-in writes interleaved f32
/// frames and advances `written`; MacAmp reads them and advances `read`; `ended` set: no more frames will come.
final class SourceRing {
    let path: String
    let frames: Int
    let channels: Int
    private let base: UnsafeMutableRawPointer
    private let size: Int
    /// Kept open to see the file's size: a plug-in that truncates it would fault the mapping
    private let fd: Int32
    /// Frames MacAmp has taken
    private var position: UInt64 = 0

    init?(folder: URL, rate: Double, channels: Int, frames: Int) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("source-\(UUID().uuidString).ring").path
        let size = Int(MacAmpDSPRingDataOffset) + frames * channels * MemoryLayout<Float>.size
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return nil }
        guard ftruncate(fd, off_t(size)) == 0, let map = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              map != UnsafeMutableRawPointer(bitPattern: -1) else {
            close(fd)
            unlink(path)
            return nil
        }
        let header = map.assumingMemoryBound(to: UInt32.self)
        header[0] = UInt32(MacAmpSourceRingMagic)
        header[1] = UInt32(MacAmpSourceRingVersion)
        header[2] = UInt32(rate.rounded())
        header[3] = UInt32(channels)
        header[4] = UInt32(frames)
        (self.path, self.frames, self.channels, self.base, self.size, self.fd) = (path, frames, channels, map, size, fd)
    }

    deinit {
        munmap(base, size)
        close(fd)
        unlink(path)
    }

    private func counter(_ offset: Int) -> UnsafeMutablePointer<UInt64> {
        base.advanced(by: offset).assumingMemoryBound(to: UInt64.self)
    }

    /// Waits for `buffer.frameLength` frames (what is left once the plug-in has ended) and copies them in, a channel each.
    /// 0: the plug-in ended, or the run was cancelled. `playing`: only silence while the player plays can time out
    func read(into buffer: AVAudioPCMBuffer, feed: RemoteAudioFile.Feed, playing: () -> Bool = { true }) throws -> AVAudioFrameCount {
        let want = UInt64(buffer.frameLength)
        var lastWritten = position
        var quietSince = Date()
        while !feed.isCancelled {
            // shortcut: a truncation between this check and the reads below still faults, a microsecond window; catch SIGBUS if plug-ins ever resize rings
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_size >= size else { throw PluginSourceError.ring }
            // `ended` first: everything written before it was set is then in `written`
            let ended = MacAmpRingLoad(counter(Int(MacAmpSourceRingEndedOffset))) != 0
            let written = MacAmpRingLoad(counter(Int(MacAmpSourceRingWrittenOffset)))
            guard written >= position, written - position <= UInt64(frames) else { throw PluginSourceError.ring }
            let available = written - position
            if available >= want || ended {
                let count = Int(min(available, want))
                copy(count, into: buffer)
                position += UInt64(count)
                MacAmpRingStore(counter(Int(MacAmpSourceRingReadOffset)), position)
                return AVAudioFrameCount(count)
            }
            let waiting = playing()
            if written != lastWritten || !feed.isIdle || !waiting {
                (lastWritten, quietSince) = (written, Date())
            } else if Date().timeIntervalSince(quietSince) > (written == 0 ? PluginAudioSource.firstFrameTimeout : PluginAudioSource.silenceTimeout) {
                throw RemoteReadError.timedOut
            }
            usleep(waiting ? PluginAudioSource.pollMicroseconds : PluginAudioSource.pausedPollMicroseconds)
        }
        return 0
    }

    private func copy(_ count: Int, into buffer: AVAudioPCMBuffer) {
        guard let out = buffer.floatChannelData else { return }
        let data = base.advanced(by: Int(MacAmpDSPRingDataOffset)).assumingMemoryBound(to: Float.self)
        let channels = min(channels, Int(buffer.format.channelCount))
        for frame in 0..<count {
            let at = Int((position + UInt64(frame)) % UInt64(frames)) * self.channels
            for channel in 0..<channels {
                let sample = data[at + channel]
                out[channel][frame] = sample.isFinite ? sample : 0 // a NaN would silence the EQ until the next track
            }
        }
    }
}
