import Cocoa
import Foundation
import UserNotifications

/// The host wired to the player, and the player controls added in 0.14: `play` by playlist number, the playing format in
/// `track`, `player.options` (shuffle, repeat, balance) and `player.eq` (EQ on/off, Auto, presets, levels). Each event goes out only
/// when its value changes.
extension GeneralPluginHost {
    struct PlayerActions {
        /// Plays playlist entry `index` (from 1); false when there is none
        var playIndex: (Int) -> Bool = { _ in false }
        /// Bitrate (kbps), sample rate (Hz) and channels of the track at this URL while it is the loaded one
        var format: (URL) -> (bitrate: Int, sampleRate: Int, channels: Int)? = { _ in nil }
        var options: () -> (shuffle: Bool, repeating: Bool) = { (false, false) }
        var setShuffle: (Bool) -> Void = { _ in }
        var setRepeat: (Bool) -> Void = { _ in }
        /// -100 (left) ... 100 (right)
        var balance: () -> Int = { 0 }
        var setBalance: (Int) -> Void = { _ in }
        /// EQ on or off, Auto (a preset by the track's genre), the names in the Presets menu (built-in, then saved ones),
        /// the preset the sliders match now, and the sliders themselves (dB)
        var eq: () -> (on: Bool, auto: Bool, presets: [String], preset: String?, levels: EQPreset?) = { (false, false, [], nil, nil) }
        var setEq: (Bool) -> Void = { _ in }
        var setAuto: (Bool) -> Void = { _ in }
        /// Applies the preset with this name as the Presets menu does; false when there is none
        var applyPreset: (String) -> Bool = { _ in false }
    }

