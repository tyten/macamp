import Foundation
import AppKit
import AVFoundation
import MacAmpObjC

enum AudioNodeBus {
    static let main: AVAudioNodeBus = 0
    static let filePrimary: AVAudioNodeBus = 0
    static let stream: AVAudioNodeBus = 1
    static let fileCrossfade: AVAudioNodeBus = 2
}

/// Playback engine. Graph:
///
///     playerNode (files)  ─┐
///                          ├─ sourceMixer (fade gain + balance) ─ EQ ─ TimePitch ─ Reverb ─ visMixer ─ mainMixer (volume) ─ output
///     streamNode (radio)  ─┘                                                                └─ tap: spectrum / oscilloscope
///
/// Internet radio is decoded by `StreamDecoder` and played through the same graph, so EQ, DSP and the
/// visualizer work for streams too. Formats the decoder cannot handle (Ogg Vorbis, fMP4 or encrypted HLS) fall back to `AVPlayer`.
///
/// Main-thread confined, except for the mixer tap and the stream decoding queue.
public class AudioEngine {
    public static let shared = AudioEngine()

    // AVFoundation Engine
    let engine = AVAudioEngine()
    /// File player for the current track. Crossfading swaps it with `spareNode`, which then plays the
    /// end of the previous track while it fades out.
    var playerNode = AVAudioPlayerNode()
    var spareNode = AVAudioPlayerNode()
    /// Level of the track on `playerNode` (1 = as recorded); the user's volume stays on the main mixer
    var trackGain: Float = 1
    /// The file `trackGain` belongs to
    var gainPath: String?
    /// Asked for a file's level in dB before it plays (plug-ins answer it); nil or 0 = as recorded
    public var trackGainFor: ((URL) async -> Double)?
    /// The sound of a plug-in's `plugin://` entry at this rate; throws a PluginSourceError when it can't play
    var pluginSourceFor: ((URL, Double) throws -> PluginAudioSource)?
    let streamNode = AVAudioPlayerNode()
    let sourceMixer = AVAudioMixerNode()
    let eqNode = AVAudioUnitEQ(numberOfBands: 10)
    let timePitchNode = AVAudioUnitTimePitch()
    let reverbNode = AVAudioUnitReverb()
    let visMixer = AVAudioMixerNode()

    // Analysis
    let fftAnalyzer = FFTAnalyzer(fftSize: Int(AppConstants.Audio.bufferSize))
    public let visualizerFrame = VisualizerFrameBuffer()

    // Playback state (local files, and network files read as they play)
    var audioFile: PlaybackSource?
    /// Network file feeds by player node: stopping a node ends its feed
    var remoteFeeds: [ObjectIdentifier: RemoteAudioFile.Feed] = [:]
    /// A network file's node waits for its feed to queue enough audio (start, seek, network running behind)
    var remoteWaiting = false
    private var currentSecurityScopedURL: URL?
    var fileDuration: TimeInterval = 0
    var sampleRate: Double = AppConstants.Audio.defaultSampleRate
    var startFrameOffset: AVAudioFramePosition = 0
    /// CUE track inside the file: frames played are [rangeStartFrame, rangeEndFrame); the whole file otherwise.
    /// `fileDuration` and all times below are relative to the range start.
    var rangeStartFrame: AVAudioFramePosition = 0
    var rangeEndFrame: AVAudioFramePosition = 0
    var currentTrackTime: TimeInterval = 0
    /// Invalidates completion handlers of segments scheduled before a stop/seek/new track.
    var playbackGeneration: Int = 0
    /// Incremented on every load(); lets a superseded concurrent load bail out after its await.
    private var loadGeneration: Int = 0
    /// The scheduled segment finished while a pause fade-out was in progress; resume must advance instead.
    var finishedWhilePaused = false
    private var playbackActivity: NSObjectProtocol?
    private var activeLoads: Int = 0
    private var transitionCount: Int = 0
    var stalledRecoveryAttempts = 0
    /// Paused by recoverStalledOutput(); the next wake or output change plays on (exposed for tests).
    public internal(set) var pausedByStalledOutput = false

    /// True while a ProcessInfo user-initiated playback assertion is held (exposed for tests).
    public var isHoldingPlaybackActivity: Bool { playbackActivity != nil }

    public func beginTrackTransition() {
        transitionCount += 1
        updatePlaybackActivity()
    }

