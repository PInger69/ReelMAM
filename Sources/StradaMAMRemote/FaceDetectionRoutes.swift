// Apple platforms only: this code is built on CryptoKit, Network and Security.
#if canImport(CryptoKit) && canImport(Network)
import Foundation
import Darwin
import GRDB
import StradaMAMCore

extension RemoteAPI {
    func faceRoute(_ parts: [String], _ request: HTTPRequest, grant: EditorGrant) throws -> HTTPResponse {
        switch parts {
        case ["cast", "scan-project"]:
            guard let studioCast, let projects, let project = activeProject, projectOwner != nil, grant.initials != nil else {
                return .error(403, "studio project owner access required")
            }
            guard request.method == "POST" else { return .error(405, "use POST") }
            try projects.enableFaceIndexing(project.id)
            return json(["started": studioCast.startProject(catalog: catalog, roots: proxyRoots)])
        case ["cast", "appearances"], ["cast", "label-appearance"], ["cast","prepare-identities"], ["cast","trial"], ["cast","conflicts"]:
            guard let studioCast, activeProject != nil, projectOwner != nil else {
                return .error(403, "studio project owner access required")
            }
            let q = request.query
            let allowed = try studioCast.visibleScans(catalog: catalog, roots: proxyRoots,
                        identityAsset: parts.last == "conflicts" ? q["asset"] : nil).allowed
            switch parts.last {
            case "appearances":
                guard let person=q["person"] else { return .error(400,"Choose a person.") }
                return json(try catalog.faceAppearances(person:person,clip:q["clip"] ?? "",offset:max(0,Int(q["offset"] ?? "") ?? 0),
                    allowed:allowed,newClips:q["newClips"]=="1",assetID:q["asset"],samples:q["samples"]=="1"))
            case "conflicts":
                guard request.method == "GET" || request.method == "HEAD" else { return .error(405,"use GET") }
                struct ConflictPage: Encodable {
                    let review: CastLabelReview
                    let worker: StudioFaceIdentityWorker.Progress?
                }
                return json(ConflictPage(review:try catalog.castLabelConflicts(asset:q["asset"],allowed:allowed),
                                         worker:try studioCast.identityWorker?.progress(catalog:catalog,allowed:allowed)))
            case "trial":
                return json(try catalog.faceTrial(allowed:allowed))
            case "prepare-identities":
                guard request.method == "POST" else { return .error(405,"use POST") }
                guard let worker=studioCast.identityWorker else { return .error(503,"SFace worker unavailable.") }
                worker.start(catalog:catalog,allowed:allowed)
                return json(try worker.progress(catalog:catalog,allowed:allowed))
            default:
                guard request.method == "POST" else { return .error(405,"use POST") }
                guard grant.initials != nil else { return .error(428,"Set your initials before labeling an appearance.") }
                guard let id=q["portrait"], let previous=q["previous"], let previousName=q["previousName"],
                      let name=q["name"]?.trimmingCharacters(in:.whitespacesAndNewlines), !name.isEmpty,
                      name.count<=100, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                else { return .error(400,"Choose an appearance and enter a name of up to 100 characters.") }
                guard let person=try catalog.labelAppearance(id:id,previous:previous,previousName:previousName,target:q["target"],name:name,allowed:allowed,
                    expectedConfirmed:q["confirmed"].map { $0 == "1" })
                else { return .error(409,"This appearance changed or the name is shared. Reopen its appearances and select the intended cast entry.") }
                studioCast.identityWorker?.start(catalog:catalog,allowed:allowed)
                return json(person)
            }
        case ["cast", "matches"], ["cast", "review-match"]:
            guard let studioCast, activeProject != nil, projectOwner != nil else {
                return .error(403, "studio project owner access required")
            }
            let q = request.query
            guard let target = q["target"] else { return .error(400, "Choose a named person.") }
            let allowed = try studioCast.visibleScans(catalog: catalog, roots: proxyRoots).allowed
            if parts.last == "matches" {
                guard request.method == "GET" || request.method == "HEAD" else { return .error(405, "use GET") }
                guard let page = try catalog.faceMatches(target: target, allowedRevisions: allowed)
                else { return .error(404, "This person is no longer available in this project.") }
                struct Review: Encodable {
                    let name: String
                    let references: Int
                    let matches: [FaceAppearance]
                    let worker: StudioFaceIdentityWorker.Progress?
                }
                return json(Review(name:page.name,references:page.references,matches:page.matches,
                                   worker:try studioCast.identityWorker?.progress(catalog:catalog,allowed:allowed)))
            }
            guard request.method == "POST" else { return .error(405, "use POST") }
            guard grant.initials != nil else { return .error(428,"Set your initials before reviewing a match.") }
            guard let candidate = q["candidate"], let portrait = q["portrait"], let name = q["name"],
                  let decision = q["decision"], ["confirm","dismiss"].contains(decision) else {
                return .error(400, "Choose a match to review.")
            }
            guard try catalog.reviewFaceMatch(target: target, name: name, candidate: candidate, portrait: portrait,
                                              previousName: q["previousName"] ?? "", confirm: decision == "confirm", allowedRevisions: allowed)
            else { return .error(409, "This suggestion changed. Check again for current matches.") }
            return json(["saved": true])
        case ["cast", "people"]:
            guard let studioCast, grant.initials != nil || (activeProject != nil && projectOwner != nil) else { return .error(403, "studio access required") }
            return json(try studioCast.people(catalog: catalog, roots: proxyRoots, named: request.query["named"] == "1",
                        offset: min(max(0, Int(request.query["offset"] ?? "") ?? 0), 10_000_000),
                        limit: min(max(1, Int(request.query["limit"] ?? "") ?? 36), 72),
                        automaticIndexing: activeProject?.indexFacesAutomatically == true))
        case ["cast", "portrait"]:
            guard let studioCast, grant.initials != nil || (activeProject != nil && projectOwner != nil) else { return .error(403, "studio access required") }
            guard let id = request.query["id"], let jpg = try studioCast.portrait(id, catalog: catalog, roots: proxyRoots) else {
                return .error(404, "portrait unavailable")
            }
            return HTTPResponse(status: 200, headers: [("Content-Type", "image/jpeg"), ("Cache-Control", "private, no-store")],
                                body: request.method == "HEAD" ? .headOnly(length: UInt64(jpg.count)) : .data(jpg))
        case ["cast", "scan"], ["cast", "name"]:
            guard let studioCast, grant.initials != nil else { return .error(403, "studio access required") }
            guard request.method == "POST" else { return .error(405, "use POST") }
            guard let id = request.query["asset"], let a = try catalog.asset(id: id),
                  let proxyID = try summaries(for: [a]).first?.proxy?.id,
                  let proxy = try catalog.db.read({ try ProxyRecord.fetchOne($0, key: proxyID) })
            else { return .error(404, "verified proxy unavailable") }
            if parts.last == "scan" {
                if !studioCast.status(id).busy, !studioCast.start(asset: a, proxy: proxy, catalog: catalog, roots: proxyRoots) {
                    return .error(409, "Another clip is being scanned. Try again when it finishes.")
                }
                return json(studioCast.status(id))
            }
            guard let person = request.query["person"], let old = request.query["previous"],
                  let raw = request.query["name"] else { return .error(400, "choose a face and enter a name") }
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.count <= 100, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return .error(400, "enter a name of up to 100 characters") }
            let choice: FaceNameChoice
            if let target = request.query["link"] { choice = .samePerson(target) }
            else { choice = request.query["separate"] == "1" ? .differentPerson : .ask }
            do {
                let portrait = request.query["portrait"]
                if let portrait, try studioCast.portrait(portrait, catalog: catalog, roots: proxyRoots) == nil {
                    return .error(409, "This portrait changed. Refresh Find faces and try again.")
                }
                guard let saved = try catalog.savedFacePerson(assetID: id, personID: person, previous: old, name: name, choice: choice, confirmedPortrait: portrait)
                else { return .error(409, "This name changed. Refresh Find faces and try again.") }
                if activeProject != nil, saved.name != nil, portrait != nil, let worker = studioCast.identityWorker,
                   let allowed = try? studioCast.visibleScans(catalog: catalog, roots: proxyRoots).allowed {
                    worker.start(catalog: catalog, allowed: allowed)
                }
                struct NameResult: Encodable { let saved: Bool; let person: String; let name: String? }
                return json(NameResult(saved: true, person: saved.id, name: saved.name))
            } catch let conflict as ExistingCastName {
                var response = json(["error": conflict.localizedDescription, "existingPerson": conflict.personID])
                response.status = 409
                return response
            }
        default: return .error(404, "unknown face action")
        }
    }
}
#endif
