import Foundation
import AVFoundation
import MacAmpObjC

extension AudioEngine {
    // MARK: - Playback Control
    public func play() {
        stalledRecoveryAttempts = 0
        pausedByStalledOutput = false
        if isStreaming {
            if status == .playing { return }
            status = .playing
            if crossfadeArmed && isCrossfading {
                // File -> stream: the file fades out while the stream connects
                crossfadeArmed = false
                startCrossfadeRamp(over: crossfadeDuration)
            }
            startStreamTimer()
            if let sp = streamPlayer {
                sp.play()
            } else if streamNeedsRestart || icySession == nil {
                resetStreamNode()
                startStreamSession()
            } else {
                startStreamNodeIfReady()
            }
            return
        }

        guard let file = audioFile else { return }

        // Resuming from pause: unpause the node (or, if the pause fade is still running, just cancel it)
        if status == .paused {
            guard ensureEngineRunning() else {
                onStreamEvent?(AppConstants.Audio.outputUnavailableMessage)
                return
            }
            status = .playing
            if finishedWhilePaused {
                finishedWhilePaused = false
                handlePlaybackCompletion()
                return
            }
            // A network file still filling its queue starts when its feed says so
            if !remoteWaiting, !MacAmpObjC.play(playerNode) {
                seek(to: currentTrackTime)
                return
            }
            fade(to: 1.0, duration: AudioEngine.fadeInDuration)
            startTimer()
            return
        }

        playbackGeneration += 1
        let gen = playbackGeneration
        finishedWhilePaused = false

        stopFileNode(playerNode)

        let startFrame = rangeStartFrame + AVAudioFramePosition(max(0, min(currentTrackTime, fileDuration)) * sampleRate)
        let frameCount = AVAudioFrameCount(max(0, rangeEndFrame - startFrame))
        guard frameCount > 0 else {
            handlePlaybackCompletion()
            return
        }
        startFrameOffset = startFrame
        guard ensureEngineRunning() else {
            crossfadeArmed = false
            cutCrossfade()
            onStreamEvent?(AppConstants.Audio.outputUnavailableMessage)
            status = .playing
            startTimer()
            return
        }

        if crossfadeArmed && isCrossfading {
            crossfadeArmed = false
            playerNode.volume = 0
            startFileNode(file: file, from: startFrame, frames: frameCount, generation: gen)
            status = .playing
            startCrossfadeRamp(over: crossfadeDuration)
        } else {
            crossfadeArmed = false
            cutCrossfade()
            sourceMixer.outputVolume = 0
            startFileNode(file: file, from: startFrame, frames: frameCount, generation: gen)
            status = .playing
            fade(to: 1.0, duration: AudioEngine.fadeInDuration)
        }
        startTimer()
    }

    private func startFileNode(file: PlaybackSource, from startFrame: AVAudioFramePosition, frames: AVAudioFrameCount, generation gen: Int) {
        scheduleFileSegment(file, from: startFrame, frames: frames, generation: gen)
        // A network file's or plug-in's node starts once its feed has queued enough (scheduleRemote)
        if file is FedSource || MacAmpObjC.play(playerNode) {
            return
        }
        // Engine reported isRunning == true while its HAL IO unit was wedged/asleep ("player did not see an IO cycle.")
        guard forceRestartEngine() else { return }
        // Invalidate any completion callback flushed when forceRestartEngine() stopped the engine.
        playbackGeneration += 1
        let retryGen = playbackGeneration
        scheduleFileSegment(file, from: startFrame, frames: frames, generation: retryGen)
        _ = MacAmpObjC.play(playerNode)
    }

    private func scheduleFileSegment(_ file: PlaybackSource, from startFrame: AVAudioFramePosition, frames: AVAudioFrameCount, generation gen: Int) {
        if let remote = file as? FedSource {
            scheduleRemote(remote, from: startFrame, frames: frames, generation: gen)
            return
        }
        guard let file = file as? AVAudioFile else { return }
        // .dataPlayedBack: fire when the audio has actually been heard, not merely read from disk
        // (otherwise short files "finish" immediately and long ones lose their tail).
        _ = MacAmpObjC.scheduleSegment(on: playerNode, file: file, startingFrame: startFrame, frameCount: frames) { [weak self] in
            DispatchQueue.main.async {
                // An output change can stop the engine and deliver this callback for unplayed audio.
                guard let self, self.playbackGeneration == gen, self.engine.isRunning else { return }
                self.handlePlaybackCompletion()
            }
        }
    }

