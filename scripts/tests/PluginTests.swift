import Cocoa
import Foundation
import AVFoundation
import CoreMedia
import Network
import UniformTypeIdentifiers
import SwiftUI
import CGoom
import MacAmpObjC
@testable import MacAmp

func pluginTests() {
    testGroup("Plug-ins: mechanism and in_ffmpeg commands (1.2)") {
        let forged = PlayerCoordinator.manifestText("X\n\nIt says it doesn't use the internet." + String(repeating: "y", count: 5000))
        assertTrue(!forged.contains("\n") && forged.count == PlayerCoordinator.installPluginTextLimit + 1 && forged.hasSuffix("…"),
                   "Install dialog: a package's text is one clipped line")
        assertEqual(PlayerCoordinator.manifestText("MacAmp Remote"), "MacAmp Remote", "A plain title stays as it is")
        // 1 MB on stderr, past what the pipe holds: the program still ends, and the end of it is the message
        let chatty = awaitValue { await Task { try await PluginConversion.run(URL(fileURLWithPath: "/bin/sh"),
            ["-c", "head -c 1000000 /dev/zero | tr '\\0' x >&2; echo >&2; echo 'Invalid data found' >&2; exit 1"]) }.result }
        if case .failure(let error as PluginConversion.PluginError) = chatty {
            assertTrue(error.message.hasSuffix("x\nInvalid data found") && error.message.utf8.count <= 4096,
                       "A program that writes a lot of errors doesn't hang the conversion; the end of it is the message")
        } else { assertTrue(false, "A program that writes a lot of errors doesn't hang the conversion") }
        // Stop before the program started: terminate() on an unlaunched process used to raise and crash MacAmp
        let cancelClock = Date()
        let early = Task { try await PluginConversion.run(URL(fileURLWithPath: "/bin/sleep"), ["5"]) }
        early.cancel()
        PluginConversion.cancelAll()
        let outcome = awaitValue { await early.result }
        if case .failure(let error) = outcome {
            assertTrue(error is CancellationError && Date().timeIntervalSince(cancelClock) < 4, "Cancelled before start: ends as cancelled, the program doesn't run on")
        } else { assertTrue(false, "Cancelled before start: ends as cancelled") }
        // A stand-in plug-in: shell scripts instead of FFmpeg
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/plugins-\(UUID().uuidString)", isDirectory: true)
        let bundle = root.appendingPathComponent("Stub.macampplugin")
        let macos = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let info: [String: Any] = ["MacAmpPluginKind": "converter", "MacAmpPluginTitle": "Stub [in_stub]",
                                   "MacAmpPluginAudioExtensions": ["xyz", "slow", "bad"], "MacAmpPluginVideoExtensions": ["vid"],
                                   "MacAmpPluginEncoders": ["ogg", "mp3"]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        // ffprobe: one audio stream, 2 s; ffmpeg: progress lines then the output file (its last argument)
        try "#!/bin/sh\necho '{\"streams\":[{\"index\":0,\"codec_type\":\"audio\",\"codec_name\":\"wmav2\"}],\"format\":{\"duration\":\"2.0\",\"tags\":{\"TITLE\":\"Stub Song\",\"Artist\":\"Stub Band\"}}}'\n"
            .write(to: macos.appendingPathComponent("ffprobe"), atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        for last; do :; done
        echo "$*" >> "${TMPDIR:-/tmp}/macamp-stub-ffmpeg-args"
        case "$*" in *.slow*) sleep 10 ;; *.bad*) echo "Invalid data found when processing input" >&2; exit 1 ;; esac
        echo out_time_us=1000000; echo out_time_us=2000000
        echo converted > "$last"
        """.write(to: macos.appendingPathComponent("ffmpeg"), atomically: true, encoding: .utf8)
        for tool in ["ffprobe", "ffmpeg"] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macos.appendingPathComponent(tool).path) }
        // As if downloaded: macOS marks it, MacAmp clears the mark on install (after the user's yes)
        setxattr(bundle.path, "com.apple.quarantine", "0081;00000000;Safari;", 21, 0, 0)
        assertTrue(!AppConstants.Audio.supportedExtensions.contains("xyz"), "Formats unknown before the install")
        assertTrue(!DiskWriterFormat.available.contains(.ogg) && !DiskWriterFormat.available.contains(.mp3), "No Ogg / MP3 to rip to without the plug-in")
        let installed = try PluginManager.install(bundle)
        assertEqual(installed.title, "Stub [in_stub]", "Plug-in read")
        let target = PluginManager.folder.appendingPathComponent("Stub.macampplugin")
        assertTrue(getxattr(target.path, "com.apple.quarantine", nil, 0, 0, 0) < 0, "Quarantine mark removed")
        assertTrue(AppConstants.Audio.supportedExtensions.isSuperset(of: ["xyz", "vid"]), "Its formats are playable now")
        assertTrue(VideoController.isVideo(URL(fileURLWithPath: "/m/a.vid")) && !VideoController.isVideo(URL(fileURLWithPath: "/m/a.xyz")), "Video formats known")

        // Converting: once, with progress, cached
        let input = root.appendingPathComponent("song.xyz")
        try "data".write(to: input, atomically: true, encoding: .utf8)
        var fractions: [Double] = []
        PluginConversion.onProgress = { _, f in fractions.append(f) }
        let output = awaitValue { try? await PluginConversion.convert(input) }
        _ = spinRunLoop(until: { fractions.count >= 2 }, timeout: 2)
        PluginConversion.onProgress = nil
        assertEqual(output?.pathExtension, "flac", "Audio becomes FLAC")
        assertEqual(output.flatMap { try? String(contentsOf: $0, encoding: .utf8) }, "converted\n", "Plug-in output kept")
        assertEqual(fractions, [0.5, 1.0], "Progress from ffmpeg's out_time")
        assertEqual(PluginConversion.cachedOutput(for: input), output, "Cached for next time")
        // Errors come back with ffmpeg's message; cancelling stops ffmpeg and leaves nothing behind
        let bad = root.appendingPathComponent("broken.bad")
        try "x".write(to: bad, atomically: true, encoding: .utf8)
        let failure = awaitValue { () -> String in
            do { _ = try await PluginConversion.convert(bad); return "" } catch { return error.localizedDescription }
        }
        assertEqual(failure, "Invalid data found when processing input", "Plug-in error shown")
        // CD Ripping / Disk Writer to Ogg and MP3 through the plug-in's ffmpeg: a WAV first, then encoded at the chosen bitrate
        assertTrue(DiskWriterFormat.available.contains(.ogg) && DiskWriterFormat.available.contains(.mp3), "Ogg Vorbis and MP3 offered with the plug-in")
        let argsLog = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macamp-stub-ffmpeg-args")
        try? FileManager.default.removeItem(at: argsLog)
        let tone = root.appendingPathComponent("tone.wav")
        try writeTestTone(to: tone, seconds: 0.2)
        let ripFolder = root.appendingPathComponent("rip")
        let ogg = awaitValue { try? await DiskWriter.write(TrackItem(url: tone, title: "Tone"), to: ripFolder, name: "Album/01 - Tone", format: .ogg, aacKbps: 192) }
        assertEqual(ogg?.lastPathComponent, "01 - Tone.ogg", "Ripped under the template's name")
        let encodeArgs = (try? String(contentsOf: argsLog, encoding: .utf8)) ?? ""
        assertTrue(encodeArgs.contains("-c:a libvorbis -b:a 192k") && encodeArgs.contains(".wav"), "A WAV encoded by libvorbis at 192 kbps (\(encodeArgs))")
        let ripped = (try? FileManager.default.contentsOfDirectory(atPath: ripFolder.appendingPathComponent("Album").path)) ?? []
        assertEqual(ripped, ["01 - Tone.ogg"], "No partial or temporary file next to it")
        let mp3 = awaitValue { try? await DiskWriter.write(TrackItem(url: tone, title: "Tone"), to: ripFolder, name: "02 - Tone", format: .mp3, aacKbps: 320) }
        assertTrue(mp3?.pathExtension == "mp3" && ((try? String(contentsOf: argsLog, encoding: .utf8)) ?? "").contains("-c:a libmp3lame -b:a 320k"), "MP3 by LAME at 320 kbps")
        if let ogg {
            try? FileManager.default.removeItem(at: argsLog)
            _ = awaitValue { (try? await AudioTagWriter.write([.artist: "Band", .title: "Song", .track: "1/9"], to: ogg)) != nil }
            let tagArgs = (try? String(contentsOf: argsLog, encoding: .utf8)) ?? ""
            assertTrue(tagArgs.contains("-c copy") && tagArgs.contains("-metadata artist=Band") && tagArgs.contains("-metadata track=1/9"),
                       "Tags written by copying the audio, not encoding it again (\(tagArgs))")
        }

        // Before playing: length and tags from ffprobe, nothing converted
        let fresh = root.appendingPathComponent("fresh.xyz")
        try "new".write(to: fresh, atomically: true, encoding: .utf8)
        let freshMeta = awaitValue { await TrackItem.resolveMetadataAsync(from: fresh) }
        assertTrue(freshMeta.duration == 2 && freshMeta.artist == "Stub Band" && freshMeta.title == "Stub Song",
                   "Playlist gets 0:02 and the tags (any case of tag names) before the file plays (\(freshMeta))")
        assertTrue(PluginConversion.cachedOutput(for: fresh) == nil, "Reading tags converted nothing")
        let slow = root.appendingPathComponent("long.slow")
        try "x".write(to: slow, atomically: true, encoding: .utf8)
        let started = Date()
        let task = Task { try await PluginConversion.convert(slow) }
        _ = spinRunLoop(until: { false }, timeout: 0.5)
        task.cancel()
        let cancelled = awaitValue { (try? await task.value) == nil }
        assertTrue(cancelled && Date().timeIntervalSince(started) < 5, "Cancel stops ffmpeg at once")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: PluginConversion.cacheFolder.path)) ?? []
        assertTrue(!leftovers.contains { $0.contains("partial") }, "No partial file left")
        // Stop (handleStop → cancelAll) ends a running conversion too
        let other = root.appendingPathComponent("other.slow")
        try "y".write(to: other, atomically: true, encoding: .utf8)
        let stopped = Date()
        let running = Task { try await PluginConversion.convert(other) }
        _ = spinRunLoop(until: { false }, timeout: 0.5)
        PluginConversion.cancelAll()
        let ended = awaitValue { (try? await running.value) == nil }
        assertTrue(ended && Date().timeIntervalSince(stopped) < 5, "Stop ends the conversion")

        // The commands in_ffmpeg gets
        func probe(_ json: String) -> PluginConversion.Probe { try! JSONDecoder().decode(PluginConversion.Probe.self, from: Data(json.utf8)) }
        let mkv = probe(#"{"streams":[{"index":0,"codec_type":"video","codec_name":"h264","height":1080},{"index":1,"codec_type":"audio","codec_name":"aac"},{"index":2,"codec_type":"audio","codec_name":"opus"},{"index":3,"codec_type":"subtitle","codec_name":"subrip"},{"index":4,"codec_type":"subtitle","codec_name":"hdmv_pgs_subtitle"},{"index":5,"codec_type":"video","codec_name":"mjpeg","disposition":{"attached_pic":1}}],"format":{"duration":"60"}}"#)
        let (mkvArgs, mkvExt) = PluginConversion.arguments(for: mkv)
        assertEqual(mkvExt, "mp4", "Video becomes MP4")
        assertEqual(mkvArgs, ["-map", "0:0", "-c:v", "copy", "-map", "0:1", "-c:a:0", "copy", "-map", "0:2", "-c:a:1", "aac", "-b:a:1", "192k",
                              "-map", "0:3", "-c:s", "mov_text", "-map_metadata", "0"],
                    "H.264 and AAC copied, Opus to AAC, text subtitles kept, picture subtitles and cover art left out")
        let avi = probe(#"{"streams":[{"index":0,"codec_type":"video","codec_name":"mpeg4","height":480},{"index":1,"codec_type":"audio","codec_name":"mp3"}]}"#)
        assertEqual(Array(PluginConversion.arguments(for: avi).args.prefix(8)), ["-map", "0:0", "-c:v", "h264_videotoolbox", "-b:v", "2500k", "-pix_fmt", "yuv420p"],
                    "Xvid re-encoded with the hardware H.264 encoder")
        let hevc = probe(#"{"streams":[{"index":0,"codec_type":"video","codec_name":"hevc"}]}"#)
        assertTrue(PluginConversion.arguments(for: hevc).args.contains("hvc1"), "HEVC tagged so macOS plays it")
        let song = probe(#"{"streams":[{"index":0,"codec_type":"audio","codec_name":"ape"},{"index":1,"codec_type":"video","codec_name":"png","disposition":{"attached_pic":1}}]}"#)
        assertEqual(PluginConversion.arguments(for: song).ext, "flac", "Audio with cover art is still audio")
        assertEqual(PluginManager.missingPlugin(for: "dsf"), "FFmpeg", "DSF points to the FFmpeg plug-in")
        assertEqual(PluginManager.missingPlugin(for: "dff"), "FFmpeg", "DFF points to the FFmpeg plug-in")
        let dsd64 = probe(#"{"streams":[{"index":0,"codec_type":"audio","codec_name":"dsd_lsbf_planar","sample_rate":"352800"}]}"#)
        assertTrue(!PluginConversion.arguments(for: dsd64).args.contains("-ar"), "DSD64 (352.8 kHz) keeps its native rate")
        let dsd128 = probe(#"{"streams":[{"index":0,"codec_type":"audio","codec_name":"dsd_lsbf_planar","sample_rate":"705600"}]}"#)
        let dsd128Args = PluginConversion.arguments(for: dsd128).args
        assertTrue(dsd128Args.contains("-ar") && dsd128Args.contains("352800"), "DSD128 (705.6 kHz) resampled to 352.8 kHz (\(dsd128Args))")
        let pcm384 = probe(#"{"streams":[{"index":0,"codec_type":"audio","codec_name":"wavpack","sample_rate":"384000"}]}"#)
        assertTrue(PluginConversion.arguments(for: pcm384).args.contains("352800"), "384 kHz audio capped to 352.8 kHz for CoreAudio FLAC")

        try? FileManager.default.removeItem(at: target)
        PluginManager.reload()
        assertTrue(!AppConstants.Audio.supportedExtensions.contains("xyz"), "Formats gone with the plug-in")
        let missing = awaitValue { () -> String in
            do { _ = try await DiskWriter.write(TrackItem(url: tone, title: "Tone"), to: ripFolder, name: "03", format: .ogg); return "" }
            catch { return error.localizedDescription }
        }
        assertEqual(missing, "Ogg Vorbis needs the FFmpeg plug-in (Preferences ▸ Plug-ins ▸ Input)", "Without the plug-in a rip to Ogg says why")
    }

    testGroup("Plug-ins: a renderer of its own (in_mod)") {
        // A stand-in for openmpt-render: progress lines, then the WAV at its second argument
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/renderer-\(UUID().uuidString)", isDirectory: true)
        let bundle = root.appendingPathComponent("StubMod.macampplugin")
        let macos = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let info: [String: Any] = ["MacAmpPluginKind": "converter", "MacAmpPluginTitle": "StubMod [in_stubmod]",
                                   "MacAmpPluginRenderer": "render", "MacAmpPluginAudioExtensions": ["tmod", "badmod"]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try """
        #!/bin/sh
        if [ "$1" = "--info" ]; then echo x >> "$(dirname "$2")/info-calls"; echo duration=12.5; echo "title=Stub Tune"; echo artist=Tracker; exit 0; fi
        case "$1" in *.badmod) echo "Not a module libopenmpt can play" >&2; exit 1 ;; esac
        echo progress=0.500; echo progress=1.000
        echo rendered > "$2"
        """.write(to: macos.appendingPathComponent("render"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macos.appendingPathComponent("render").path)
        let installed = try PluginManager.install(bundle)
        defer { try? FileManager.default.removeItem(at: PluginManager.folder.appendingPathComponent("StubMod.macampplugin")); PluginManager.reload() }
        assertEqual(installed.renderer?.lastPathComponent, "render", "Its own tool, no ffmpeg needed")

        let input = root.appendingPathComponent("tune.tmod")
        try "module".write(to: input, atomically: true, encoding: .utf8)
        // Before playing: length and tags from `--info`, asked once though the playlist reads them separately
        let meta = awaitValue { await TrackItem.resolveMetadataAsync(from: input) }
        assertTrue(meta.duration == 12.5 && meta.artist == "Tracker" && meta.title == "Stub Tune", "0:12 and the module's tags before playing (\(meta))")
        let calls = (try? String(contentsOf: root.appendingPathComponent("info-calls"), encoding: .utf8))?.split(separator: "\n").count
        assertEqual(calls, 1, "The plug-in is asked once per file")
        assertTrue(PluginConversion.cachedOutput(for: input) == nil, "Nothing rendered for the playlist")
        var fractions: [Double] = []
        PluginConversion.onProgress = { _, f in fractions.append(f) }
        let output = awaitValue { try? await PluginConversion.convert(input) }
        _ = spinRunLoop(until: { fractions.count >= 2 }, timeout: 2)
        PluginConversion.onProgress = nil
        assertEqual(output?.pathExtension, "wav", "Rendered to WAV")
        assertEqual(output.flatMap { try? String(contentsOf: $0, encoding: .utf8) }, "rendered\n", "The tool's output kept")
        assertEqual(fractions, [0.5, 1.0], "Progress from its progress= lines")
        assertEqual(PluginConversion.cachedOutput(for: input), output, "Cached for next time")
        let bad = root.appendingPathComponent("broken.badmod")
        try "x".write(to: bad, atomically: true, encoding: .utf8)
        let failure = awaitValue { () -> String in
            do { _ = try await PluginConversion.convert(bad); return "" } catch { return error.localizedDescription }
        }
        assertEqual(failure, "Not a module libopenmpt can play", "The tool's error shown")

        // A renderer name can't point outside the bundle
        var escaping = info
        escaping["MacAmpPluginRenderer"] = "../../../../bin/sh"
        try PropertyListSerialization.data(fromPropertyList: escaping, format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        assertTrue(PluginManager.read(bundle)?.renderer == nil, "No renderer from a path")
        assertEqual(PluginManager.missingPlugin(for: "xm"), "Module", "Modules without the plug-in: the marquee names it")
        assertEqual(PluginManager.missingPlugin(for: "wma"), "FFmpeg")
    }

    testGroup("in_mod plug-in on a real module (needs scripts/build_mod_plugin.sh)") {
        let built = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build/plugins/MacAmp Modules.macampplugin")
        guard FileManager.default.fileExists(atPath: built.path) else { print("  (skipped: plug-in not built)"); return }
        _ = try PluginManager.install(built)
        defer { try? FileManager.default.removeItem(at: PluginManager.folder.appendingPathComponent(built.lastPathComponent)); PluginManager.reload() }
        assertTrue(AppConstants.Audio.supportedExtensions.isSuperset(of: ["mod", "xm", "s3m", "it"]), "Module formats playable")
        // 16 rows at speed 6, 125 BPM: 1.92 s of music, then libopenmpt's own 0.1 s fade so the end doesn't click
        let wav = awaitValue { try? await PluginConversion.convert(fixtures.appendingPathComponent("plugin-test.mod")) }
        let file = wav.flatMap { try? AVAudioFile(forReading: $0) }
        assertTrue(file.map { abs(Double($0.length) / $0.fileFormat.sampleRate - 2.02) < 0.03 && $0.fileFormat.channelCount == 2 } ?? false,
                   "MOD → stereo WAV, 1.92 s + fade")
        let named = awaitValue { await TrackItem.resolveMetadataAsync(from: fixtures.appendingPathComponent("plugin-test.mod")) }
        assertTrue(named.title == "MacAmp test" && abs(named.duration - 1.92) < 0.01,
                   "Playlist: the module's own title and its length without the fade (\(named))")
        let played = try loadSync(AudioEngine.shared, fixtures.appendingPathComponent("plugin-test.mod"))
        AudioEngine.shared.stop()
        assertTrue(abs(played.duration - 2.02) < 0.03, "Playing: the rendered file's length, fade included (\(played.duration))")
        let notModule = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/\(UUID().uuidString).xm")
        try FileManager.default.createDirectory(at: notModule.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 300).write(to: notModule)
        let failure = awaitValue { () -> String in
            do { _ = try await PluginConversion.convert(notModule); return "" } catch { return error.localizedDescription }
        }
        assertTrue(failure.hasPrefix("Not a module libopenmpt can play"), "Junk with a module extension: libopenmpt's refusal shown (\(failure))")
    }

    testGroup("in_gme plug-in: a song per entry (needs scripts/build_chiptune_plugin.sh)") {
        assertEqual(PluginManager.missingPlugin(for: "nsf"), "Chiptune", "NSF without the plug-in: the marquee names it")
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let built = cwd.appendingPathComponent("build/plugins/MacAmp Chiptune.macampplugin")
        // libgme's own test files (a Game Boy tune as NSF, a Mega Drive VGZ), not copied into the repository
        let source = cwd.appendingPathComponent("build/chiptune-plugin/src-0.6.5")
        guard FileManager.default.fileExists(atPath: built.path), FileManager.default.fileExists(atPath: source.path) else {
            print("  (skipped: plug-in not built)"); return
        }
        _ = try PluginManager.install(built)
        defer { try? FileManager.default.removeItem(at: PluginManager.folder.appendingPathComponent(built.lastPathComponent)); PluginManager.reload() }
        assertTrue(AppConstants.Audio.supportedExtensions.isSuperset(of: ["nsf", "spc", "gbs", "vgm", "vgz"]), "Chiptune formats playable")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/gme-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // The same tune with its header saying 3 songs (byte 6 of an NSF): a soundtrack file
        var nsf = try Data(contentsOf: source.appendingPathComponent("test.nsf"))
        nsf[6] = 3
        let soundtrack = dir.appendingPathComponent("game.nsf")
        try nsf.write(to: soundtrack)
        try FileManager.default.copyItem(at: source.appendingPathComponent("test.vgz"), to: dir.appendingPathComponent("song.vgz"))

        let added = awaitValue { await PlayerCoordinator.scanPaths([soundtrack.path, dir.appendingPathComponent("song.vgz").path]).tracks }
        assertEqual(added.map { $0.url.fragment ?? "" }, ["track=1", "track=2", "track=3", ""], "Each song of the NSF its own entry, the VGZ one")
        assertEqual(added.dropLast().map(\.title), ["Tetris (GB) #1", "Tetris (GB) #2", "Tetris (GB) #3"], "Numbered after the game")
        assertTrue(added.last?.title == "Blast Processing Power" && added.last?.artist == "Ivan YO", "VGM tags (\(String(describing: added.last)))")
        let folder = awaitValue { await PlayerCoordinator.scanPaths([dir.path]).tracks }
        assertEqual(folder.count, 4, "A folder lists the songs too")

        let second = awaitValue { try? await PluginConversion.convert(added[1].url) }
        let third = awaitValue { try? await PluginConversion.convert(added[2].url) }
        assertTrue(second != nil && third != nil && second != third, "Each song rendered and cached on its own")
        let file = second.flatMap { try? AVAudioFile(forReading: $0) }
        assertTrue(file.map { abs(Double($0.length) / $0.fileFormat.sampleRate - 158) < 0.5 && $0.fileFormat.channelCount == 2 } ?? false,
                   "No length in the file: 2:30 and an 8 s fade")
        let played = try loadSync(AudioEngine.shared, added[2].url)
        AudioEngine.shared.stop()
        assertTrue(played.title == "Tetris (GB) #3" && abs(played.duration - 158) < 0.5, "Playing song 3 (\(played.title), \(played.duration))")
        // An NSF knows no lengths: the playlist's is measured, so it doesn't change once the song plays (2:38 for all)
        assertTrue(abs(added[2].duration - played.duration) < 0.05, "Playlist length = played length (\(added[2].duration), \(played.duration))")
    }

    testGroup("in_ffmpeg plug-in on real files (needs scripts/build_ffmpeg_plugin.sh)") {
        let built = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build/plugins/MacAmp FFmpeg.macampplugin")
        guard FileManager.default.fileExists(atPath: built.path) else { print("  (skipped: plug-in not built)"); return }
        _ = try PluginManager.install(built)
        defer { try? FileManager.default.removeItem(at: PluginManager.folder.appendingPathComponent(built.lastPathComponent)); PluginManager.reload() }
        for name in ["plugin-test.wma", "plugin-test.wv"] {
            let flac = awaitValue { try? await PluginConversion.convert(fixtures.appendingPathComponent(name)) }
            let file = flac.flatMap { try? AVAudioFile(forReading: $0) }
            assertTrue(file.map { abs(Double($0.length) / $0.fileFormat.sampleRate - 2) < 0.1 } ?? false, "\(name) → FLAC, 2 s")
        }
        // DSF (DSD64 & DSD128) and DFF (DSD64) → FLAC playable by CoreAudio (352.8 kHz cap)
        let dsdFolder = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/dsd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dsdFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dsdFolder) }
        func writeDSF(to url: URL, dsdRate: UInt32, blocks: Int = 22) throws {
            let blockBytes = 4096
            let dataBytes = UInt64(blocks * blockBytes * 2)
            let sampleCount = UInt64(blocks * blockBytes * 8)
            var d = Data()
            func le32(_ v: UInt32) { var x = v.littleEndian; d.append(contentsOf: withUnsafeBytes(of: &x, Array.init)) }
            func le64(_ v: UInt64) { var x = v.littleEndian; d.append(contentsOf: withUnsafeBytes(of: &x, Array.init)) }
            d.append(contentsOf: "DSD ".utf8); le64(28); le64(28 + 52 + 12 + dataBytes); le64(0)
            d.append(contentsOf: "fmt ".utf8); le64(52); le32(1); le32(0); le32(2); le32(2)
            le32(dsdRate); le32(1); le64(sampleCount); le32(UInt32(blockBytes)); le32(0)
            d.append(contentsOf: "data".utf8); le64(12 + dataBytes)
            d.append(Data(repeating: 0x96, count: Int(dataBytes)))
            try d.write(to: url)
        }
        func writeDFF(to url: URL, dsdRate: UInt32, bytesPerChannel: Int = 88_200) throws {
            let dataBytes = UInt64(bytesPerChannel * 2)
            var prop = Data()
            func be16(_ v: UInt16, into out: inout Data) { var x = v.bigEndian; out.append(contentsOf: withUnsafeBytes(of: &x, Array.init)) }
            func be32(_ v: UInt32, into out: inout Data) { var x = v.bigEndian; out.append(contentsOf: withUnsafeBytes(of: &x, Array.init)) }
            func be64(_ v: UInt64, into out: inout Data) { var x = v.bigEndian; out.append(contentsOf: withUnsafeBytes(of: &x, Array.init)) }
            prop.append(contentsOf: "SND ".utf8)
            prop.append(contentsOf: "FS  ".utf8); be64(4, into: &prop); be32(dsdRate, into: &prop)
            prop.append(contentsOf: "CHNL".utf8); be64(10, into: &prop); be16(2, into: &prop); prop.append(contentsOf: "SLFTSRGT".utf8)
            prop.append(contentsOf: "CMPR".utf8); be64(4, into: &prop); prop.append(contentsOf: "DSD ".utf8)
            var body = Data()
            body.append(contentsOf: "DSD ".utf8)
            body.append(contentsOf: "FVER".utf8); be64(4, into: &body); be32(0x01050000, into: &body)
            body.append(contentsOf: "PROP".utf8); be64(UInt64(prop.count), into: &body); body.append(prop)
            body.append(contentsOf: "DSD ".utf8); be64(dataBytes, into: &body); body.append(Data(repeating: 0x69, count: Int(dataBytes)))
            var d = Data()
            d.append(contentsOf: "FRM8".utf8); be64(UInt64(body.count), into: &d); d.append(body)
            try d.write(to: url)
        }
        let dsf64 = dsdFolder.appendingPathComponent("test-dsd64.dsf")
        let dsf128 = dsdFolder.appendingPathComponent("test-dsd128.dsf")
        let dff64 = dsdFolder.appendingPathComponent("test-dsd64.dff")
        try writeDSF(to: dsf64, dsdRate: 2_822_400)
        try writeDSF(to: dsf128, dsdRate: 5_644_800, blocks: 44)
        try writeDFF(to: dff64, dsdRate: 2_822_400)
        for (url, label) in [(dsf64, "DSF DSD64"), (dsf128, "DSF DSD128"), (dff64, "DFF DSD64")] {
            let flac = awaitValue { try? await PluginConversion.convert(url) }
            let file = flac.flatMap { try? AVAudioFile(forReading: $0) }
            assertTrue(file?.fileFormat.sampleRate == 352_800 && (file.map { Double($0.length) / $0.fileFormat.sampleRate } ?? 0) > 0.2,
                       "\(label) → 352.8 kHz FLAC readable by AVAudioFile")
        }
        // Ogg Vorbis and MP3 really written by the plug-in's LAME / libvorbis, with tags macOS reads
        if PluginManager.encoder(for: "ogg") != nil {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/rip-\(UUID().uuidString)")
            let tone = folder.appendingPathComponent("tone.wav")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try writeTestTone(to: tone, seconds: 2)
            for format in [DiskWriterFormat.ogg, .mp3] {
                let neighbors = ["partial", "tagging"].map {
                    folder.appendingPathComponent("song.\($0).\(format.fileExtension)")
                }
                for neighbor in neighbors { try Data([42]).write(to: neighbor) }
                let file = awaitValue { try? await DiskWriter.write(TrackItem(url: tone, title: "Tone"), to: folder, name: "song", format: format, aacKbps: 192) }
                guard let file else { assertTrue(false, "\(format) written"); continue }
                _ = awaitValue { (try? await AudioTagWriter.write([.artist: "Band", .title: "Song"], to: file)) != nil }
                for neighbor in neighbors { assertEqual(try Data(contentsOf: neighbor), Data([42]), "Neighbor preserved") }
                let length = awaitValue { await TrackItem.resolveDuration(from: file) }
                let tags = awaitValue { await TrackItem.resolveArtistAndTitle(from: file) }
                assertTrue(abs(length - 2) < 0.1 && tags.artist == "Band" && tags.title == "Song",
                           "\(format.title): 2 s, tagged Band / Song, read by macOS (\(length), \(tags))")
            }
        } else {
            print("  (Ogg / MP3: skipped, this FFmpeg plug-in build has no encoders yet)")
        }

        // MKV: H.264 copied, both audio tracks with languages, subtitles as text
        let mkv = awaitValue { try? await PluginConversion.convert(fixtures.appendingPathComponent("plugin-test.mkv")) }
        let asset = mkv.map { AVURLAsset(url: $0) }
        let video = awaitValue { (try? await asset?.loadTracks(withMediaType: .video).first?.load(.isPlayable)) ?? false }
        let audio = awaitValue { (try? await asset?.loadTracks(withMediaType: .audio).count) ?? 0 }
        let subs = awaitValue { (try? await asset?.loadMediaSelectionGroup(for: .legible)?.options.count) ?? 0 }
        assertTrue(video, "MKV picture plays")
        assertEqual(audio, 2, "Both audio tracks kept")
        assertTrue(subs >= 1, "Subtitles kept as text")
        let tracks = awaitValue { await VideoTracks.audioTracks(of: mkv!) }
        assertEqual(tracks.map(\.title), ["Russian (AAC, 1 ch)", "English (AAC, 1 ch)"], "Track languages carried over")
        // AVI with Xvid: re-encoded to H.264 that macOS plays
        let avi = awaitValue { try? await PluginConversion.convert(fixtures.appendingPathComponent("plugin-test.avi")) }
        let aviCodec = awaitValue { () -> String in
            guard let avi, let track = try? await AVURLAsset(url: avi).loadTracks(withMediaType: .video).first,
                  let format = try? await track.load(.formatDescriptions).first else { return "" }
            return VideoController.fourCC(CMFormatDescriptionGetMediaSubType(format))
        }
        assertEqual(aviCodec, "avc1", "Xvid became H.264")
        // Through the engine as any track
        let engine = AudioEngine.shared
        defer { engine.stop() }
        let meta = try loadSync(engine, fixtures.appendingPathComponent("plugin-test.mkv"))
        assertTrue(abs(meta.duration - 2) < 0.2, "Engine plays the MKV's sound (\(meta.duration) s)")
    }

    testGroup("General Purpose: windows, menus, style, number settings and cache") {
        let savedState = PersistenceManager.shared.state
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/general-api2-\(UUID().uuidString)", isDirectory: true)
        let log = root.appendingPathComponent("events.log")
        let audioFile = root.appendingPathComponent("song.mp3")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: audioFile)
        defer {
            PersistenceManager.shared.state = savedState
            PersistenceManager.shared.saveSession()
            try? FileManager.default.removeItem(at: PluginManager.folder.appendingPathComponent("LegacyLyrics.macampplugin"))
            try? FileManager.default.removeItem(at: PluginManager.folder.appendingPathComponent("WindowPlugin.macampplugin"))
            PluginManager.reload()
            try? FileManager.default.removeItem(at: root)
        }

        // Legacy kind=lyrics is no longer accepted by the core
        let legacyBundle = root.appendingPathComponent("LegacyLyrics.macampplugin")
        let legacyMacOS = legacyBundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: legacyMacOS, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "com.macamp.tests.legacy-lyrics",
            "MacAmpPluginKind": "lyrics",
            "MacAmpPluginTitle": "Legacy Lyrics [gen_lyrics]",
            "MacAmpPluginTool": "lyrics-find",
        ], format: .xml, options: 0).write(to: legacyBundle.appendingPathComponent("Contents/Info.plist"))
        let legacyTool = legacyMacOS.appendingPathComponent("lyrics-find")
        try "#!/bin/sh\nexit 0\n".write(to: legacyTool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: legacyTool.path)
        assertTrue(PluginManager.readPackage(legacyBundle) == nil, "Legacy kind=lyrics bundle is rejected")

        func makeWindowBundle(name: String, title: String, script: String, api: Int = 1,
                            settings: [[String: Any]]) throws -> URL {
            let bundle = root.appendingPathComponent("\(name).macampplugin")
            let macos = bundle.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            let info: [String: Any] = [
                "CFBundleIdentifier": "com.macamp.tests.\(name.lowercased())",
                "CFBundleShortVersionString": "1.0",
                "MacAmpPluginKind": "general",
                "MacAmpPluginTitle": title,
                "MacAmpPluginTool": "tool",
                "MacAmpPluginAPI": api,
                "MacAmpPluginNetwork": false,
                "MacAmpPluginSettings": settings,
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            let tool = macos.appendingPathComponent("tool")
            try script.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            return bundle
        }

        // Number setting validation in Info.plist
        let validSettings: [[String: Any]] = [
            ["key": "size", "title": "Size", "type": "number", "min": 7, "max": 24, "default": 10],
        ]
        assertTrue((try? makeWindowBundle(name: "BadRange", title: "Bad", script: "#!/bin/sh\n",
            settings: [["key": "size", "title": "Size", "type": "number", "min": 24, "max": 7, "default": 10]])).flatMap(PluginManager.readGeneral) == nil,
            "Number setting with min > max is rejected")
        assertTrue((try? makeWindowBundle(name: "BadDefault", title: "Bad", script: "#!/bin/sh\n",
            settings: [["key": "size", "title": "Size", "type": "number", "min": 7, "max": 24, "default": 30]])).flatMap(PluginManager.readGeneral) == nil,
            "Number setting with out-of-range default is rejected")
        assertTrue((try? makeWindowBundle(name: "BoolDefault", title: "Bad", script: "#!/bin/sh\n",
            settings: [["key": "size", "title": "Size", "type": "number", "min": 0, "max": 10, "default": true]])).flatMap(PluginManager.readGeneral) == nil,
            "Number setting with boolean default is rejected")

        let script = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(log.path)'
          case "$line" in
            *'"event":"hello"'*)
              printf '%s\\n' '{"cmd":"window","id":"main","title":"Demo Window","height":290}'
              printf '%s\\n' '{"cmd":"window","id":"main","title":"Demo Renamed","height":319}'
              printf '%s\\n' '{"cmd":"window_lines","window":"main","lines":["Line 0","Line 1","Line 2"]}'
              printf '%s\\n' '{"cmd":"window_select","window":"main","line":1}'
              printf '%s\\n' '{"cmd":"window_select","window":"main","line":99}'
              printf '%s\\n' '{"cmd":"window_select","window":"main","line":-1}'
              printf '%s\\n' '{"cmd":"window_select","window":"main","line":9223372036854775807}'
              printf '%s\\n' '{"cmd":"setting","key":"size","value":9223372036854775807}'
              printf '%s\\n' '{"cmd":"window","id":"a.b","title":"Dotted","height":150}'
              printf '%s\\n' '{"cmd":"window_style","window":"main","font":"Menlo","size":13,"align":"center"}'
              printf '%s\\n' '{"cmd":"window_style","window":"main","size":99}'
              printf '%s\\n' '{"cmd":"window_style","window":"main","align":"justify"}'
              printf '%s\\n' '{"cmd":"setting","key":"size","value":14}'
              printf '%s\\n' '{"cmd":"setting","key":"size","value":99}'
              printf '%s\\n' '{"cmd":"setting","key":"size","value":true}'
              printf '%s\\n' '{"cmd":"window","id":"w2","title":"W2","height":150}'
              printf '%s\\n' '{"cmd":"window","id":"w3","title":"W3","height":150}'
              printf '%s\\n' '{"cmd":"window","id":"w4","title":"W4","height":150}'
              printf '%s\\n' '{"cmd":"window","id":"w5","title":"W5","height":150}'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """
        let bundle = try makeWindowBundle(name: "WindowPlugin", title: "Demo Window [gen_demo]", script: script, settings: validSettings)
        guard let plugin = PluginManager.readGeneral(bundle) else { assertTrue(false, "Window plug-in read"); return }
        assertTrue(plugin.api == 1 && plugin.settings.first?.kind == .number && plugin.settings.first?.range == 7...24,
                   "Metadata and number setting range read")

        let track = GeneralPluginHost.Track(url: audioFile, title: "Song", artist: "Artist", album: nil,
                                            duration: 180, index: 1, stream: false, file: audioFile)
        var menuChanges = 0
        let winManager = PluginWindowManager()
        winManager.onMenuChanged = { menuChanges += 1 }
        let host = GeneralPluginHost(actions: .init(
            offline: { false }, track: { track }, playback: { (.paused, 0) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in }
        ), windows: winManager)
        host.setEnabled(plugin, true)
        assertTrue(spinRunLoop(until: {
            host.windows.menuEntries.count == PluginWindowManager.Constants.maxWindowsPerPlugin
                && host.settings(for: plugin)["size"] == .int(14)
        }, timeout: 3), "Window commands applied and window count capped at limit")

        assertEqual(host.windows.menuEntries.count, PluginWindowManager.Constants.maxWindowsPerPlugin, "Excess windows beyond limit are ignored")
        assertTrue(host.windows.window(pluginID: plugin.id, windowID: "a.b") == nil
                   && host.windows.window(pluginID: plugin.id, windowID: "w4") != nil, "A dotted window id is rejected")
        assertEqual(host.windows.menuEntries.first?.title, "Demo Renamed", "Repeated window command updates title")
        assertTrue(host.windows.menuEntries.first?.isVisible == false, "Declared window starts hidden by default")
        assertEqual(host.windows.view(pluginID: plugin.id, windowID: "main")?.lines, ["Line 0", "Line 1", "Line 2"], "window_lines applied")
        assertEqual(host.windows.view(pluginID: plugin.id, windowID: "main")?.selectedLine, 1, "Valid window_select applied, invalid indices ignored")
        assertEqual(host.windows.style(pluginID: plugin.id, windowID: "main"),
                    PluginWindowStyle(fontName: "Menlo", fontSize: 13, alignment: .center),
                    "Valid window_style applied, invalid size/align ignored")
        assertTrue(menuChanges > 0, "Declaring a window notifies menus")

        // Number setting survives AppState encode/decode
        let stateRT = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(PersistenceManager.shared.state))
        assertEqual(stateRT.generalPluginSettings[plugin.id]?["size"], .int(14), "Number setting persists across reload")

        // Show, click, hide -> window_shown, window_click, window_hidden events
        assertTrue(host.windows.showWindow(pluginID: plugin.id, windowID: "main") == nil, "Show plug-in window")
        assertTrue(host.windows.menuEntries.first?.isVisible == true, "Menu entry reflects visibility")
        host.windows.view(pluginID: plugin.id, windowID: "main")?.onClick?(2)
        assertTrue(host.windows.hideWindow(pluginID: plugin.id, windowID: "main") == nil, "Hide plug-in window")
        assertTrue(spinRunLoop(until: {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return text.contains(#""event":"window_shown""#)
                && text.contains(#""event":"window_click""#)
                && text.contains(#""line":2"#)
                && text.contains(#""event":"window_hidden""#)
        }, timeout: 2), "window_shown, window_click and window_hidden sent to plug-in")

        let parsedEvents = ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let helloEvent = parsedEvents.first { $0["event"] as? String == "hello" }
        let trackEvent = parsedEvents.first { $0["event"] as? String == "track" }
        assertTrue(helloEvent?["api"] as? Int == 1
            && helloEvent?["cache"] as? String == GeneralPluginHost.cacheFolder(for: plugin.id).path,
                   "hello contains api:1 and the plug-in cache folder")
        assertEqual(trackEvent?["file"] as? String, audioFile.path, "track event includes local file path")

        // CacheStore.folders includes plug-in caches and Clear cache removes files inside plug-in subfolders
        assertTrue(CacheStore.folders.contains(GeneralPluginHost.cacheRoot), "Clear cache includes plug-in cache root")
        let cacheSub = GeneralPluginHost.cacheFolder(for: plugin.id)
        try FileManager.default.createDirectory(at: cacheSub, withIntermediateDirectories: true)
        let cachedFile = cacheSub.appendingPathComponent("entry.txt")
        try Data("cached".utf8).write(to: cachedFile)
        CacheStore.clear(keeping: nil, active: nil, folders: [GeneralPluginHost.cacheRoot])
        assertTrue(!FileManager.default.fileExists(atPath: cachedFile.path), "Clear cache deletes files inside Caches/MacAmp/Plugins/<id>")

        // Disabling removes windows and menu items
        host.setEnabled(plugin, false)
        assertTrue(host.windows.menuEntries.isEmpty && host.windows.allWindows.isEmpty, "Disabling closes plug-in windows and removes menu items")
        assertTrue(spinRunLoop(until: { host.processID(for: plugin.id) == nil }, timeout: 2), "Window plug-in exits on disable")

        // Permanent crash closes windows and clears menu items
        let crashWindowScript = """
        #!/bin/sh
        printf '%s\\n' '{"cmd":"window","id":"temp","title":"Temp","height":200}'
        sleep 0.15
        exit 9
        """
        let crashBundle = try makeWindowBundle(name: "CrashWin", title: "Crash Win", script: crashWindowScript, settings: [])
        if let crash = PluginManager.readGeneral(crashBundle) {
            host.setEnabled(crash, true)
            assertTrue(spinRunLoop(until: { host.status(for: crash) == GeneralPluginHost.Constants.crashedStatus }, timeout: 3),
                       "Crashing window plug-in stops after one restart")
            assertTrue(host.windows.menuEntries.isEmpty && host.windows.allWindows.isEmpty,
                       "Permanent crash closes plug-in windows and clears menu items")
            host.setEnabled(crash, false)
        }

        // Menu integration: without plug-in windows both menus stay clean; declared windows appear ordered by plug-in title
        let coord = PlayerCoordinator.shared
        let baseContextTitles = coord.buildWinampMenu().items.map(\.title)
        assertTrue(!baseContextTitles.contains("Lyrics") && !baseContextTitles.contains("Zebra") && !baseContextTitles.contains("Alpha"),
                   "No plug-in window items in context menu when none are declared")
        assertTrue(coord.pluginWindows.declareWindow(pluginID: "com.test.z", pluginTitle: "Zebra Plug-in", windowID: "w", title: "Zebra", height: 200) == nil,
                   "Declare second-sorted plug-in window")
        assertTrue(coord.pluginWindows.declareWindow(pluginID: "com.test.a", pluginTitle: "Alpha Plug-in", windowID: "w", title: "Alpha", height: 200) == nil,
                   "Declare first-sorted plug-in window")
        let withContextTitles = coord.buildWinampMenu().items.map(\.title)
        let alphaIdx = withContextTitles.firstIndex(of: "Alpha")
        let zebraIdx = withContextTitles.firstIndex(of: "Zebra")
        let videoIdx = withContextTitles.firstIndex(of: "Video")
        assertTrue(alphaIdx != nil && zebraIdx != nil && videoIdx != nil && videoIdx! < alphaIdx! && alphaIdx! < zebraIdx!,
                   "Context menu places plug-in windows after Video/Album Art, ordered by plug-in title")
        let winMenu = NSApp.windowsMenu
        let winTitles = winMenu?.items.map(\.title) ?? []
        if let wAlpha = winTitles.firstIndex(of: "Alpha"), let wZebra = winTitles.firstIndex(of: "Zebra") {
            assertTrue(wAlpha < wZebra, "Main Window menu orders plug-in windows by plug-in title")
        }
        coord.pluginWindows.removeWindows(for: "com.test.z", clearPersistedVisibility: true)
        coord.pluginWindows.removeWindows(for: "com.test.a", clearPersistedVisibility: true)
        assertEqual(coord.buildWinampMenu().items.map(\.title), baseContextTitles, "Removing plug-in windows restores exact context menu")

        // Real built MacAmp Lyrics plug-in end-to-end check (if built)
        let builtLyrics = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/plugins/MacAmp Lyrics.macampplugin")
        if FileManager.default.fileExists(atPath: builtLyrics.path),
           let lyricsPlugin = PluginManager.readGeneral(builtLyrics) {
            assertTrue(lyricsPlugin.api == 1 && lyricsPlugin.usesNetwork && lyricsPlugin.settings.count == 3,
                       "Built MacAmp Lyrics is a General plug-in with network and font/size/align settings")
            var seeks: [TimeInterval] = []
            let sidecarTrack = GeneralPluginHost.Track(url: fixtures.appendingPathComponent("tone.flac"),
                                                       title: "Tone", artist: "Test", album: nil,
                                                       duration: 2, index: 1, stream: false,
                                                       file: fixtures.appendingPathComponent("tone.flac"))
            let lyricsHost = GeneralPluginHost(actions: .init(
                offline: { true }, track: { sidecarTrack }, playback: { (.paused, 0) }, volume: { 80 },
                play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { seeks.append($0) }, fadeout: {},
                stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in }))
            lyricsHost.setEnabled(lyricsPlugin, true)
            assertTrue(spinRunLoop(until: { lyricsHost.windows.menuEntries.first?.title == "Lyrics" }, timeout: 3),
                       "gen_lyrics declares Lyrics window")
            _ = lyricsHost.windows.showWindow(pluginID: lyricsPlugin.id, windowID: "lyrics")
            assertTrue(spinRunLoop(until: {
                lyricsHost.windows.view(pluginID: lyricsPlugin.id, windowID: "lyrics")?.lines == ["Sidecar first line", "Sidecar second line"]
            }, timeout: 3), "gen_lyrics loads sidecar LRC when window opens")
            lyricsHost.windows.view(pluginID: lyricsPlugin.id, windowID: "lyrics")?.onClick?(1)
            assertTrue(spinRunLoop(until: { seeks == [1.0] }, timeout: 2), "Clicking a synced line sends seek command")

            if let seconds = ProcessInfo.processInfo.environment["MACAMP_LYRICS_CPU_PROBE_SECONDS"].flatMap(Double.init),
               let marker = ProcessInfo.processInfo.environment["MACAMP_LYRICS_CPU_PROBE_FILE"],
               let child = lyricsHost.processID(for: lyricsPlugin.id) {
                try "\(getpid()) \(child)".write(toFile: marker, atomically: true, encoding: .utf8)
                Thread.sleep(forTimeInterval: seconds)
            }

            lyricsHost.setEnabled(lyricsPlugin, false)
            assertTrue(spinRunLoop(until: { lyricsHost.processID(for: lyricsPlugin.id) == nil }, timeout: 2),
                       "gen_lyrics exits cleanly on disable")
        }
    }

    testGroup("General Purpose: window controls (window.controls)") {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/controls-\(UUID().uuidString)", isDirectory: true)
        let log = root.appendingPathComponent("events.log")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controls = #"[{"id":"label","type":"label","text":"Search:"},{"id":"q","type":"edit","text":"abc"},"#
            + #"{"id":"go","type":"button","text":"Search","width":50},{"id":"hd","type":"check","text":"HD","value":true,"bar":"bottom"}]"#
        let script = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(log.path)'
          case "$line" in
            *'"event":"hello"'*)
              printf '%s\\n' '{"cmd":"window","id":"main","title":"Search","height":232}'
              printf '%s\\n' '{"cmd":"window_controls","window":"main","controls":\(controls)}'
              printf '%s\\n' '{"cmd":"window_controls","window":"main","controls":[{"id":"x","type":"slider"}],"req":"k1"}'
              printf '%s\\n' '{"cmd":"window_controls","window":"main","controls":[{"id":"x","type":"button"},{"id":"x","type":"edit"}],"req":"k2"}'
              printf '%s\\n' '{"cmd":"window_controls","window":"main","controls":[{"id":"x","type":"button","value":true}],"req":"k3"}'
              printf '%s\\n' '{"cmd":"window_controls","window":"missing","controls":[],"req":"k4"}'
              printf '%s\\n' '{"cmd":"window_set","window":"main","id":"go","enabled":false}'
              printf '%s\\n' '{"cmd":"window_set","window":"main","id":"go","value":true,"req":"k5"}'
              printf '%s\\n' '{"cmd":"window_set","window":"main","id":"nope","text":"x","req":"k6"}'
              printf '%s\\n' '{"cmd":"window_set","window":"main","id":"q","req":"k7"}'
              printf '%s\\n' '{"cmd":"window_set","window":"main","id":"label","text":"Find:","req":"done"}'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """
        let bundle = root.appendingPathComponent("Controls.macampplugin")
        let macos = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "com.macamp.tests.controls", "CFBundleShortVersionString": "1.0",
            "MacAmpPluginKind": "general", "MacAmpPluginTitle": "Controls [gen_controls]", "MacAmpPluginTool": "tool",
            "MacAmpPluginAPI": 1, "MacAmpPluginNetwork": false,
        ], format: .xml, options: 0).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try script.write(to: macos.appendingPathComponent("tool"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macos.appendingPathComponent("tool").path)
        guard let plugin = PluginManager.readGeneral(bundle) else { assertTrue(false, "Controls plug-in read"); return }

        let host = GeneralPluginHost(actions: .init(
            offline: { true }, track: { nil }, playback: { (.stopped, 0) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in }), windows: PluginWindowManager())
        host.setEnabled(plugin, true)
        defer { host.setEnabled(plugin, false) }
        func events() -> [[String: Any]] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        func error(_ req: String) -> String? {
            events().first { $0["event"] as? String == "error" && $0["req"] as? String == req }?["code"] as? String
        }
        assertTrue(spinRunLoop(until: {
            host.windows.view(pluginID: plugin.id, windowID: "main")?.controls.controls.first?.text == "Find:" && error("k7") != nil
        }, timeout: 3), "window_controls and window_set applied")
        guard let view = host.windows.view(pluginID: plugin.id, windowID: "main") else { return }
        let model = view.controls
        assertEqual(model.controls.map(\.id), ["label", "q", "go", "hd"], "Invalid window_controls leave the controls as they were")
        assertEqual(model.controls.map(\.kind), [.label, .edit, .button, .check], "Control kinds read")
        assertTrue(model.controls[1].text == "abc" && model.controls[2].width == 50 && !model.controls[2].enabled
                   && model.controls[3].value && model.controls[3].bar == .bottom && model.controls[0].bar == .top,
                   "Text, width, enabled, value and bar read, window_set disables the button")
        assertTrue(model.has(.top) && model.has(.bottom), "Both bars in use")
        assertEqual(["k1", "k2", "k3", "k4", "k5", "k6", "k7"].map(error),
                    ["invalid", "invalid", "invalid", "not_found", "invalid", "not_found", "invalid"],
                    "Unknown kind, duplicate id, value on a button, unknown window, value on a button, unknown control, empty window_set")

        // People type, press and tick: each event carries every edit's text and check's state
        model.text("q").wrappedValue = "health"
        model.fire("go")
        model.value("hd").wrappedValue = false
        func controlEvents() -> [[String: Any]] { events().filter { $0["event"] as? String == "window_control" } }
        assertTrue(spinRunLoop(until: { controlEvents().count == 2 }, timeout: 2), "window_control sent for the button and the check")
        let sent = controlEvents()
        assertTrue(sent.first?["window"] as? String == "main" && sent.first?["id"] as? String == "go"
                   && (sent.first?["values"] as? [String: Any])?["q"] as? String == "health"
                   && (sent.first?["values"] as? [String: Any])?["hd"] as? Bool == true, "Button event carries the typed text and the check")
        assertTrue(sent.last?["id"] as? String == "hd" && (sent.last?["values"] as? [String: Any])?["hd"] as? Bool == false,
                   "Check event carries its new state")

        // The bars take their height from the list; none left when the plug-in sends []
        view.frame = NSRect(x: 0, y: 0, width: 275, height: 200)
        view.layoutSubtreeIfNeeded()
        let list = view.subviews.first { $0 is NSScrollView }
        assertEqual(list?.frame, NSRect(x: 0, y: PluginControl.Constants.barHeight, width: 275, height: 200 - 2 * PluginControl.Constants.barHeight),
                    "The list sits between the two bars")
        assertEqual(host.windows.setControls([], pluginID: plugin.id, windowID: "main"), nil, "window_controls [] accepted")
        view.layoutSubtreeIfNeeded()
        assertEqual(list?.frame, NSRect(x: 0, y: 0, width: 275, height: 200), "No bars: the list fills the window again")
    }

    testGroup("General Purpose: package, lifecycle, commands and settings") {
        let savedState = PersistenceManager.shared.state
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/general-\(UUID().uuidString)", isDirectory: true)
        let log = root.appendingPathComponent("events.log")
        let existing = root.appendingPathComponent("enqueue.mp3")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: existing)
        defer {
            PersistenceManager.shared.state = savedState
            PersistenceManager.shared.saveSession()
            try? FileManager.default.removeItem(at: PluginManager.folder.appendingPathComponent("General.macampplugin"))
            PluginManager.reload()
            try? FileManager.default.removeItem(at: root)
        }

        let settings: [[String: Any]] = [
            ["key": "timer", "title": "Timer", "type": "choice", "default": "Off", "choices": ["Off", "30 minutes"]],
            ["key": "label", "title": "Label", "type": "text", "default": "Quiet"],
            ["key": "enabled", "title": "Enabled", "type": "checkbox", "default": false],
        ]
        let commands = ([
            #"{"cmd":"pause"}"#,
            #"{"cmd":"stop_after_current","on":true}"#,
            #"{"cmd":"stop_after_current","on":false}"#,
            #"{"cmd":"enqueue","url":"file:///definitely/missing.mp3"}"#,
            #"{"cmd":"enqueue","url":"ftp://example.com/song.mp3"}"#,
            "{\"cmd\":\"enqueue\",\"url\":\"\(existing.absoluteString)\"}",
            #"{"cmd":"enqueue","url":"https://example.com/song.mp3"}"#,
            #"{"cmd":"setting","key":"foreign","value":"x"}"#,
            #"{"cmd":"setting","key":"timer","value":true}"#,
            #"{"cmd":"setting","key":"timer","value":"30 minutes"}"#,
            #"{"cmd":"get"}"#,
            #"{"cmd":"unknown"}"#,
            "not json",
        ] + (0..<(GeneralPluginHost.Constants.commandLimit + 5)).map { "{\"cmd\":\"status\",\"text\":\"spam \($0)\"}" })
            .map { "printf '%s\\n' '\($0)'" }.joined(separator: "\n")
        let script = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(log.path)'
          case "$line" in
            *'"event":"hello"'*)
        \(commands)
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """

        func makeBundle(name: String, script: String, api: Int = 1, toolName: String = "general-test",
                        settings: [[String: Any]] = settings, network: Bool = false) throws -> URL {
            let bundle = root.appendingPathComponent("\(name).macampplugin")
            let macos = bundle.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            let info: [String: Any] = [
                "CFBundleIdentifier": "com.macamp.tests.\(name.lowercased())",
                "CFBundleShortVersionString": "1.0",
                "MacAmpPluginKind": "general",
                "MacAmpPluginTitle": "Test General [gen_test]",
                "MacAmpPluginTool": toolName,
                "MacAmpPluginAPI": api,
                "MacAmpPluginNetwork": network,
                "MacAmpPluginSettings": settings,
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            let tool = macos.appendingPathComponent(toolName)
            try script.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            return bundle
        }

        let bundle = try makeBundle(name: "General", script: script)
        let parsed = PluginManager.readGeneral(bundle)
        assertTrue(parsed?.api == 1 && parsed?.version == "1.0" && parsed?.settings.count == 3, "General package and settings read")
        assertEqual(parsed?.settings.map(\.kind), [.choice, .text, .checkbox], "Setting types kept")
        let futureAPI = (try? makeBundle(name: "Future", script: script, api: 2)).flatMap(PluginManager.readGeneral)
        assertTrue(futureAPI != nil && futureAPI?.isCompatible == false && futureAPI?.incompatibilityReason == "API 2",
                   "A future API is read as incompatible (needs a newer MacAmp)")
        assertTrue((try? makeBundle(name: "ZeroAPI", script: script, api: 0)).flatMap(PluginManager.readGeneral) == nil,
                   "API < 1 is rejected")
        assertTrue((try? makeBundle(name: "Escaping", script: script, toolName: "../general-test")).flatMap(PluginManager.readGeneral) == nil,
                   "A general tool name containing / is rejected")
        let invalidSettings = [["key": "timer", "title": "Timer", "type": "choice", "default": "Never", "choices": ["Off"]]]
        assertTrue((try? makeBundle(name: "BadSettings", script: script, settings: invalidSettings)).flatMap(PluginManager.readGeneral) == nil,
                   "An invalid setting default is rejected")

        PersistenceManager.shared.state.generalPluginEnabled["com.macamp.tests.general"] = true
        let installed = try PluginManager.install(bundle)
        guard let plugin = installed.general else { assertTrue(false, "General installed"); return }
        assertTrue(!PersistenceManager.shared.state.generalPluginEnabled[plugin.id, default: false], "A newly installed General plug-in is disabled")
        assertEqual(plugin.settings.map(\.defaultValue), [.string("Off"), .string("Quiet"), .bool(false)], "Setting defaults read")

        let duplicate = root.appendingPathComponent("Second copy.macampplugin")
        try FileManager.default.copyItem(at: bundle, to: duplicate)
        assertTrue((try? PluginManager.install(duplicate)) == nil, "A different bundle cannot claim an installed ID")
        let legacyCopy = PluginManager.folder.appendingPathComponent(duplicate.lastPathComponent)
        try FileManager.default.copyItem(at: duplicate, to: legacyCopy)
        PluginManager.reload()
        assertTrue(!PluginManager.general.contains { $0.id == plugin.id }, "Neither ambiguous package can run")
        try FileManager.default.removeItem(at: legacyCopy)
        let updated = try PluginManager.install(bundle)
        assertEqual(updated.general?.id, plugin.id, "A same-name update replaces the original package")
        assertEqual(PluginManager.general.filter { $0.id == plugin.id }.count, 1, "One installed package after update")
        PersistenceManager.shared.state.generalPluginEnabled[plugin.id] = true
        _ = try PluginManager.install(bundle)
        assertTrue(PersistenceManager.shared.state.generalPluginEnabled[plugin.id] == true, "An update of an enabled plug-in stays enabled")
        _ = try PluginManager.install(try makeBundle(name: "General", script: script, network: true))
        assertTrue(PersistenceManager.shared.state.generalPluginEnabled[plugin.id] == false, "An update that newly needs the network is disabled")
        _ = try makeBundle(name: "General", script: script)
        _ = try PluginManager.install(bundle)

        var pauseCalls = 0
        var stopAfter: [Bool] = []
        var enqueued: [URL] = []
        var messages: [String] = []
        let track = GeneralPluginHost.Track(url: existing, title: "Song", artist: "Artist", album: "Album",
                                            duration: 123, index: 4, stream: false)
        let host = GeneralPluginHost(actions: .init(
            offline: { true }, track: { track }, playback: { (.playing, 12.5) }, volume: { 55 },
            play: {}, pause: { pauseCalls += 1 }, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { stopAfter.append($0) }, setVolume: { _ in }, enqueue: { enqueued.append($0) },
            status: { messages.append($0) }))
        host.setEnabled(plugin, true)
        assertTrue(spinRunLoop(until: {
            pauseCalls == 1 && stopAfter.count == 2
                && host.settings(for: plugin)["timer"] == .string("30 minutes")
                && !messages.isEmpty
        }, timeout: 3), "Commands received from the child process")
        assertEqual(pauseCalls, 1, "pause command pauses once")
        assertEqual(stopAfter, [true, false], "stop_after_current sets and clears the exact flag")
        assertEqual(enqueued.map(\.scheme), ["file", "https"], "Only an existing file and HTTP(S) enqueue")
        assertTrue(messages.count < GeneralPluginHost.Constants.commandLimit && !messages.isEmpty, "Command rate limit drops excess commands")

        let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        let events = lines.compactMap { line -> String? in
            guard let data = line.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return json["event"] as? String
        }
        assertEqual(Array(events.prefix(3)), ["hello", "track", "state"], "hello is followed by track and state")
        assertTrue(lines.contains { $0.contains(#""event":"settings""#) && $0.contains(#""30 minutes""#) },
                   "A saved setting is returned as a settings event")
        let roundTrip = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(PersistenceManager.shared.state))
        assertEqual(roundTrip.generalPluginSettings[plugin.id]?["timer"], .string("30 minutes"), "General settings survive state reload")

        if let seconds = ProcessInfo.processInfo.environment["MACAMP_GENERAL_CPU_PROBE_SECONDS"].flatMap(Double.init),
           let marker = ProcessInfo.processInfo.environment["MACAMP_GENERAL_CPU_PROBE_FILE"],
           let child = host.processID(for: plugin.id) {
            try "\(getpid()) \(child)".write(toFile: marker, atomically: true, encoding: .utf8)
            Thread.sleep(forTimeInterval: seconds)
        }

        let runningPID = host.processID(for: plugin.id)
        host.setEnabled(plugin, false)
        assertTrue(spinRunLoop(until: { host.processID(for: plugin.id) == nil }, timeout: 2), "quit ends the process when disabled")
        assertTrue(runningPID != nil && lines.isEmpty == false, "The General plug-in was a separate process")

        let crashBundle = try makeBundle(name: "Crash", script: "#!/bin/sh\nexit 7\n", settings: [])
        guard let crash = PluginManager.readGeneral(crashBundle) else { assertTrue(false, "Crash plug-in read"); return }
        let crashHost = GeneralPluginHost(actions: .init(
            offline: { false }, track: { nil }, playback: { (.paused, 8) }, volume: { 25 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in }))
        crashHost.setEnabled(crash, true)
        assertTrue(spinRunLoop(until: { crashHost.status(for: crash) == GeneralPluginHost.Constants.crashedStatus }, timeout: 3),
                   "A crashed plug-in restarts once, then stops")
        assertEqual(crashHost.restartCount(for: crash.id), 1, "Exactly one crash restart")
        crashHost.setEnabled(crash, false)

        // Before F_SETNOSIGPIPE this killed the test process (and MacAmp) with SIGPIPE
        let deafBundle = try makeBundle(name: "Deaf", script: "#!/bin/sh\nexec 0<&-\nsleep 5\n", settings: [])
        guard let deaf = PluginManager.readGeneral(deafBundle) else { assertTrue(false, "Deaf plug-in read"); return }
        crashHost.setEnabled(deaf, true)
        _ = spinRunLoop(until: { false }, timeout: 0.3)
        (0..<50).forEach { crashHost.volumeChanged(Double($0) / 100) }
        _ = spinRunLoop(until: { false }, timeout: 0.3)
        assertTrue(crashHost.processID(for: deaf.id) != nil, "A plug-in that closed stdin does not take the player down")
        crashHost.setEnabled(deaf, false)
    }

    testGroup("General Purpose contract 4.4: capabilities, error events, requirements and fuzzing") {
        let savedState = PersistenceManager.shared.state
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/contract44-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            PersistenceManager.shared.state = savedState
            PersistenceManager.shared.saveSession()
            try? FileManager.default.removeItem(at: PluginManager.folder.appendingPathComponent("NeedsNewer.macampplugin"))
            PluginManager.reload()
            try? FileManager.default.removeItem(at: root)
        }

        let expectedSupports = ["player", "settings", "settings.number", "cache", "track.file", "errors", "window", "window.lines", "notify", "track.gain", "playlist.read", "settings.qr", "player.options", "player.eq", "skin.colors", "window.skin", "audio.source", "window.controls"]
        assertEqual(PluginCapability.supportedNames(for: .general), expectedSupports, "Capability table matches 0.18 stable list")
        assertEqual(Set(PluginErrorCode.allCases.map(\.rawValue)),
                    ["unknown_command", "unsupported", "invalid", "not_found", "limit", "denied"],
                    "All 6 error codes defined")

        func makeBundle(name: String, script: String, api: Int = 2, requires: Any? = nil, kind: String = "general") throws -> URL {
            let bundle = root.appendingPathComponent("\(name).macampplugin")
            let macos = bundle.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            var info: [String: Any] = [
                "CFBundleIdentifier": "com.macamp.tests.c44.\(name.lowercased())",
                "CFBundleShortVersionString": "1.0",
                "MacAmpPluginKind": kind,
                "MacAmpPluginTitle": "Test \(name) [gen_\(name.lowercased())]",
                "MacAmpPluginTool": "tool",
                "MacAmpPluginAPI": api,
                "MacAmpPluginNetwork": false,
            ]
            if let requires { info["MacAmpPluginRequires"] = requires }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            let tool = macos.appendingPathComponent("tool")
            try script.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            return bundle
        }

        func readJSONLines(_ url: URL) -> [[String: Any]] {
            ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }

        // 1. MacAmpPluginRequires validation & incompatible plug-in handling
        assertTrue((try? makeBundle(name: "BadReqType", script: "#!/bin/sh\n", requires: "window")).flatMap(PluginManager.readGeneral) == nil,
                   "Non-array MacAmpPluginRequires is rejected")
        assertTrue((try? makeBundle(name: "BadReqEmpty", script: "#!/bin/sh\n", requires: [""])).flatMap(PluginManager.readGeneral) == nil,
                   "Empty string in MacAmpPluginRequires is rejected")

        let newerBundle = try makeBundle(name: "NeedsNewer", script: "#!/bin/sh\necho ran > '\(root.path)/should-not-exist'\n",
                                         api: 1, requires: ["window.assets", "future.magic"])
        let installedNewer = try PluginManager.install(newerBundle)
        guard let newerPlugin = installedNewer.general else { assertTrue(false, "Incompatible plug-in installs"); return }
        assertTrue(!newerPlugin.isCompatible, "Missing requirements mark plug-in incompatible")
        assertEqual(newerPlugin.incompatibilityReason, "window.assets, future.magic", "Missing requirements listed in order")
        let api3Bundle = try makeBundle(name: "API2", script: "#!/bin/sh\nexit 0\n", api: 2, requires: ["window"])
        guard let api3Plugin = PluginManager.readGeneral(api3Bundle) else { assertTrue(false, "API 2 bundle reads"); return }
        assertTrue(!api3Plugin.isCompatible && api3Plugin.incompatibilityReason == "API 2", "API 2 is newer than this MacAmp")

        let compatHost = GeneralPluginHost(actions: .init(
            offline: { true }, track: { nil }, playback: { (.stopped, 0) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in }))
        assertEqual(compatHost.status(for: newerPlugin), "needs a newer MacAmp: window.assets, future.magic", "Incompatible status shown")
        assertEqual(compatHost.status(for: api3Plugin), "needs a newer MacAmp: API 2", "API 2 status shown")
        // Even if session.json has enabled=true, incompatible plug-ins never start
        PersistenceManager.shared.state.generalPluginEnabled[newerPlugin.id] = true
        PersistenceManager.shared.state.generalPluginEnabled[api3Plugin.id] = true
        compatHost.startEnabled([newerPlugin, api3Plugin])
        compatHost.setEnabled(newerPlugin, true)
        assertTrue(compatHost.processID(for: newerPlugin.id) == nil && compatHost.processID(for: api3Plugin.id) == nil,
                   "Incompatible plug-ins never spawn processes")
        assertTrue(!FileManager.default.fileExists(atPath: root.appendingPathComponent("should-not-exist").path),
                   "Incompatible plug-in binary never executed")

        // 2. Errors, req echo/omission, content:controls vs bogus, reserved vs unknown, not_found, limit
        let errLog = root.appendingPathComponent("err-events.log")
        let longReq = String(repeating: "r", count: 70)
        var statuses: [String] = []
        var notifications: [[String]] = []
        var cleared: [String] = []
        var gainUpdates: [String] = []
        let errScript = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(errLog.path)'
          case "$line" in
            *'"event":"hello"'*)
              printf '%s\\n' 'not-json'
              printf '%s\\n' '{"cmd":"invented_cmd","req":"r1"}'
              printf '%s\\n' '{"cmd":"window_assets","req":42}'
              printf '%s\\n' '{"cmd":"window","id":"ui","title":"UI","height":200,"content":"controls","req":"c1"}'
              printf '%s\\n' '{"cmd":"window","id":"ui","title":"UI","height":200,"content":"bogus","req":"c2"}'
              printf '%s\\n' '{"cmd":"window_show","window":"missing","req":"nf1"}'
              printf '%s\\n' '{"cmd":"setting","key":"missing_key","value":"x","req":"nf2"}'
              printf '%s\\n' '{"cmd":"status","text":"ok-with-bad-req","req":"\(longReq)"}'
              printf '%s\\n' '{"cmd":"unknown_long_req","req":"\(longReq)"}'
              printf '%s\\n' '{"cmd":"notify","title":"Song","text":"Artist"}'
              printf '%s\\n' '{"cmd":"notify","title":"","req":"n1"}'
              printf '%s\\n' '{"cmd":"notify","title":"Song","text":5,"req":"n2"}'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """
        let errBundle = try makeBundle(name: "Errors", script: errScript, api: 1)
        guard let errPlugin = PluginManager.readGeneral(errBundle) else { assertTrue(false, "Errors bundle read"); return }
        let errHost = GeneralPluginHost(actions: .init(
            offline: { true }, track: { nil }, playback: { (.stopped, 0) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { statuses.append($0) },
            notify: { notifications.append([$0, $1, $2]) }, clearNotification: { cleared.append($0) },
            gainChanged: { gainUpdates.append("\($0) \($1)") }))
        errHost.setEnabled(errPlugin, true)
        assertTrue(spinRunLoop(until: {
            readJSONLines(errLog).filter { $0["event"] as? String == "error" }.count >= 10 && statuses == ["ok-with-bad-req"]
                && !notifications.isEmpty
        }, timeout: 3), "All error events received and valid command with bad req executed")
        assertEqual(notifications, [[errPlugin.id, "Song", "Artist"]], "A valid notify reaches MacAmp with the plug-in's ID")

        let errEvents = readJSONLines(errLog)
        let hello2 = errEvents.first { $0["event"] as? String == "hello" }
        assertEqual(hello2?["supports"] as? [String], expectedSupports, "hello contains the exact supports list")
        assertTrue(hello2?["experimental"] == nil, "hello.experimental is omitted")
        let errors = errEvents.filter { $0["event"] as? String == "error" }
        func findError(req: String) -> [String: Any]? { errors.first { $0["req"] as? String == req } }
        assertTrue(errors.contains { $0["cmd"] == nil && $0["code"] as? String == "invalid" }, "Non-JSON omits cmd and returns invalid")
        assertEqual(findError(req: "r1")?["code"] as? String, "unknown_command", "Invented command returns unknown_command with string req")
        let reservedErr = errors.first { PluginManager.strictInt($0["req"]) == 42 }
        assertEqual(reservedErr?["code"] as? String, "unsupported", "Reserved command returns unsupported with integer req")
        assertEqual(findError(req: "c1")?["code"] as? String, "unsupported", "window content:controls returns unsupported")
        assertEqual(findError(req: "c2")?["code"] as? String, "invalid", "window content:bogus returns invalid")
        assertEqual(findError(req: "nf1")?["code"] as? String, "not_found", "Unknown window returns not_found")
        assertEqual(findError(req: "nf2")?["code"] as? String, "not_found", "Unknown setting key returns not_found")
        let badReqErr = errors.first { $0["cmd"] as? String == "unknown_long_req" }
        assertTrue(badReqErr != nil && badReqErr?["req"] == nil, "Invalid req (>64 chars) is omitted from error")
        assertEqual(findError(req: "n1")?["code"] as? String, "invalid", "notify without a title returns invalid")
        assertEqual(findError(req: "n2")?["code"] as? String, "invalid", "notify with non-string text returns invalid")
        errHost.setEnabled(errPlugin, false)

        // audio.process: a DSP/Effect plug-in subscribes, gets its ring, a seek flushes it, quitting takes it out
        let dspLog = root.appendingPathComponent("dsp-events.log")
        let dspScript = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(dspLog.path)'
          case "$line" in
            *'"event":"hello"'*)
              printf '%s\\n' '{"cmd":"audio_subscribe","stream":"tap","req":"t1"}'
              printf '%s\\n' '{"cmd":"audio_subscribe","stream":"process"}'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """
        let dspBundle = try makeBundle(name: "Effect", script: dspScript, api: 1, requires: ["audio.process"], kind: "dsp")
        guard let dspPlugin = PluginManager.readGeneral(dspBundle) else { assertTrue(false, "DSP bundle read"); return }
        assertTrue(dspPlugin.kind == .dsp && dspPlugin.isCompatible, "A dsp package reads as a DSP/Effect plug-in")
        assertTrue(!PluginCapability.isSupported("audio.process", for: .general), "General plug-ins don't get the sound")
        var dspActions = GeneralPluginHost.Actions(
            offline: { true }, track: { nil }, playback: { (.playing, 0) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in })
        var attached: [String?] = []
        var flushes = 0
        dspActions.processAudio = { folder, ready in
            attached.append(folder?.lastPathComponent)
            if folder != nil {
                ready(["path": "/tmp/ring", "rate": 44100.0, "channels": 2, "format": "f32", "frames": 65536, "latency": 4410])
            }
        }
        dspActions.flushAudio = { flushes += 1 }
        let dspHost = GeneralPluginHost(actions: dspActions)
        dspHost.setEnabled(dspPlugin, true)
        assertTrue(spinRunLoop(until: { readJSONLines(dspLog).contains { $0["event"] as? String == "audio_ready" } }, timeout: 3),
                   "audio_ready reaches the plug-in")
        let dspEvents = readJSONLines(dspLog)
        assertTrue((dspEvents.first { $0["event"] as? String == "hello" }?["supports"] as? [String])?.contains("audio.process") == true,
                   "hello.supports lists audio.process for a DSP/Effect plug-in")
        assertEqual(dspEvents.first { $0["req"] as? String == "t1" }?["code"] as? String, "unsupported", "The tap stream isn't there yet")
        let ready = dspEvents.first { $0["event"] as? String == "audio_ready" }
        assertTrue(ready?["stream"] as? String == "process" && ready?["path"] as? String == "/tmp/ring" && PluginManager.strictInt(ready?["latency"]) == 4410,
                   "audio_ready: stream, ring path and the delay")
        assertEqual(attached, [GeneralPluginHost.cacheFolder(for: dspPlugin.id).lastPathComponent], "Rings go in the plug-in's cache folder")
        dspHost.seekChanged(30)
        assertTrue(flushes == 1 && spinRunLoop(until: { readJSONLines(dspLog).contains { $0["event"] as? String == "audio_flush" } }, timeout: 2),
                   "A seek flushes the unit and tells the plug-in")
        dspHost.setEnabled(dspPlugin, false)
        assertTrue(attached.count == 2 && attached[1] == nil, "Turned off: out of the chain (\(attached))")

        // audio.source: a plug-in's own plugin:// entries; each run of the player gets a ring, source_play and source_stop
        let sourceLog = root.appendingPathComponent("source-events.log")
        let sourceID = "com.macamp.tests.c44.source"
        let sourceBundle = try makeBundle(name: "Source", script: """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(sourceLog.path)'
          case "$line" in
            *'"event":"hello"'*)
              printf '%s\\n' '{"cmd":"enqueue","url":"plugin://\(sourceID)/song%201","title":"Song","artist":"Band","duration":180}'
              printf '%s\\n' '{"cmd":"enqueue","url":"plugin://com.macamp.tests.c44.other/x","duration":5,"req":"foreign"}'
              printf '%s\\n' '{"cmd":"enqueue","url":"plugin://\(sourceID)/x","req":"length"}'
              printf '%s\\n' '{"cmd":"enqueue","url":"plugin://\(sourceID)/","duration":5,"req":"item"}'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """, api: 1)
        guard let sourcePlugin = PluginManager.readGeneral(sourceBundle) else { assertTrue(false, "Source bundle read"); return }
        var sourceEntries: [TrackItem] = []
        var sourceActions = GeneralPluginHost.Actions(
            offline: { true }, track: { nil }, playback: { (.playing, 0) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in })
        sourceActions.addEntry = { sourceEntries.append($0) }
        let sourceHost = GeneralPluginHost(actions: sourceActions)
        let sourceCache = GeneralPluginHost.cacheFolder(for: sourceID)
        try FileManager.default.createDirectory(at: sourceCache, withIntermediateDirectories: true)
        try Data([1]).write(to: sourceCache.appendingPathComponent("source-left.ring"))
        try Data([1]).write(to: sourceCache.appendingPathComponent("keep.txt"))
        sourceHost.setEnabled(sourcePlugin, true)
        assertTrue(!FileManager.default.fileExists(atPath: sourceCache.appendingPathComponent("source-left.ring").path)
                   && FileManager.default.fileExists(atPath: sourceCache.appendingPathComponent("keep.txt").path),
                   "A plug-in starting: rings a crashed MacAmp left are removed, its other files stay")
        func sourceEvents(_ name: String) -> [[String: Any]] { readJSONLines(sourceLog).filter { $0["event"] as? String == name } }
        func sourceError(_ body: () throws -> Void) -> PluginSourceError? {
            do { try body(); return nil } catch { return error as? PluginSourceError }
        }
        assertTrue(spinRunLoop(until: { sourceEvents("error").count == 3 }, timeout: 3), "The bad entries are refused")
        assertTrue((sourceEvents("hello").first?["supports"] as? [String])?.contains("audio.source") == true,
                   "hello.supports lists audio.source for a General Purpose plug-in")
        assertEqual(Set(sourceEvents("error").compactMap { $0["code"] as? String == "invalid" ? $0["req"] as? String : nil }),
                    ["foreign", "length", "item"], "Only its own entry, with a length and an item")
        let entry = sourceEntries.first
        assertTrue(sourceEntries.count == 1 && entry?.url.absoluteString == "plugin://\(sourceID)/song%201" && entry?.title == "Song"
                   && entry?.artist == "Band" && entry?.duration == 180, "The entry keeps its title, artist and length")
        assertTrue(entry?.url.isRadioStream == false && URL(string: "https://example.com/live")!.isRadioStream,
                   "A plug-in's entry is not a radio stream")
        if let entry, let source = try? sourceHost.audioSource(for: entry, rate: 48_000) {
            assertEqual(source.length, 180 * 48_000, "Its length is the entry's")
            let feed = source.schedule(on: AVAudioPlayerNode(), from: 30 * 48_000, frames: 48_000,
                                       ready: {}, starved: {}, done: {}, failed: { _ in })
            assertTrue(spinRunLoop(until: { !sourceEvents("source_play").isEmpty }, timeout: 3), "source_play reaches the plug-in")
            let play = sourceEvents("source_play").first ?? [:]
            let ringPath = play["path"] as? String ?? ""
            assertTrue(play["url"] as? String == entry.url.absoluteString && play["position"] as? Double == 30
                       && play["rate"] as? Double == 48_000 && PluginManager.strictInt(play["channels"]) == 2
                       && play["format"] as? String == "f32" && PluginManager.strictInt(play["frames"]) == PluginAudioSource.ringFrames
                       && play["paused"] as? Bool == true,
                       "source_play: the entry, where to start, the ring, and that the player doesn't play yet (\(play))")
            assertTrue(ringPath.hasPrefix(GeneralPluginHost.cacheFolder(for: sourcePlugin.id).path) && FileManager.default.fileExists(atPath: ringPath),
                       "The ring is in the plug-in's cache folder")
            feed.cancel()
            assertTrue(spinRunLoop(until: { sourceEvents("source_stop").contains { $0["path"] as? String == ringPath } }, timeout: 3),
                       "A stopped run sends source_stop for its ring")
            assertTrue(!FileManager.default.fileExists(atPath: ringPath), "The ring file goes with its run")
            source.isPlaying = true
            let playing = source.schedule(on: AVAudioPlayerNode(), from: 0, frames: 48_000, ready: {}, starved: {}, done: {}, failed: { _ in })
            assertTrue(spinRunLoop(until: { sourceEvents("source_play").count == 2 }, timeout: 3)
                       && sourceEvents("source_play").last?["paused"] as? Bool == false, "While the player plays: paused is false")
            playing.cancel()
            let lengthless = TrackItem(url: entry.url, title: entry.title, duration: 0)
            assertEqual(sourceError { _ = try sourceHost.audioSource(for: lengthless, rate: 48_000) }, .noLength,
                       "An entry without its length (a bookmark) says so, not that the plug-in isn't running")
        } else {
            assertTrue(false, "A running plug-in's entry has a source")
        }
        sourceHost.setEnabled(sourcePlugin, false)
        assertTrue(spinRunLoop(until: { entry.map { e in sourceError { _ = try sourceHost.audioSource(for: e, rate: 48_000) } == .notRunning(sourceID) } ?? true }, timeout: 2),
                   "No source once the plug-in has quit")
        let mine = URL(string: "plugin://\(sourceID)/a")!, file = URL(fileURLWithPath: "/tmp/a.mp3")
        assertTrue(!PluginAudioSource.canCrossfade(from: mine, to: URL(string: "plugin://\(sourceID.uppercased())/b")!)
                   && !PluginAudioSource.canCrossfade(from: mine, to: nil)
                   && PluginAudioSource.canCrossfade(from: mine, to: file) && PluginAudioSource.canCrossfade(from: file, to: mine)
                   && PluginAudioSource.canCrossfade(from: mine, to: URL(string: "plugin://com.other/b")!),
                   "No crossfade between two entries of one plug-in, nor into a next track not known yet")

        // The ring as a plug-in writes it (plugins/SDK.md): frames in, a channel each out, the end, a bad counter, a cancel
        let ringFolder = root.appendingPathComponent("ring", isDirectory: true)
        var ring = SourceRing(folder: ringFolder, rate: 48_000, channels: 2, frames: 8)
        let ringSize = Int(MacAmpDSPRingDataOffset) + 8 * 2 * MemoryLayout<Float>.size
        let ringFD = ring.map { open($0.path, O_RDWR) } ?? -1
        if let path = ring?.path, ringFD >= 0, let map = mmap(nil, ringSize, PROT_READ | PROT_WRITE, MAP_SHARED, ringFD, 0),
           map != UnsafeMutableRawPointer(bitPattern: -1) {
            close(ringFD)
            defer { munmap(map, ringSize) }
            let header = map.assumingMemoryBound(to: UInt32.self)
            assertEqual((0..<5).map { header[$0] }, [UInt32(MacAmpSourceRingMagic), 1, 48_000, 2, 8], "Header: magic, version, rate, channels, frames")
            func counter(_ offset: Int) -> UnsafeMutablePointer<UInt64> { map.advanced(by: offset).assumingMemoryBound(to: UInt64.self) }
            let samples = map.advanced(by: Int(MacAmpDSPRingDataOffset)).assumingMemoryBound(to: Float.self)
            var written: UInt64 = 0
            func write(_ frames: [(Float, Float)]) {
                for (left, right) in frames {
                    let at = Int(written % 8) * 2
                    (samples[at], samples[at + 1]) = (left, right)
                    written += 1
                }
                MacAmpRingStore(counter(Int(MacAmpSourceRingWrittenOffset)), written)
            }
            let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!, frameCapacity: 4)!
            let feed = RemoteAudioFile.Feed()
            func read() -> [Float]? {
                buffer.frameLength = 4
                guard let ring, let count = try? ring.read(into: buffer, feed: feed), let out = buffer.floatChannelData else { return nil }
                return (0..<Int(count)).flatMap { [out[0][$0], out[1][$0]] }
            }
            write([(1, -1), (2, -2), (3, -3), (4, -4), (5, -5), (.nan, 6)])
            assertEqual(read(), [1, -1, 2, -2, 3, -3, 4, -4], "Four frames come out a channel each")
            assertEqual(MacAmpRingLoad(counter(Int(MacAmpSourceRingReadOffset))), 4, "read tells the plug-in what MacAmp took")
            write([(7, -7), (8, -8), (9, -9)])
            assertEqual(read(), [5, -5, 0, 6, 7, -7, 8, -8], "Across the end of the ring; a NaN comes out silent")
            MacAmpRingStore(counter(Int(MacAmpSourceRingEndedOffset)), 1)
            assertEqual(read(), [9, -9], "Once ended: what is left")
            assertEqual(read(), [], "Then nothing: the track is over")
            MacAmpRingStore(counter(Int(MacAmpSourceRingWrittenOffset)), 100)
            assertTrue(read() == nil, "A plug-in that writes past the ring fails the run")
            MacAmpRingStore(counter(Int(MacAmpSourceRingWrittenOffset)), written)
            MacAmpRingStore(counter(Int(MacAmpSourceRingEndedOffset)), 0)
            truncate(path, 0) // what open(path, "w+b") does in Python
            assertTrue(read() == nil, "A ring file the plug-in truncated fails the run instead of crashing MacAmp")
            truncate(path, off_t(ringSize))
            feed.cancel()
            assertEqual(read(), [], "A cancelled run stops waiting for frames")
            ring = nil
            assertTrue(!FileManager.default.fileExists(atPath: path), "The ring file goes with the ring")
        } else {
            assertTrue(false, "The ring maps from the plug-in's side")
        }

        // window.skin: the plug-in's own skinned window, its controls bound to its settings
        let skinLog = root.appendingPathComponent("skin-events.log")
        let skinBundle = try makeBundle(name: "Skinned", script: """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(skinLog.path)'
          case "$line" in
            *'"event":"settings"'*)
              printf '%s\\n' '{"cmd":"skin_text","id":"left","text":"23 MIN"}'
              printf '%s\\n' '{"cmd":"skin_text","id":"nope","text":"x","req":"t1"}'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """, api: 1, kind: "dsp")
        let infoURL = skinBundle.appendingPathComponent("Contents/Info.plist")
        var skinInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any] ?? [:]
        skinInfo["MacAmpPluginSettings"] = [
            ["key": "bass", "title": "Bass", "type": "number", "min": 0, "max": 100, "default": 50],
            ["key": "width", "title": "Width", "type": "number", "min": 0, "max": 10, "default": 0],
            ["key": "power", "title": "Power", "type": "checkbox", "default": true],
            ["key": "output", "title": "Output", "type": "choice", "choices": ["Speakers", "Headphones"], "default": "Speakers"],
        ]
        try PropertyListSerialization.data(fromPropertyList: skinInfo, format: .xml, options: 0).write(to: infoURL)
        let skinResources = skinBundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: skinResources, withIntermediateDirectories: true)
        func writePNG(_ name: String, width: Int, height: Int) throws {
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // The sprites (y 100...150 from the top) red, the background grey: the drawing shows which was drawn
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 3))
            let url = skinResources.appendingPathComponent(name)
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, ctx.makeImage()!, nil)
            _ = CGImageDestinationFinalize(destination)
        }
        try writePNG("skin.png", width: 200, height: 150)
        try writePNG("skin@2x.png", width: 400, height: 300)
        func writeSkin(_ controls: [[String: Any]], size: [Int] = [200, 100], extra: [String: Any] = [:]) throws {
            let json: [String: Any] = ["version": 1, "image": "skin.png", "size": size, "background": [0, 0],
                                       "title": "Skinned Effect", "controls": controls].merging(extra) { $1 }
            try JSONSerialization.data(withJSONObject: json).write(to: skinResources.appendingPathComponent("skin.json"))
        }
        let goodControls: [[String: Any]] = [
            ["type": "slider", "setting": "bass", "rect": [10, 10, 10, 80], "thumb": [0, 100, 10, 10], "fill": [180, 10]],
            ["type": "slider", "setting": "width", "rect": [40, 10, 100, 10], "thumb": [0, 110, 10, 10]],
            ["type": "toggle", "setting": "power", "rect": [150, 10, 20, 20], "on": [100, 100]],
            ["type": "choice", "setting": "output", "value": "Headphones", "rect": [150, 40, 20, 20], "on": [100, 120]],
            ["type": "close", "rect": [190, 0, 10, 10]],
            ["type": "text", "id": "left", "rect": [40, 60, 100, 20], "color": "#ffb000", "size": 12, "bold": true, "text": "OFF"],
        ]
        try writeSkin(goodControls)
        guard let skinnedPlugin = PluginManager.readGeneral(skinBundle) else { assertTrue(false, "Skinned bundle read"); return }
        let skin = try? PluginSkin.load(bundle: skinBundle, settings: skinnedPlugin.settings, defaultTitle: skinnedPlugin.title)
        assertTrue(skin?.size == CGSize(width: 200, height: 100) && skin?.controls.count == 6 && skin?.imageScale == 2 && skin?.title == "Skinned Effect",
                   "skin.json read: size, controls, the @2x image, title")
        if let bass = skin?.controls.first, let width = skin?.controls[1] {
            assertTrue(bass.isVertical && !width.isVertical, "A slider is vertical when its rect is taller than wide")
            assertEqual(bass.thumbRect(fraction: 0), CGRect(x: 10, y: 80, width: 10, height: 10), "A vertical slider's 0 is at the bottom")
            assertEqual(bass.thumbRect(fraction: 1), CGRect(x: 10, y: 10, width: 10, height: 10), "...and its top is the most")
            assertEqual(width.thumbRect(fraction: 0.5), CGRect(x: 85, y: 10, width: 10, height: 10), "A horizontal slider runs left to right")
            let thumb = bass.thumbRect(fraction: 0.5)
            let grab = bass.grab(at: CGPoint(x: thumb.midX, y: thumb.minY + 3), fraction: 0.5)
            assertTrue(grab == 3 && abs(bass.fraction(at: CGPoint(x: thumb.midX, y: thumb.minY + 3), grab: grab) - 0.5) < 1e-9,
                       "Held on the thumb, it doesn't jump")
            assertEqual(bass.grab(at: CGPoint(x: 15, y: 15), fraction: 0), 5, "Held on the track, the thumb's middle comes to the mouse")
            assertEqual(skin?.control(at: CGPoint(x: 155, y: 45)), 3, "A point finds its control")
            assertEqual(skin?.control(at: CGPoint(x: 100, y: 50)), nil, "Empty space moves the window")
            assertEqual(skin?.control(at: CGPoint(x: 60, y: 70)), nil, "...and so does text")
            assertEqual(skin?.textIDs, ["left"], "A text control is known by its id")
        }
        func refused(_ controls: [[String: Any]], size: [Int] = [200, 100], extra: [String: Any] = [:]) -> String {
            try? writeSkin(controls, size: size, extra: extra)
            do { _ = try PluginSkin.load(bundle: skinBundle, settings: skinnedPlugin.settings, defaultTitle: ""); return "" }
            catch { return "\(error)" }
        }
        assertTrue(refused([["type": "slider", "setting": "nope", "rect": [0, 0, 10, 10], "thumb": [0, 0, 5, 5]]]).contains("setting must name"),
                   "A control on an unknown setting is refused")
        assertTrue(refused([["type": "toggle", "setting": "bass", "rect": [0, 0, 10, 10], "on": [0, 0]]]).contains("needs a checkbox"),
                   "A control on a setting of the wrong kind is refused")
        assertTrue(refused([["type": "toggle", "setting": "power", "rect": [0, 0, 10, 10], "on": [195, 145]]]).contains("outside the image"),
                   "A sprite outside the image is refused")
        assertTrue(refused([["type": "close", "rect": [195, 95, 10, 10]]]).contains("outside the window"), "A control outside the window is refused")
        assertTrue(refused([["type": "choice", "setting": "output", "value": "Car", "rect": [0, 0, 10, 10], "on": [0, 0]]]).contains("one of the choices"),
                   "A choice for a value the setting hasn't is refused")
        assertTrue(refused([], size: [200, 2000]).contains("size"), "A window too big is refused")
        let text: [String: Any] = ["type": "text", "id": "a", "rect": [0, 0, 50, 10], "color": "#ffffff", "size": 10]
        assertTrue(refused([text, text]).contains("same id"), "Two texts with one id are refused")
        assertTrue(refused([text.merging(["color": "red"]) { $1 }]).contains("#rrggbb"), "A text colour not in #rrggbb is refused")
        assertTrue(refused([text.merging(["id": "a b"]) { $1 }]).contains("id must be"), "A text id with a space is refused")
        try writePNG("skin@2x.png", width: 300, height: 300)
        assertTrue(refused(goodControls).contains("twice the size"), "An @2x image of the wrong size is refused")
        try writePNG("skin@2x.png", width: 400, height: 300)
        try writeSkin(goodControls, extra: ["titleInactive": [0, 120, 200, 14]])
        assertEqual((try? PluginSkin.load(bundle: skinBundle, settings: skinnedPlugin.settings, defaultTitle: ""))?.titleInactive,
                    CGRect(x: 0, y: 120, width: 200, height: 14), "The unlit title bar is read")
        assertTrue(refused(goodControls, extra: ["titleInactive": [0, 140, 200, 14]]).contains("titleInactive lies outside"),
                   "An unlit title bar outside the image is refused")
        assertTrue(refused(goodControls, extra: ["titleInactive": [0, 0, 200]]).contains("titleInactive must be"),
                   "An unlit title bar without a height is refused")
        try writePNG("skin@4x.png", width: 800, height: 600)
        try writeSkin(goodControls)
        assertEqual((try? PluginSkin.load(bundle: skinBundle, settings: skinnedPlugin.settings, defaultTitle: ""))?.imageScale, 4,
                    "The @4x image wins over @2x")
        try writePNG("skin@4x.png", width: 800, height: 300)
        assertTrue(refused(goodControls).contains("four times the size"), "An @4x image of the wrong size is refused")
        try FileManager.default.removeItem(at: skinResources.appendingPathComponent("skin@4x.png"))
        try writeSkin(goodControls)

        let skinHost = GeneralPluginHost(actions: GeneralPluginHost.Actions(
            offline: { true }, track: { nil }, playback: { (.playing, 0) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in }))
        skinHost.setEnabled(skinnedPlugin, true)
        let skinView = skinHost.windows.skinView(pluginID: skinnedPlugin.id)
        assertTrue(skinView != nil && skinView?.window?.isVisible == false, "Started: the skinned window is made, hidden until asked")
        assertTrue(skinHost.showSkinWindow(skinnedPlugin) && skinView?.window?.isVisible == true, "Configure shows the skinned window")
        assertTrue(skinHost.windows.menuEntries.contains { $0.title == "Skinned Effect" && $0.windowID == PluginWindowManager.skinWindowID },
                   "It is listed with the plug-in's windows")
        assertEqual(skinView?.bounds.size, CGSize(width: 200, height: 100), "The window is the skin's size in skin points")
        skinView?.onChange?("bass", .int(80))
        assertEqual(skinHost.settings(for: skinnedPlugin)["bass"], .int(80), "A slider moved in the window changes the setting")
        assertTrue(spinRunLoop(until: {
            readJSONLines(skinLog).contains { ($0["settings"] as? [String: Any])?["bass"] as? Int == 80 }
        }, timeout: 3), "...and the plug-in hears it as settings")
        /// Red or not at a point of the window, drawn at 2x as on a Retina screen
        func isRed(_ point: CGPoint) -> Bool {
            guard let view = skinView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
            view.cacheDisplay(in: view.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / view.bounds.width
            guard let color = rep.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.usingColorSpace(.sRGB) else { return false }
            return color.redComponent - color.greenComponent > 0.4 // red sprite (shifted by colour spaces) vs grey background
        }
        assertTrue(spinRunLoop(until: {
            readJSONLines(skinLog).contains { $0["event"] as? String == "error" && $0["req"] as? String == "t1" && $0["code"] as? String == "not_found" }
        }, timeout: 3), "skin_text for a text the skin hasn't: not_found")
        assertTrue(isRed(CGPoint(x: 160, y: 20)) && !isRed(CGPoint(x: 100, y: 50)), "Power on draws its sprite over the background")
        assertTrue(isRed(CGPoint(x: 15, y: 30)) && !isRed(CGPoint(x: 15, y: 15)), "The bass thumb sits at 80 %, the track above it unlit")
        let elements = skinView?.accessibilityChildren() as? [NSAccessibilityElement] ?? []
        assertEqual(elements.count, 6, "Each control is there for VoiceOver")
        if elements.count == 6 {
            assertEqual(elements[5].accessibilityValue() as? String, "23 MIN", "The plug-in's skin_text shows in its text control")
            assertEqual(elements[0].accessibilityValue() as? Int, 80, "The slider's value as VoiceOver reads it")
            _ = elements[1].accessibilityPerformIncrement()
            assertEqual(skinHost.settings(for: skinnedPlugin)["width"], .int(1), "Increment steps a slider")
            _ = elements[2].accessibilityPerformPress()
            assertEqual(skinHost.settings(for: skinnedPlugin)["power"], .bool(false), "Pressing a toggle flips its setting")
            assertTrue(!isRed(CGPoint(x: 160, y: 20)), "Power off: the background shows")
            _ = elements[3].accessibilityPerformPress()
            assertEqual(skinHost.settings(for: skinnedPlugin)["output"], .string("Headphones"), "Pressing a choice picks its value")
            _ = elements[4].accessibilityPerformPress()
            assertTrue(skinView?.window?.isVisible == false, "Close hides the window")
        }
        let owner = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        owner.level = .floating
        assertTrue(skinHost.showSkinWindow(skinnedPlugin, above: owner) && skinView?.window?.level == .floating,
                   "Shown from Preferences: above it, not hidden under it")
        skinHost.windows.resetLevels()
        assertEqual(skinView?.window?.level, .normal, "Preferences closed: back at the player's level")
        skinHost.setEnabled(skinnedPlugin, false)
        assertTrue(skinHost.windows.skinView(pluginID: skinnedPlugin.id) == nil, "Turned off: its window goes")
        assertTrue(!skinHost.showSkinWindow(skinnedPlugin) && skinHost.windows.skinView(pluginID: skinnedPlugin.id) == nil,
                   "Off: no window to show (its controls would change nothing)")
        try writeSkin([["type": "toggle", "setting": "bass", "rect": [0, 0, 10, 10], "on": [0, 0]]])
        skinHost.setEnabled(skinnedPlugin, true)
        assertTrue(!skinHost.showSkinWindow(skinnedPlugin), "A refused skin: no window, the settings dialog does it all")
        skinHost.setEnabled(skinnedPlugin, false)

        // track.gain: MacAmp asks only plug-ins that require it, waits for their answers and applies what they say
        let gainLog = root.appendingPathComponent("gain-events.log")
        let gainScript = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(gainLog.path)'
          case "$line" in
            *'"event":"prepare"'*) printf '%s\\n' '{"cmd":"gain","url":"/music/a.mp3","db":-6}' ;;
            *'"event":"settings"'*)
              printf '%s\\n' '{"cmd":"gain","url":"/music/a.mp3","db":-3}'
              printf '%s\\n' '{"cmd":"gain","url":"/music/never-asked.mp3","db":-3,"req":"g1"}'
              printf '%s\\n' '{"cmd":"gain","url":"/music/a.mp3","db":99,"req":"g2"}'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """
        let gainBundle = try makeBundle(name: "Gain", script: gainScript, api: 1, requires: ["track.gain"])
        guard let gainPlugin = PluginManager.readGeneral(gainBundle) else { assertTrue(false, "Gain bundle read"); return }
        assertEqual(awaitValue { await errHost.prepare(URL(fileURLWithPath: "/music/a.mp3")) }, 0,
                    "No plug-in requires track.gain: the file plays as recorded")
        errHost.setEnabled(gainPlugin, true)
        // Timed from a running script: a shell still starting up under load would answer late
        _ = spinRunLoop(until: { readJSONLines(gainLog).contains { $0["event"] as? String == "hello" } }, timeout: 2)
        var started = Date()
        assertEqual(awaitValue { await errHost.prepare(URL(fileURLWithPath: "/music/a.mp3")) }, -6, "The plug-in's answer is the file's level")
        assertTrue(Date().timeIntervalSince(started) < GeneralPluginHost.Constants.prepareTimeout, "MacAmp stops waiting once all have answered")
        started = Date()
        assertEqual(awaitValue { await errHost.prepare(URL(fileURLWithPath: "/music/b.mp3")) }, 0, "No answer for this file: as recorded")
        assertTrue(Date().timeIntervalSince(started) >= GeneralPluginHost.Constants.prepareTimeout, "A missing answer waits only the timeout")
        errHost.offlineChanged()
        assertTrue(spinRunLoop(until: { gainUpdates.contains("/music/a.mp3 -3.0") }, timeout: 2), "An unasked gain updates the file's level")
        assertTrue(spinRunLoop(until: {
            let errs = readJSONLines(gainLog).filter { $0["event"] as? String == "error" }
            return errs.contains { $0["req"] as? String == "g1" && $0["code"] as? String == "not_found" }
                && errs.contains { $0["req"] as? String == "g2" && $0["code"] as? String == "invalid" }
        }, timeout: 2), "gain for a file never asked about returns not_found; out of range returns invalid")
        assertTrue(!readJSONLines(errLog).contains { $0["event"] as? String == "prepare" }, "Plug-ins without track.gain get no prepare")
        errHost.setEnabled(gainPlugin, false)
        assertTrue(gainUpdates.last == "/music/b.mp3 0.0" && gainUpdates.contains("/music/a.mp3 0.0"),
                   "A stopped plug-in no longer counts: its files go back to as recorded (\(gainUpdates))")
        _ = spinRunLoop(until: { errHost.processID(for: gainPlugin.id) == nil }, timeout: 2)
        // Enabled again while a file plays: MacAmp asks about that file at once, no restart of the track needed
        var playingUpdates: [String] = []
        let playing = URL(fileURLWithPath: "/music/a.mp3")
        let playingHost = GeneralPluginHost(actions: .init(
            offline: { true },
            track: { .init(url: playing, title: "A", artist: "", album: nil, duration: 60, index: 1, stream: false, file: playing) },
            playback: { (.playing, 5) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in },
            gainChanged: { playingUpdates.append("\($0) \($1)") },
            nextFile: { URL(fileURLWithPath: "/music/next.mp3") }))
        playingHost.setEnabled(gainPlugin, true)
        assertTrue(spinRunLoop(until: { playingUpdates == ["/music/a.mp3 -6.0"] }, timeout: 2),
                   "A plug-in enabled during playback sets the playing file's level (\(playingUpdates))")
        // A new track: the next one is asked about at once, without waiting, so a slow plug-in gets the whole track
        playingHost.trackChanged()
        assertTrue(spinRunLoop(until: {
            readJSONLines(gainLog).contains { $0["event"] as? String == "prepare" && $0["url"] as? String == "/music/next.mp3" }
        }, timeout: 2), "The track expected next gets an early prepare")
        playingHost.setEnabled(gainPlugin, false)
        _ = spinRunLoop(until: { playingHost.processID(for: gainPlugin.id) == nil }, timeout: 2)

        // playlist.read: the whole playlist, only to plug-ins that require it, at start, on get and once a burst settles
        let listLog = root.appendingPathComponent("playlist-events.log")
        let listBundle = try makeBundle(name: "Playlist", script: """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(listLog.path)'
          case "$line" in
            *'"event":"playlist"'*) [ -e '\(listLog.path).asked' ] || { : > '\(listLog.path).asked'; printf '%s\\n' '{"cmd":"get"}'; } ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """, api: 1, requires: ["playlist.read"])
        guard let listPlugin = PluginManager.readGeneral(listBundle) else { assertTrue(false, "Playlist bundle read"); return }
        var entries = [playing, URL(string: "http://radio.example/stream")!]
        let listHost = GeneralPluginHost(actions: .init(
            offline: { true }, track: { nil }, playback: { (.stopped, 0) }, volume: { 50 },
            play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in },
            playlist: {
                entries.enumerated().map { .init(url: $1, title: "T\($0)", artist: "", album: nil, duration: 60, index: $0 + 1,
                                                 stream: !$1.isFileURL, file: $1.isFileURL ? $1 : nil) }
            }))
        func playlists() -> [[[String: Any]]] {
            readJSONLines(listLog).filter { $0["event"] as? String == "playlist" }.compactMap { $0["tracks"] as? [[String: Any]] }
        }
        listHost.setEnabled(listPlugin, true)
        assertTrue(spinRunLoop(until: { playlists().count == 2 }, timeout: 2), "The playlist comes at start and again on get")
        let first = playlists().first ?? []
        assertEqual(first.map { $0["url"] as? String }, ["/music/a.mp3", "http://radio.example/stream"], "Entries in playlist order")
        assertEqual(first.map { $0["index"] as? Int }, [1, 2], "Indexes count from 1, as in track")
        assertEqual(first.map { $0["stream"] as? Bool }, [false, true], "Streams are marked")
        assertEqual(first.first?["file"] as? String, "/music/a.mp3", "A local entry has its file")
        entries.append(URL(fileURLWithPath: "/music/c.mp3"))
        (0..<5).forEach { _ in listHost.playlistChanged() } // tags read one by one
        assertTrue(spinRunLoop(until: { playlists().count == 3 }, timeout: 2), "A changed playlist is sent")
        _ = spinRunLoop(until: { false }, timeout: GeneralPluginHost.Constants.playlistDelay * 2)
        assertEqual(playlists().count, 3, "A burst of changes goes out as one event")
        assertEqual(playlists().last?.count, 3, "The event has the playlist as it is now")
        assertTrue(!readJSONLines(gainLog).contains { $0["event"] as? String == "playlist" }, "Plug-ins without playlist.read get no playlist")
        listHost.setEnabled(listPlugin, false)
        _ = spinRunLoop(until: { listHost.processID(for: listPlugin.id) == nil }, timeout: 2)

        // player.options and play by number: shuffle, repeat, balance, the playing format in track
        let optionsLog = root.appendingPathComponent("options-events.log")
        let optionsBundle = try makeBundle(name: "Options", script: """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(optionsLog.path)'
          case "$line" in
            *'"event":"hello"'*)
              printf '%s\\n' '{"cmd":"play","index":2}' '{"cmd":"play","index":0,"req":"zero"}' '{"cmd":"play","index":9,"req":"nine"}' \\
                '{"cmd":"options","shuffle":true}' '{"cmd":"options","req":"empty"}' '{"cmd":"options","repeat":"yes","req":"str"}' \\
                '{"cmd":"balance","value":-30.4}' '{"cmd":"balance","value":101,"req":"far"}' \\
                '{"cmd":"eq","on":false,"auto":true}' '{"cmd":"eq","preset":"Rock"}' '{"cmd":"eq","preset":"Nope","req":"nopreset"}' \\
                '{"cmd":"eq","req":"eqempty"}' '{"cmd":"eq","on":"no","req":"eqstr"}' '{"cmd":"play"}' ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """, api: 1, requires: ["player.options", "player.eq"])
        guard let optionsPlugin = PluginManager.readGeneral(optionsBundle) else { assertTrue(false, "Options bundle read"); return }
        var calls: [String] = []
        var shuffle = false, balance = 10, eqOn = true, eqAuto = false, eqPreset: String? = "Rock"
        let optionsHost = GeneralPluginHost(actions: .init(
            offline: { true },
            track: { .init(url: playing, title: "A", artist: "", album: nil, duration: 60, index: 1, stream: false, file: playing) },
            playback: { (.playing, 5) }, volume: { 50 },
            play: { calls.append("play") }, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
            stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in },
            player: .init(playIndex: { calls.append("play \($0)"); return $0 <= 3 },
                          format: { $0 == playing ? (320, 44100, 2) : nil },
                          options: { (shuffle, false) },
                          setShuffle: { shuffle = $0; calls.append("shuffle \($0)") },
                          setRepeat: { calls.append("repeat \($0)") },
                          balance: { balance },
                          setBalance: { balance = $0; calls.append("balance \($0)") },
                          eq: { (eqOn, eqAuto, ["Classical", "Rock"], eqPreset, EQPreset(name: "", preampDb: 1.04, bandsDb: Array(repeating: -2.96, count: 10))) },
                          setEq: { eqOn = $0; calls.append("eq \($0)") },
                          setAuto: { eqAuto = $0; calls.append("auto \($0)") },
                          applyPreset: { calls.append("preset \($0)"); return $0 == "Rock" })))
        optionsHost.setEnabled(optionsPlugin, true)
        func optionErrors() -> [String] {
            readJSONLines(optionsLog).filter { $0["event"] as? String == "error" }.compactMap { "\($0["req"] ?? "")=\($0["code"] ?? "")" }
        }
        assertTrue(spinRunLoop(until: { calls.count == 9 && optionErrors().count == 8 }, timeout: 2), "Player commands handled (\(calls))")
        assertEqual(calls, ["play 2", "play 9", "shuffle true", "balance -30", "eq false", "auto true", "preset Rock", "preset Nope", "play"],
                    "play by number, options, balance and eq reach the player")
        assertEqual(optionErrors().sorted(), ["empty=invalid", "eqempty=invalid", "eqstr=invalid", "far=invalid", "nine=not_found",
                                              "nopreset=not_found", "str=invalid", "zero=invalid"],
                    "Bad numbers, empty options or eq and a wrong type are refused; a missing entry or preset is not_found")
        let optionEvents = readJSONLines(optionsLog)
        let startTrack = optionEvents.first { $0["event"] as? String == "track" }
        assertTrue(startTrack?["bitrate"] as? Int == 320 && startTrack?["sampleRate"] as? Int == 44100 && startTrack?["channels"] as? Int == 2,
                   "track carries the playing format")
        assertTrue(optionEvents.contains { $0["event"] as? String == "options" && $0["shuffle"] as? Bool == false && $0["repeat"] as? Bool == false }
                   && optionEvents.contains { $0["event"] as? String == "balance" && $0["value"] as? Int == 10 }
                   && optionEvents.contains { $0["event"] as? String == "eq" && $0["on"] as? Bool == true && $0["auto"] as? Bool == false && $0["presets"] as? [String] == ["Classical", "Rock"] && $0["preset"] as? String == "Rock"
                                         && $0["preamp"] as? Double == 1.0 && ($0["bands"] as? [Double])?.first == -3.0 },
                   "options, balance and eq come at start")
        optionsHost.optionsChanged()
        optionsHost.balanceChanged()
        optionsHost.eqChanged()
        eqPreset = nil
        optionsHost.eqChanged()
        optionsHost.eqChanged() // the same values again: nothing new to send
        assertTrue(spinRunLoop(until: {
            let events = readJSONLines(optionsLog)
            return events.contains { $0["event"] as? String == "options" && $0["shuffle"] as? Bool == true }
                && events.contains { $0["event"] as? String == "balance" && $0["value"] as? Int == -30 }
                && events.contains { $0["event"] as? String == "eq" && $0["on"] as? Bool == false && $0["auto"] as? Bool == true && $0["preset"] == nil }
        }, timeout: 2), "Changes to options, balance and eq are sent")
        let eqEvents = readJSONLines(optionsLog).filter { $0["event"] as? String == "eq" }
        assertEqual(eqEvents.count, 3, "eq goes out at start and once per change, not again for the same values")
        optionsHost.setEnabled(optionsPlugin, false)
        _ = spinRunLoop(until: { optionsHost.processID(for: optionsPlugin.id) == nil }, timeout: 2)

        errHost.setEnabled(errPlugin, false)
        _ = spinRunLoop(until: { errHost.processID(for: errPlugin.id) == nil }, timeout: 2)
        assertEqual(cleared, [errPlugin.id], "Disabling a plug-in removes its notification")

        // 3. Limit error: 5th window AND > 2000 lines
        let limitLog = root.appendingPathComponent("limit-events.log")
        let limitScript = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(limitLog.path)'
          case "$line" in
            *'"event":"hello"'*)
              printf '%s\\n' '{"cmd":"window","id":"w1","title":"W1","height":150}'
              printf '%s\\n' '{"cmd":"window","id":"w2","title":"W2","height":150}'
              printf '%s\\n' '{"cmd":"window","id":"w3","title":"W3","height":150}'
              printf '%s\\n' '{"cmd":"window","id":"w4","title":"W4","height":150}'
              printf '%s\\n' '{"cmd":"window","id":"w5","title":"W5","height":150,"req":"lim1"}'
              python3 -c 'import json; print(json.dumps({"cmd":"window_lines","window":"w1","lines":["x"]*2005,"req":"lim2"}))'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """
        let limitBundle = try makeBundle(name: "Limits", script: limitScript, api: 1)
        if let limitPlugin = PluginManager.readGeneral(limitBundle) {
            errHost.setEnabled(limitPlugin, true)
            assertTrue(spinRunLoop(until: {
                let errs = readJSONLines(limitLog).filter { $0["event"] as? String == "error" }
                return errs.contains { $0["req"] as? String == "lim1" && $0["code"] as? String == "limit" }
                    && errs.contains { $0["req"] as? String == "lim2" && $0["code"] as? String == "limit" }
            }, timeout: 3), "Exceeding window and line limits returns limit")
            errHost.setEnabled(limitPlugin, false)
            _ = spinRunLoop(until: { errHost.processID(for: limitPlugin.id) == nil }, timeout: 2)
        }

        // 5. 100 garbage lines (non-JSON, arrays, huge integers, 1e308, deep nesting, empty, very long line)
        var survivedStatus = ""
        let fuzzScript = """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"event":"hello"'*)
              python3 -u -c '
        import sys, time
        garbage = [
            "not json at all",
            "[1,2,3]",
            "null",
            "42",
            "true",
            "",
            "   ",
            "{\\"cmd\\":\\"seek\\",\\"seconds\\":1e308}",
            "{\\"cmd\\":\\"window_select\\",\\"window\\":\\"x\\",\\"line\\":9223372036854775807}",
            "{\\"cmd\\":\\"window_select\\",\\"window\\":\\"x\\",\\"line\\":9223372036854775808}",
            "{\\"cmd\\":\\"status\\",\\"req\\":9223372036854775808,\\"text\\":\\"hi\\"}",
            "[" * 600 + "]" * 600,
            "{\\"a\\":" * 200 + "1" + "}" * 200,
            "{\\"cmd\\":\\"status\\",\\"text\\":\\"" + "x" * 100000 + "\\"}",
        ]
        for i in range(100):
            sys.stdout.write(garbage[i % len(garbage)] + "\\n")
        sys.stdout.flush()
        time.sleep(1.15)
        sys.stdout.write("{\\"cmd\\":\\"status\\",\\"text\\":\\"survived-fuzz\\"}\\n")
        sys.stdout.flush()
        '
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """
        let fuzzBundle = try makeBundle(name: "Fuzz", script: fuzzScript, api: 1)
        if let fuzzPlugin = PluginManager.readGeneral(fuzzBundle) {
            let fuzzHost = GeneralPluginHost(actions: .init(
                offline: { true }, track: { nil }, playback: { (.stopped, 0) }, volume: { 50 },
                play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
                stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { survivedStatus = $0 }))
            fuzzHost.setEnabled(fuzzPlugin, true)
            assertTrue(spinRunLoop(until: { survivedStatus == "survived-fuzz" }, timeout: 4),
                       "Host and plug-in survive 100 garbage lines and execute a valid command afterwards")
            fuzzHost.setEnabled(fuzzPlugin, false)
            _ = spinRunLoop(until: { fuzzHost.processID(for: fuzzPlugin.id) == nil }, timeout: 2)
        }
    }

    testGroup("Contract 4.5a: contract.json matches core and SDK.md") {
        let repo = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let contractURL = repo.appendingPathComponent("plugins/contract.json")
        let sdkURL = repo.appendingPathComponent("plugins/SDK.md")
        let readmeURL = repo.appendingPathComponent("plugins/README.md")

        let data = try Data(contentsOf: contractURL)
        let contract = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        assertTrue(contract != nil, "plugins/contract.json parses as a JSON object")
        guard let contract else { return }

        assertEqual(contract["contractVersion"] as? Int, 1, "contractVersion is 1")

        // 1. Supported API range
        let apiRange = contract["supportedGeneralAPI"] as? [String: Any]
        assertEqual(apiRange?["min"] as? Int, PluginManager.Constants.supportedGeneralAPI.lowerBound, "supportedGeneralAPI.min matches core")
        assertEqual(apiRange?["max"] as? Int, PluginManager.Constants.supportedGeneralAPI.upperBound, "supportedGeneralAPI.max matches core")

        // 2. Capabilities table (names, order, status, kinds)
        let capEntries = contract["capabilities"] as? [[String: Any]] ?? []
        assertEqual(capEntries.count, PluginCapability.all.count, "contract.json capability count matches PluginCapability.all")
        for (idx, expected) in PluginCapability.all.enumerated() where idx < capEntries.count {
            let entry = capEntries[idx]
            assertEqual(entry["name"] as? String, expected.name, "capability[\(idx)] name matches")
            assertEqual(entry["status"] as? String, expected.status.rawValue, "capability \(expected.name) status matches")
            let kinds = Set((entry["kinds"] as? [String] ?? []).compactMap(PluginKind.init(rawValue:)))
            assertEqual(kinds, expected.kinds, "capability \(expected.name) kinds match")
            assertTrue(entry["minAPI"] == nil, "capability \(expected.name) has no minAPI: one API")
        }

        // 3. Stable commands, reserved commands, stable events, windowContents, errorCodes
        let commands = contract["commands"] as? [String: [String: Any]] ?? [:]
        assertEqual(Set(commands.keys), Set(PluginCapability.stableCommands), "contract.json commands match PluginCapability.stableCommands")
        for (cmdName, cmdSpec) in commands {
            let cap = PluginCapability.capability(forCommand: cmdName)
            assertEqual(cmdSpec["capability"] as? String, cap?.name, "command \(cmdName) capability matches")
        }

        assertEqual(contract["reservedCommands"] as? [String], PluginCapability.reservedCommands, "reservedCommands matches core")

        let events = contract["events"] as? [String: [String: Any]] ?? [:]
        assertEqual(Set(events.keys), Set(PluginCapability.stableEvents), "contract.json events match PluginCapability.stableEvents")
        for (eventName, eventSpec) in events {
            let cap = PluginCapability.all.first { $0.events.contains(eventName) }
            assertEqual(eventSpec["capability"] as? String, cap?.name, "event \(eventName) capability matches")
        }

        let windowContents = contract["windowContents"] as? [String: [String]]
        assertEqual(Set(windowContents?["supported"] ?? []), PluginCapability.supportedWindowContents, "windowContents.supported matches core")
        assertEqual(Set(windowContents?["planned"] ?? []), PluginCapability.plannedWindowContents, "windowContents.planned matches core")

        assertEqual(contract["errorCodes"] as? [String], PluginErrorCode.allCases.map(\.rawValue), "errorCodes matches PluginErrorCode.allCases")

        // 4. Limits match core constants
        let limits = contract["limits"] as? [String: Any] ?? [:]
        assertEqual(limits["commandsPerSecond"] as? Int, GeneralPluginHost.Constants.commandLimit, "limit commandsPerSecond")
        assertEqual(limits["errorsPerSecond"] as? Int, GeneralPluginHost.Constants.errorLimit, "limit errorsPerSecond")
        assertEqual(limits["gainMaxDecibels"] as? Double, GeneralPluginHost.Constants.gainLimit, "limit gainMaxDecibels")
        assertEqual(limits["gainMinDecibels"] as? Double, -GeneralPluginHost.Constants.gainLimit, "limit gainMinDecibels")
        assertEqual(limits["gainBoostLimitDecibels"] as? Double, AppConstants.Audio.trackGainBoostLimit, "limit gainBoostLimitDecibels")
        assertEqual(limits["prepareTimeoutSeconds"] as? Double, GeneralPluginHost.Constants.prepareTimeout, "limit prepareTimeoutSeconds")
        assertEqual(limits["playlistDelaySeconds"] as? Double, GeneralPluginHost.Constants.playlistDelay, "limit playlistDelaySeconds")
        assertEqual(limits["commandWindowSeconds"] as? Int, Int(GeneralPluginHost.Constants.commandWindow), "limit commandWindowSeconds")
        assertEqual(limits["shutdownTimeoutSeconds"] as? Int, Int(GeneralPluginHost.Constants.shutdownTimeout), "limit shutdownTimeoutSeconds")
        assertEqual(limits["statusMaxLength"] as? Int, GeneralPluginHost.Constants.statusLimit, "limit statusMaxLength")
        assertEqual(limits["reqMaxLength"] as? Int, GeneralPluginHost.Constants.reqLimit, "limit reqMaxLength")
        assertEqual(limits["maxLineBytes"] as? Int, GeneralPluginHost.Constants.maxLineBytes, "limit maxLineBytes")
        assertEqual(limits["maxWindowsPerPlugin"] as? Int, PluginWindowManager.Constants.maxWindowsPerPlugin, "limit maxWindowsPerPlugin")
        assertEqual(limits["windowIDMaxLength"] as? Int, PluginWindowManager.Constants.maxIDLength, "limit windowIDMaxLength")
        assertEqual(limits["windowTitleMaxLength"] as? Int, PluginWindowManager.Constants.maxTitleLength, "limit windowTitleMaxLength")
        assertEqual(limits["windowMinHeight"] as? Int, Int(PluginWindowManager.Constants.minHeight), "limit windowMinHeight")
        assertEqual(limits["windowMaxHeight"] as? Int, Int(PluginWindowManager.Constants.maxHeight), "limit windowMaxHeight")
        assertEqual(limits["windowMaxLines"] as? Int, PluginWindowManager.Constants.maxLines, "limit windowMaxLines")
        assertEqual(limits["windowLineMaxLength"] as? Int, PluginWindowManager.Constants.maxLineLength, "limit windowLineMaxLength")
        assertEqual(limits["windowMaxControls"] as? Int, PluginControl.Constants.maxControls, "limit windowMaxControls")
        assertEqual(limits["controlIDMaxLength"] as? Int, PluginControl.Constants.maxIDLength, "limit controlIDMaxLength")
        assertEqual(limits["controlTextMaxLength"] as? Int, PluginControl.Constants.maxTextLength, "limit controlTextMaxLength")
        assertEqual(limits["fontSizeMin"] as? Int, AppState.fontSizeRange.lowerBound, "limit fontSizeMin")
        assertEqual(limits["fontSizeMax"] as? Int, AppState.fontSizeRange.upperBound, "limit fontSizeMax")
        assertEqual(limits["volumeMin"] as? Int, 0, "limit volumeMin")
        assertEqual(limits["volumeMax"] as? Int, 100, "limit volumeMax")
        assertEqual(limits["balanceMin"] as? Int, -100, "limit balanceMin")
        assertEqual(limits["balanceMax"] as? Int, 100, "limit balanceMax")
        assertEqual(limits["logMaxBytes"] as? Int, GeneralPluginLog.Constants.maxBytes, "limit logMaxBytes")

        // 5. Manifest keys & setting types match core
        let manifest = contract["manifest"] as? [String: Any] ?? [:]
        let common = manifest["common"] as? [String: Any] ?? [:]
        let expectedCommon: Set<String> = [
            PluginManager.Constants.bundleIdentifierKey,
            PluginManager.Constants.bundleVersionKey,
            PluginManager.kindKey,
            PluginManager.titleKey,
        ]
        assertEqual(Set(common.keys), expectedCommon, "manifest.common keys match core")

        let kindEnum = (common[PluginManager.kindKey] as? [String: Any])?["enum"] as? [String] ?? []
        assertEqual(Set(kindEnum), ["general", "dsp", "converter", "avs-presets", "milkdrop-presets", "skins"], "MacAmpPluginKind enum matches core")

        let kinds = manifest["kinds"] as? [String: [String: Any]] ?? [:]
        let generalKeys = Set((kinds[PluginManager.Constants.generalKind] ?? [:]).keys)
        let expectedGeneralKeys: Set<String> = [
            PluginManager.Constants.toolKey,
            PluginManager.Constants.apiKey,
            PluginManager.Constants.networkKey,
            PluginManager.Constants.requiresKey,
            PluginManager.Constants.settingsKey,
        ]
        assertEqual(generalKeys, expectedGeneralKeys, "manifest.kinds.general keys match core")
        assertEqual(Set((kinds[PluginManager.Constants.dspKind] ?? [:]).keys), expectedGeneralKeys, "manifest.kinds.dsp: the same keys as general")

        let converterKeys = Set((kinds[PluginManager.Constants.converterKind] ?? [:]).keys)
        let expectedConverterKeys: Set<String> = [
            "MacAmpPluginRenderer",
            "MacAmpPluginAudioExtensions",
            "MacAmpPluginVideoExtensions",
            "MacAmpPluginEncoders",
            "MacAmpPluginTrackExtensions",
        ]
        assertEqual(converterKeys, expectedConverterKeys, "manifest.kinds.converter keys match core")

        let settingTypes = contract["settingTypes"] as? [String: Any] ?? [:]
        assertEqual(Set(settingTypes.keys), Set(PluginManager.GeneralSetting.Kind.allCases.map(\.rawValue)), "settingTypes matches GeneralSetting.Kind")

        // 6. SDK.md documents every command, event, error code, stable capability, and reserved command
        let sdk = try String(contentsOf: sdkURL, encoding: .utf8)
        let readme = try String(contentsOf: readmeURL, encoding: .utf8)
        for cmd in commands.keys.sorted() {
            assertTrue(sdk.contains("`\(cmd)`"), "SDK.md documents command `\(cmd)`")
        }
        for event in events.keys.sorted() {
            assertTrue(sdk.contains("`\(event)`"), "SDK.md documents event `\(event)`")
        }
        for code in PluginErrorCode.allCases.map(\.rawValue) {
            assertTrue(sdk.contains("`\(code)`"), "SDK.md documents error code `\(code)`")
        }
        for cap in PluginCapability.all {
            assertTrue(sdk.contains("`\(cap.name)`"), "SDK.md mentions capability `\(cap.name)`")
        }
        for reserved in PluginCapability.reservedCommands {
            assertTrue(sdk.contains("`\(reserved)`"), "SDK.md mentions reserved command `\(reserved)`")
        }
        let forbiddenRefs = ["MacAmp/Core", "MacAmp/UI", "MacAmp/Audio", "MacAmp/Skin", "MacAmp/Playlist", "MacAmp/State", "MacAmp/Windowing", "scripts/"]
        assertTrue(forbiddenRefs.allSatisfy { !sdk.contains($0) }, "SDK.md has no references to core source or scripts/")
        assertTrue(forbiddenRefs.allSatisfy { !readme.contains($0) }, "README.md has no references to core source or scripts/")
    }

    testGroup("General Purpose log 4.5c: stderr, error, rotation and Show Log") {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/general-log-\(UUID().uuidString)", isDirectory: true)
        let logRoot = root.appendingPathComponent("Logs", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        assertEqual(GeneralPluginLog.sanitizedFileName(for: "com.test/bad:id"), "com.test_bad_id.log", "log filename strips / and :")
        assertEqual(GeneralPluginLog.sanitizedFileName(for: ".."), "plugin.log", "log filename rejects ..")

        let testLog = GeneralPluginLog(root: logRoot, maxBytes: 256)
        let pluginID = "test.log-plugin"
        assertTrue(!testLog.hasLog(for: pluginID), "hasLog is false before any log exists (Show Log disabled)")

        // Run a real plug-in process that emits stderr and an invalid command
        let bundle = root.appendingPathComponent("Logger.macampplugin")
        let macos = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": pluginID,
            "MacAmpPluginKind": "general",
            "MacAmpPluginTitle": "Logger",
            "MacAmpPluginTool": "tool",
            "MacAmpPluginAPI": 1,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let script = """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"event":"hello"'*)
              echo "diagnostic stderr line" >&2
              printf '%s\\n' '{"cmd":"volume","value":999,"req":"badvol"}'
              ;;
            *'"event":"quit"'*) exit 0 ;;
          esac
        done
        """
        let toolURL = macos.appendingPathComponent("tool")
        try script.write(to: toolURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolURL.path)

        let plugin = PluginManager.readGeneral(bundle)
        assertTrue(plugin != nil, "Logger plug-in parses")
        if let plugin {
            let host = GeneralPluginHost(actions: .init(
                offline: { true }, track: { nil }, playback: { (.stopped, 0) }, volume: { 50 },
                play: {}, pause: {}, stop: {}, next: {}, previous: {}, seek: { _ in }, fadeout: {},
                stopAfterCurrent: { _ in }, setVolume: { _ in }, enqueue: { _ in }, status: { _ in }),
                log: testLog)
            host.setEnabled(plugin, true)
            assertTrue(spinRunLoop(until: {
                testLog.flush()
                guard let content = try? String(contentsOf: testLog.fileURL(for: pluginID), encoding: .utf8) else { return false }
                return content.contains("stderr: diagnostic stderr line") && content.contains("error [invalid]")
            }, timeout: 3), "stderr and error refusal lines are written to plug-in log")
            assertTrue(testLog.hasLog(for: pluginID), "hasLog becomes true after log exists (Show Log enabled)")

            host.setEnabled(plugin, false)
            _ = spinRunLoop(until: { host.processID(for: pluginID) == nil }, timeout: 2)
            testLog.flush()
        }

        // Overflow rotates current .log to .log.1
        let rotID = "test.rotate"
        let rotLog = GeneralPluginLog(root: logRoot, maxBytes: 180)
        for i in 0..<6 {
            rotLog.append("entry-\(i)-" + String(repeating: "a", count: 40), for: rotID)
        }
        rotLog.flush()
        assertTrue(FileManager.default.fileExists(atPath: rotLog.fileURL(for: rotID).path), "active .log exists after rotation")
        assertTrue(FileManager.default.fileExists(atPath: rotLog.rotatedFileURL(for: rotID).path), "rotated .log.1 exists after overflow")
        let activeText = (try? String(contentsOf: rotLog.fileURL(for: rotID), encoding: .utf8)) ?? ""
        let rotatedText = (try? String(contentsOf: rotLog.rotatedFileURL(for: rotID), encoding: .utf8)) ?? ""
        assertTrue(activeText.contains("entry-5-"), "latest entry is in active .log")
        assertTrue(!rotatedText.isEmpty, "rotated .log.1 contains older entries")
    }

    testGroup("Developer kit 4.5d: plugin-check on template, examples, and bad plug-ins") {
        let repo = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let checker = repo.appendingPathComponent("plugins/tools/plugin-check")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macamp-tests/plugin-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func runProcess(_ executable: String, args: [String], env: [String: String]? = nil) -> (status: Int32, output: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            if let env {
                var merged = ProcessInfo.processInfo.environment
                for (k, v) in env { merged[k] = v }
                p.environment = merged
            }
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
            } catch {
                return (-1, "\(error)")
            }
        }

        func ensureBuilt(bundle: URL, source: URL, buildScript: URL) {
            let fm = FileManager.default
            let needsBuild: Bool
            if !fm.fileExists(atPath: bundle.path) {
                needsBuild = true
            } else if let bDate = (try? fm.attributesOfItem(atPath: bundle.path)[.modificationDate]) as? Date,
                      let sDate = (try? fm.attributesOfItem(atPath: source.path)[.modificationDate]) as? Date {
                needsBuild = sDate > bDate
            } else {
                needsBuild = false
            }
            if needsBuild {
                let res = runProcess("/bin/bash", args: [buildScript.path])
                assertEqual(res.status, 0, "Build script \(buildScript.lastPathComponent) succeeds: \(res.output)")
            }
        }

        let templateBundle = repo.appendingPathComponent("plugins/template/build/My Plugin.macampplugin")
        let sleepBundle = repo.appendingPathComponent("build/plugins/MacAmp Sleep Timer.macampplugin")
        let lyricsBundle = repo.appendingPathComponent("build/plugins/MacAmp Lyrics.macampplugin")
        let notifyBundle = repo.appendingPathComponent("build/plugins/MacAmp Notifications.macampplugin")
        let replayGainBundle = repo.appendingPathComponent("build/plugins/MacAmp ReplayGain.macampplugin")
        let remoteBundle = repo.appendingPathComponent("build/plugins/MacAmp Remote.macampplugin")

        ensureBuilt(bundle: templateBundle,
                    source: repo.appendingPathComponent("plugins/template/my_plugin.swift"),
                    buildScript: repo.appendingPathComponent("plugins/template/build.sh"))
        ensureBuilt(bundle: sleepBundle,
                    source: repo.appendingPathComponent("plugins/gen_sleep/gen_sleep.swift"),
                    buildScript: repo.appendingPathComponent("plugins/gen_sleep/build.sh"))
        ensureBuilt(bundle: lyricsBundle,
                    source: repo.appendingPathComponent("plugins/gen_lyrics/gen_lyrics.swift"),
                    buildScript: repo.appendingPathComponent("plugins/gen_lyrics/build.sh"))
        ensureBuilt(bundle: notifyBundle,
                    source: repo.appendingPathComponent("plugins/gen_notify/gen_notify.swift"),
                    buildScript: repo.appendingPathComponent("plugins/gen_notify/build.sh"))
        ensureBuilt(bundle: replayGainBundle,
                    source: repo.appendingPathComponent("plugins/gen_replaygain/gen_replaygain.swift"),
                    buildScript: repo.appendingPathComponent("plugins/gen_replaygain/build.sh"))
        ensureBuilt(bundle: remoteBundle,
                    source: repo.appendingPathComponent("plugins/gen_remote/gen_remote.swift"),
                    buildScript: repo.appendingPathComponent("plugins/gen_remote/build.sh"))

        // 1. Valid bundles (template + Sleep Timer + Lyrics + Notifications + ReplayGain) pass plugin-check in parallel
        let validJobs: [(String, [String], [String: String]?)] = [
            ("template", [templateBundle.path], nil),
            ("gen_sleep", [
                sleepBundle.path,
                "--script", repo.appendingPathComponent("plugins/gen_sleep/check-timer.jsonl").path,
                "--script", repo.appendingPathComponent("plugins/gen_sleep/check-end.jsonl").path,
            ], ["GEN_SLEEP_SECONDS_PER_MINUTE": "1"]),
            ("gen_lyrics", [
                lyricsBundle.path,
                "--script", repo.appendingPathComponent("plugins/gen_lyrics/check.jsonl").path,
                "--fixtures", repo.appendingPathComponent("plugins/gen_lyrics/fixtures").path,
            ], nil),
            ("gen_notify", [
                notifyBundle.path,
                "--script", repo.appendingPathComponent("plugins/gen_notify/check.jsonl").path,
            ], nil),
            ("gen_replaygain", [
                replayGainBundle.path,
                "--script", repo.appendingPathComponent("plugins/gen_replaygain/check.jsonl").path,
                "--fixtures", repo.appendingPathComponent("scripts/fixtures").path,
            ], nil),
            ("gen_remote", [
                remoteBundle.path,
                "--script", repo.appendingPathComponent("plugins/gen_remote/check.jsonl").path,
                "--script", repo.appendingPathComponent("plugins/gen_remote/check-newcode.jsonl").path,
            ], nil),
        ]
        var validResults: [String: (status: Int32, output: String)] = [:]
        let lock = NSLock()
        let group = DispatchGroup()
        for (label, args, env) in validJobs {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let res = runProcess(checker.path, args: args, env: env)
                lock.lock(); validResults[label] = res; lock.unlock()
                group.leave()
            }
        }
        group.wait()
        for (label, _, _) in validJobs {
            let res = validResults[label]!
            assertEqual(res.status, 0, "plugin-check passes on \(label): \(res.output)")
            assertTrue(res.output.contains("0 FAIL"), "plugin-check reports 0 FAIL on \(label)")
        }

        // The Remote plug-in end to end: its page, stream and commands over HTTP on a free port
        let remote = Process()
        remote.executableURL = remoteBundle.appendingPathComponent("Contents/MacOS/gen_remote")
        let remoteIn = Pipe(), remoteOut = Pipe()
        remote.standardInput = remoteIn
        remote.standardOutput = remoteOut
        remote.standardError = FileHandle.nullDevice
        let remoteLines = NSMutableString()
        remoteOut.fileHandleForReading.readabilityHandler = { handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            DispatchQueue.main.async { remoteLines.append(text) }
        }
        func toRemote(_ event: [String: Any]) {
            var data = try! JSONSerialization.data(withJSONObject: event)
            data.append(0x0a)
            remoteIn.fileHandleForWriting.write(data)
        }
        let port = Int.random(in: 30_000...60_000)
        let base = "http://127.0.0.1:\(port)"
        func curl(_ args: [String]) -> String { runProcess("/usr/bin/curl", args: ["-s", "-m", "2"] + args).output }
        func settings(_ access: String, codeMode: String = "Keep the same") -> [String: Any] {
            ["port": port, "access": access, "codeMode": codeMode, "code": "testcode"]
        }
        try remote.run()
        toRemote(["event": "hello", "api": 1, "version": "test", "offline": true, "settings": settings("Control"), "supports": []])
        toRemote(["event": "track", "url": "/private/song.mp3", "file": "/private/song.mp3", "title": "Song", "artist": "Band",
                  "duration": 200, "index": 1, "stream": false, "bitrate": 192, "sampleRate": 44100, "channels": 2])
        toRemote(["event": "playlist", "tracks": [["url": "/private/song.mp3", "title": "Song", "artist": "Band", "duration": 200,
                                                   "index": 1, "stream": false]]])
        assertTrue(spinRunLoop(until: { curl(["-o", "/dev/null", "-w", "%{http_code}", base + "/"]) == "403" }, timeout: 3),
                   "Remote: no code, no page")
        let page = curl(["-D", "-", base + "/?code=testcode"])
        assertTrue(page.hasPrefix("HTTP/1.1 200") && page.contains("Set-Cookie: macamp_remote=testcode;") && page.contains("SameSite=Strict")
                   && page.contains("script-src 'sha256-") && page.contains("<title>MacAmp Remote</title>"),
                   "Remote: the link with the code serves the page, sets the cookie and a strict CSP")
        let cookie = ["-b", "macamp_remote=testcode"]
        let events = curl(cookie + ["-m", "1", base + "/events"])
        assertTrue(events.contains(#""event":"remote""#) && events.contains(#""event":"track""#) && events.contains(#""event":"playlist""#)
                   && events.contains(#""bitrate":192"#) && !events.contains("/private"),
                   "Remote: the stream starts with a snapshot, without file paths")
        let json = ["-H", "Content-Type: application/json"]
        assertEqual(curl(cookie + json + ["-o", "/dev/null", "-w", "%{http_code}", "-d", #"{"cmd":"next","req":"x"}"#, base + "/command"]), "204",
                    "Remote: a command is accepted")
        assertTrue(spinRunLoop(until: { remoteLines.contains(#"{"cmd":"next"}"#) }, timeout: 2), "Remote: the command reaches MacAmp, extra fields dropped")
        assertEqual(curl(cookie + json + ["-o", "/dev/null", "-w", "%{http_code}", "-d", #"{"cmd":"enqueue","url":"file:///etc/hosts"}"#, base + "/command"]),
                    "400", "Remote: commands outside the list are refused")
        assertEqual(curl(cookie + ["-o", "/dev/null", "-w", "%{http_code}", "-d", "cmd=next", base + "/command"]), "415",
                    "Remote: a form post (what another site could send) is refused")
        toRemote(["event": "settings", "offline": true, "settings": settings("View only")])
        assertTrue(spinRunLoop(until: {
            curl(cookie + json + ["-o", "/dev/null", "-w", "%{http_code}", "-d", #"{"cmd":"next"}"#, base + "/command"]) == "403"
        }, timeout: 2), "Remote: View only refuses commands")
        toRemote(["event": "settings", "offline": true, "settings": settings("Control", codeMode: "No code")])
        assertTrue(spinRunLoop(until: { curl(["-o", "/dev/null", "-w", "%{http_code}", base + "/"]) == "200" }, timeout: 2),
                   "Remote: with No code the page opens without one")
        toRemote(["event": "quit"])
        assertTrue(spinRunLoop(until: { !remote.isRunning }, timeout: 2), "Remote: exits on quit")
        remoteOut.fileHandleForReading.readabilityHandler = nil

        // The ReplayGain plug-in reads the tags MacAmp no longer knows about (self-check: track and album gain)
        let gainTool = replayGainBundle.appendingPathComponent("Contents/MacOS/gen_replaygain").path
        for (file, expected) in [("replaygain.mp3", "-7.25 -6.1"), ("replaygain.flac", "-3.0 -3.0"),
                                 ("replaygain.m4a", "-4.5 -4.5"), ("tone.mp3", "0.0 0.0")] {
            let result = runProcess(gainTool, args: ["--gain", repo.appendingPathComponent("scripts/fixtures/\(file)").path], env: nil)
            assertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), expected, "gen_replaygain reads \(file)")
        }
        // Files without tags are measured (EBU R128): the meter reads Tech 3341's -23 LUFS sine, and a real file
        let meter = runProcess(gainTool, args: ["--selftest"], env: nil)
        assertEqual(meter.status, 0, "gen_replaygain measures the EBU Tech 3341 sine at -23 LUFS: \(meter.output)")
        let tone = runProcess(gainTool, args: ["--measure", repo.appendingPathComponent("scripts/fixtures/tone.mp3").path], env: nil)
        assertTrue(Double(tone.output.split(separator: " ").first ?? "") != nil, "gen_replaygain measures tone.mp3: \(tone.output)")

        // 2. Intentionally bad bundles must FAIL plugin-check for the exact expected reason
        func makeBadBundle(name: String, info: [String: Any], script: String, sign: Bool = true) throws -> URL {
            let bundle = root.appendingPathComponent("\(name).macampplugin")
            let macos = bundle.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            let tool = macos.appendingPathComponent("tool")
            try script.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            if sign {
                _ = runProcess("/usr/bin/codesign", args: ["--force", "--deep", "--sign", "-", bundle.path])
            }
            return bundle
        }

        let baseInfo: [String: Any] = [
            "CFBundleIdentifier": "com.macamp.tests.bad",
            "MacAmpPluginKind": "general",
            "MacAmpPluginTitle": "Bad Plug-in",
            "MacAmpPluginTool": "tool",
            "MacAmpPluginAPI": 1,
            "MacAmpPluginNetwork": false,
        ]
        let badPlistInfo: [String: Any] = [
            "MacAmpPluginKind": "general",
            "MacAmpPluginTool": "../escape",
            "MacAmpPluginAPI": true,
        ]
        let badCases: [(String, URL, String)] = [
            ("non-json", try makeBadBundle(name: "BadNonJSON", info: baseInfo, script: """
                #!/bin/sh
                while IFS= read -r line; do
                  case "$line" in
                    *'"event":"hello"'*) echo "hello plain text not json" ;;
                    *'"event":"quit"'*) exit 0 ;;
                  esac
                done
                """), "non-JSON stdout line"),
            ("ignores-quit", try makeBadBundle(name: "BadIgnoreQuit", info: baseInfo, script: """
                #!/bin/sh
                while IFS= read -r line; do
                  :
                done
                sleep 5
                """), "did not exit within"),
            ("invalid-plist", try makeBadBundle(name: "BadPlist", info: badPlistInfo, script: "#!/bin/sh\nexit 0\n", sign: false),
             "MacAmpPluginTool must be a non-empty filename"),
            ("line-flood", try makeBadBundle(name: "BadFlood", info: baseInfo, script: """
                #!/bin/sh
                while IFS= read -r line; do
                  case "$line" in
                    *'"event":"hello"'*)
                      i=0
                      while [ "$i" -lt 30 ]; do
                        printf '{"cmd":"status","text":"flood %d"}\\n' "$i"
                        i=$((i + 1))
                      done
                      ;;
                    *'"event":"quit"'*) exit 0 ;;
                  esac
                done
                """), "stdout rate exceeded"),
            ("unknown-cmd", try makeBadBundle(name: "BadUnknownCmd", info: baseInfo, script: """
                #!/bin/sh
                while IFS= read -r line; do
                  case "$line" in
                    *'"event":"hello"'*) printf '{"cmd":"teleport","x":1}\\n' ;;
                    *'"event":"quit"'*) exit 0 ;;
                  esac
                done
                """), "unknown command 'teleport'"),
            ("busy-cpu", try makeBadBundle(name: "BadBusyCPU", info: baseInfo, script: """
                #!/usr/bin/env python3
                import select, sys
                while True:
                    # Busy spin polling stdin without sleeping
                    r, _, _ = select.select([sys.stdin], [], [], 0)
                    if r:
                        line = sys.stdin.readline()
                        if not line or '"quit"' in line:
                            sys.exit(0)
                """), "idle CPU too high"),
        ]

        var badResults: [String: (status: Int32, output: String)] = [:]
        for (label, bundle, _) in badCases {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let res = runProcess(checker.path, args: [bundle.path])
                lock.lock(); badResults[label] = res; lock.unlock()
                group.leave()
            }
        }
        group.wait()
        for (label, _, expectedSubstring) in badCases {
            let res = badResults[label]!
            assertTrue(res.status != 0, "plugin-check exits non-zero for bad plug-in '\(label)'")
            assertTrue(res.output.contains("[FAIL]") && res.output.contains(expectedSubstring),
                       "plugin-check reports '\(expectedSubstring)' for '\(label)'; got: \(res.output)")
        }
    }
}

/// A quiet 440 Hz stereo WAV for the encoders
func writeTestTone(to url: URL, seconds: Double) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100,
                                                           AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16])
    let frames = AVAudioFrameCount(44100 * seconds)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for ch in 0..<2 { for i in 0..<Int(frames) { buffer.floatChannelData![ch][i] = 0.2 * sin(Float(i) * 2 * .pi * 440 / 44100) } }
    try file.write(from: buffer)
}
