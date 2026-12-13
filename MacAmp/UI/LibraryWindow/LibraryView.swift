import SwiftUI
import AppKit

/// The page the Library shows; other windows open it on a page (Video's "TV" button, the Minibrowser's radio link)
@MainActor
final class LibraryNavigation: ObservableObject {
    static let shared = LibraryNavigation()
    @Published var node: LibraryNode = .localMedia
}

/// Nodes of the library tree (docs/UI-screens/library*.png)
enum LibraryNode: Hashable {
    case localMedia
    case view(UUID)
    case playlists
    case playlist(UUID)
    case devices
    case cd(URL)
    case internetRadio
    case subsonic
    case mediaServers
    case mediaServer(String)
}

/// Winamp 2.95 Media Library content (inside the GEN frame): tree on the left with the "Library" button,
/// the selected node's page on the right.
struct MediaLibraryView: View {
    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    @ObservedObject var library = MediaLibrary.shared
    @ObservedObject private var navigation = LibraryNavigation.shared
    @ObservedObject private var subsonic = SubsonicLibrary.shared
    @ObservedObject private var upnp = UPnPLibrary.shared
    private var node: LibraryNode {
        get { navigation.node }
        nonmutating set { navigation.node = newValue }
    }
    @State private var discs: [URL] = PlayerCoordinator.mountedAudioCDs()
    @State private var treeWidth = CGFloat(PersistenceManager.shared.state.libraryTreeWidth)

    var body: some View {
        let theme = GenexTheme.current
        HStack(spacing: 0) {
            VStack(spacing: 3) {
                tree(theme)
                GenexButton("Library") { LibraryActions.showLibraryMenu() }
                    .frame(maxWidth: .infinity)
            }
            .frame(width: treeWidth)
            PaneDivider(vertical: true) { delta in
                treeWidth = min(400, max(80, treeWidth + delta))
            } onEnd: {
                PersistenceManager.shared.state.libraryTreeWidth = Double(treeWidth)
                PersistenceManager.shared.scheduleSave()
            }
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.top, 2)
        .background(theme.windowBackground)
        .onAppear { UPnPLibrary.shared.refreshIfNeeded() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            discs = PlayerCoordinator.mountedAudioCDs()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            discs = PlayerCoordinator.mountedAudioCDs()
        }
    }

    // MARK: Tree