    /// A network file is decoded into buffers as it arrives: the node waits until a few are queued, pauses when the
    /// network falls behind (Buffering...) and plays on when it catches up, so the time shown stays the time heard
    private func scheduleRemote(_ file: FedSource, from startFrame: AVAudioFramePosition, frames: AVAudioFrameCount, generation gen: Int) {
        let node = playerNode
        matchConnectionFormat(of: node, to: file.processingFormat)
        remoteWaiting = true
        let current = { [weak self] () -> AudioEngine? in
            guard let self, self.playbackGeneration == gen, self.playerNode === node else { return nil }
            return self
        }
        let feed = file.schedule(on: node, from: startFrame, frames: frames, ready: {
            DispatchQueue.main.async {
                guard let self = current(), self.remoteWaiting else { return }
                self.remoteWaiting = false
                guard self.status == .playing else { return }
                if !MacAmpObjC.play(node), self.forceRestartEngine() { self.seek(to: self.currentTrackTime) }
            }
        }, starved: {
            DispatchQueue.main.async {
                guard let self = current(), self.status == .playing else { return }
                self.currentTrackTime = self.nodePlaybackTime() ?? self.currentTrackTime
                self.remoteWaiting = true
                MacAmpObjC.pause(node)
                self.onStreamEvent?(AppConstants.Audio.bufferingMessage)
            }
        }, done: {
            DispatchQueue.main.async {
                guard let self = current(), self.engine.isRunning else { return }
                self.handlePlaybackCompletion()
            }
        }, failed: { error in
            DispatchQueue.main.async { current()?.onStreamEvent?(error.localizedDescription) }
        })
        remoteFeeds[ObjectIdentifier(node)] = feed
    }

    /// Buffers must come in the format the node is connected with; a file player is reconnected when a network file differs
    private func matchConnectionFormat(of node: AVAudioPlayerNode, to format: AVAudioFormat) {
        let current = node.outputFormat(forBus: AudioNodeBus.main)
        guard current.sampleRate != format.sampleRate || current.channelCount != format.channelCount,
              let point = engine.outputConnectionPoints(for: node, outputBus: AudioNodeBus.main).first, let mixer = point.node else { return }
        engine.disconnectNodeOutput(node)
        engine.connect(node, to: mixer, fromBus: AudioNodeBus.main, toBus: point.bus, format: format)
    }

    public func pause() {
        guard status == .playing else { return }
        let duration = fadeOutDuration

        if isStreaming {
            status = .paused
            playbackTimer?.invalidate()
            playbackTimer = nil
            onTimeUpdate?(streamElapsed)
            let sessionToken = streamSessionToken
            fade(to: 0, duration: duration) { [weak self] finished in
                guard let self, finished, self.status == .paused, self.streamSessionToken == sessionToken else { return }
                // Live radio can't be resumed from where it stopped: drop the connection and reconnect on play()
                if let sp = self.streamPlayer {
                    sp.pause()
                } else {
                    self.streamSessionToken += 1
                    self.icySession?.stop()
                    self.resetStreamNode()
                    self.streamNeedsRestart = true
                }
                self.idleEngineIfQuiet()
            }
            return
        }

        // Keep playbackGeneration unchanged: the scheduled segment stays valid across pause/resume,
        // and its completion handler must still advance to the next track.
        cutCrossfade()
        let gen = playbackGeneration
        currentTrackTime = currentTime
        status = .paused
        playbackTimer?.invalidate()
        playbackTimer = nil
        onTimeUpdate?(currentTrackTime)

        fade(to: 0, duration: duration) { [weak self] finished in
            guard let self, finished, self.status == .paused, self.playbackGeneration == gen else { return }
            // The node kept playing during the fade; remember where it really stopped
            self.currentTrackTime = self.nodePlaybackTime() ?? self.currentTrackTime
            MacAmpObjC.pause(self.playerNode)
            self.onTimeUpdate?(self.currentTrackTime)
            self.idleEngineIfQuiet()
        }
    }

    public func togglePause() {
        if status == .playing {
            pause()
        } else if status == .paused {
            play()
        }
    }

