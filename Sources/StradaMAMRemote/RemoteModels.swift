// Apple platforms only: this code is built on CryptoKit, Network and Security.
#if canImport(CryptoKit) && canImport(Network)
import Foundation
import Darwin
import GRDB
import StradaMAMCore

// MARK: Wire types

public struct RemoteProxyInfo: Codable, Equatable, Sendable {
    public var id: String
    public var fileName: String
    public var preset: String
    public var bytes: Int64
    public var etag: String
    /// Average bitrate in megabits per second, for planning a download.
    public var megabitsPerSecond: Double?
}

/// What an editor sees of a clip. Deliberately has no path, bookmark or fingerprint:
/// where the original lives on the mini is not the editor's business.
public struct RemoteAsset: Codable, Equatable, Sendable {
    public var id: String
    /// Catalog listing only. Opening a clip checks whether the registered file is currently available.
    public var hasRegisteredProxy: Bool? = nil
    /// Cached disk checks. Nil means availability has not been established yet.
    public var sourceOnline: Bool? = nil
    public var proxyOnline: Bool? = nil
    public var registeredProxyUnavailable: Bool? = nil
    /// True when the clip is locked against removal and proxy replacement.
    public var locked: Bool? = nil
    public var review: ClipReview? = nil
    public var hasPoster: Bool? = nil
    public var posterRevision: String? = nil
    public var isImage: Bool? = nil
    public var mediaKind: MediaKind? = nil
    public var sourceRevision: String? = nil
    public var fileName: String
    public var reelName: String?
    public var volumeName: String?
    public var formatName: String
    public var width: Int
    public var height: Int
    public var frameRateNum: Int
    public var frameRateDen: Int
    public var durationFrames: Int
    public var durationSeconds: Double
    public var startTimecode: String
    public var startTimecodeFrames: Int
    public var dropFrame: Bool
    public var audioChannels: Int
    public var capturedAt: Date?
    public var rating: Int
    public var notes: String
    public var originalBytes: Int64
    public var proxy: RemoteProxyInfo?
}

public struct RemotePage: Codable, Sendable {
    public var total: Int
    public var offset: Int
    public var items: [RemoteAsset]
    public var matches: [String: RemoteSearchHit]?
    public var castName: String? = nil
}

public struct RemoteAssetDetail: Codable, Sendable {
    public var asset: RemoteAsset
    public var markers: [Marker]
    public var transcript: [TranscriptSegment]
    public var tags: [SceneTag]
    public var binIDs: [String]
    public var cast: [CastSighting]?
    public var canManageCast: Bool?
    public var scanningFaces: Bool?
    public var sourceOnline: Bool? = nil
    public var lastKnownSourcePath: String? = nil
    public var registeredProxyUnavailable: Bool? = nil
    public var faceStatus: String?
    public var dailyPreviewName: String? = nil
    public var originalPlaybackType: String? = nil
    public var canPrepareBrowserPlayback: Bool? = nil
    public var recoveredClip: RemoteRecoveredClip? = nil
    public var transcription: RemoteTranscriptionStatus? = nil
    /// Separately recorded sound for this clip, the one to play first.
    public var masterAudio: [RemoteMasterAudio]? = nil
    public var clockCorrection: RemoteClockCorrection? = nil
    /// True when the clip is matched to other recordings by time of day.
    public var usesClock: Bool? = nil
}

/// The start a clip would carry had its camera been synced. Its recorded timecode is unchanged.
public struct RemoteClockCorrection: Codable, Sendable {
    public let startTimecode, setBy: String
    public let seconds: Double
}

public struct RemoteMasterAudio: Codable, Sendable {
    public let id, fileName: String
    /// Seconds into the clip where the recording starts, and the part of the clip it covers, from 0 to 1.
    public let startsAt, covered: Double
}

public struct RemoteTranscriptionStatus: Codable, Sendable {
    public let state: String
    public let detail: String?
}

public struct RemoteRecoveredClip: Codable, Sendable {
    public let id, fileName: String
}

public struct RemoteBin: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var parentID: String?
    public var castPeople: [String]? = nil
    public var isSmart: Bool
    public var count: Int
    /// Mirrors a folder on disk; made by scanning, not by hand.
    public var isFolder: Bool = false
    /// For a folder, the two folders above it, so folders with the same name can be told apart.
    public var location: String? = nil
}

public struct RemoteSearchHit: Codable, Equatable, Sendable {
    public var assetID: String
    public var kind: String
    public var timeSeconds: Double?
    public var snippet: String
}

public struct RemoteManifest: Codable, Sendable {
    public var totalBytes: Int64
    public var items: [Item]
    public struct Item: Codable, Equatable, Sendable {
        public var assetID: String
        public var fileName: String
        public var durationSeconds: Double
        public var proxy: RemoteProxyInfo
    }
}

public struct RemoteMe: Codable, Sendable {
    public var studioWideAccess: Bool? = nil
    public var accountID: String? = nil
    public var canApproveAccounts: Bool? = nil
    public var canManageCurrentProject: Bool? = nil
    public var canManageProjects: Bool? = nil
    public var projectName: String? = nil
    public var projectID: String? = nil
    public var projectRole: ProjectRole? = nil
    public var canResolveOriginal: Bool? = nil
    public var canPairResolvePanel: Bool? = nil
    public var canNameFaces: Bool? = nil
    public var name: String
    /// Nil until the editor has chosen and locked their initials.
    public var initials: String?
}

/// Studio delivery requires a signed-in editor and a provider that checks the registered file.
public enum ProxyDeliveryPolicy: Sendable {
    case off
    case required(ProxyDeliveryProvider)
}

public struct RemoteInfo: Codable, Sendable {
    public var name: String
    public var apiVersion: Int
    public var scanning: Bool? = nil
    public var sourceRemovalRevision: String? = nil
    public var posterCount: Int? = nil
    public var posterRevision: String? = nil
    public var assetCount: Int
    public var editor: String
}
#endif