    public func endTrackTransition() {
        transitionCount = max(0, transitionCount - 1)
        updatePlaybackActivity()
        idleEngineIfQuiet()
    }

    private func updatePlaybackActivity() {
        let shouldHold = status == .playing || activeLoads > 0 || transitionCount > 0
        if shouldHold {
            if playbackActivity == nil {
                playbackActivity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiated,
                    reason: AppConstants.Audio.playbackActivityReason
                )
            }
        } else if let playbackActivity {
            ProcessInfo.processInfo.endActivity(playbackActivity)
            self.playbackActivity = nil
        }
    }

    public internal(set) var status: PlayerStatus = .stopped {
        didSet {
            if oldValue != status {
                (audioFile as? PluginAudioSource)?.isPlaying = status == .playing
                updatePlaybackActivity()
                updateAnalysisTap()
                onStatusUpdate?(status)
            }
        }
    }
    public private(set) var currentMetadata: TrackMetadata?

    // Callbacks
    public var onStatusUpdate: ((PlayerStatus) -> Void)?
    public var onTimeUpdate: ((TimeInterval) -> Void)?
    public var onSeek: ((TimeInterval) -> Void)?
    public var onVolumeUpdate: ((Double) -> Void)?
    public var onPlaybackFinished: (() -> Void)?
    
    /// Crossfade length in seconds (0 = off). The next track starts this long before the current one ends.
    public var crossfadeDuration: TimeInterval = 0
    /// Asked near a track's end: true when another file will follow (so ending early is safe).
    public var canCrossfadeIntoNext: (() -> Bool)?
    /// Early end reported; the next load overlaps instead of cutting the track.
    var crossfadeArmed = false
    var crossfadeTimer: Timer?
    /// True while the previous track is still audible under the new one (exposed for tests).
    public internal(set) var isCrossfading = false
    /// Main thread, one per 1024-frame analysis window (~43 fps at 44.1 kHz); nothing while silent.
    /// Read the frame with `frame.read(spectrum:waveform:)`.
    public var onVisualizerFrame: ((VisualizerFrameBuffer) -> Void)?
    public var onMetadataUpdate: ((_ artist: String, _ title: String, _ bitrate: Int?, _ sampleRate: Int?, _ isSong: Bool) -> Void)?
    /// Short user-facing messages for buffering, reconnects and audio output errors.
    public var onStreamEvent: ((String) -> Void)?

    /// When false (visualizer off, windows hidden/minimized) the spectrum tap is removed entirely.
    public var isAnalysisEnabled: Bool = true {
        didSet { if oldValue != isAnalysisEnabled { updateAnalysisTap() } }
    }

    // Streaming state
    public internal(set) var icySession: RadioStreamSession?
    var streamURL: URL?
    /// AVPlayer fallback for formats StreamDecoder can't decode (no EQ/DSP/visualizer there).
    var streamPlayer: AVPlayer?
    public var isStreaming: Bool { streamURL != nil }
    /// True when the current stream is decoded in-engine (EQ/DSP/visualizer apply); false for the AVPlayer fallback.
    public var isStreamDecodedInEngine: Bool { isStreaming && streamPlayer == nil }
    var streamElapsed: TimeInterval = 0
    /// Bumped whenever the network session is replaced; drops deliveries from an old session.
    var streamSessionToken: Int = 0
    /// Bumped whenever streamNode is stopped; drops completion handlers of its old buffers.
    var streamNodeToken: Int = 0
    var streamFormat: AVAudioFormat?
    /// Seconds of decoded audio scheduled on streamNode and not yet played back.
    public internal(set) var streamBufferedSeconds: Double = 0
    var isStreamNodeStarted = false
    /// Paused/interrupted stream: the next play() opens a fresh connection (live radio can't resume).
    var streamNeedsRestart = false
    var reconnectAttempts = 0
    var reconnectWorkItem: DispatchWorkItem?
    public static let streamPrebufferSeconds: Double = 0.75
    public static let maxReconnectAttempts = 3
    public static var reconnectDelay: TimeInterval = 2.0

    // Fades
    var fadeTimer: Timer?
    var fadeToken: Int = 0
    var fadeCompletion: ((Bool) -> Void)?
    static let fadeInDuration: TimeInterval = 0.03

    // Progress tracking timer
    var playbackTimer: Timer?
    var isTapInstalled: Bool = false
    public internal(set) var currentOutputDeviceID: AudioDeviceID? = nil
    /// The HAL output unit (exposed for tests).
    public var engineOutputUnit: AudioUnit? { engine.outputNode.audioUnit }

    private init() {
        setupGraph()
        setupEQ()
        setupDSP()
        setupNotifications()

        // Restore custom output device if saved in persistence
        if let savedUID = PersistenceManager.shared.state.selectedAudioOutputDeviceUID,
           let found = AudioDeviceManager.shared.availableDevices.first(where: { $0.uid == savedUID }) {
            setOutputDevice(deviceID: found.id)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        currentSecurityScopedURL?.stopAccessingSecurityScopedResource()
    }

    private func setupNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEngineConfigurationChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: engine
        )
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(handleSystemOrDisplayWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(handleSystemOrDisplayWake(_:)),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
    }

    @objc private func handleEngineConfigurationChange(_ notification: Notification) {
        // AVFoundation stops the engine and posts this from its own internal queue.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.engine.isRunning else { return }
            self.stalledRecoveryAttempts = 0
            let savedTime = self.currentTrackTime
            let devices = AudioDeviceManager.shared
            devices.refreshDevices()
            _ = self.applyOutputDevice(devices.activeOutputDeviceID())
            if self.pausedByStalledOutput {
                self.resumeAfterStalledOutput()
                return
            }
            if self.status == .playing {
                guard self.ensureEngineRunning() else { return }
            }
            self.restoreAfterOutputChange(at: savedTime)
            print("AudioEngine: Audio configuration changed, playback is \(self.status)")
        }
    }

    @objc private func handleSystemOrDisplayWake(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.pausedByStalledOutput {
                self.resumeAfterStalledOutput()
                return
            }
            guard self.status == .playing else { return }
            self.stalledRecoveryAttempts = 0
            let nodeStopped = (!self.isStreaming && !self.remoteWaiting && !self.playerNode.isPlaying)
                || (self.isStreamDecodedInEngine && self.isStreamNodeStarted && !self.streamNode.isPlaying)
            guard !self.engine.isRunning || nodeStopped else { return }
            let savedTime = self.currentTrackTime
            guard self.forceRestartEngine() else { return }
            self.restoreAfterOutputChange(at: savedTime)
        }
    }

    /// Plays on after recoverStalledOutput() paused; stays armed while the output is still unavailable.
    private func resumeAfterStalledOutput() {
        play()
        if status != .playing { pausedByStalledOutput = true }
    }

    func restoreAfterOutputChange(at savedTime: TimeInterval) {
        reinstallMixerTap()
        if status == .playing {
            resumeAfterRouteChange(at: savedTime)
        } else if status == .paused, audioFile != nil {
            preparePaused(at: savedTime)
        }
    }

    /// The engine drops scheduled buffers on a route change; restart whatever was playing.
    private func resumeAfterRouteChange(at savedTime: TimeInterval) {
        if isStreaming {
            if let sp = streamPlayer {
                sp.play()
            } else {
                resetStreamNode()
                startStreamSession()
            }
            startStreamTimer()
        } else if audioFile != nil {
            // seek() reschedules from savedTime and restarts the node because status is .playing
            seek(to: savedTime)
        }
    }


    private func setupGraph() {
        engine.attach(playerNode)
        engine.attach(spareNode)
        engine.attach(streamNode)
        engine.attach(sourceMixer)
        engine.attach(eqNode)
        engine.attach(timePitchNode)
        engine.attach(reverbNode)
        engine.attach(visMixer)
        visMixer.outputVolume = 1.0

        engine.connect(playerNode, to: sourceMixer, fromBus: AudioNodeBus.main, toBus: AudioNodeBus.filePrimary, format: nil)
        engine.connect(spareNode, to: sourceMixer, fromBus: AudioNodeBus.main, toBus: AudioNodeBus.fileCrossfade, format: nil)
        // streamNode is connected to bus 1 once the stream's decoded format is known
        engine.connect(sourceMixer, to: eqNode, format: nil)
        // EQ -> [TimePitch] -> [Reverb] -> visMixer -> mainMixer: DSP nodes are wired in only while active (see rewireDSPChain)
        engine.connect(eqNode, to: visMixer, format: nil)
        engine.connect(visMixer, to: engine.mainMixerNode, format: nil)

        // Started on first play, paused again when idle: a running engine renders silence through
        // EQ/TimePitch/Reverb non-stop (~5% CPU on Apple Silicon) even with nothing playing.
        engine.prepare()
    }
    
    /// The file's real bitrate in kbps (MP3 320, FLAC ~900, CD / WAV 1411), as Core Audio reports it; else size / length
    nonisolated static func fileBitrate(_ url: URL, duration: TimeInterval) -> Int {
        var fileID: AudioFileID?
        if AudioFileOpenURL(url as CFURL, .readPermission, 0, &fileID) == noErr, let fileID {
            defer { AudioFileClose(fileID) }
            var rate: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioFileGetProperty(fileID, kAudioFilePropertyBitRate, &size, &rate) == noErr, rate > 0 { return Int(rate / 1000) }
        }
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return duration > 0 && bytes > 0 ? Int(Double(bytes) * 8 / duration / 1000) : 0
    }

    /// Test runs (./build.sh test sets MACAMP_TEST_HOME) play into a muted output unit: volume, fades and the
    /// visualizer tap work as usual before it, but nothing reaches the speakers.
    static let isTestRun = ProcessInfo.processInfo.environment["MACAMP_TEST_HOME"] != nil

    /// Mutes the output unit in test runs; again after every start and device change, which can reset it
    func silenceIfTestRun() {
        guard AudioEngine.isTestRun, let unit = engine.outputNode.audioUnit else { return }
        AudioUnitSetParameter(unit, kHALOutputParam_Volume, kAudioUnitScope_Global, 0, 0, 0)
    }

    private func startEngineOnce() -> Bool {
        MacAmpObjC.start(engine)
    }

    @discardableResult
    func forceRestartEngine() -> Bool {
        if isTapInstalled {
            MacAmpObjC.removeTap(on: visMixer, bus: AudioNodeBus.main)
            isTapInstalled = false
        }
        MacAmpObjC.stop(engine)
        let devices = AudioDeviceManager.shared
        devices.refreshDevices()
        _ = applyOutputDevice(devices.activeOutputDeviceID(), force: true)
        MacAmpObjC.prepare(engine)
        if startEngineOnce() {
            silenceIfTestRun()
            updateAnalysisTap()
            print("AudioEngine: Engine restarted after refreshing the output device")
            return true
        }
        // Sample rate or channel layout may have changed while sleeping; reset the graph state and retry once.
        MacAmpObjC.reset(engine)
        _ = applyOutputDevice(devices.activeOutputDeviceID(), force: true)
        MacAmpObjC.prepare(engine)
        if startEngineOnce() {
            silenceIfTestRun()
            updateAnalysisTap()
            print("AudioEngine: Engine restarted after reset")
            return true
        }
        print("AudioEngine: Could not restart AVAudioEngine")
        return false
    }

    @discardableResult
    func ensureEngineRunning() -> Bool {
        silenceIfTestRun()
        if engine.isRunning { return true }
        if startEngineOnce() {
            silenceIfTestRun()
            return true
        }
        return forceRestartEngine()
    }
    
    /// Pauses the audio I/O while nothing is audible, so a paused/stopped player uses 0% CPU.
    func idleEngineIfQuiet() {
        guard status != .playing, activeLoads == 0, transitionCount == 0, engine.isRunning else { return }
        MacAmpObjC.pause(engine)
    }
    
    public var isEngineRunning: Bool { engine.isRunning }


    /// DSP "Enable" switch from Preferences
    var isDspEnabled = false
    
    /// DSP nodes currently wired into the graph
    var wiredTimePitch = false
    var wiredReverb = false
    /// A DSP/Effect plug-in's unit (`audio.process`): in the chain after the built-in effects while one is subscribed
    var pluginDSP: AVAudioUnit?
    var wiredPluginDSP: AVAudioUnit?

    // MARK: - Track Loading
    @MainActor
    public func load(url: URL) async throws -> TrackMetadata {
        stalledRecoveryAttempts = 0
        pausedByStalledOutput = false
        activeLoads += 1
        updatePlaybackActivity()
        defer {
            activeLoads -= 1
            updatePlaybackActivity()
        }
        loadGeneration += 1
        let loadToken = loadGeneration
        // A Subsonic / media server track is read over the network as it plays; a type only a plug-in decodes, or a server
        // without Range requests, plays from a downloaded copy. The old track keeps playing while it opens.
        var url = url
        var remote: FedSource?
        if PluginAudioSource.isEntry(url) {
            let rate = engine.outputNode.outputFormat(forBus: AudioNodeBus.main).sampleRate
            guard let open = pluginSourceFor else { throw PluginSourceError.notRunning(PluginAudioSource.pluginID(of: url) ?? "") }
            remote = try open(url, rate > 0 ? rate : AppConstants.Audio.defaultSampleRate)
        } else if RemoteTrack.isTrack(url) {
            remote = try await RemoteTrack.open(url)
            guard loadToken == loadGeneration else { throw CancellationError() }
            if remote == nil {
                url = try await RemoteTrack.localFile(for: url)
                guard loadToken == loadGeneration else { throw CancellationError() }
            }
        }

        // Track change: quick fade so the old track doesn't end with a click
        if status == .playing && fadeOutDuration > 0 && !crossfadeArmed {
            await fadeOutAsync(duration: min(AppConstants.Audio.trackChangeFadeMax, fadeOutDuration))
            guard loadToken == loadGeneration else { throw CancellationError() }
        }

        // Loading a new track always ends the previous one; otherwise a paused segment of the
        // old file would be resumed by play() instead of the new track.
        teardownCurrentSource()
        if status != .stopped {
            status = .stopped
        }

        if let old = currentSecurityScopedURL {
            old.stopAccessingSecurityScopedResource()
            currentSecurityScopedURL = nil
        }
        if url.isFileURL && url.startAccessingSecurityScopedResource() {
            currentSecurityScopedURL = url
        }

        if let remote {
            return useRemoteFile(remote, url: url)
        }

        // Remote Audio / SHOUTcast / Icecast stream handling
        if !url.isFileURL {
            guard !MacAmpNetwork.isOffline else { throw MacAmpNetwork.offlineError }
            // Resolve direct stream endpoint if URL is a .pls or .m3u
            let resolvedURL = await ICYStreamSession.resolveStreamURL(from: url)
            guard loadToken == loadGeneration else { throw CancellationError() }

            self.streamURL = resolvedURL
            self.streamElapsed = 0
            self.fileDuration = 0
            self.currentTrackTime = 0
            self.reconnectAttempts = 0
            startStreamSession()

            let fallbackTitle = resolvedURL.lastPathComponent.isEmpty ? (resolvedURL.host ?? AppConstants.Audio.radioTitlePlaceholder) : resolvedURL.lastPathComponent
            let meta = TrackMetadata(
                url: url,
                title: fallbackTitle,
                artist: AppConstants.Audio.radioArtistPlaceholder,
                duration: 0,
                bitrate: AppConstants.Audio.defaultStreamBitrate,
                sampleRate: AppConstants.Audio.defaultStreamSampleRate,
                audioMode: .stereo
            )
            self.currentMetadata = meta
            return meta
        }

        // Local audio file (a CUE track plays a range of it)
        let localURL = url.withoutPlaybackRange
        let range = url.playbackRange
        // MIDI plays from its rendered audio (rendered once, then cached)
        // MIDI plays from its rendering, a video from the audio track picked in the Video window,
        // MKV / WMA / APE... from what the converter plug-in made of them
        let audioURL: URL
        if let chosen = VideoTracks.audioOverride(for: localURL) {
            audioURL = chosen
        } else if MIDIRenderer.isMIDI(localURL) {
            audioURL = try await MIDIRenderer.renderedFile(for: localURL)
        } else if PluginConversion.needsConversion(localURL) {
            audioURL = try await PluginConversion.convert(localURL)
        } else {
            audioURL = localURL
        }
        guard loadToken == loadGeneration else { throw CancellationError() }
        let file = try AVAudioFile(forReading: audioURL)
        CacheStore.touch(audioURL)

        var duration: TimeInterval = 0
        if file.processingFormat.sampleRate > 0 && file.length > 0 {
            duration = Double(file.length) / file.processingFormat.sampleRate
        }

        // Tags of a CUE track's file describe the album; the playlist entry has the track's own
        var (artist, title) = ("", "")
        if range == nil {
            let (resolvedDur, resolvedArtist, resolvedTitle) = await TrackItem.resolveMetadataAsync(from: localURL)
            guard loadToken == loadGeneration else { throw CancellationError() }
            // A converted file's own length is what plays (a module renders with a short fade the plug-in doesn't count)
            if resolvedDur > 0, audioURL == localURL || MIDIRenderer.isMIDI(localURL) {
                duration = resolvedDur
            }
            (artist, title) = (resolvedArtist, resolvedTitle)
        }

        let gain = await trackGainFor?(localURL) ?? 0
        guard loadToken == loadGeneration else { throw CancellationError() }
        self.gainPath = localURL.path
        self.trackGain = Self.gainFactor(gain)
        self.audioFile = file
        self.sampleRate = file.processingFormat.sampleRate

        // Untagged file: empty artist, title = file name (same as the playlist shows it)
        let finalTitle = title
        let finalArtist = artist

        let channels = file.processingFormat.channelCount
        let channelMode: AudioChannelMode = channels > 1 ? .stereo : .mono
        let bitrate = AudioEngine.fileBitrate(audioURL, duration: duration)

        let totalFrames = file.length > 0 ? file.length : AVAudioFramePosition(duration * sampleRate)
        if let range {
            rangeStartFrame = min(totalFrames, AVAudioFramePosition(range.start * sampleRate))
            rangeEndFrame = range.end.map { min(totalFrames, AVAudioFramePosition($0 * sampleRate)) } ?? totalFrames
            rangeEndFrame = max(rangeStartFrame, rangeEndFrame)
            duration = Double(rangeEndFrame - rangeStartFrame) / sampleRate
        } else {
            rangeStartFrame = 0
            rangeEndFrame = totalFrames
        }

        self.fileDuration = duration

        let meta = TrackMetadata(
            url: url,
            title: finalTitle,
            artist: finalArtist,
            duration: duration,
            bitrate: bitrate,
            sampleRate: Int(sampleRate / 1000),
            audioMode: channelMode
        )
        self.currentMetadata = meta
        return meta
    }

    /// A network file becomes the current track: the whole file, its tags if it has them (else the playlist's)
    private func useRemoteFile(_ file: FedSource, url: URL) -> TrackMetadata {
        audioFile = file
        (file as? PluginAudioSource)?.isPlaying = status == .playing
        sampleRate = file.processingFormat.sampleRate
        trackGain = 1
        gainPath = nil
        rangeStartFrame = 0
        rangeEndFrame = file.length
        fileDuration = sampleRate > 0 ? Double(file.length) / sampleRate : 0
        let meta = TrackMetadata(url: url, title: file.title.isEmpty ? url.deletingPathExtension().lastPathComponent : file.title,
                                 artist: file.artist, duration: fileDuration, bitrate: file.bitrate, sampleRate: Int(sampleRate / 1000),
                                 audioMode: file.processingFormat.channelCount > 1 ? .stereo : .mono)
        currentMetadata = meta
        return meta
    }

    /// Stops a file player node, and the network feed filling it
    func stopFileNode(_ node: AVAudioPlayerNode) {
        remoteFeeds.removeValue(forKey: ObjectIdentifier(node))?.cancel()
        if node === playerNode { remoteWaiting = false }
        MacAmpObjC.stop(node)
    }

    /// Stops and forgets the current file or stream source (no status change, no fade).
    private func teardownCurrentSource() {
        playbackGeneration += 1
        finishedWhilePaused = false
        if crossfadeArmed && audioFile != nil {
            // Keep the old track playing on the other node; play() fades it out under the new one
            cutCrossfade()
            swap(&playerNode, &spareNode)
            isCrossfading = true
        } else {
            crossfadeArmed = false
            cutCrossfade()
            stopFileNode(playerNode)
        }
        remoteWaiting = false
        audioFile = nil
        playbackTimer?.invalidate()
        playbackTimer = nil
        startFrameOffset = 0
        currentTrackTime = 0
        teardownStream()
    }

    public func updateCurrentMetadata(title: String, artist: String, bitrate: Int? = nil, sampleRate: Int? = nil) {
        guard let old = currentMetadata else { return }
        currentMetadata = TrackMetadata(
            url: old.url,
            title: title,
            artist: artist,
            duration: old.duration,
            bitrate: bitrate ?? old.bitrate,
            sampleRate: sampleRate ?? old.sampleRate,
            audioMode: old.audioMode
        )
    }
}
