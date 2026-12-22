#if os(macOS)
import Foundation
import StradaMAMAI
import StradaMAMCore

/// Tags every project's clips and stills in the background, a few at a time. It reads only pictures
/// saved in the catalogue, so it never touches shared storage and resumes where it stopped.
actor PictureTagBackfill {
    typealias Look = @Sendable (Data) throws -> PictureTagger.Findings
    private let look: Look
    /// Loading Apple's models can take most of a minute the first time. On its own thread, that never
    /// holds up the shared ones that dialogue, streaming and page requests run on.
    private let thread = DispatchQueue(label: "sam.picture-tags", qos: .background)
    private var running = false
    private var queue: [String: [PictureTagWork]] = [:]
    private var nextSweep: [String: Date] = [:]
    private var failed: Set<String> = []

    init(look: @escaping Look = PictureTagger.look) { self.look = look }

    /// Returns whether any clip was done, so the caller knows to come straight back.
    func run(projects: StudioProjects, batch: Int = 4) async throws -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        var advanced = false
        for project in try projects.projects() {
            try Task.checkCancellation(); try HostQuiesce.check()
            do {
                let catalog = try projects.catalog(project.id)
                if queue[project.id]?.isEmpty ?? true {
                    guard nextSweep[project.id] ?? .distantPast <= Date() else { continue }
                    queue[project.id] = try catalog.pendingPictureTags(model: PictureTagger.model).reversed()
                    // Finding what is due reads every poster's entry, so a project that is up to date rests longer.
                    let caughtUp = queue[project.id]?.isEmpty ?? true
                    nextSweep[project.id] = Date().addingTimeInterval(caughtUp ? 600 : 0)
                    failed.remove(project.id)
                }
                defer { if failed.contains(project.id) { nextSweep[project.id] = Date().addingTimeInterval(600) } }
                for _ in 0..<batch {
                    guard let work = queue[project.id]?.popLast() else { break }
                    do {
                        try await tag(work, in: catalog)
                        advanced = true
                    } catch let error where error is CancellationError || error is HostQuiesce.Stopping {
                        throw error
                    } catch {
                        // The other clips go on; this one is tried again after a rest.
                        NSLog("S.A.M. picture tags for clip %@: %@", work.assetID, error.localizedDescription)
                        failed.insert(project.id)
                    }
                }
            } catch let error where error is CancellationError || error is HostQuiesce.Stopping {
                throw error
            } catch {
                NSLog("S.A.M. picture tags %@: %@", project.id, error.localizedDescription)
                queue[project.id] = nil
                nextSweep[project.id] = Date().addingTimeInterval(60)
            }
        }
        return advanced
    }

    private func seen(_ jpeg: Data) async throws -> PictureTagger.Findings {
        try await withCheckedThrowingContinuation { reply in
            thread.async { [look] in reply.resume(with: Result { try look(jpeg) }) }
        }
    }

    private func tag(_ work: PictureTagWork, in catalog: Catalog) async throws {
        guard let asset = try catalog.asset(id: work.assetID) else { return }
        let plan = try work.proxyID.map { try catalog.pictureTagFrames(proxyID: $0, asset: asset) }
        let frames: [Int?] = plan?.frames ?? [nil]
        var labels: [FrameLabel] = [], texts: [FrameLabel] = [], problem: String?
        for frame in frames {
            try Task.checkCancellation(); try HostQuiesce.check()
            guard let jpeg = try catalog.pictureTagImage(work, frame: frame) else { continue }
            do {
                let found = try await seen(jpeg), time = asset.frameRate.seconds(forFrames: frame ?? 0)
                labels += found.labels.map { FrameLabel(label: $0.name, confidence: $0.confidence, timeSeconds: time) }
                texts += found.texts.map { FrameLabel(label: $0.name, confidence: $0.confidence, timeSeconds: time) }
            } catch is PictureTagger.DamagedPicture { problem = "The saved picture could not be opened." }
        }
        // A poster says what is in the clip, not when, so its tags carry no length.
        let interval = plan?.interval ?? 0
        var tags = TagBuilder.ranges(assetID: asset.id, kind: .label, samples: labels, sampleInterval: interval, maxGap: interval * 2.5)
            + TagBuilder.ranges(assetID: asset.id, kind: .text, samples: texts, sampleInterval: interval, maxGap: interval * 2.5)
                .sorted { $0.confidence > $1.confidence }.prefix(60)
        for index in tags.indices { tags[index].endSeconds = max(tags[index].startSeconds, min(tags[index].endSeconds, asset.durationSeconds)) }
        try catalog.savePictureTags(tags, for: work, problem: problem)
    }
}
#endif