    private func tree(_ theme: GenexTheme) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                treeRow("Local Media", .localMedia, indent: 0, theme)
                ForEach(library.views) { view in treeRow(view.name, .view(view.id), indent: 1, last: view.id == library.views.last?.id, theme) }
                treeRow("Playlists", .playlists, indent: 0, theme)
                ForEach(library.playlists) { list in treeRow(list.name, .playlist(list.id), indent: 1, last: list.id == library.playlists.last?.id, theme) }
                treeRow("Devices", .devices, indent: 0, theme)
                ForEach(discs, id: \.self) { disc in treeRow("CD \(disc.lastPathComponent)", .cd(disc), indent: 1, last: disc == discs.last, theme) }
                treeRow("Internet Radio", .internetRadio, indent: 0, theme)
                if subsonic.isConfigured { treeRow("Subsonic", .subsonic, indent: 0, theme) }
                if upnp.isEnabled {
                    treeRow("Media Servers", .mediaServers, indent: 0, theme)
                    ForEach(upnp.servers) { server in treeRow(server.name, .mediaServer(server.id), indent: 1, last: server.id == upnp.servers.last?.id, theme) }
                }
            }
            .padding(2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.itemBackground)
        .overlay(Rectangle().stroke(theme.divider, lineWidth: 1))
    }

    private func treeRow(_ title: String, _ target: LibraryNode, indent: Int, last: Bool = false, _ theme: GenexTheme) -> some View {
        let selected = node == target
        return HStack(spacing: 0) {
            // Winamp's tree: dotted branches from the parent, the last child's ending at its row
            if indent > 0 { TreeConnector(isLast: last, color: theme.divider, height: 15).padding(.leading, 2) }
            Text(title)
                .font(.system(size: 11))
                .lineLimit(1)
                .foregroundColor(selected ? theme.selectedText : theme.itemForeground)
                .padding(.horizontal, 2)
                .background(selected ? theme.selection : Color.clear)
            Spacer(minLength: 0)
        }
        .frame(height: 15)
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).onEnded {
            if case .playlist(let id) = target { LibraryActions.play(library.playlists.first { $0.id == id }?.tracks ?? [], enqueue: false) }
        })
        .simultaneousGesture(TapGesture().onEnded { node = target })
        .contextMenu { treeContextMenu(target) }
    }

    @ViewBuilder
    private func treeContextMenu(_ target: LibraryNode) -> some View {
        switch target {
        case .view(let id) where !MediaLibrary.defaultViews.map(\.name).contains(library.views.first { $0.id == id }?.name ?? ""):
            Button("Delete view") { library.views.removeAll { $0.id == id }; library.save(); node = .localMedia }
        case .playlist(let id):
            Button("Play") { LibraryActions.play(library.playlists.first { $0.id == id }?.tracks ?? [], enqueue: false) }
            Button("Enqueue") { LibraryActions.play(library.playlists.first { $0.id == id }?.tracks ?? [], enqueue: true) }
            Button("Delete playlist") { library.removePlaylist(id); node = .playlists }
        default:
            EmptyView()
        }
    }

    // MARK: Pages

    @ViewBuilder
    private var page: some View {
        switch node {
        case .localMedia:
            MediaListPage(items: library.items)
        case .view(let id):
            if let view = library.views.first(where: { $0.id == id }) {
                if view.artistAlbumBrowser {
                    ArtistAlbumPage(items: library.items(for: view))
                } else {
                    MediaListPage(items: library.items(for: view), searchKey: view.id.uuidString)
                }
            }
        case .playlists:
            InfoPage(text: "This is where you manage your playlists.\n\nA playlist contains a series of audio tracks which can be played in sequence.\n\nDouble click a playlist on the left to load it into the Playlist Editor and play it, or select it to see its tracks.",
                     buttons: [("Create new playlist", LibraryActions.createPlaylist),
                               ("Import playlist from file", LibraryActions.importPlaylistFile),
                               ("Import active (current) playlist", LibraryActions.importCurrentPlaylist)])
        case .playlist(let id):
            MediaListPage(items: (library.playlists.first { $0.id == id }?.tracks ?? []).map(MediaLibraryItem.init(track:)),
                          searchable: false)
        case .devices:
            InfoPage(text: "This is the list of devices (CD players) currently connected to your Mac.\n\nInsert an audio CD in a CD drive to see it here.", buttons: [])
        case .cd(let disc):
            CDPage(disc: disc)
        case .internetRadio:
            RadioPage()
        case .subsonic:
            SubsonicPage()
        case .mediaServers:
            InfoPage(text: upnp.searching ? "Looking for media servers on the local network..."
                     : upnp.error.map { "[Error] \($0)" }
                     ?? (upnp.servers.isEmpty ? "No media servers found.\n\nMedia servers (UPnP / DLNA) share music over the local network: a NAS, MiniDLNA, Jellyfin, Plex, Kodi... Turn on the server's DLNA / media server option, then press Refresh."
                     : "Media servers (UPnP / DLNA) found on the local network.\n\nSelect a server on the left to browse its folders."),
                     buttons: [("Refresh", { UPnPLibrary.shared.refresh() })])
        case .mediaServer(let id):
            if let server = upnp.servers.first(where: { $0.id == id }) { MediaServerPage(server: server).id(id) }
        }
    }
}

extension MediaLibraryItem {
    init(track: TrackItem) {
        self.init(url: track.url, title: track.title)
        artist = track.artist
        length = track.duration
    }
}

// MARK: - Shared list (columns, header, rows)

struct MediaColumn {
    let title: String
    let width: CGFloat
    let alignment: Alignment
    let value: (MediaLibraryItem) -> String

