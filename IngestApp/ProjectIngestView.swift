import AppKit
import CryptoKit
import StradaMAMCore
import StradaMAMMedia
import SwiftUI

/// Project mode shares the dedicated app's camera connection and verified offload engine.
struct ProjectIngestView: View {
    let link: SAMIngestLink
    let phones: PhoneCameras
    @Environment(\.dismiss) private var dismiss
    @State private var connection: SAMProjectIngest?
    @State private var items: [TransferItem] = []
    @State private var selected = Set<String>()
    @State private var library = ""
    @State private var message = "Connecting to the project…"
    @State private var failures: [String] = []
    @State private var folders: [String] = []
    private var folderKey: String { "projectSourceFolders." + link.host.absoluteString + "." + link.project.uuidString }
    @State private var busy = false
    @State private var stop = false
    @State private var ready = false
    @AppStorage("samWorkstationUUID") private var workstation = ""

    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            Text("StradaXR Ingest").font(.title.bold())
            Text([connection?.name, link.host.absoluteString].compactMap { $0 }.joined(separator:"  ·  "))
                .textSelection(.enabled)
            if connection != nil {
                HStack {
                    Button("Add Files or Folders…") { chooseFolders() }
                    Menu("Add iPhone") {
                        ForEach(phones.cameras) { camera in
                            Button(camera.name) { Task { await addPhone(camera) } }
                        }
                    }.fixedSize().disabled(phones.cameras.isEmpty)
                    Spacer()
                    Button("Select All") { selected = Set(items.map(\.id)) }.disabled(items.isEmpty)
                    Button("Clear Selection") { selected.removeAll() }.disabled(selected.isEmpty)
                }.disabled(busy)
                if !folders.isEmpty {
                    DisclosureGroup("Source folders (\(folders.count))") {
                        ScrollView {
                            ForEach(folders,id:\.self) { path in
                                HStack {
                                    Text(path).lineLimit(1).truncationMode(.middle).help(path)
                                    Spacer()
                                    Button("List Clips") { listSources([URL(fileURLWithPath:path)]) }
                                    Button("Remove") {
                                        folders.removeAll { $0 == path }
                                        UserDefaults.standard.set(folders,forKey:folderKey)
                                        let ids = Set(items.filter { $0.sourceID == TransferSource.folder(path).id }.map(\.id))
                                        items.removeAll { ids.contains($0.id) }
                                        selected.subtract(ids)
                                    }
                                }
                            }
                        }.frame(maxHeight:90)
                    }.disabled(busy)
                }
                Picker("Originals",selection:$library) {
                    Text("Leave in place").tag("")
                    ForEach(["XR","XRTERRA-NAS"],id:\.self) { Text("Verified copy to " + $0).tag($0) }
                }.disabled(busy)
                if !library.isEmpty, let connection {
                    Text("/Volumes/" + library + "/SAM Originals/" + connection.project).font(.caption).textSelection(.enabled)
                }
                List(items) { item in
                    Toggle(isOn:Binding(get:{ selected.contains(item.id) },set:{ if $0 { selected.insert(item.id) } else { selected.remove(item.id) } })) {
                        HStack {
                            Text(item.relativePath).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(item.sourceName).foregroundStyle(.secondary)
                            Text(ByteCountFormatter.string(fromByteCount:item.size, countStyle:.file))
                        }
                    }.toggleStyle(.checkbox)
                }.disabled(busy)
            }
            Text(message).textSelection(.enabled)
            if !failures.isEmpty { ScrollView { Text(failures.joined(separator:"\n")).textSelection(.enabled) }.frame(maxHeight:75) }
            HStack {
                Button("Close") { dismiss() }.disabled(busy)
                Spacer()
                if busy {
                    Button(stop ? "Stopping…" : "Stop After Current Clip") { stop = true }.disabled(stop)
                } else if connection != nil && !ready {
                    Button("Check Host Storage") { Task { await checkStorage() } }
                } else if !selected.isEmpty && ready {
                    Button("Ingest \(selected.count) Selected") { Task { await run() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22).frame(minWidth:720,minHeight:480)
        .interactiveDismissDisabled(busy)
        .task {
            do {
                connection = try await SAMProjectIngest.connect(link)
                folders = UserDefaults.standard.stringArray(forKey:folderKey) ?? []
                if link.host.scheme == "https" { UserDefaults.standard.set(link.host.absoluteString, forKey:"samProjectHost") }
                if UUID(uuidString:workstation) == nil { workstation = UUID().uuidString }
                await checkStorage()
            } catch { message = error.localizedDescription }
        }
    }
    private func checkStorage() async {
        guard let connection else { return }
        do {
            try await connection.checkStorage()
            ready = true
            message = "Choose footage to ingest into " + connection.name + "."
        } catch { ready = false; message = error.localizedDescription }
    }
    private func append(_ clips: [TransferItem]) {
        var known = Set(items.map(\.id))
        for clip in clips where known.insert(clip.id).inserted {
            items.append(clip)
            selected.insert(clip.id)
        }
    }
    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        for url in urls where (try? url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true && !folders.contains(url.path) {
            folders.append(url.path)
        }
        UserDefaults.standard.set(folders,forKey:folderKey)
        listSources(urls)
    }
    private func listSources(_ urls: [URL]) {
        guard urls.allSatisfy({ FileManager.default.isReadableFile(atPath:$0.path) }) else {
            message = "This source is offline or unreadable. Reconnect it and list its clips again."
            return
        }
        busy = true
        message = "Listing selected footage…"
        Task {
            let files = await Task.detached(priority:.utility) {
                urls.flatMap { url -> [TransferItem] in
                    if (try? url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true {
                        return TransferPlanner.scan(.folder(url.path), destination:nil, history:nil, catalog:nil, storage:nil)
                    }
                    guard !MediaLibrary.mediaFiles(at:url.path).isEmpty,
                          let size = try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize else { return [] }
                    return [TransferPlanner.selectedFile(url, size:Int64(size))]
                }
            }.value
            append(files)
            message = "\(items.count) clips listed."
            busy = false
            stop = false
        }
    }
    private func addPhone(_ camera: PhoneCameras.Camera) async {
        busy = true
        defer { busy = false; stop = false }
        do {
            let files = try await phones.clips(on:camera.id)
            let source = TransferSource(id:"camera:" + camera.id, name:camera.name, kind:.device)
            append(TransferPlanner.deviceItems(source, files:files.map { ($0.name,$0.size,$0.date) }, destination:nil, history:nil))
            message = "Choose a verified library copy for iPhone clips. The originals stay on the phone."
        } catch { message = error.localizedDescription }
    }
    private func run() async {
        guard let connection, let station = UUID(uuidString:workstation), !busy else { return }
        let batch = items.filter { selected.contains($0.id) }
        guard !library.isEmpty || !batch.contains(where:{ $0.sourcePath == nil }) else {
            message = "Choose XR or XRTERRA-NAS for the iPhone offload."
            return
        }
        busy = true
        stop = false
        failures = []
        let activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],reason:"Ingesting S.A.M. footage")
        defer { busy = false; ProcessInfo.processInfo.endActivity(activity) }
        do { try await connection.checkStorage() } catch { ready = false; message = error.localizedDescription; return }
        var complete = 0
        for item in batch {
            if stop { break }
            do {
                let report: @Sendable (String) -> Void = { text in
                    Task { @MainActor in self.message = item.name + " · " + text }
                }
                let path: String
                if library.isEmpty, let original = item.sourcePath { path = original }
                else {
                    let destination = try Self.destination(item, library:library, project:connection.project, station:station)
                    let update: @Sendable (Int64) async -> Void = { bytes in
                        let percent = Int(100 * Double(bytes) / (2 * Double(max(item.size,1))))
                        await MainActor.run { self.message = item.name + " · Copy and read-back \(percent)%" }
                    }
                    switch item.origin {
                    case .device(let name):
                        _ = try await phones.fetch(cameraID:String(item.sourceID.dropFirst("camera:".count)),clip:name,size:item.size,to:destination.path,progress:update)
                    case .file(let original):
                        try await Self.copyFile(URL(fileURLWithPath:original), to:destination, progress:update)
                        for sidecar in item.sidecars {
                            let url = URL(fileURLWithPath:sidecar)
                            try await Self.copyFile(url, to:destination.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent), progress:{_ in})
                        }
                    }
                    path = destination.path
                }
                _ = try await connection.publish(path:path, workstation:station, progress:report)
                selected.remove(item.id)
                complete += 1
            } catch { failures.append(item.name + " · " + error.localizedDescription) }
        }
        message = "\(complete) of \(batch.count) saved to \(connection.name)." + (failures.isEmpty ? "" : " Failed clips remain selected.")
    }
    private static func destination(_ item: TransferItem, library: String, project: String, station: UUID) throws -> URL {
        let volume = URL(fileURLWithPath:"/Volumes/" + library)
        guard ["XR","XRTERRA-NAS"].contains(library), UUID(uuidString:project) != nil,
              (try? volume.resourceValues(forKeys:[.volumeURLKey]).volume?.standardizedFileURL.path) == volume.path else {
            throw IngestProblem("Mount the selected library on this Mac before copying.")
        }
        let source = SHA256.hash(data:Data((station.uuidString + item.sourceID).utf8)).prefix(8).map { String(format:"%02x",$0) }.joined()
        let root = volume.appendingPathComponent("SAM Originals").appendingPathComponent(project)
        let target = root.appendingPathComponent(source).appendingPathComponent(item.sourceName.replacingOccurrences(of:"/",with:"_")).appendingPathComponent(item.relativePath)
        guard target.standardizedFileURL.resolvingSymlinksInPath().path == target.path,
              target.path.hasPrefix(root.path + "/") else { throw IngestProblem("Invalid library destination.") }
        try FileManager.default.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
        return target
    }
    nonisolated private static func copyFile(_ url: URL, to target: URL, progress: @escaping @Sendable (Int64) async -> Void) async throws {
        let input = try FileHandle(forReadingFrom:url)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        _ = try await VerifiedCameraCopy.copy(to:target.path,size:Int64(size),read:{ offset,count in
            try input.seek(toOffset:UInt64(offset))
            return try input.read(upToCount:count) ?? Data()
        },progress:progress)
        guard try input.seekToEnd() == size else { throw IngestProblem("Source size changed during copy.") }
    }
}
