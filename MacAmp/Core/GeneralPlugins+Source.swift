import Foundation

/// `audio.source`: a plug-in adds its own `plugin://<id>/<item>` entries with `enqueue` and makes their sound when they
/// play (PluginAudioSource). It plays like a file: length, seeking, EQ, DSP and visualizers.
extension GeneralPluginHost {
    /// `enqueue` of a `plugin://` entry: only the plug-in's own, with its length in seconds
    func receiveSourceEntry(_ url: URL, _ command: [String: Any], from id: String) -> (code: PluginErrorCode, message: String)? {
        guard PluginAudioSource.pluginID(of: url)?.caseInsensitiveCompare(id) == .orderedSame, url.path.count > 1 else {
            return (.invalid, "a plugin:// url names this plug-in's id and an item")
        }
        guard let duration = number(command["duration"]), duration.isFinite, duration > 0,
              duration < AppConstants.Audio.maxTrackSeconds else { return (.invalid, "a plugin:// entry needs its duration in seconds") }
        guard let title = (command["title"] ?? "") as? String, let artist = (command["artist"] ?? "") as? String else {
            return (.invalid, "title and artist must be strings")
        }
        let name = title.isEmpty ? url.lastPathComponent : title
        actions.addEntry(TrackItem(url: url, title: String(name.prefix(Constants.statusLimit)),
                                   artist: String(artist.prefix(Constants.statusLimit)), duration: duration))
        return nil
    }

    /// The sound of a `plugin://` entry while its plug-in runs; events reach it as long as it does
    func audioSource(for track: TrackItem, rate: Double) throws -> PluginAudioSource {
        let owner = PluginAudioSource.pluginID(of: track.url) ?? ""
        guard let id = processes.keys.first(where: { $0.caseInsensitiveCompare(owner) == .orderedSame }) else {
            throw PluginSourceError.notRunning(owner)
        }
        guard let source = PluginAudioSource(url: track.url, title: track.title, artist: track.artist, duration: track.duration,
                                             rate: rate, folder: Self.cacheFolder(for: id), send: { [weak self] event in
            MainActor.assumeIsolated { self?.processes[id]?.send(event) }
        }) else { throw PluginSourceError.noLength }
        return source
    }

    /// Rings of runs MacAmp didn't end (quit or crashed mid-run); a plug-in starting has none in use
    nonisolated static func removeStaleRings(for id: String) {
        let folder = cacheFolder(for: id)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix("source-") && name.hasSuffix(".ring") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