    static let standard: [MediaColumn] = [
        MediaColumn(title: "Artist", width: 120, alignment: .leading) { $0.artist },
        MediaColumn(title: "Title", width: 150, alignment: .leading) { $0.title },
        MediaColumn(title: "Album", width: 120, alignment: .leading) { $0.album },
        MediaColumn(title: "Length", width: 46, alignment: .trailing) { $0.length > 0 ? PlaylistModel.formatTime($0.length) : "" },
        MediaColumn(title: "Track #", width: 46, alignment: .trailing) { $0.trackNumber > 0 ? String($0.trackNumber) : "" },
        MediaColumn(title: "Genre", width: 80, alignment: .leading) { $0.genre },
        MediaColumn(title: "Year", width: 40, alignment: .leading) { $0.year },
        MediaColumn(title: "Filename", width: 260, alignment: .leading) { $0.url.isFileURL ? $0.url.path : $0.url.absoluteString },
    ]
}

// MARK: - Local Media / views / playlist pages

struct MediaListPage: View {
    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    let items: [MediaLibraryItem]
    var searchable = true
    /// Which list this is, for a remembered search ("LocalMedia", a view's id)
    var searchKey = "LocalMedia"
    @State private var search = ""
    @State private var selection = Set<String>()

    var body: some View {
        let theme = GenexTheme.current
        let shown = MediaLibrary.filter(items, search: search)
        VStack(spacing: 3) {
            if searchable {
                SearchBar(text: $search)
                    .onAppear { if PersistenceManager.shared.state.libraryRememberSearch { search = PersistenceManager.shared.state.librarySearches[searchKey] ?? "" } }
                    .onChange(of: search) { _, value in
                        guard PersistenceManager.shared.state.libraryRememberSearch else { return }
                        PersistenceManager.shared.state.librarySearches[searchKey] = value
                        PersistenceManager.shared.scheduleSave()
                    }
            }
            MediaListView(rows: shown, columns: MediaColumn.standard.map { ($0.title, $0.width, $0.alignment, $0.value) },
                          selection: $selection, autosave: searchable ? "LocalMedia" : "Playlist", defaultSort: searchable ? "Artist" : nil,
                          url: { $0.url }, menu: { LibraryActions.itemMenu($0, removable: searchable) },
                          onDelete: searchable ? { LibraryActions.removeFromLibrary($0) } : nil) { rows, shift in
                // 2.95: "Play entire playlist on playlist item doubleclick" / "Play entire query on single query item doubleclick"
                let state = PersistenceManager.shared.state
                let whole = searchable ? state.libraryPlayWholeQuery : state.libraryPlayWholePlaylist
                if whole, rows.count == 1, state.libraryDoubleClickEnqueues == shift, let start = shown.firstIndex(where: { $0.id == rows[0].id }) {
                    LibraryActions.play(shown.map(\.track), enqueue: false, startAt: start)
                } else {
                    LibraryActions.doubleClick(rows.map(\.track), shift: shift)
                }
            }
            HStack(spacing: 3) {
                let picked = shown.filter { selection.contains($0.id) }.map(\.track)
                GenexButton("Play", width: 46) { LibraryActions.play(picked, enqueue: false) }.disabled(picked.isEmpty)
                GenexButton("Enqueue", width: 56) { LibraryActions.play(picked, enqueue: true) }.disabled(picked.isEmpty)
                GenexButton("Play all", width: 56) { LibraryActions.play(shown.map(\.track), enqueue: false) }.disabled(shown.isEmpty)
                GenexButton("Enqueue all", width: 70) { LibraryActions.play(shown.map(\.track), enqueue: true) }.disabled(shown.isEmpty)
                Text(LibraryActions.summary(shown))
                    .font(.system(size: 10))
                    .foregroundColor(theme.windowText)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }
}

struct SearchBar: View {
    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    @Binding var text: String
    /// Winamp's "Search:"; a plug-in's text field (window.controls) has its own label or none
    let label: String

    init(text: Binding<String>, label: String = "Search:") {
        _text = text
        self.label = label
    }

    var body: some View {
        let theme = GenexTheme.current
        HStack(spacing: 4) {
            if !label.isEmpty { Text(label).font(.system(size: 11)).foregroundColor(theme.windowText) }
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .foregroundColor(theme.itemForeground)
                .padding(.horizontal, 3)
                .frame(height: 15)
                .background(theme.itemBackground)
                .overlay(Rectangle().stroke(theme.divider, lineWidth: 1))
        }
    }
}

/// Local Media ▸ Audio: Artist and Album panes above the track list.
struct ArtistAlbumPage: View {
    let items: [MediaLibraryItem]
    @State private var artist: String?
    @State private var album: String?

    private struct Group: Identifiable { let id: String; let name: String; let albums: Int; let tracks: Int }

    var body: some View {
        let byArtist = Dictionary(grouping: items, by: \.artist)
        let artists = [Group(id: "*", name: "All (\(byArtist.count) artists)", albums: Set(items.map(\.album)).count, tracks: items.count)]
            + byArtist.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { name in
                Group(id: name, name: name.isEmpty ? "(unknown artist)" : name,
                      albums: Set(byArtist[name]!.map(\.album)).count, tracks: byArtist[name]!.count)
            }
        let artistItems = artist.map { byArtist[$0] ?? [] } ?? items
        let byAlbum = Dictionary(grouping: artistItems, by: \.album)
        let albums = [Group(id: "*", name: "All (\(byAlbum.count) albums)", albums: 0, tracks: artistItems.count)]
            + byAlbum.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { name in
                Group(id: name, name: name.isEmpty ? "(unknown album)" : name, albums: 0, tracks: byAlbum[name]!.count)
            }
        let tracks = album.map { byAlbum[$0] ?? [] } ?? artistItems
        VStack(spacing: 0) {
            ArtistAlbumPanes {
                MediaListView(rows: artists, columns: [("Artist", 150, .leading, { $0.name }), ("Albums", 46, .trailing, { String($0.albums) }),
                                                        ("Tracks", 46, .trailing, { String($0.tracks) })],
                              selection: Binding(get: { [artist ?? "*"] }, set: { artist = $0.first == "*" ? nil : $0.first; album = nil }),
                              autosave: "AudioArtists", defaultSort: "Artist", pinsFirstRow: true) { _, shift in
                    LibraryActions.doubleClick(tracks.map(\.track), shift: shift)
                }
            } albums: {
                MediaListView(rows: albums, columns: [("Album", 170, .leading, { $0.name }), ("Tracks", 46, .trailing, { String($0.tracks) })],
                              selection: Binding(get: { [album ?? "*"] }, set: { album = $0.first == "*" ? nil : $0.first }),
                              autosave: "AudioAlbums", defaultSort: "Album", pinsFirstRow: true) { _, shift in
                    LibraryActions.doubleClick(tracks.map(\.track), shift: shift)
                }
            }
            MediaListPage(items: tracks)
        }
    }
}

struct InfoPage: View {
    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    let text: String
    let buttons: [(String, () -> Void)]
    var body: some View {
        let theme = GenexTheme.current
        VStack(spacing: 3) {
            Spacer()
            Text(text)
                .font(.system(size: 11))
                .multilineTextAlignment(.center)
                .foregroundColor(theme.windowText)
                .padding(.horizontal, 20)
            Spacer()
            HStack(spacing: 3) {
                ForEach(buttons.indices, id: \.self) { i in GenexButton(buttons[i].0, action: buttons[i].1) }
                Spacer(minLength: 0)
            }
        }
    }
}

// MARK: - Devices ▸ CD

struct CDPage: View {
    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    let disc: URL
    @State private var cd: AudioCD?
    @State private var selection = Set<String>()
    @State private var status = ""
    @ObservedObject private var progress = RipProgress.shared

    var body: some View {
        let theme = GenexTheme.current
        let volume = disc.standardizedFileURL.path
        let ripping = AudioCD.ripping.contains(volume)
        let tracks = (cd?.tracks ?? []).map { t -> MediaLibraryItem in
            var item = MediaLibraryItem(url: t.url, title: t.title)
            item.artist = t.artist
            item.trackNumber = t.number
            item.length = t.length
            return item
        }
        let picked = tracks.filter { selection.contains($0.id) }
        VStack(alignment: .leading, spacing: 3) {
            Text(cd.map { $0.album.isEmpty ? disc.lastPathComponent : "\($0.artist) - \($0.album)\($0.year.isEmpty ? "" : " (\($0.year))")" } ?? disc.lastPathComponent)
                .font(.system(size: 11)).foregroundColor(theme.windowText).lineLimit(1)
            MediaListView(rows: tracks, columns: [("Track #", 50, .trailing, { String($0.trackNumber) }),
                                                  ("Artist", 130, .leading, { $0.artist }),
                                                  ("Title", 220, .leading, { $0.title }),
                                                  ("Length", 50, .trailing, { PlaylistModel.formatTime($0.length) })],
                          selection: $selection, autosave: "CD", url: { $0.url },
                          menu: { LibraryActions.itemMenu($0, removable: false) }) { rows, shift in
                play(rows, enqueue: PersistenceManager.shared.state.libraryDoubleClickEnqueues != shift)
            }
            HStack(spacing: 3) {
                GenexButton("Play CD") { play(tracks, enqueue: false) }
                GenexButton("Enqueue CD") { play(tracks, enqueue: true) }
                GenexButton("Play selected") { play(picked, enqueue: false) }.disabled(picked.isEmpty)
                GenexButton("Enqueue selected") { play(picked, enqueue: true) }.disabled(picked.isEmpty)
                GenexButton("Extract") {
                    guard let cd else { return }
                    LibraryActions.rip(cd, tracks: (picked.isEmpty ? tracks : picked).map(\.trackNumber))
                }.disabled(ripping)
                GenexButton("Eject CD") { try? NSWorkspace.shared.unmountAndEjectDevice(at: disc) }.disabled(ripping)
                Text(progress.status[volume] ?? status).font(.system(size: 10)).foregroundColor(theme.windowText).lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .task(id: disc) {
            cd = AudioCD(volume: disc)
            status = cd == nil ? "Not an audio CD" : "Looking up MusicBrainz..."
            if cd != nil, let found = await AudioCD.named(volume: disc) {
                cd = found
                status = found.album.isEmpty ? "Disc not found on MusicBrainz" : ""
            }
        }
    }

    private func play(_ items: [MediaLibraryItem], enqueue: Bool) {
        guard let cd else { return }
        LibraryActions.playCD(cd, tracks: items.map { TrackItem(url: $0.url, title: $0.title, artist: $0.artist, duration: $0.length) }, enqueue: enqueue)
    }
}

// MARK: - Internet Radio

struct RadioPage: View {
    /// Genre box entry that lists the stations starred with the context menu
    private static let favoritesGenre = "\u{1}favorites"

    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    @State private var stations: [RadioStation] = []
    @State private var genres: [String] = []
    @State private var favorites: Set<String> = []
    @State private var search = ""
    @State private var genre = ""
    @State private var bandwidth = RadioDirectory.Bandwidth.any
    @State private var selection = Set<String>()
    @State private var status = ""
    @State private var syncing = false

    var body: some View {
        let theme = GenexTheme.current
        let picked = stations.filter { selection.contains($0.id) }
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                SearchBar(text: $search)
                Text("Bandwidth:").font(.system(size: 11)).foregroundColor(theme.windowText)
                Win32ComboBox(selection: $bandwidth, options: RadioDirectory.Bandwidth.allCases.map { ($0, $0.rawValue) }, width: 90)
                Text("Genre:").font(.system(size: 11)).foregroundColor(theme.windowText)
                Win32ComboBox(selection: $genre, options: [("", ""), (Self.favoritesGenre, "Favorites")] + genres.map { ($0, $0) }, width: 110)
            }
            MediaListView(rows: stations, columns: [("Name", 200, .leading, { $0.name }), ("Genre", 90, .leading, { $0.genre }),
                                                     ("Now playing", 110, .leading, { _ in "" }),
                                                     ("Listeners", 60, .trailing, { String($0.clickcount) }),
                                                     ("Bitrate (kbps)", 80, .trailing, { $0.bitrate > 0 ? String($0.bitrate) : "" })],
                          selection: $selection, autosave: "InternetRadio", url: { $0.streamURL }, menu: { stationMenu($0) }) { rows, shift in
                LibraryActions.playStations(rows, enqueue: PersistenceManager.shared.state.libraryDoubleClickEnqueues != shift)
            }
            HStack(spacing: 3) {
                GenexButton("Play", width: 46) { LibraryActions.playStations(picked, enqueue: false) }.disabled(picked.isEmpty)
                GenexButton("Enqueue", width: 56) { LibraryActions.playStations(picked, enqueue: true) }.disabled(picked.isEmpty)
                GenexButton("Refresh", width: 56) { sync(force: true) }.disabled(syncing)
                Text(status).font(.system(size: 10)).foregroundColor(theme.windowText).lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .onAppear {
            favorites = LibraryDatabase.shared.favoriteKeys()
            reloadLocal()
            sync(force: false)
        }
        .onChange(of: search) { _, _ in reloadLocal() }
        .onChange(of: genre) { _, _ in reloadLocal() }
        .onChange(of: bandwidth) { _, _ in reloadLocal() }
    }

    /// Filters the local copy (Preferences ▸ Library ▸ Internet Radio: sources and preferred languages)
    private func reloadLocal() {
        let state = PersistenceManager.shared.state
        let providers = RadioProviders.enabledProviders(state: state).map(\.rawValue)
        let favoritesOnly = genre == Self.favoritesGenre
        genres = LibraryDatabase.shared.radioGenres(providers: providers)
        stations = LibraryDatabase.shared.queryStations(
            search: search, providers: favoritesOnly ? [] : providers, favoritesOnly: favoritesOnly,
            genre: favoritesOnly ? "" : genre, languages: RadioProviders.parsePreferredLanguages(state.radioPreferredLanguages),
            bandwidth: bandwidth)
        if !syncing { status = "\(stations.count) stations" }
    }

    private func stationMenu(_ rows: [RadioStation]) -> NSMenu? {
        guard !rows.isEmpty else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: @escaping () -> Void) { menu.addItem(Win32ClosureMenuItem(title: title, handler: action)) }
        add("Play selection\tEnter") { LibraryActions.playStations(rows, enqueue: false) }
        add("Enqueue selection\t⇧Enter") { LibraryActions.playStations(rows, enqueue: true) }
        menu.addItem(.separator())
        let starred = rows.allSatisfy { favorites.contains($0.id) }
        add(starred ? "Remove from favorites" : "Add to favorites") {
            for s in rows { LibraryDatabase.shared.setFavorite(providerId: s.providerId, stationId: s.stationuuid, isFavorite: !starred) }
            favorites = LibraryDatabase.shared.favoriteKeys()
            reloadLocal()
        }
        return menu
    }

    /// Fetches the sources whose copy is older than the refresh frequency allows (Refresh: all of them), then filters it
    private func sync(force: Bool) {
        let state = PersistenceManager.shared.state
        syncing = true
        if force || stations.isEmpty { status = "Loading stations..." }
        Task { @MainActor in
            let summary = await RadioProviders.sync(providers: RadioProviders.enabledProviders(state: state), customURL: state.radioCustomURL,
                                                    limit: state.libraryMaxStreams, maxAgeHours: state.radioRefreshHours, force: force)
            syncing = false
            reloadLocal()
            // Offline: the old list stays and the error shows, as 2.95's "[Error] resolving hostname"
            if let error = summary.errors.sorted(by: { $0.key.title < $1.key.title }).first {
                status = stations.isEmpty ? "[Error] \(error.value)" : "\(stations.count) stations ([Error] \(error.key.title): \(error.value))"
            }
        }
    }
}

// MARK: - Subsonic

/// Library ▸ Subsonic: artists and albums of the server above the tracks, like Local Media ▸ Audio.
/// The search box under the panes asks the server (Enter). Albums and tracks are fetched when picked, never the whole server.
struct SubsonicPage: View {
    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    @ObservedObject private var library = SubsonicLibrary.shared
    @State private var artist: String?
    @State private var albums: [SubsonicAlbum] = []
    @State private var album: String?
    @State private var songs: [SubsonicSong] = []
    @State private var search = ""
    @State private var status = ""

    var body: some View {
        let theme = GenexTheme.current
        VStack(spacing: 0) {
            ArtistAlbumPanes { artistPane } albums: { albumPane }
            // As in Audio (2.95): the search box sits under the panes, over the tracks it fills
            HStack(spacing: 4) {
                SearchBar(text: $search).onSubmit { runSearch() }
                Text(status).font(.system(size: 10)).foregroundColor(theme.windowText).lineLimit(1).frame(maxWidth: 220, alignment: .leading)
            }
            .padding(.bottom, 3)
            MediaListPage(items: songs.map(\.libraryItem), searchable: false)
        }
        // Opening the page, and a new Connect in Preferences while it is open, load the artists again
        .task(id: library.generation) {
            if library.artists.isEmpty {
                artist = nil; album = nil; albums = []; songs = []
                loadArtists()
            }
        }
    }

    private var artistPane: some View {
        let columns: [MediaListView<SubsonicArtist>.Column] = [("Artist", 150, .leading, { $0.name }),
                                                              ("Albums", 46, .trailing, { $0.albumCount.map(String.init) ?? "" })]
        let selection = Binding<Set<String>>(get: { Set(artist.map { [$0] } ?? []) }, set: { pick(artist: $0.first) })
        return MediaListView(rows: library.artists, columns: columns, selection: selection, autosave: "SubsonicArtists", defaultSort: "Artist") { rows, shift in
            playArtist(rows.first, shift: shift)
        }
    }

    private var albumPane: some View {
        let columns: [MediaListView<SubsonicAlbum>.Column] = [("Album", 170, .leading, { $0.name }),
                                                             ("Year", 40, .leading, { $0.year.map(String.init) ?? "" }),
                                                             ("Tracks", 46, .trailing, { $0.songCount.map(String.init) ?? "" })]
        let selection = Binding<Set<String>>(get: { Set(album.map { [$0] } ?? []) }, set: { pick(album: $0.first) })
        return MediaListView(rows: albums, columns: columns, selection: selection, autosave: "SubsonicAlbums") { _, shift in
            LibraryActions.doubleClick(songs.map(\.trackItem), shift: shift)
        }
    }

    /// Runs a server request, showing "Loading..." and then the error, if any
    private func fetch(_ work: @escaping @MainActor () async throws -> Void) {
        status = "Loading..."
        Task { @MainActor in
            do {
                try await work()
                status = ""
            } catch {
                status = "[Error] \(error.localizedDescription)"
            }
        }
    }

    private func loadArtists() {
        fetch {
            library.artists = try await Subsonic.artists()
            status = "\(library.artists.count) artists"
        }
    }

    private func pick(artist id: String?) {
        guard let id, id != artist else { return }
        artist = id
        album = nil
        albums = []
        songs = []
        fetch { let found = try await Subsonic.albums(artistID: id); if artist == id { albums = found } }
    }

    private func pick(album id: String?) {
        guard let id, id != album else { return }
        album = id
        fetch { let found = try await Subsonic.songs(albumID: id); if album == id { songs = found } }
    }

    private func runSearch() {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        album = nil
        fetch {
            songs = try await Subsonic.search(text)
            status = "\(songs.count) found"
        }
    }

    /// Double-click an artist: all their albums, in the server's order
    private func playArtist(_ row: SubsonicArtist?, shift: Bool) {
        guard let row else { return }
        fetch {
            var tracks: [TrackItem] = []
            for album in try await Subsonic.albums(artistID: row.id) {
                tracks += try await Subsonic.songs(albumID: album.id).map(\.trackItem)
            }
            LibraryActions.doubleClick(tracks, shift: shift)
        }
    }
}

// MARK: - Media Servers

/// Library ▸ Media Servers ▸ a server: its folders as the server lays them out, over the tracks of the open folder.
/// A folder is fetched when opened, never the whole server.
struct MediaServerPage: View {
    /// Redraws with the new skin's colours: GenexTheme.current is read in body and is not observable by itself
    @ObservedObject private var skinManager = SkinManager.shared
    let server: UPnPServer
    /// Folders opened from the root: (object id, title)
    @State private var path: [(id: String, title: String)] = []
    @State private var entries: [UPnPEntry] = []
    @State private var selection = Set<String>()
    @State private var status = ""
    static let upRow = UPnPEntry(id: "..", title: "..", isFolder: true)

    var body: some View {
        let theme = GenexTheme.current
        let folders = (path.isEmpty ? [] : [Self.upRow]) + entries.filter(\.isFolder)
        let tracks = entries.filter { !$0.isFolder }
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Text(([server.name] + path.map(\.title)).joined(separator: " / "))
                    .font(.system(size: 11)).foregroundColor(theme.windowText).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 4)
                Text(status).font(.system(size: 10)).foregroundColor(theme.windowText).lineLimit(1)
            }
            if !folders.isEmpty {
                MediaListView(rows: folders, columns: [("Folder", 300, .leading, { $0.title })], selection: $selection, autosave: "MediaServerFolders", pinsFirstRow: !path.isEmpty) { rows, _ in
                    guard let row = rows.first else { return }
                    if row.id == Self.upRow.id { _ = path.popLast() } else { path.append((row.id, row.title)) }
                }
            }
            if !tracks.isEmpty { MediaListPage(items: tracks.map(\.libraryItem), searchable: false) }
            if folders.isEmpty && tracks.isEmpty { Spacer() }
        }
        .task(id: path.last?.id ?? "0") { await load() }
    }

