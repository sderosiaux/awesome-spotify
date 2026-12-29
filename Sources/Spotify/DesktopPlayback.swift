import AppKit
import Carbon
import Domain
import Foundation

public enum DesktopError: LocalizedError, Equatable, Sendable {
    case closed, permission, unavailable, singleTrack
    public var errorDescription: String? {
        switch self {
        case .closed: "Spotify is closed. Open Spotify and try again."
        case .permission: "Allow Cadence in System Settings → Privacy & Security → Automation, or open the link in Spotify."
        case .unavailable: "Spotify didn’t confirm the request. Check Desktop before trying again."
        case .singleTrack: "Spotify Desktop accepts one track at a time."
        }
    }
}

public actor DesktopPlayback: PlaybackController {
    public static let bundleID = "com.spotify.client"
    public nonisolated let capabilities = PlaybackCapabilities(canSeek: true)
    private let events: any DesktopEvents

    public init() { events = AppleEvents() }
    init(events: any DesktopEvents) { self.events = events }

    public static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    public func observedState() throws -> PlaybackState { try events.observe() }
    public func playTrack(_ id: TrackID) throws {
        guard !id.isDemo else { throw SpotifyError.demo }
        try events.send(.play(id))
    }

    public func playSelection(_ ids: [TrackID], startAt index: Int) throws {
        guard ids.count == 1, index == 0 else { throw DesktopError.singleTrack }
        try playTrack(ids[index])
    }

    public func toggle() throws { try events.send(.toggle) }
    public func previous() throws { try events.send(.previous) }
    public func next() throws { try events.send(.next) }
    public func seek(toMS position: Int) async throws {
        guard (0...Int(Int32.max)).contains(position) else { throw SpotifyError.invalidRequest }
        try events.send(.seek(seconds: Double(position) / 1_000))
    }
}

enum DesktopCommand: Equatable, Sendable {
    case play(TrackID)
    case seek(seconds: Double)
    case toggle, previous, next

    var code: String {
        switch self {
        case .play: "PCtx"
        case .seek: "setd"
        case .toggle: "PlPs"
        case .previous: "Prev"
        case .next: "Next"
        }
    }
}

protocol DesktopEvents: Sendable {
    func send(_ command: DesktopCommand) throws
    func observe() throws -> PlaybackState
}

// Event and property codes from Spotify.sdef. Targeting a live PID prevents implicit launches.
struct AppleEvents: DesktopEvents {
    var locate: @Sendable () -> pid_t? = {
        NSRunningApplication.runningApplications(withBundleIdentifier: DesktopPlayback.bundleID).first?.processIdentifier
    }

    private func target() throws -> NSAppleEventDescriptor {
        guard let pid = locate() else { throw DesktopError.closed }
        return NSAppleEventDescriptor(processIdentifier: pid)
    }

    func send(_ command: DesktopCommand) throws {
        let event: NSAppleEventDescriptor
        if case .seek(let seconds) = command {
            event = descriptor(try target(), suite: "core", id: command.code)
            event.setParam(try specifier("pPos", in: .null()), forKeyword: code("----"))
            event.setParam(NSAppleEventDescriptor(double: seconds), forKeyword: code("data"))
        } else {
            event = descriptor(try target(), suite: "spfy", id: command.code)
            if case .play(let track) = command {
                guard !track.isDemo else { throw SpotifyError.demo }
                event.setParam(NSAppleEventDescriptor(string: track.uri), forKeyword: code("----"))
            }
        }
        _ = try execute(event)
    }

    func observe() throws -> PlaybackState {
        let target = try target()
        func get(_ property: String, ofTrack: Bool = false) throws -> NSAppleEventDescriptor? {
            let event = descriptor(target, suite: "core", id: "getd")
            let container = ofTrack ? try specifier("pTrk", in: .null()) : .null()
            let spec = try specifier(property, in: container)
            event.setParam(spec, forKeyword: code("----"))
            return try execute(event).paramDescriptor(forKeyword: code("----"))
        }
        let state = try get("pPlS")?.enumCodeValue
        guard state == code("kPSP") || state == code("kPSp") else { return PlaybackState() }
        let playing = state == code("kPSP")
        guard let raw = try get("ID  ", ofTrack: true)?.stringValue,
            let id = TrackID.parse(raw) ?? TrackID(raw), !id.isDemo
        else {
            return PlaybackState(isPlaying: playing)
        }
        let title = try get("pnam", ofTrack: true)?.stringValue ?? ""
        let artist = try get("pArt", ofTrack: true)?.stringValue ?? ""
        let art = try? get("aUrl", ofTrack: true)?.stringValue
        let album = try? get("pAlb", ofTrack: true)?.stringValue
        let number = try? get("pTrN", ofTrack: true)?.int32Value
        // Desktop returns pDur in milliseconds despite Spotify.sdef describing it as seconds.
        let duration = try? get("pDur", ofTrack: true)?.int32Value
        let seconds = try? get("pPos")?.doubleValue
        let progress = seconds.flatMap {
            (0...Double(Int32.max)).contains($0 * 1_000) ? Int(($0 * 1_000).rounded()) : nil
        }
        return PlaybackState(
            track: TrackInfo(
                id: id, title: title, artist: artist, artwork: art.flatMap(spotifyArtworkURL), album: album,
                durationMS: duration.map(Int.init), trackNumber: number.map(Int.init)),
            isPlaying: playing, progressMS: progress
        )
    }

    private func code(_ value: String) -> OSType {
        value.utf8.reduce(0) { ($0 << 8) | OSType($1) }
    }

    private func descriptor(_ target: NSAppleEventDescriptor, suite: String, id: String) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(
            eventClass: code(suite), eventID: code(id), targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    private func specifier(_ name: String, in parent: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code("prop")), forKeyword: code("want"))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: code("prop")), forKeyword: code("form"))
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code(name)), forKeyword: code("seld"))
        record.setDescriptor(parent, forKeyword: code("from"))
        guard let spec = record.coerce(toDescriptorType: code("obj ")) else { throw DesktopError.unavailable }
        return spec
    }

    private func execute(_ event: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        do {
            let result = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 5)
            let number = result.paramDescriptor(forKeyword: code("errn"))?.int32Value ?? 0
            if number != 0 { throw Self.error(Int(number)) }
            return result
        } catch let error as DesktopError {
            throw error
        } catch { throw Self.error((error as NSError).code) }
    }

    static func error(_ status: Int) -> DesktopError {
        switch status {
        case -1743, -1744: .permission
        case -600, -609: .closed
        default: .unavailable
        }
    }
}
