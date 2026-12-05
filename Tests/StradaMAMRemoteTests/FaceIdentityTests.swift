#if os(macOS)
import CryptoKit
import Foundation
import GRDB
import Testing
import StradaMAMCore
import StradaMAMAI
@testable import StradaMAMRemote

@Suite struct FaceIdentityTests {
    @Test func namedReferenceLinksUnknownFacesAcrossClipsAndProtectsUncertainDetections() throws {
        let catalog = try Catalog.inMemory()
        let first = try catalog.save(Asset(sourcePath: "/archive/first.mov", durationFrames: 240))
        let next = try catalog.save(Asset(sourcePath: "/archive/next.mov", durationFrames: 240))
        let hidden = try catalog.save(Asset(sourcePath: "/archive/hidden.mov", durationFrames: 240))
        let person = Person(id: "alex", name: "Alex")
        let competitor = Person(id: "lee", name: "Lee")
        let unknown = Person(id: "unknown")
        func sight(_ db: Database, _ id: String, _ asset: Asset, _ group: Person, _ time: Double, _ vector: [Float]) throws {
            let revision = asset.id
            try FaceSighting(id:id,assetID:asset.id,personID:group.id,timeSeconds:time,x:0,y:0,width:0.3,height:0.3,embedding:Data()).insert(db)
            try db.execute(sql:"INSERT INTO facePicture VALUES (?,?,?)",arguments:[id,revision,Data([1])])
            try db.execute(sql:"INSERT INTO faceIdentityPrint VALUES (?,?,?,?)",arguments:[id,FaceIdentityModel.id,revision,FaceSighting.data(from:vector)])
        }
        try catalog.db.write { db in
            try person.insert(db); try competitor.insert(db); try unknown.insert(db)
            for asset in [first, next, hidden] {
                let proxy = ProxyRecord(assetID: asset.id, path: "/cache/\(asset.id).mov", preset: .h264_720, status: .ready)
                try proxy.insert(db)
                try db.execute(sql:"INSERT INTO faceScan(assetID,proxyID,revision,complete) VALUES (?,?,?,1)",arguments:[asset.id,proxy.id,asset.id])
            }
            try sight(db, "named", first, person, 1, [1,0,0])
            try sight(db, "other-name", first, competitor, 1, [0,1,0])
            try db.execute(sql:"INSERT INTO faceIdentityReference VALUES ('named','alex'),('other-name','lee')")
            try sight(db, "first-repeat", first, unknown, 2, [1,0,0])
            try sight(db, "next-a", next, unknown, 3, [1,0,0])
            try sight(db, "next-b", next, unknown, 4, [1,0,0])
            try sight(db, "uncertain", next, unknown, 5, [0.71,0.71,0])
            try sight(db, "declined", next, unknown, 6, [1,0,0])
            try db.execute(sql:"INSERT INTO declinedFaceMatch VALUES ('alex','declined')")
            try sight(db, "occupied", first, unknown, 1, [1,0,0])
            try sight(db, "collision-a", next, unknown, 7, [1,0,0])
            try sight(db, "collision-b", next, unknown, 7, [1,0,0])
            try sight(db, "hidden-clip", hidden, unknown, 0, [1,0,0])
        }
        let allowed = String(decoding: try JSONEncoder().encode([first.id, next.id]), as: UTF8.self)
        #expect(try catalog.linkRecognizedFaces(allowed: allowed) == 3)
        #expect(try catalog.linkRecognizedFaces(allowed: allowed) == 0)
        let all = try Dictionary(uniqueKeysWithValues: catalog.allFaces().map { ($0.id,$0.personID) })
        for id in ["first-repeat", "next-a", "next-b"] { #expect(all[id] == person.id) }
        for id in ["uncertain", "declined", "occupied", "collision-a", "collision-b", "hidden-clip"] { #expect(all[id] == unknown.id) }
        let linked = try catalog.faceAppearances(person:person.id,clip:"",offset:0,allowed:allowed)
        #expect(Set(linked.items.map(\.asset)) == [first.id,next.id] && linked.items.count == 2)
        #expect(linked.referenceCount == 1 && linked.referenceClips == 1)
        let samples = try catalog.faceAppearances(person:person.id,clip:"",offset:0,allowed:allowed,assetID:next.id,samples:true)
        #expect(samples.items.map(\.portrait) == ["next-a", "next-b"])
        let indexed = try catalog.db.read { db in
            try String.fetchSet(db, sql:"SELECT assetID FROM searchIndex WHERE kind='person' AND text MATCH 'Alex'")
        }
        #expect(indexed == [first.id,next.id])
    }

    @Test func singleAppearanceAndCompetingCastUseOnlyHumanReferences() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let studio=try Catalog.inMemory(), registry=try StudioProjects(directory:root,studio:studio)
        let project=try registry.create(name:"Cast trial",customer:""), other=try registry.create(name:"Other",customer:"")
        let catalog=try registry.catalog(project.id), grants=try GrantStore(), owner=try grants.invite(name:"Studio")
        _=try grants.lockInitials(id:owner.grant.id,"QA")
        let viewer=try grants.invite(name:"Viewer",projectID:project.id,projectRole:.viewer)
        let audit=try AuditLog(path:root.appendingPathComponent("audit.sqlite").path,key:SymmetricKey(size:.bits256))
        let api=RemoteAPI(catalog:studio,grants:grants,proxyRoots:[root.path],delivery:.off,audit:audit)
        api.projects=registry;api.projectOwner=ProjectAdministration(grants:grants,choose:nil,inviteHost:nil)
        api.studioCast=StudioCast(verify:{_,_ in})
        func call(_ resource:String,_ q:[String:String],post:Bool=false,projectID:String?=nil,token:String?=nil) -> HTTPResponse {
            api.handle(HTTPRequest(method:post ? "POST":"GET",path:"/v1/p/"+(projectID ?? project.id)+"/cast/"+resource,
                                   query:q,headers:["x-stradaxr":"1","authorization":"Bearer "+(token ?? owner.token)]),peer:"fixture")
        }
        func decode<T:Decodable>(_ type:T.Type,_ response:HTTPResponse) throws -> T {
            let check1 = response.status == 200  // a local keeps #require compiling with older Xcode
            try #require(check1)
            guard case let .data(data)=response.body else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(type,from:data)
        }
        var assets:[(id:String,revision:String)]=[]
        for n in 0..<3 {
            let asset=try catalog.save(Asset(sourcePath:"/original/clip\(n).mov",durationFrames:240))
            let url=root.appendingPathComponent("p\(n).mp4")
            try Data("proxy".utf8).write(to:url)
            let proxy=ProxyRecord(assetID:asset.id,path:url.path,preset:.h264_720,status:.ready)
            try catalog.save(proxy)
            let stored=try #require(try catalog.db.read { try ProxyRecord.fetchOne($0,key:proxy.id) })
            let item=try #require(try IndexedProxy.resolve(stored,in:catalog,roots:[RemoteAPI.canonical(root.path)]))
            try catalog.db.write { db in
                try db.execute(sql:"INSERT INTO faceScan(assetID,proxyID,revision,complete) VALUES (?,?,?,1)",arguments:[asset.id,proxy.id,item.revision])
            }
            assets.append((asset.id,item.revision))
        }
        func sight(_ id:String,_ group:String,_ clip:Int,_ time:Double,_ vector:[Float]) throws {
            let a=assets[clip]
            try catalog.db.write { db in
                if try !Person.exists(db,key:group) {try Person(id:group).insert(db)}
                try FaceSighting(id:id,assetID:a.id,personID:group,timeSeconds:time,x:0,y:0,width:0.3,height:0.3,embedding:Data()).insert(db)
                try db.execute(sql:"INSERT INTO facePicture VALUES (?,?,?)",arguments:[id,a.revision,Data([1])])
                try db.execute(sql:"INSERT INTO faceIdentityPrint VALUES (?,?,?,?)",arguments:[id,FaceIdentityModel.id,a.revision,FaceSighting.data(from:vector)])
            }
        }
        try sight("reference-a","g",0,1,[1,0])
        try sight("reference-b","g",0,2,[0,1])
        try sight("same-frame","g",0,1,[1,0])
        try sight("match","g",1,0,[1,0])
        try sight("other-match","g",2,1,[1,0])
        try sight("ambiguous","g",1,3,[0.71,0.71])
        func label(_ id:String,_ name:String) throws -> Person {
            try decode(Person.self,call("label-appearance",["portrait":id,"previous":"g","previousName":"","name":name],post:true))
        }
        let a=try label("reference-a","A"), b=try label("reference-b","B")
        let query=["target":a.id]
        func matches() throws -> Set<String> {
            Set(try decode(FaceMatchPage.self,call("matches",query)).matches.map(\.portrait))
        }
        #expect(try matches() == ["match","other-match"])
        #expect(call("matches",query,projectID:other.id).status==404)
        #expect(call("matches",query,token:viewer.token).status==403)
        let merged=["name":"A","candidate":"g","portrait":"match","target":a.id,"decision":"confirm"]
        #expect(call("review-match",merged,post:true,token:viewer.token).status==403)
        #expect(call("review-match",merged).status==405)
        #expect(call("review-match",merged,post:true).status==200)
        #expect(call("review-match",merged,post:true).status==409)
        #expect(try matches()==["other-match"])
        let dismissed=merged.merging(["portrait":"other-match","decision":"dismiss"]) { _,new in new }
        #expect(call("review-match",dismissed,post:true).status==200)
        #expect(try matches().isEmpty)
        let heldOut=try decode(FaceTrialResult.self,call("trial",[:]))
        #expect(heldOut.correct>0 && heldOut.wrong==0)
        let resultA=try #require(heldOut.people.first { $0.person.id==a.id })
        let resultB=try #require(heldOut.people.first { $0.person.id==b.id })
        #expect(resultA.clips==2 && resultA.correct==1 && resultA.insufficient==1)
        #expect(resultB.clips==1 && resultB.correct==0 && resultB.insufficient==1)
        // Two named sightings in the same clip inherited B's label. Only A's references fit.
        try sight("inherited-1",b.id,2,5,[1,0])
        try sight("inherited-2",b.id,2,6,[1,0])
        try sight("right-label",b.id,2,7,[0,1])
        try sight("too-close",b.id,2,8,[0.71,0.71])
        try sight("unrepresented","no-ref",2,9,[1,0])
        try catalog.db.write { try $0.execute(sql:"UPDATE person SET name='C' WHERE id='no-ref'") }
        struct Review: Decodable { let review: CastLabelReview }
        let global=try decode(Review.self,call("conflicts",[:])).review
        #expect(global.clips==1 && global.appearances==2 && global.suggestions.count==1)
        #expect(global.missingReferences==["C"])
        let scoped=try decode(Review.self,call("conflicts",["asset":assets[2].id])).review
        #expect(scoped.suggestions.map(\.appearance.portrait)==["inherited-1","inherited-2"])
        #expect(scoped.suggestions.allSatisfy { $0.appearance.currentName=="B" && $0.target.id==a.id })
        #expect(try decode(Review.self,call("conflicts",["asset":assets[1].id])).review.appearances==0)
        #expect(try decode(Review.self,call("conflicts",[:],projectID:other.id)).review.appearances==0)
        #expect(call("conflicts",[:],token:viewer.token).status==403)
        #expect(call("conflicts",[:],post:true).status==405)
        let named=["target":a.id,"name":"A","candidate":b.id,"portrait":"inherited-1","decision":"confirm"]
        #expect(call("review-match",named,post:true).status==409)
        #expect(call("review-match",named.merging(["previousName":"B"]){_,v in v},post:true).status==200)
        let decline=named.merging(["previousName":"B","portrait":"inherited-2","decision":"dismiss"]){_,v in v}
        #expect(call("review-match",decline,post:true).status==200)
        #expect(try decode(Review.self,call("conflicts",[:])).review.appearances==0)
        #expect(try catalog.db.read { try FaceSighting.fetchOne($0,key:"inherited-2")?.personID } == b.id)
        // The dismissed B sighting is eligible for deliberate manual labeling. Only
        // one usable portrait per previously unrepresented clip should be offered.
        let newB=["person":b.id,"newClips":"1"]
        var newPage=try decode(FaceAppearancePage.self,call("appearances",newB))
        #expect(newPage.referenceCount==1 && newPage.referenceClips==1)
        #expect(newPage.items.map(\.portrait)==["inherited-2"])
        #expect(call("appearances",newB,token:viewer.token).status==403)
        #expect(try decode(FaceAppearancePage.self,call("appearances",newB,projectID:other.id)).items.isEmpty)
        #expect(try decode(FaceAppearancePage.self,call("appearances",newB.merging(["clip":"clip1"]){_,v in v})).items.isEmpty)
        let saveB=["portrait":"right-label","previous":b.id,"previousName":"B","target":b.id,"name":"B","confirmed":"0"]
        #expect(call("label-appearance",saveB,post:true).status==200)
        #expect(call("label-appearance",saveB,post:true).status==409)
        newPage=try decode(FaceAppearancePage.self,call("appearances",newB))
        #expect(newPage.items.isEmpty && newPage.referenceCount==2 && newPage.referenceClips==2)
        // A missing or obsolete print cannot count as a usable reference or a candidate.
        try catalog.db.write { try $0.execute(sql:"UPDATE faceIdentityPrint SET revision='obsolete' WHERE sightingID='right-label'") }
        newPage=try decode(FaceAppearancePage.self,call("appearances",newB))
        #expect(newPage.referenceClips==1 && newPage.items.count==1 && newPage.items[0].portrait != "right-label")
        let fix=["portrait":"match","previous":a.id,"previousName":"A","target":b.id,"name":"B"]
        #expect(call("label-appearance",fix,post:true).status==200)
        #expect(call("label-appearance",fix,post:true).status==409)
        let sightings=try catalog.db.read { try Dictionary(uniqueKeysWithValues:FaceSighting.fetchAll($0).map { ($0.id,$0.personID ?? "") }) }
        #expect(sightings["match"]==b.id && sightings["reference-a"]==a.id && sightings["other-match"]=="g")
        let filtered=try decode(FaceAppearancePage.self,call("appearances",["person":b.id,"clip":"clip1"]))
        #expect(filtered.items.map(\.portrait)==["match"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAM_SFACE_TRIAL_PORTRAITS"] != nil))
    func appleLandmarksAndRealComfyModel() throws {
        let dir=URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["SAM_SFACE_TRIAL_PORTRAITS"]))
        let client=ComfyEmbeddingClient(endpoint:.local)
        defer{client.close()}
        var valid=0, skipped=0
        for url in try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).filter({$0.pathExtension=="jpg"}) {
            let data=try Data(contentsOf:url)
            guard let points=try VisionAnalyzer.identityLandmarks(jpeg:data) else {skipped+=1; continue}
            let result=try client.faces([.init(jpeg:data,points:points),.init(jpeg:data,points:points)])
            #expect(result.count==2 && result[0].count==512)
            #expect(FaceClusterer.cosineSimilarity(FaceSighting.vector(from:result[0]),FaceSighting.vector(from:result[1]))>0.999)
            valid+=1
        }
        print("SFace trial portraits: \(valid) encoded, \(skipped) without usable landmarks")
        #expect(valid>0)
    }
}
#endif