    public var currentTime: TimeInterval {
        if isStreaming {
            return streamElapsed
        }
        if status == .paused {
            return currentTrackTime
        }
        guard status == .playing else { return 0 }
        return nodePlaybackTime() ?? currentTrackTime
    }

    /// Position of the file player node, in seconds of the file's timeline (unclamped).
    private func rawNodePlaybackTime() -> TimeInterval? {
        var sampleTime: Double = 0
        var rate: Double = 0
        guard MacAmpObjC.playbackTime(for: playerNode, sampleTime: &sampleTime, sampleRate: &rate), rate > 0 else {
            return nil
        }
        // playerTime counts in the node's output rate, which can differ from the file's rate (44.1k file on a 48k device)
        let played = sampleTime / rate
        return Double(startFrameOffset - rangeStartFrame) / sampleRate + played
    }

    /// Position of the file player node, in seconds of the file's timeline.
    private func nodePlaybackTime() -> TimeInterval? {
        guard let calculated = rawNodePlaybackTime() else { return nil }
        return max(0, min(calculated, fileDuration))
    }

    public func stop() {
        stopInternal(fade: true)
    }

    /// Winamp "Stop w/ fadeout" (Shift+V): stops with a long fade instead of the short anti-click one.
    public func stop(fadeOutDuration: TimeInterval) {
        stopInternal(fade: true, duration: fadeOutDuration)
    }

    /// - Parameter fade: fade out before silencing the node (user Stop), or cut immediately (track ended, errors).
    /// - Parameter duration: fade length; defaults to the "Fade out on Pause/Stop" preference.
    func stopInternal(fade shouldFade: Bool, duration: TimeInterval? = nil) {
        let wasPlaying = (status == .playing)
        stalledRecoveryAttempts = 0
        pausedByStalledOutput = false
        crossfadeArmed = false
        cutCrossfade()
        playbackGeneration += 1
        let gen = playbackGeneration
        finishedWhilePaused = false
        playbackTimer?.invalidate()
        playbackTimer = nil

        let fadeDuration = (shouldFade && wasPlaying) ? (duration ?? fadeOutDuration) : 0

        if isStreaming {
            let nodeToken = streamNodeToken
            // Network and state go away now; the already-queued audio fades out on its own
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            streamSessionToken += 1
            icySession?.stop()
            icySession = nil
            let player = streamPlayer
            streamPlayer = nil
            streamURL = nil
            streamElapsed = 0
            streamNeedsRestart = false
            status = .stopped
            onTimeUpdate?(0)
            fade(to: 0, duration: fadeDuration) { [weak self] _ in
                player?.pause()
                guard let self, self.streamNodeToken == nodeToken else { return }
                self.resetStreamNode()
                self.idleEngineIfQuiet()
            }
            return
        }

        status = .stopped
        startFrameOffset = 0
        currentTrackTime = 0
        onTimeUpdate?(0)

        fade(to: 0, duration: fadeDuration) { [weak self] _ in
            // Skip if play()/seek()/load() already took over the node
            guard let self, self.playbackGeneration == gen else { return }
            self.stopFileNode(self.playerNode)
            self.idleEngineIfQuiet()
        }
    }

    public func seek(to time: TimeInterval) {
        guard !isStreaming else { return }
        guard let file = audioFile else { return }
        let clampedTime = max(0, min(time, fileDuration))
        currentTrackTime = clampedTime

        playbackGeneration += 1
        let gen = playbackGeneration
        finishedWhilePaused = false
        crossfadeArmed = false
        cutCrossfade()
        stopFileNode(playerNode)

        let targetFrame = rangeStartFrame + AVAudioFramePosition(clampedTime * sampleRate)
        let frameCount = AVAudioFrameCount(max(0, rangeEndFrame - targetFrame))
        startFrameOffset = targetFrame

        if status == .playing, frameCount > 0, !ensureEngineRunning() {
            onStreamEvent?(AppConstants.Audio.outputUnavailableMessage)
            startTimer()
            onTimeUpdate?(clampedTime)
            return
        }

        if status == .playing {
            if frameCount > 0 {
                startFileNode(file: file, from: targetFrame, frames: frameCount, generation: gen)
                fade(to: 1.0, duration: AudioEngine.fadeInDuration)
                startTimer()
            } else {
                handlePlaybackCompletion()
            }
        } else if frameCount > 0 {
            scheduleFileSegment(file, from: targetFrame, frames: frameCount, generation: gen)
        }

        onTimeUpdate?(clampedTime)
        onSeek?(clampedTime)
    }

