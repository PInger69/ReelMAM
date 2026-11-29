import AppKit
import Observation
import StradaMAMCore
import StradaMAMMedia

/// What the ingest window shows and does: the sources on the left, the destination on the right,
/// the clips found between them, and the copy.
@MainActor
@Observable
final class IngestModel {
    enum Stage: Equatable {
        case idle
        case scanning(String)
        case listed
        case copying
        case finished
    }

    /// Which clips the list shows, by what is known about them.
    struct Filter: Equatable {
        var new = true
        var copiedBefore = true
        var atDestination = true
    }

    // MARK: Choices, remembered between launches

    var destination: String? {
        didSet { defaults.set(destination, forKey: "destination"); if destination != oldValue { requestScan() } }
    }
    var libraryFolder: String? {
        didSet {
            defaults.set(libraryFolder, forKey: "library")
            if libraryFolder != oldValue {
                batchAssetIDs = []
                batchLibrary = nil
                requestScan()
            }
        }
    }
    var makesProxies = true { didSet { defaults.set(makesProxies, forKey: "makesProxies") } }
    var preset: ProxyPreset = .proResProxyHalf { didSet { defaults.set(preset.rawValue, forKey: "preset") } }
    /// Folders added by hand: a share, a folder on a drive.
    private(set) var folders: [String] = [] { didSet { defaults.set(folders, forKey: "folders") } }
    /// Sources the user unticked. Everything else that is connected is scanned.
    private var unticked: Set<String> = [] { didSet { defaults.set(Array(unticked), forKey: "unticked") } }

    // MARK: What was found

    private(set) var volumes: [TransferSource] = []
    private(set) var items: [TransferItem] = []
    /// Clips ticked to copy.
    var chosen: Set<String> = []
    var filter = Filter()
    var showAudio = true
    var showImages = true
    var showVideos = true
    private(set) var stage: Stage = .idle
    /// True when a source or the destination changed since the list was made.
    private(set) var listIsStale = false
    private(set) var problems: [String] = []
    private(set) var progress: TransferRunner.Progress?
    private(set) var isStopping = false
    /// Whether the last copy made proxies, so finished clips say what was done to them.
    private(set) var lastRunMadeProxies = false
    private(set) var batchAssetIDs: Set<String> = []
    @ObservationIgnored private var batchLibrary: MediaLibrary?
    let station: IngestStation?
    private let stationConfigurationError: String?
    private(set) var stationAssignments: [String: IngestStation.Camera] = [:]
    private(set) var stationMirrorStatus: String?

    let phones: PhoneCameras
    let thumbnails: Thumbnails

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var scanRequested = false
    @ObservationIgnored private var runner: TransferRunner?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var phoneLinks: [String: LinkSpeed?] = [:]