    private func load() async {
        let folder = path.last?.id ?? "0"
        entries = []
        selection = []
        status = "Loading..."
        do {
            let found = try await UPnP.browse(server, folder: folder)
            guard folder == (path.last?.id ?? "0") else { return }
            entries = found
            status = ""
        } catch is CancellationError {
        } catch {
            status = "[Error] \(error.localizedDescription)"
        }
    }
}

/// gen_ml's draggable divider between two panes (skinneddivider.cpp): a thin gap with the resize cursor
/// How far the Library's pane dividers go (Audio and Subsonic pages)
private enum PaneLimits {
    static let artistFractions: ClosedRange<CGFloat> = 0.15...0.85
    static let heights: ClosedRange<CGFloat> = 40...400
    static let minArtistWidth: CGFloat = 60
}

/// 2.95's Audio layout, shared by the Audio and Subsonic pages: Artist | Album panes, both dividers dragged and remembered
struct ArtistAlbumPanes<Artists: View, Albums: View>: View {
    @ViewBuilder let artists: Artists
    @ViewBuilder let albums: Albums
    @State private var height = CGFloat(PersistenceManager.shared.state.libraryPanesHeight)
    @State private var artistFraction = CGFloat(PersistenceManager.shared.state.libraryArtistFraction)

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let room = max(1, geo.size.width - PaneDivider.thickness)
                HStack(spacing: 0) {
                    artists.frame(width: max(PaneLimits.minArtistWidth, room * artistFraction))
                    PaneDivider(vertical: true) { delta in
                        artistFraction = min(PaneLimits.artistFractions.upperBound, max(PaneLimits.artistFractions.lowerBound, artistFraction + delta / room))
                    } onEnd: {
                        PersistenceManager.shared.state.libraryArtistFraction = Double(artistFraction)
                        PersistenceManager.shared.scheduleSave()
                    }
                    albums
                }
            }
            .frame(height: height)
            PaneDivider(vertical: false) { delta in
                height = min(PaneLimits.heights.upperBound, max(PaneLimits.heights.lowerBound, height + delta))
            } onEnd: {
                PersistenceManager.shared.state.libraryPanesHeight = Double(height)
                PersistenceManager.shared.scheduleSave()
            }
        }
    }
}

struct PaneDivider: View {
    static let thickness: CGFloat = 4
    /// true: between a left and a right pane
    let vertical: Bool
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    @State private var last: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: vertical ? Self.thickness : nil, height: vertical ? nil : Self.thickness)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let moved = vertical ? value.translation.width : value.translation.height
                    onDrag(moved - last)
                    last = moved
                }
                .onEnded { _ in
                    last = 0
                    onEnd()
                })
    }
}