    /// Primes the audio engine in a paused state at a specific timestamp without audible playback.
    /// Used for restoring playback session state across application restarts.
    public func preparePaused(at time: TimeInterval) {
        guard !isStreaming else { return }
        let clampedTime = max(0, min(time, fileDuration > 0 ? fileDuration : time))
        currentTrackTime = clampedTime

        playbackGeneration += 1
        let gen = playbackGeneration
        finishedWhilePaused = false
        crossfadeArmed = false
        cutCrossfade()
        stopFileNode(playerNode)

        if let file = audioFile {
            let targetFrame = rangeStartFrame + AVAudioFramePosition(clampedTime * sampleRate)
            let frameCount = AVAudioFrameCount(max(0, rangeEndFrame - targetFrame))
            startFrameOffset = targetFrame

            if frameCount > 0 {
                scheduleFileSegment(file, from: targetFrame, frames: frameCount, generation: gen)
            }
        }

        sourceMixer.outputVolume = 0
        status = .paused
        playbackTimer?.invalidate()
        playbackTimer = nil
        onTimeUpdate?(clampedTime)
        idleEngineIfQuiet()
    }

    private func handlePlaybackCompletion() {
        if crossfadeArmed {
            // The early end was already reported and nothing took over: just end quietly
            stopInternal(fade: false)
            return
        }
        if status == .playing {
            beginTrackTransition()
            stopInternal(fade: false)
            onPlaybackFinished?()
            DispatchQueue.main.async { [weak self] in
                self?.endTrackTransition()
            }
        } else if status == .paused {
            // Track reached its end during the pause fade-out; advance when the user resumes
            finishedWhilePaused = true
        }
    }

    private func startTimer() {
        playbackTimer?.invalidate()
        var lastSampleTime: AVAudioFramePosition?
        var stalledTicks = 0
        let timer = Timer(timeInterval: AppConstants.Audio.playbackTimerInterval, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            // A network file filling its queue isn't stalled, and hasn't moved
            guard self.status == .playing, !self.remoteWaiting else { return }
            let scheduledEnd = self.sampleRate > 0 ? Double(self.rangeEndFrame - self.rangeStartFrame) / self.sampleRate : self.fileDuration
            let endThreshold = max(self.fileDuration, scheduledEnd) + AppConstants.Audio.trackEndGraceSeconds
            if let raw = self.rawNodePlaybackTime(), max(self.fileDuration, scheduledEnd) > 0, raw >= endThreshold {
                self.handlePlaybackCompletion()
                return
            }
            let renderTime = self.playerNode.lastRenderTime
            let sampleTime: AVAudioFramePosition? = (renderTime?.isSampleTimeValid == true) ? renderTime?.sampleTime : nil
            if sampleTime == nil || sampleTime == lastSampleTime {
                stalledTicks += 1
                if stalledTicks >= AppConstants.Audio.stalledTickLimit {
                    stalledTicks = 0
                    self.recoverStalledOutput()
                    return
                }
            } else {
                lastSampleTime = sampleTime
                stalledTicks = 0
                self.stalledRecoveryAttempts = 0
            }
            let cur = self.currentTime
            self.currentTrackTime = cur
            self.onTimeUpdate?(cur)
            self.startCrossfadeIfDue(at: cur)
        }
        timer.tolerance = AppConstants.Audio.playbackTimerTolerance // lets macOS coalesce wakeups
        RunLoop.main.add(timer, forMode: .common)
        playbackTimer = timer
    }

    private func recoverStalledOutput() {
        let savedTime = currentTrackTime
        stalledRecoveryAttempts += 1
        // A dead output can hang every attempt in AVAudioPlayerNode.play() and keeps the Mac awake: pause until a wake or output change
        guard stalledRecoveryAttempts <= AppConstants.Audio.fastRecoveryAttemptLimit else {
            stalledRecoveryAttempts = 0
            preparePaused(at: savedTime)
            pausedByStalledOutput = true
            onStreamEvent?(AppConstants.Audio.outputUnavailableMessage)
            return
        }
        guard forceRestartEngine() else { return }
        restoreAfterOutputChange(at: savedTime)
    }
}
