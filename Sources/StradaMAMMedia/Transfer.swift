import Foundation
import StradaMAMCore

// MARK: Connection speed

/// How fast a source is connected to this Mac.
public struct LinkSpeed: Equatable, Hashable, Sendable {
    public var bitsPerSecond: Double
    /// What the connection is, e.g. "USB 3.2 Gen 2" or "Thunderbolt".
    public var name: String

    public init(bitsPerSecond: Double, name: String) {
        self.bitsPerSecond = bitsPerSecond
        self.name = name
    }

    /// Clips are copied off cards over 10 Gbps (USB 3.2 Gen 2) or faster.
    public static let recommendedBitsPerSecond: Double = 10e9

    public var isBelowRecommended: Bool { bitsPerSecond < Self.recommendedBitsPerSecond * 0.99 }

    /// A link never carries its nominal rate; this is what a long copy can expect.
    public var expectedBytesPerSecond: Double { bitsPerSecond / 8 * 0.75 }

    public var rate: String {
        bitsPerSecond >= 1e9
            ? (bitsPerSecond.truncatingRemainder(dividingBy: 1e9) == 0 ? "\(Int(bitsPerSecond / 1e9)) Gbps"
                                                                        : String(format: "%.1f Gbps", bitsPerSecond / 1e9))
            : "\(Int(bitsPerSecond / 1e6)) Mbps"
    }

    public var label: String { name + " · " + rate }

    /// The speed a USB device reports in the I/O Registry (`USBSpeed` / `Device Speed`).
    public static func usb(code: Int) -> LinkSpeed? {
        switch code {
        case 0: return LinkSpeed(bitsPerSecond: 1.5e6, name: "USB 1 Low Speed")
        case 1: return LinkSpeed(bitsPerSecond: 12e6, name: "USB 1 Full Speed")
        case 2: return LinkSpeed(bitsPerSecond: 480e6, name: "USB 2")
        case 3: return LinkSpeed(bitsPerSecond: 5e9, name: "USB 3.2 Gen 1")
        case 4: return LinkSpeed(bitsPerSecond: 10e9, name: "USB 3.2 Gen 2")
        case 5: return LinkSpeed(bitsPerSecond: 20e9, name: "USB 3.2 Gen 2x2")
        default: return nil
        }
    }

    /// A USB link given in bits per second (`UsbLinkSpeed`).
    public static func usb(bitsPerSecond: Double) -> LinkSpeed {
        let name: String
        switch bitsPerSecond {
        case ..<1e6: name = "USB 1"
        case ..<100e6: name = "USB 1 Full Speed"
        case ..<1e9: name = "USB 2"
        case ..<6e9: name = "USB 3.2 Gen 1"
        case ..<15e9: name = "USB 3.2 Gen 2"
        case ..<30e9: name = "USB 3.2 Gen 2x2"
        default: name = "USB4"
        }
        return LinkSpeed(bitsPerSecond: bitsPerSecond, name: name)
    }

    public static let thunderbolt = LinkSpeed(bitsPerSecond: 40e9, name: "Thunderbolt")
}

// MARK: What can be copied

/// Something clips are copied from: a card or drive, a folder, or an iPhone or camera on a cable.
public struct TransferSource: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// A mounted volume or a folder.
        case folder(String)
        /// A device that does not mount, such as an iPhone; its clips are fetched by the app.
        case device
    }

    public var id: String
    public var name: String
    public var kind: Kind
    /// How it is connected, when that could be found out.
    public var link: LinkSpeed?
    /// True for a card in a reader or a drive on a cable, as opposed to an internal disk or a share.
    public var isExternal: Bool
    public var capacity: Int64?

    public init(id: String, name: String, kind: Kind, link: LinkSpeed? = nil, isExternal: Bool = false, capacity: Int64? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.link = link
        self.isExternal = isExternal
        self.capacity = capacity
    }

    public static func folder(_ path: String, name: String? = nil, link: LinkSpeed? = nil, isExternal: Bool = false,
                              capacity: Int64? = nil) -> TransferSource {
        let path = (path as NSString).standardizingPath
        return TransferSource(id: path, name: name ?? (path as NSString).lastPathComponent, kind: .folder(path),
                              link: link, isExternal: isExternal, capacity: capacity)
    }

    public var path: String? {
        if case .folder(let path) = kind { return path }
        return nil
    }
}

/// One clip found on a source, and what is known about it before anything is copied.
public struct TransferItem: Identifiable, Hashable, Sendable {
    public enum Origin: Hashable, Sendable {
        case file(String)
        /// A file on a device, by the name the device gives it.
        case device(String)
    }

    /// Whether this clip has been copied before.
    public enum History: Hashable, Sendable {
        case new
        /// The same content is already in the destination, at this path. Nothing needs copying.
        case atDestination(String)
        /// Copied before, to this path, on this date when it is known; that copy is not in this destination.
        case copiedBefore(Date?, String)

        public var isNew: Bool { self == .new }
    }

    public var id: String
    public var sourceID: String
    public var sourceName: String
    public var origin: Origin
    /// Where it is on its source, from the source's top.
    public var relativePath: String
    public var size: Int64
    public var date: Date?
    /// Files that belong with the clip (Blackmagic `.sidecar`, RED `.RMD`, `.xmp`, `.cdl`), copied with it.
    public var sidecars: [String]
    /// Where the copy goes; nil when nothing is copied and proxies are made where the clip is.
    public var destinationPath: String?
    public var history: History
    /// Size plus a hash of both ends; nil for clips on a device, which cannot be read before fetching.
    public var fingerprint: String?
    /// Space already occupied by this device transfer, measured when scanning or after an interruption.
    public private(set) var reusableDestinationBytes: Int64 = 0

    public mutating func refreshCameraDestinationSpace() {
        guard case .device = origin, let path = destinationPath else { return }
        let final = TransferPlanner.size(of: path)
        if final == size { reusableDestinationBytes = size; return }
        let partial = TransferPlanner.size(of: path + ".ingest-partial")
        reusableDestinationBytes = partial >= 0 && partial <= size ? partial : 0
    }

    public var name: String { (relativePath as NSString).lastPathComponent }
    public var mediaKind: MediaKind { MediaKind.inferred(path: name) }
    public var isImage: Bool { mediaKind == .image }

    public var sourcePath: String? {
        if case .file(let path) = origin { return path }
        return nil
    }
}

extension TransferItem {
    /// True when running it copies bytes, not just makes a proxy of something already in place.
    public var copiesSomething: Bool {
        if case .atDestination = history { return false }
        return destinationPath != nil
    }
}
