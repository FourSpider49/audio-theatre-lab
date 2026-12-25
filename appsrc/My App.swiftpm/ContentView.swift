import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    case songs = "Songs", albums = "Albums", artists = "Artists", sound = "Sound", lab = "Lab"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .songs: return "music.note"
        case .albums: return "square.stack"
        case .artists: return "music.mic"
        case .sound: return "slider.horizontal.3"
        case .lab: return "testtube.2"
        }
    }
}

enum ImportPurpose {
    case music, lyrics, artwork

    var types: [UTType] {
        let lrc = UTType(filenameExtension: "lrc") ?? .plainText
        switch self {
        case .music: return [.audio, lrc, .plainText]      // songs, plus .lrc/.txt lyrics with matching names
        case .lyrics: return [lrc, .plainText]
        case .artwork: return [.image]
        }
    }
}

/// Apple Music-style shell: sidebar, a top bar with transport buttons, a "now playing" display and menus,
/// and a full-screen player with lyrics. Bars use the system's Liquid Glass on iOS 26.
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = PlayerModel()
    @State private var selection: SidebarItem? = .songs
    @State private var search = ""
    @State private var showNowPlaying = false
    @State private var showImporter = false
    @State private var showFolderPicker = false
    @State private var folderStatus = "P:–"
    @State private var folderWarning = false
    @State private var pickerError: String?
    @State private var scanStatus = "D2 · FIXED-2"
    @State private var scanWarning = false
    @State private var pickToast: String?
    @State private var importPurpose = ImportPurpose.music
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            NavigationStack {
                detail
                    .toolbar { toolbarContent }
            }
            .searchable(text: $search, placement: .toolbar, prompt: "Search Library")
        }
        .safeAreaInset(edge: .bottom, alignment: .leading) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(scanStatus) · \(folderStatus) · FIXED-3").font(.caption2).padding(6)
                    .background((scanWarning || folderWarning) ? Color.orange.opacity(0.25) : Color.secondary.opacity(0.15), in: Capsule())
                if let pickToast { Text(pickToast).font(.caption).padding(6).background(.regularMaterial, in: Capsule()) }
            }.padding(.leading, 8)
        }
        .onReceive(model.library.$folderStatus) { folderStatus = $0 }
        .onReceive(model.library.$folderWarning) { folderWarning = $0 }
        .sheet(isPresented: $showFolderPicker) {
            FolderDocumentPicker { urls in
                showFolderPicker = false
                Task { await model.library.importPickedFolders(urls) }
            } cancelled: { showFolderPicker = false }
        }
        .onReceive(model.library.$scanStatus) { scanStatus = $0 }
        .onReceive(model.library.$scanWarning) { scanWarning = $0 }
        .onReceive(model.library.$pickToast) { pickToast = $0 }
        .task(id: pickToast) {
            guard let shown = pickToast else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled && pickToast == shown { model.library.pickToast = nil }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: importPurpose.types,
                      allowsMultipleSelection: importPurpose == .music) { result in
            handleImport(result)
        }
        .fullScreenCover(isPresented: $showNowPlaying) {
            FullPlayerView(model: model) { purpose in
                showNowPlaying = false                                  // the picker cannot open on top of the player
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { openImporter(purpose) }
            }
        }
        .fullScreenCover(isPresented: $model.showCalibration) {
            CalibrationView(model: model)
        }
        .alert("Couldn’t open file", isPresented: Binding(
            get: { pickerError != nil }, set: { if !$0 { pickerError = nil } }
        )) {
            Button("OK", role: .cancel) { pickerError = nil }
        } message: {
            Text(pickerError ?? "")
        }
        .onReceive(model.library.$message) { message in
            if let message { pickerError = message }
        }
        .onAppear { model.setup() }
        .task(id: scenePhase) {
            if scenePhase == .active { await model.library.scanLocalFolders() }
        }
    }

    // MARK: Sidebar and content

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Library") {
                ForEach([SidebarItem.songs, .albums, .artists]) { item in
                    Label(item.rawValue, systemImage: item.symbol).tag(item)
                }
            }
            Section("Spatial") {
                ForEach([SidebarItem.sound, .lab]) { item in
                    Label(item.rawValue, systemImage: item.symbol).tag(item)
                }
            }
        }

        .navigationTitle("Music")
    }

    @ViewBuilder
    private var detail: some View {
        switch selection ?? .songs {
        case .songs: SongsView(model: model, library: model.library, search: search)
        case .albums: AlbumsView(model: model, library: model.library, search: search, kind: .albums)
        case .artists: AlbumsView(model: model, library: model.library, search: search, kind: .artists)
        case .sound: SoundView(model: model)
        case .lab: LabView(model: model)
        }
    }

    // MARK: Top bar (like Apple Music on the Mac: transport left, display centre, menus right)

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            Button { model.shuffle.toggle() } label: { Image(systemName: "shuffle") }
                .foregroundStyle(model.shuffle ? Color.accentColor : Color.secondary)
            Button { model.previous() } label: { Image(systemName: "backward.fill") }
            Button { model.togglePlay() } label: { Image(systemName: model.isPlaying ? "pause.fill" : "play.fill") }
            Button { model.next() } label: { Image(systemName: "forward.fill") }
            Button { model.repeatAll.toggle() } label: { Image(systemName: "repeat") }
                .foregroundStyle(model.repeatAll ? Color.accentColor : Color.secondary)
        }
        ToolbarItem(placement: .principal) {
            NowPlayingPill(model: model) { showNowPlaying = true }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            soundMenu
            libraryMenu
        }
    }

    private var soundMenu: some View {
        Menu {
            Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                ForEach(PlaybackMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Preset", selection: Binding(get: { model.selectedPreset }, set: { model.select($0) })) {
                ForEach(Preset.all) { Text($0.name).tag($0) }
            }
            .pickerStyle(.inline)
            Toggle("Room Reflections", isOn: Binding(get: { model.roomEnabled }, set: { model.setRoom($0) }))
            Divider()
            Button("Calibrate Head Tracking…", systemImage: "faceid") { model.openCalibration() }
            Button("Sound Settings…", systemImage: "slider.horizontal.3") { selection = .sound }
        } label: {
            Label("Sound", systemImage: "waveform.circle")
        }
    }

    private var libraryMenu: some View {
        Menu {
            Button("Add Music…", systemImage: "plus") { openImporter(.music) }
            Button("Add Folder…", systemImage: "folder.badge.plus") { showFolderPicker = true }
            Divider()
            Button("Add Lyrics to Current Song…", systemImage: "text.quote") { openImporter(.lyrics) }
                .disabled(model.currentTrack == nil)
            Button("Set Artwork for Current Song…", systemImage: "photo") { openImporter(.artwork) }
                .disabled(model.currentTrack == nil)
        } label: {
            Label("Library", systemImage: "plus.circle")
        }
    }

    // MARK: Importing

    private func openImporter(_ purpose: ImportPurpose) {
        importPurpose = purpose
        showImporter = true
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        let urls: [URL]
        switch result {
        case .success(let picked): urls = picked
        case .failure(let error):
            let failure = error as NSError
            if failure.domain != NSCocoaErrorDomain || failure.code != NSUserCancelledError {
                model.library.noteScanError("Files picker", failure.localizedDescription)
                pickerError = "Step: Files picker. Paths scanned: none. Files found: 0. \(failure.localizedDescription) (FIXED-2)"
            }
            return
        }
        guard let first = urls.first else {
            pickerError = "Step: Files picker. Paths scanned: none. Files found: 0. Scanned 0 folders, 0 tracks. (FIXED-2)"
            return
        }
        switch importPurpose {
        case .music: model.addFiles(urls)
        case .lyrics: model.addLyrics(from: first)
        case .artwork: model.setArtwork(from: first)
        }
    }
}


private struct FolderDocumentPicker: UIViewControllerRepresentable {
    let picked: ([URL]) -> Void
    let cancelled: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(picked: picked, cancelled: cancelled) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let picked: ([URL]) -> Void
        let cancelled: () -> Void
        init(picked: @escaping ([URL]) -> Void, cancelled: @escaping () -> Void) {
            self.picked = picked
            self.cancelled = cancelled
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            picked(urls)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { cancelled() }
    }
}