    convenience init(coordinator: PlayerCoordinator) {
        /// The local file a track plays from: a CUE track's whole file, a Subsonic / media server track's cached copy, none for streams
        func localFile(_ url: URL) -> URL? {
            if url.isFileURL { return url.withoutPlaybackRange }
            return RemoteTrack.cacheFile(for: url).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        }
        /// A playlist entry as plug-ins see it; `index` counts from 1
        func entry(_ track: TrackItem, index: Int) -> Track {
            let stream = track.url.isRadioStream
            return Track(url: track.url, title: track.title, artist: track.artist, album: nil,
                         duration: track.duration, index: index, stream: stream, file: localFile(track.url))
        }
        self.init(actions: Actions(
            offline: { [weak coordinator] in coordinator?.persistence.state.networkOffline ?? true },
            track: { [weak coordinator] in
                guard let coordinator, let track = coordinator.playlist.currentTrack else { return nil }
                return entry(track, index: (coordinator.playlist.currentIndex ?? 0) + 1)
            },
            playback: { [weak coordinator] in
                (coordinator?.audioEngine.status ?? .stopped, coordinator?.audioEngine.currentTime ?? 0)
            },
            volume: { [weak coordinator] in Int(round((coordinator?.audioEngine.volume ?? 0) * 100)) },
            play: { [weak coordinator] in
                guard let coordinator, coordinator.audioEngine.status != .playing else { return }
                coordinator.handlePlay()
            },
            pause: { [weak coordinator] in
                guard let coordinator, coordinator.audioEngine.status == .playing else { return }
                coordinator.handlePause()
            },
            stop: { [weak coordinator] in coordinator?.handleStop() },
            next: { [weak coordinator] in coordinator?.handleNext() },
            previous: { [weak coordinator] in coordinator?.handlePrev() },
            seek: { [weak coordinator] in coordinator?.seek(to: $0) },
            fadeout: { [weak coordinator] in coordinator?.handleStopWithFadeout() },
            stopAfterCurrent: { [weak coordinator] in coordinator?.setStopAfterCurrent($0) },
            setVolume: { [weak coordinator] in coordinator?.setVolume(Double($0) / 100, showFeedback: false) },
            enqueue: { [weak coordinator] in coordinator?.enqueueFromPlugin($0) },
            status: { [weak coordinator] in
                coordinator?.mainView?.marquee.showTemporaryMessage($0, duration: AppConstants.Marquee.noticeDuration)
            },
            notify: { pluginID, title, text in
                // macOS asks once; later calls return the saved answer. Shown only while MacAmp is not the active app.
                let center = UNUserNotificationCenter.current()
                center.requestAuthorization(options: [.alert]) { granted, _ in
                    guard granted else { return }
                    let content = UNMutableNotificationContent()
                    content.title = title
                    content.body = text
                    // One per plug-in: a new notification replaces its previous one in Notification Center
                    center.add(UNNotificationRequest(identifier: pluginID, content: content, trigger: nil))
                }
            },
            clearNotification: { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [$0]) },
            gainChanged: { [weak coordinator] in coordinator?.audioEngine.setTrackGain($1, forPath: $0) },
            nextFile: { [weak coordinator] in coordinator?.playlist.peekNext.flatMap { localFile($0.url) } },
            playlist: { [weak coordinator] in
                coordinator?.playlist.tracks.enumerated().map { entry($1, index: $0 + 1) } ?? []
            },
            processAudio: { [weak coordinator] folder, ready in
                guard let engine = coordinator?.audioEngine else { return }
                if let folder { engine.attachPluginDSP(folder: folder, ready: ready) } else { engine.detachPluginDSP() }
            },
            flushAudio: { [weak coordinator] in coordinator?.audioEngine.flushPluginDSP() },
            addEntry: { [weak coordinator] in
                coordinator?.playlist.add(tracks: [$0])
                coordinator?.plView.needsDisplay = true
            },
            player: PlayerActions(
                playIndex: { [weak coordinator] index in
                    guard let coordinator, coordinator.playlist.tracks.indices.contains(index - 1) else { return false }
                    coordinator.loadAndPlay(track: coordinator.playlist.tracks[index - 1]) // as a double-click in the playlist
                    return true
                },
                format: { [weak coordinator] url in
                    guard let engine = coordinator?.audioEngine, let meta = engine.currentMetadata, meta.url == url else { return nil }
                    // The engine keeps a file's exact rate; a stream has only the kHz its server announced
                    let rate = url.isRadioStream ? meta.sampleRate * 1000 : Int(engine.sampleRate.rounded())
                    return (meta.bitrate, rate, meta.audioMode == .mono ? 1 : 2)
                },
                options: { [weak coordinator] in (coordinator?.playlist.isShuffle ?? false, coordinator?.playlist.isRepeat ?? false) },
                setShuffle: { [weak coordinator] on in
                    guard let coordinator, coordinator.playlist.isShuffle != on else { return }
                    coordinator.handleToggleShuffle()
                },
                setRepeat: { [weak coordinator] on in
                    guard let coordinator, coordinator.playlist.isRepeat != on else { return }
                    coordinator.handleToggleRepeat()
                },
                balance: { [weak coordinator] in Int(round((coordinator?.audioEngine.balance ?? 0) * 100)) },
                setBalance: { [weak coordinator] in coordinator?.setBalance(Double($0) / 100, showFeedback: false) },
                eq: { [weak coordinator] in
                    let presets = EqualizerPresetsManager.shared
                    var seen = Set<String>() // a saved preset may reuse a built-in name: list it once
                    let names = (presets.builtInPresets + presets.userPresets).map(\.name).filter { seen.insert($0).inserted }
                    guard let eqView = coordinator?.eqView else { return (false, false, names, nil, nil) }
                    // MacAmp keeps no chosen preset (the sliders may move after it): name the one they match, saved ones first
                    let now = eqView.currentEQPreset()
                    let candidates = presets.userPresets.reversed() + presets.builtInPresets + [EqualizerPresetsManager.flatPreset]
                    let match = candidates.first { preset in
                        zip([preset.preampDb] + preset.bandsDb, [now.preampDb] + now.bandsDb).allSatisfy { abs($0 - $1) < 0.05 }
                    }
                    return (eqView.onToggle.isOn, eqView.autoToggle.isOn, names, match?.name, now)
                },
                // The toggles' onChanged do the rest: turn the EQ on, save the setting, send eq
                setEq: { [weak coordinator] in coordinator?.eqView?.onToggle.isOn = $0 },
                setAuto: { [weak coordinator] in coordinator?.eqView?.autoToggle.isOn = $0 },
                applyPreset: { [weak coordinator] name in
                    let presets = EqualizerPresetsManager.shared
                    // A saved preset wins over a built-in one with the same name
                    guard let eqView = coordinator?.eqView, let preset = (presets.builtInPresets + presets.userPresets).last(where: { $0.name == name }) else { return false }
                    eqView.applyPreset(preset)
                    return true
                })
        ), windows: PluginWindowManager(coordinator: coordinator))
    }

    func optionsChanged() { broadcast { self.optionsEvent() } }
    func balanceChanged() { broadcast { self.balanceEvent() } }
    func skinChanged() { broadcast { self.skinEvent() } }
    func eqChanged() {
        let event = eqEvent()
        guard sentEq != event as NSDictionary else { return }
        sentEq = event as NSDictionary
        broadcast { event }
    }

    /// What a plug-in gets at start and on `get` after `track`
    func playerEvents() -> [[String: Any]] { [stateEvent(), volumeEvent(), optionsEvent(), balanceEvent(), eqEvent(), skinEvent()] }

    func formatFields(_ track: Track) -> [String: Any] {
        guard let format = actions.player.format(track.url) else { return [:] }
        var fields: [String: Any] = ["channels": format.channels]
        if format.bitrate > 0 { fields["bitrate"] = format.bitrate }
        if format.sampleRate > 0 { fields["sampleRate"] = format.sampleRate }
        return fields
    }

    func receivePlayer(_ name: String, _ command: [String: Any]) -> (code: PluginErrorCode, message: String)? {
        switch name {
        case "play":
            guard let raw = command["index"] else { actions.play(); return nil }
            guard let index = PluginManager.strictInt(raw), index >= 1 else { return (.invalid, "index must be an integer from 1") }
            return actions.player.playIndex(index) ? nil : (.notFound, "no playlist entry \(index)")
        case "options":
            var values: [String: Bool] = [:]
            for key in ["shuffle", "repeat"] where command[key] != nil {
                guard let value = PluginManager.strictBool(command[key]) else { return (.invalid, "\(key) must be true or false") }
                values[key] = value
            }
            guard !values.isEmpty else { return (.invalid, "options needs shuffle or repeat") }
            values["shuffle"].map(actions.player.setShuffle)
            values["repeat"].map(actions.player.setRepeat)
        case "balance":
            guard let value = number(command["value"]), value.isFinite, (-100...100).contains(value) else {
                return (.invalid, "balance must be -100...100")
            }
            actions.player.setBalance(Int(round(value)))
        case "eq":
            let preset = command["preset"]
            guard command["on"] != nil || command["auto"] != nil || preset != nil else { return (.invalid, "eq needs on, auto or preset") }
            var toggles: [String: Bool] = [:]
            for key in ["on", "auto"] where command[key] != nil {
                guard let value = PluginManager.strictBool(command[key]) else { return (.invalid, "\(key) must be true or false") }
                toggles[key] = value
            }
            toggles["on"].map(actions.player.setEq)
            toggles["auto"].map(actions.player.setAuto)
            if let preset {
                guard let name = preset as? String, !name.isEmpty else { return (.invalid, "preset must be a preset name") }
                guard actions.player.applyPreset(name) else { return (.notFound, "no EQ preset \(name)") }
            }
        default:
            return (.unknownCommand, "unknown command \(name)")
        }
        return nil
    }

    private func optionsEvent() -> [String: Any] {
        let options = actions.player.options()
        return ["event": "options", "shuffle": options.shuffle, "repeat": options.repeating]
    }

    private func balanceEvent() -> [String: Any] { ["event": "balance", "value": actions.player.balance()] }

    private func eqEvent() -> [String: Any] {
        let eq = actions.player.eq()
        var event: [String: Any] = ["event": "eq", "on": eq.on, "auto": eq.auto, "presets": eq.presets]
        event["preset"] = eq.preset
        if let levels = eq.levels {
            // Tenths of a dB: enough to draw, and a drag repeats fewer identical events
            let tenths = { (db: Float) in (Double(db) * 10).rounded() / 10 }
            event["preamp"] = tenths(levels.preampDb)
            event["bands"] = levels.bandsDb.map(tenths)
        }
        return event
    }

    /// Where `skinEvent` samples a skin without GENEX.BMP, and how it keeps text readable
    private enum SkinPalette {
        /// WCAG AA contrast for normal text
        static let minContrast: CGFloat = 4.5
        static let darkText = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.13, alpha: 1)
        /// Points per side of the grid whose median colour stands for a region
        static let sampleGrid = 4
        /// Middle of a GEN button face, as fractions of the bitmap
        static let buttonFace = CGRect(x: 0.2, y: 0.25, width: 0.6, height: 0.5)
        /// MAIN.BMP body between the sliders and the buttons, and a CBUTTONS.BMP button face (1x pixels)
        static let mainBody = CGRect(x: 8, y: 74, width: 100, height: 10)
        static let cbuttonFace = CGRect(x: 4, y: 4, width: 15, height: 10)
        /// Above this relative luminance the body counts as light
        static let lightLuminance: CGFloat = 0.35
        static let borderBlend: CGFloat = 0.35
        static let buttonBlend: CGFloat = 0.16
    }

    /// `skin.colors` palette for plug-ins (e.g. gen_remote): own GENEX.BMP + PLEDIT.TXT (+ MAIN/CBUTTONS fallback) with WCAG contrast guard.
    private func skinEvent() -> [String: Any] {
        func srgb(_ color: NSColor) -> NSColor { (color.usingColorSpace(.sRGB) ?? color).withAlphaComponent(1) }
        func hex(_ color: NSColor) -> String {
            let c = srgb(color)
            return String(format: "#%02x%02x%02x",
                          Int(round(c.redComponent * 255)),
                          Int(round(c.greenComponent * 255)),
                          Int(round(c.blueComponent * 255)))
        }
        func luminance(_ color: NSColor) -> CGFloat {
            let c = srgb(color)
            func lin(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(c.redComponent) + 0.7152 * lin(c.greenComponent) + 0.0722 * lin(c.blueComponent)
        }
        func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
            let l1 = luminance(a), l2 = luminance(b)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }
        func readable(_ fg: NSColor, on bg: NSColor) -> NSColor {
            if contrast(fg, bg) >= SkinPalette.minContrast { return fg }
            let dark = SkinPalette.darkText
            return contrast(.white, bg) >= contrast(dark, bg) ? .white : dark
        }
        /// Median RGB of a small sample grid in a CGImage (avoids hitting a stray border or glyph pixel).
        func sampleMedian(_ image: CGImage, rect: CGRect) -> NSColor? {
            let rep = NSBitmapImageRep(cgImage: image)
            var rs: [CGFloat] = [], gs: [CGFloat] = [], bs: [CGFloat] = []
            let n = SkinPalette.sampleGrid
            for gy in 0..<n {
                for gx in 0..<n {
                    let x = min(rep.pixelsWide - 1, max(0, Int(rect.minX + rect.width * (CGFloat(gx) + 0.5) / CGFloat(n))))
                    let y = min(rep.pixelsHigh - 1, max(0, Int(rect.minY + rect.height * (CGFloat(gy) + 0.5) / CGFloat(n))))
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    rs.append(c.redComponent); gs.append(c.greenComponent); bs.append(c.blueComponent)
                }
            }
            guard !rs.isEmpty else { return nil }
            rs.sort(); gs.sort(); bs.sort()
            let m = rs.count / 2
            return NSColor(srgbRed: rs[m], green: gs[m], blue: bs[m], alpha: 1)
        }

        let mgr = SkinManager.shared
        let skin = mgr.currentSkin
        let style = skin?.playlistStyle ?? PlaylistStyle()
        // Only treat GENEX as present when the active skin itself ships GENEX.BMP (not the base skin fallback)
        let hasOwnGenex = skin?.images["GENEX"] != nil
        let genex = GenexTheme.current

        var windowBg = genex.ns(.windowBackground)
        var windowText = genex.ns(.windowText)
        var border = genex.ns(.divider)
        var accent = genex.ns(.headerFrameTop)
        let face = SkinPalette.buttonFace
        var buttonBg = genex.button.flatMap { sampleMedian($0, rect: CGRect(x: CGFloat($0.width) * face.minX, y: CGFloat($0.height) * face.minY,
                                                                             width: CGFloat($0.width) * face.width, height: CGFloat($0.height) * face.height)) }
            ?? genex.ns(.headerBackground)
        var buttonText = genex.ns(.buttonText)

        if !hasOwnGenex, let main = skin?.images["MAIN"] {
            let s = CGFloat(skin?.pixelScale ?? 1)
            // Sample the main body (between buttons/sliders and titlebar) + CBUTTONS face for real skin colors
            let scaled = { (r: CGRect) in CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s) }
            if let body = sampleMedian(main, rect: scaled(SkinPalette.mainBody)) {
                windowBg = body
                let light = luminance(windowBg) > SkinPalette.lightLuminance
                border = windowBg.blended(withFraction: SkinPalette.borderBlend, of: light ? .black : .white) ?? border
                accent = style.normalColor
                if let cbtn = skin?.images["CBUTTONS"],
                   let cface = sampleMedian(cbtn, rect: scaled(SkinPalette.cbuttonFace)) {
                    buttonBg = cface
                } else {
                    buttonBg = windowBg.blended(withFraction: SkinPalette.buttonBlend, of: light ? .black : .white) ?? windowBg
                }
            }
        }
        windowText = readable(windowText, on: windowBg)
        buttonText = readable(buttonText, on: buttonBg)

        return [
            "event": "skin",
            "base": mgr.isBaseSkinActive,
            "name": skin?.name ?? "",
            "windowBg": hex(windowBg),
            "windowText": hex(windowText),
            "border": hex(border),
            "accent": hex(accent),
            "buttonBg": hex(buttonBg),
            "buttonText": hex(buttonText),
            "lcdBg": hex(style.normalBGColor),
            "text": hex(style.normalColor),
            "currentText": hex(style.currentColor),
            "selectedBg": hex(style.selectedBGColor)
        ]
    }
}
