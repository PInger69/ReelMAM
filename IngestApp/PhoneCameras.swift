import Foundation
import ImageCaptureCore
import Observation
import StradaMAMCore
import StradaMAMMedia
import UniformTypeIdentifiers

/// iPhones and cameras connected by cable. They do not appear as volumes, so their clips are
/// listed and fetched through the system's camera import service, the one Image Capture uses.
@MainActor
@Observable
final class PhoneCameras: NSObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    struct Camera: Identifiable, Hashable {
        var id: String
        var name: String
        /// Where it is on the USB bus, to find how fast it is connected.
        var locationID: Int
    }

    struct Clip: Sendable {
        var name: String
        var size: Int64
        var date: Date?
    }

    enum ImportError: LocalizedError {
        case notConnected(String)
        case locked(String)
        case noAnswer(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notConnected(let name): return "\(name) is not connected any more."
            case .locked(let name): return "\(name) is restricting media access. Unlock it and tap Trust if prompted. Ingest will scan automatically."
            case .noAnswer(let name): return "\(name) did not finish listing its media. Keep it connected and unlocked while its library loads."
            case .failed(let reason): return reason
            }
        }
    }

    private(set) var cameras: [Camera] = []
    @ObservationIgnored var onCatalogChange: (() -> Void)?

    @ObservationIgnored private let browser = ICDeviceBrowser()
    @ObservationIgnored private var devices: [String: ICCameraDevice] = [:]
    @ObservationIgnored private var whenReady: [String: [(Result<Void, Error>) -> Void]] = [:]
    @ObservationIgnored private var ready: Set<String> = []
    // Discovery can report restricted even after Image Capture delivers the newer unlock event.
    @ObservationIgnored private var reportedRestriction: [String: Bool] = [:]

    private func mediaIsRestricted(_ device: ICCameraDevice) -> Bool {
        reportedRestriction[Self.key(device)] ?? device.isAccessRestrictedAppleDevice
    }

    @ObservationIgnored private var files: [String: [String: ICCameraFile]] = [:]
    @ObservationIgnored private var thumbnailWaiters: [ObjectIdentifier: [(CGImage?) -> Void]] = [:]

    override init() {
        super.init()
        browser.delegate = self
        let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        if let wanted = ICDeviceTypeMask(rawValue: mask) { browser.browsedDeviceTypeMask = wanted }
        browser.start()
    }

    private static func key(_ device: ICDevice) -> String {
        device.uuidString ?? device.name ?? "camera"
    }

    private func refresh() {
        cameras = devices.map { Camera(id: $0.key, name: $0.value.name ?? "Camera", locationID: Int($0.value.usbLocationID)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        onCatalogChange?()
    }

    // MARK: Listing and fetching

    /// Videos followed by still images from the complete device catalog.
    func clips(on cameraID: String) async throws -> [Clip] {
        guard let device = devices[cameraID] else { throw ImportError.notConnected(name(of: cameraID)) }
        try await open(device, name: device.name ?? "The camera")
        // Every file the device lists, from its flat media list and by walking its folders, in
        // case one of the two leaves files out.
        var all: [ICCameraFile] = (device.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        // The same file can come back from both, as two different objects: one entry per name and size.
        func key(_ file: ICCameraFile) -> String {
            var components = [file.name ?? ""]
            var folder = file.parentFolder
            while let parent = folder {
                if let name = parent.name, !name.isEmpty { components.append(name) }
                folder = parent.parentFolder
            }
            return components.reversed().joined(separator: "/")
        }
        var seen: Set<String> = []
        all = all.filter { seen.insert(key($0)).inserted }
        func walk(_ items: [ICCameraItem]?) {
            for item in items ?? [] {
                if let folder = item as? ICCameraFolder {
                    walk(folder.contents)
                } else if let file = item as? ICCameraFile, seen.insert(key(file)).inserted {
                    all.append(file)
                }
            }
        }
        walk(device.contents)
        let videos = all.filter { Self.isVideo($0) && !FormatIdentity.isAudio($0.name ?? "") }
        let images = all.filter { FormatIdentity.isImage($0.name ?? "") }
        let audio = all.filter { FormatIdentity.isAudio($0.name ?? "") }
        let media = videos + images + audio
        let byName = Dictionary(grouping: media, by: { $0.name?.lowercased() ?? "" })
        var listed: [String: ICCameraFile] = [:]
        let clips = media.compactMap { file -> Clip? in
            guard let name = file.name, !name.isEmpty else { return nil }
            let path = byName[name.lowercased(), default: []].count > 1 ? key(file) : name
            guard path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
            listed[path] = file
            return Clip(name: path, size: Int64(file.fileSize), date: file.creationDate)
        }
        files[cameraID] = listed
        return clips
    }

    /// The media module writes and verifies each chunk before publishing a finished movie.
    func fetch(cameraID: String, clip name: String, size: Int64, to path: String,
               privateBatch: Bool = false,
               progress: @escaping @Sendable (Int64) async -> Void) async throws -> String {
        guard let device = devices[cameraID], let file = files[cameraID]?[name] else {
            throw ImportError.notConnected(self.name(of: cameraID))
        }
        guard file.fileSize == size else { throw ImportError.failed("The camera file size changed. Scan the device again.") }
        return try await VerifiedCameraCopy.copy(to: path, size: size, privateBatch: privateBatch, read: { offset, length in
            try await self.read(file, from: device, id: cameraID, offset: offset, length: length)
        }, progress: progress)
    }

    /// The thumbnail the device keeps for a clip listed by the last scan, asked for if it has not come yet.
    func thumbnail(cameraID: String, clip name: String) async -> CGImage? {
        guard let file = files[cameraID]?[name] else { return nil }
        if let image = file.thumbnail { return image }
        let id = ObjectIdentifier(file)
        return await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
            var answered = false
            let answer: (CGImage?) -> Void = { image in
                guard !answered else { return }
                answered = true
                continuation.resume(returning: image)
            }
            let first = thumbnailWaiters[id] == nil
            thumbnailWaiters[id, default: []].append(answer)
            if first { file.requestThumbnail() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { answer(nil) }
        }
    }

    private func name(of cameraID: String) -> String {
        cameras.first { $0.id == cameraID }?.name ?? "The camera"
    }

    private func open(_ device: ICCameraDevice, name: String) async throws {
        let id = Self.key(device)
        guard !mediaIsRestricted(device) else { throw ImportError.locked(name) }
        if device.hasOpenSession,
           ready.contains(id) || device.contentCatalogPercentCompleted >= 100 {
            ready.insert(id)
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var answered = false
            let answer: (Result<Void, Error>) -> Void = { result in
                guard !answered else { return }
                answered = true
                continuation.resume(with: result)
            }
            let needsSession = whenReady[id] == nil
            whenReady[id, default: []].append(answer)
            if needsSession {
                if !device.hasOpenSession { device.requestOpenSession() }
            }
            // Distinguish a real access restriction from a catalog that never finished.
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
                guard !answered, let self, self.devices[id] === device else { return }
                if !self.mediaIsRestricted(device) && device.hasOpenSession && device.contentCatalogPercentCompleted >= 100 {
                    self.finishOpening(device, .success(()))
                } else {
                    self.finishOpening(device, .failure(self.mediaIsRestricted(device) ? ImportError.locked(name) : ImportError.noAnswer(name)))
                }
            }
        }
    }

    @ObservationIgnored private var readGates: [String: CameraReadGate] = [:]

    private func read(_ file: ICCameraFile, from device: ICCameraDevice, id: String,
                      offset: Int64, length: Int) async throws -> Data {
        guard devices[id] === device else { throw ImportError.notConnected(device.name ?? "Camera") }
        guard !mediaIsRestricted(device) else { throw ImportError.locked(device.name ?? "Camera") }
        let gate: CameraReadGate
        if let open = readGates[id] { gate = open }
        else { gate = CameraReadGate(); readGates[id] = gate }
        return try await gate.read(at: offset) { reply in
            file.requestReadData(atOffset: offset, length: Int64(length), completion: reply)
        }
    }

    private static func isVideo(_ file: ICCameraFile) -> Bool {
        if let uti = file.uti, let type = UTType(uti), type.conforms(to: .movie) || type.conforms(to: .video) { return true }
        let ext = ((file.name ?? "") as NSString).pathExtension.lowercased()
        return ["mov", "mp4", "m4v", "mxf", "braw"].contains(ext)
    }

    private func finishOpening(_ device: ICDevice, _ result: Result<Void, Error>) {
        let id = Self.key(device)
        if case .success = result { ready.insert(id) }
        let waiting = whenReady.removeValue(forKey: id) ?? []
        waiting.forEach { $0(result) }
    }

    // MARK: Delegate callbacks
    //
    // Image Capture calls these on whatever thread it likes (thumbnails arrive on a background
    // one). Each is taken on the main thread before it touches this object's state.

    nonisolated private func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }

    // MARK: ICDeviceBrowserDelegate

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        onMain {
            guard let camera = device as? ICCameraDevice else { return }
            let id = Self.key(device)
            if let previous = self.devices[id], previous !== camera {
                self.disconnected(previous)
            }
            self.devices[id] = camera
            // The phone can unlock between discovery and the first Scan.
            camera.delegate = self
            self.refresh()
        }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        onMain {
            guard self.devices[Self.key(device)] === device else { return }
            self.disconnected(device)
            self.refresh()
        }
    }

    private func disconnected(_ device: ICDevice) {
        let id = Self.key(device)
        readGates.removeValue(forKey: id)?.close(ImportError.notConnected(device.name ?? "Camera"))
        devices[id] = nil
        reportedRestriction[id] = nil
        files[id] = nil
        ready.remove(id)
        finishOpening(device, .failure(ImportError.notConnected(device.name ?? "The camera")))
    }

    // MARK: ICDeviceDelegate

    nonisolated func didRemove(_ device: ICDevice) {}

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        onMain {
            let id = Self.key(device)
            guard let camera = self.devices[id], camera === device else { return }
            let name = camera.name ?? "The camera"
            if self.mediaIsRestricted(camera) {
                self.finishOpening(camera, .failure(ImportError.locked(name)))
            } else if let error {
                self.finishOpening(camera, .failure(ImportError.failed("\(name) could not be opened: \(error.localizedDescription)")))
            } else if camera.hasOpenSession && camera.contentCatalogPercentCompleted >= 100 {
                self.finishOpening(camera, .success(()))
            }
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        onMain {
            let id = Self.key(device)
            if self.devices[id] === device {
                self.ready.remove(id)
                self.readGates.removeValue(forKey: id)?.close(ImportError.failed("The camera session closed. The partial is saved."))
            }
        }
    }

    // MARK: ICCameraDeviceDelegate

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        onMain {
            guard self.devices[Self.key(device)] === device, !self.mediaIsRestricted(device) else { return }
            let wasWaiting = self.whenReady[Self.key(device)] != nil
            self.finishOpening(device, .success(()))
            if !wasWaiting { self.onCatalogChange?() }
        }
    }

    /// End an in-flight catalog request promptly and show the current access state.
    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        onMain {
            let id = Self.key(device)
            guard let camera = self.devices[id], camera === device else { return }
            self.reportedRestriction[id] = true
            let wasWaiting = self.whenReady[id] != nil
            self.ready.remove(id)
            self.files[id] = nil
            self.finishOpening(device, .failure(ImportError.locked(camera.name ?? "The camera")))
            if !wasWaiting { self.onCatalogChange?() }
        }
    }

    /// Continue the same scan when the operating system grants access to the phone.
    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        onMain {
            let id = Self.key(device)
            guard let camera = self.devices[id], camera === device else { return }
            self.reportedRestriction[id] = false
            if camera.hasOpenSession, camera.contentCatalogPercentCompleted >= 100 {
                let wasWaiting = self.whenReady[id] != nil
                self.finishOpening(device, .success(()))
                if !wasWaiting { self.onCatalogChange?() }
            } else if self.whenReady[id] == nil {
                self.onCatalogChange?()
            } else if !camera.hasOpenSession {
                camera.requestOpenSession()
            }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {
        let id = ObjectIdentifier(item)
        let image = thumbnail ?? item.thumbnail
        onMain {
            let waiting = self.thumbnailWaiters.removeValue(forKey: id) ?? []
            waiting.forEach { $0(image) }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        catalogChanged(on: camera)
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        catalogChanged(on: camera)
    }

    nonisolated private func catalogChanged(on camera: ICCameraDevice) {
        onMain {
            if self.devices[Self.key(camera)] === camera, self.ready.contains(Self.key(camera)) { self.onCatalogChange?() }
        }
    }
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
}