    init() {
        let phones = PhoneCameras()
        self.phones = phones
        thumbnails = Thumbnails(phones: phones)
        do {
            station = try IngestStation.load()
            stationConfigurationError = station == nil && UserDefaults.standard.bool(forKey: "strictIngestStation")
                ? "The strict station configuration is missing." : nil
        } catch {
            station = nil
            stationConfigurationError = "The strict station configuration could not be opened: " + error.localizedDescription
        }
        destination = defaults.string(forKey: "destination")
        libraryFolder = defaults.string(forKey: "library")
        if defaults.object(forKey: "makesProxies") != nil { makesProxies = defaults.bool(forKey: "makesProxies") }
        if let saved = defaults.string(forKey: "preset"), let preset = ProxyPreset(rawValue: saved) { self.preset = preset }
        folders = defaults.stringArray(forKey: "folders") ?? []
        unticked = Set(defaults.stringArray(forKey: "unticked") ?? [])
        stationAssignments = (defaults.dictionary(forKey: "stationAssignments") as? [String: String] ?? [:])
            .compactMapValues(IngestStation.Camera.init(rawValue:))
        if station != nil {
            do { try IngestStationTransfer.recoverPending() }
            catch { problems = ["The NEXIS mirror queue needs attention: " + error.localizedDescription] }
        }
        listIsStale = false
        phones.onCatalogChange = { [weak self] in self?.requestScan() }
        refreshVolumes()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshVolumes() }
            })
        }
        // For screenshots and unattended runs: a folder, a destination and a library from the
        // environment; the list is made at once, and the copy starts after the given seconds.
        let environment = ProcessInfo.processInfo.environment
        if !isStationMode, let folder = environment["STRADAXR_INGEST_SOURCE"] {
            folders = [folder]
            unticked = []
            destination = environment["STRADAXR_INGEST_STORAGE"]
            libraryFolder = environment["STRADAXR_INGEST_LIBRARY"]
            Task {
                await scan()
                if let delay = environment["STRADAXR_INGEST_START_AFTER"].flatMap(Double.init) {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    copy()
                }
            }
        }
    }

    // MARK: Sources

    var isStationMode: Bool { station != nil || stationConfigurationError != nil }

    func stationCamera(_ source: TransferSource) -> IngestStation.Camera? {
        if let selected = stationAssignments[source.id] { return selected }
        return source.kind == .device ? IngestStation.Camera.phone(named: source.name) : nil
    }

    func assignStationCamera(_ camera: IngestStation.Camera?, to source: TransferSource) {
        guard station != nil, !isBusy else { return }
        stationAssignments[source.id] = camera
        defaults.set(stationAssignments.mapValues(\.rawValue), forKey: "stationAssignments")
        if camera != nil { unticked.remove(source.id) }
        requestScan()
    }

    func copyDestinationLabel(_ item: TransferItem) -> String? {
        if let path = item.destinationPath { return path }
        guard station != nil, let source = sources.first(where: { $0.id == item.sourceID }) else { return nil }
        return stationCamera(source)?.relativeDirectory
    }

    func refreshMirrorStatus() {
        let directory = IngestStation.mirrorQueueURL.deletingLastPathComponent()
        let url = directory.appendingPathComponent("Mirror Status.json")
        guard let data = try? Data(contentsOf: url),
              let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let state = status["state"] as? String
        let failures = status["pendingErrors"] as? Int ?? 0
        let mirrored = status["mirroredCount"] as? Int ?? 0
        let error = (status["error"] as? String) ?? ((status["errors"] as? [[String: String]])?.first?["error"])
        if let error { stationMirrorStatus = "NEXIS mirror: " + error }
        else if state == "working" { stationMirrorStatus = "NEXIS mirror: " + ((status["phase"] as? String) ?? "working") }
        else if failures > 0 { stationMirrorStatus = "NEXIS mirror: \(failures) batches need attention" }
        else if state == "idle" { stationMirrorStatus = "NEXIS mirror: \(mirrored) verified batches" }
    }

    /// Everything that can be copied from: cards and drives, iPhones, and folders added by hand.
    var sources: [TransferSource] {
        let phoneSources = phones.cameras.map { camera in
            TransferSource(id: "camera:" + camera.id, name: camera.name, kind: .device,
                           link: phoneLink(camera), isExternal: true)
        }
        let folderSources = folders.map { TransferSource.folder($0, link: LinkSpeedProbe.forVolume(at: $0)) }
        return (volumes + phoneSources + folderSources).filter { source in
            guard let path = source.path else { return true }
            return station?.excludesSource(at: path) != true
        }
    }

    func isTicked(_ source: TransferSource) -> Bool {
        !unticked.contains(source.id) && (!isStationMode || stationCamera(source) != nil)
    }

    func setTicked(_ source: TransferSource, _ ticked: Bool) {
        if ticked { unticked.remove(source.id) } else { unticked.insert(source.id) }
        requestScan()
    }

    var tickedSources: [TransferSource] { sources.filter(isTicked) }

    /// Ticked sources connected below 10 Gbps.
    var slowSources: [TransferSource] { tickedSources.filter { $0.link?.isBelowRecommended == true } }

    func isRemovable(_ source: TransferSource) -> Bool { source.path.map(folders.contains) ?? false }

    func remove(_ source: TransferSource) {
        guard let path = source.path else { return }
        folders.removeAll { $0 == path }
        requestScan()
    }

    private func phoneLink(_ camera: PhoneCameras.Camera) -> LinkSpeed? {
        if let known = phoneLinks[camera.id] { return known }
        let link = LinkSpeedProbe.forUSBLocation(camera.locationID)
        phoneLinks[camera.id] = link
        return link
    }

    /// Cards in a reader and drives on a cable, with how each is connected.
    func refreshVolumes() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey,
                                      .volumeIsLocalKey, .volumeTotalCapacityKey, .volumeIsRootFileSystemKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        let previous = Set(volumes.map(\.id))
        volumes = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsRootFileSystem != true,
                  values.volumeIsLocal != false else { return nil }
            let external = values.volumeIsInternal == false || values.volumeIsEjectable == true || values.volumeIsRemovable == true
            guard external else { return nil }
            return TransferSource.folder(url.path, name: values.volumeName ?? url.lastPathComponent,
                                         link: LinkSpeedProbe.forVolume(at: url.path), isExternal: true,
                                         capacity: values.volumeTotalCapacity.map(Int64.init))
        }
        phoneLinks = [:]
        if previous != Set(volumes.map(\.id)) { requestScan() }
    }

    func addFolder() {
        guard let folder = chooseFolder(message: "Choose a folder to copy clips from: a card's folder, a drive or a network share.") else { return }
        if station?.excludesSource(at: folder) == true {
            problems = ["Choose a camera card or upload folder outside the station’s managed storage."]
            return
        }
        if !folders.contains(folder) { folders.append(folder) }
        unticked.remove(TransferSource.folder(folder).id)
        requestScan()
    }

    func chooseDestination() {
        guard !isStationMode else { return }
        if let folder = chooseFolder(message: "Choose where clips are copied to, on the NAS or a local drive. Each source gets a folder of its own name inside it.") {
            destination = folder
        }
    }

    func openProjects() {
        if let address = defaults.string(forKey:"samProjectHost"), var host = URLComponents(string:address), host.scheme == "https" {
            host.queryItems = [URLQueryItem(name:"view", value:"projects")]
            if let url = host.url { NSWorkspace.shared.open(url); return }
        }
        for id in ["com.stradaxr.mam","com.stradaxr.sam.client"] {
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier:id) {
                NSWorkspace.shared.openApplication(at:app, configuration:.init())
                return
            }
        }
        problems = ["Open your S.A.M. host in a browser, choose a project, then choose Ingest."]
    }

    func chooseLibrary() {
        if let folder = chooseFolder(message: "Choose the library folder to add clips and proxies to.") { libraryFolder = folder }
    }

    private func chooseFolder(message: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = message
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
    }

    // MARK: The list

    var visibleItems: [TransferItem] {
        items.filter { item in
            switch item.mediaKind {
            case .audio where !showAudio, .image where !showImages, .video where !showVideos: return false
            default: break
            }
            switch item.history {
            case .new: return filter.new
            case .copiedBefore: return filter.copiedBefore
            case .atDestination: return filter.atDestination
            }
        }
    }

    func count(_ kind: KeyPath<Filter, Bool>) -> Int {
        items.filter { item in
            switch item.history {
            case .new: return kind == \Filter.new
            case .copiedBefore: return kind == \Filter.copiedBefore
            case .atDestination: return kind == \Filter.atDestination
            }
        }.count
    }

    var chosenItems: [TransferItem] { items.filter { chosen.contains($0.id) } }
    var chosenBytes: Int64 { chosenItems.filter(\.copiesSomething).reduce(0) { $0 + $1.size } }

    func chooseAllVisible() { chosen.formUnion(visibleItems.map(\.id)) }
    func chooseNone() { chosen.subtract(visibleItems.map(\.id)) }
    func chooseNew() { chosen = Set(items.filter(\.history.isNew).map(\.id)) }

    func setChosen(_ ids: Set<String>, _ value: Bool) {
        if value { chosen.formUnion(ids) } else { chosen.subtract(ids) }
    }

    /// Seconds the chosen clips take to copy and check, from the speed of each source's link.
    var estimate: TimeInterval? {
        TransferEstimate.seconds(for: chosenItems.filter(\.copiesSomething), sources: sources)
    }

    var freeSpace: Int64? {
        guard let destination else { return nil }
        return ((try? FileManager.default.attributesOfFileSystem(forPath: destination))?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    var lacksSpace: Bool {
        if isStationMode { return false }
        guard let freeSpace else { return false }
        let required = chosenItems.filter(\.copiesSomething).reduce(Int64(0)) { $0 + $1.size - $1.reusableDestinationBytes }
        return required > freeSpace
    }

    var isBusy: Bool {
        switch stage {
        case .scanning, .copying: return true
        default: return false
        }
    }

    var canScan: Bool { stationConfigurationError == nil && !isBusy && !tickedSources.isEmpty }

    /// Why Copy cannot be pressed, if it cannot.
    var copyBlocker: String? {
        if let stationConfigurationError { return stationConfigurationError }
        if chosen.isEmpty { return items.isEmpty ? nil : "Tick the clips to copy." }
        if isStationMode { return listIsStale ? "Scan again before copying." : nil }
        if destination == nil {
            if chosenItems.contains(where: { $0.sourcePath == nil }) { return "Choose a destination: clips on an iPhone have to be copied somewhere." }
            if !makesProxies { return "Choose a destination, or turn on proxies to make them where the clips are." }
        }
        if lacksSpace { return "The destination does not have room for the chosen clips." }
        if listIsStale { return "Sources or the destination changed. Scan again first." }
        return nil
    }

    var canCopy: Bool { !isBusy && !chosen.isEmpty && copyBlocker == nil }

    // MARK: Scanning

    private func openLibrary() throws -> (library: MediaLibrary, worker: LibraryIngestWorker, history: CopyHistory) {
        var options = IngestClient.Options()
        options.libraryFolder = libraryFolder
        options.presets = makesProxies ? [preset] : []
        return try IngestClient.openLibrary(options)
    }

    private var stationHistory: CopyHistory {
        CopyHistory(url: IngestStation.configurationURL.deletingLastPathComponent().appendingPathComponent("Station Copy History.json"))
    }

    private func requestScan() {
        scanRequested = true
        listIsStale = true
        Task { await runRequestedScan() }
    }

    private func runRequestedScan() async {
        guard scanRequested, !isBusy else { return }
        scanRequested = false
        if tickedSources.isEmpty {
            items = []
            chosen = []
            listIsStale = false
            stage = .idle
            return
        }
        await scan()
    }

    func scan() async {
        guard canScan else { return }
        scanRequested = false
        let previousIDs = Set(items.map(\.id))
        let previousSelection = chosen
        stage = .scanning("Looking at the sources")
        defer {
            if scanRequested { Task { await runRequestedScan() } }
        }
        problems = []
        progress = nil
        let opened: (library: MediaLibrary, worker: LibraryIngestWorker, history: CopyHistory)?
        do {
            opened = isStationMode ? nil : try openLibrary()
        } catch {
            problems = ["The library could not be opened: \(error.localizedDescription)"]
            stage = items.isEmpty ? .idle : .listed
            return
        }
        let destination = isStationMode ? nil : self.destination
        let history = opened?.history ?? stationHistory
        let storage: StorageIndex? = destination.map { folder in StorageIndex(folder: folder) }
        var found: [TransferItem] = []
        for source in tickedSources {
            stage = .scanning("Looking at \(source.name)")
            switch source.kind {
            case .folder:
                let catalog = opened?.library.catalog
                found += await Task.detached(priority: .userInitiated) {
                    TransferPlanner.scan(source, destination: destination, history: history, catalog: catalog, storage: storage)
                }.value
            case .device:
                let cameraID = String(source.id.dropFirst("camera:".count))
                do {
                    let clips = try await phones.clips(on: cameraID)
                    found += TransferPlanner.deviceItems(source, files: clips.map { (name: $0.name, size: $0.size, date: $0.date) },
                                                         destination: destination, history: history)
                } catch {
                    problems.append(error.localizedDescription)
                }
            }
        }
        thumbnails.reset()
        items = found
        chosen = Set(found.filter { item in
            previousIDs.contains(item.id) ? previousSelection.contains(item.id) : item.history.isNew
        }.map(\.id))
        listIsStale = scanRequested
        stage = .listed
    }

    // MARK: Copying

    func copy() {
        guard canCopy else { return }
        let opened: (library: MediaLibrary, worker: LibraryIngestWorker, history: CopyHistory)?
        let chosenClips = items.filter { chosen.contains($0.id) }
        let clips: [TransferItem]
        let stationTransfer: IngestStationTransfer?
        do {
            if let station {
                opened = nil
                let batches = try station.plan(chosenClips, assignments: stationAssignments)
                stationTransfer = try IngestStationTransfer(station: station, batches: batches)
                clips = batches.flatMap(\.items)
                let paths = Dictionary(uniqueKeysWithValues: clips.map { ($0.id, $0.destinationPath) })
                for i in items.indices where paths.keys.contains(items[i].id) {
                    items[i].destinationPath = paths[items[i].id] ?? nil
                }
            } else {
                opened = try openLibrary()
                clips = chosenClips
                stationTransfer = nil
            }
        } catch {
            problems = [error.localizedDescription]
            return
        }
        if stage != .finished { batchAssetIDs = [] }
        batchLibrary = opened?.library
        lastRunMadeProxies = !isStationMode && makesProxies
        stage = .copying
        isStopping = false
        problems = []
        // Copying and rendering a card can take hours: the Mac must not sleep part-way.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: isStationMode ? "Copying and verifying original media" : "Copying footage and making proxies")
        let phones = self.phones
        let stationCopy: TransferRunner.StationCopy?
        let seal: (@Sendable () async -> [String])?
        if let stationTransfer {
            stationCopy = { item, fetch, progress in try await stationTransfer.copy(item, fetch: fetch, progress: progress) }
            seal = { await stationTransfer.seal() }
        } else {
            stationCopy = nil
            seal = nil
        }
        let privateBatch = stationTransfer != nil
        let runner = TransferRunner(items: clips, history: opened?.history ?? stationHistory, worker: opened?.worker,
                                    verifiedFetch: { item, path, progress in
            guard case .device(let name) = item.origin else { throw PackageError.cannotWrite("Expected a camera clip.") }
            return try await phones.fetch(cameraID: String(item.sourceID.dropFirst("camera:".count)), clip: name, size: item.size,
                                          to: path, privateBatch: privateBatch, progress: progress)
        }, stationCopy: stationCopy, sealStationBatches: seal, onProgress: { [weak self] progress in
            Task { @MainActor in self?.progress = progress }
        })
        self.runner = runner
        Task {
            let result = await runner.run()
            self.progress = result
            self.problems += result.stationProblems
            self.batchAssetIDs.formUnion(result.cataloguedAssetIDs.values)
            for index in self.items.indices {
                let item = self.items[index]
                if item.destinationPath != nil, let checkedPath = result.checkedPaths[item.id] {
                    self.items[index].history = .atDestination(checkedPath)
                } else if case .failed = result.phases[item.id] {
                    self.items[index].refreshCameraDestinationSpace()
                }
            }
            if !result.cataloguedAssetIDs.isEmpty {
                DistributedNotificationCenter.default().postNotificationName(
                    AppNames.catalogDidChange, object: nil,
                    userInfo: nil, deliverImmediately: true)
            }
            self.runner = nil
            self.stage = .finished
            self.isStopping = false
            if let activity = self.activity { ProcessInfo.processInfo.endActivity(activity) }
            self.activity = nil
            // What failed stays ticked, so Copy runs just those again.
            self.chosen = Set(result.phases.compactMap { id, phase in
                if case .failed = phase { return id } else { return nil }
            })
            _ = NSApp.requestUserAttention(.informationalRequest)
            await self.runRequestedScan()
        }
    }

    func sendProxies(to target: EditorTarget) {
        guard let batchLibrary else { return }
        do {
            let assets = try batchAssetIDs.sorted().compactMap { try batchLibrary.catalog.asset(id: $0) }
            let clips = batchLibrary.editorClips(for: assets)
            guard clips.contains(where: { $0.proxyPath != nil }) else {
                problems = ["This batch has no verified editorial proxies to export."]
                return
            }
            guard try EditorHandoff.save(clips, target: target, media: .proxies,
                                         collectionName: "StradaXR Ingest") else { return }
            let missing = clips.filter { $0.proxyPath == nil }.count
            if missing > 0 { problems = ["\(missing) video clips have no verified editorial proxy and were left out."] }
        } catch {
            problems = [error.localizedDescription]
        }
    }

    /// Clips being copied are finished; nothing more is started.
    func stop() {
        guard let runner else { return }
        isStopping = true
        Task { await runner.cancel() }
    }

    func phase(of item: TransferItem) -> TransferRunner.Phase? { progress?.phases[item.id] }
}
