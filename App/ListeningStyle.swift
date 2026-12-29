import AppKit
import Domain
import Spotify
import SwiftUI

enum Ink {
    static let paper = tone(0xFFFCF7, 0x201E1D)
    static let apricot = tone(0xF7C29A, 0x56382B)
    static let rose = tone(0xF7CDCB, 0x502C31)
    static let butter = tone(0xFFE7BB, 0x503F2D)
    static let type = tone(0x261C19, 0xFFF4EB)
    static let quiet = tone(0x68564D, 0xDBC9BD)
    static let action = tone(0xB92F25, 0xFF9986)
    static let onAction = tone(0xFFFFFF, 0x311811)
    static let glaze = tone(0xFFFFFF, 0x2A2321).opacity(0.7)
    static let vinyl = Color(white: 0.08)
    static let shine = Color(white: 0.24)
    static let shadow = Color.black.opacity(0.22)

    private static func tone(_ light: Int, _ dark: Int) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                return NSColor(
                    srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                    blue: CGFloat(value & 255) / 255, alpha: 1)
            })
    }
}

struct ListeningBackdrop: View {
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            ZStack {
                Ink.paper
                RadialGradient(
                    colors: [Ink.rose, Ink.rose.opacity(0)], center: .topTrailing,
                    startRadius: 0, endRadius: width * 0.7)
                RadialGradient(
                    colors: [Ink.butter, Ink.butter.opacity(0)], center: .top,
                    startRadius: 0, endRadius: width * 0.65)
                RadialGradient(
                    colors: [Ink.apricot, Ink.apricot.opacity(0)],
                    center: .init(x: 0.13, y: 0.38), startRadius: 0, endRadius: width * 0.53)
                LinearGradient(
                    stops: [
                        .init(color: Ink.paper.opacity(0), location: 0.32),
                        .init(color: Ink.paper, location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                Canvas { context, size in
                    var lines = Path()
                    for i in 0..<32 {
                        let offset = CGFloat(i) * 5.4
                        lines.move(to: .init(x: width * 0.58 + offset, y: -20))
                        lines.addCurve(
                            to: .init(x: width + 30, y: height * 0.74 - offset),
                            control1: .init(x: width * 0.86 + offset, y: height * 0.10),
                            control2: .init(x: width * 0.72 + offset, y: height * 0.69 - offset))
                    }
                    context.stroke(lines, with: .color(Ink.action.opacity(0.085)), lineWidth: 0.65)
                }
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct Vinyl: View {
    var body: some View {
        Circle()
            .fill(
                AngularGradient(
                    colors: [
                        Ink.vinyl, Ink.shine, Ink.vinyl, Ink.vinyl,
                        Ink.shine, Ink.vinyl, Ink.vinyl,
                    ], center: .center, angle: .degrees(-45))
            )
            .overlay {
                Canvas { context, size in
                    var rings = Path()
                    for step in stride(from: 0.018, to: 0.32, by: 0.007) {
                        let inset = size.width * step
                        rings.addEllipse(in: CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset))
                    }
                    context.stroke(rings, with: .color(.white.opacity(0.13)), lineWidth: 0.48)
                }
            }.accessibilityHidden(true)
    }
}

// One small, volatile cache per connected account. Never pass Spotify credentials to the CDN.
@MainActor final class ArtworkCache {
    private let images = NSCache<NSURL, NSImage>()
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        images.totalCostLimit = 28 * 1024 * 1024
        images.countLimit = 96
    }

    deinit { session.invalidateAndCancel() }

    func image(at url: URL) async -> NSImage? {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil, let host = url.host,
            host.hasSuffix(".scdn.co") || host.hasSuffix(".spotifycdn.com")
        else { return nil }
        if let cached = images.object(forKey: url as NSURL) { return cached }
        guard let (data, response) = try? await session.data(from: url), !Task.isCancelled,
            (response as? HTTPURLResponse)?.statusCode == 200, response.mimeType?.hasPrefix("image/") == true,
            data.count <= 2 * 1024 * 1024, let image = NSImage(data: data),
            let rep = image.representations.first, (1...4096).contains(rep.pixelsWide), (1...4096).contains(rep.pixelsHigh)
        else { return nil }
        images.setObject(image, forKey: url as NSURL, cost: rep.pixelsWide * rep.pixelsHigh * 4)
        return image
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

struct Sleeve: View {
    let browser: SpotifyBrowser
    var track: TrackInfo?
    var playlistArt: URL?
    var size: CGFloat
    @State private var remote: (url: URL, image: NSImage)?

    private var url: URL? {
        guard browser.connected else { return nil }
        let detail = track.flatMap { $0.artwork == nil ? browser.info($0.id) : nil }
        let thumbnail = track?.thumbnail ?? detail?.thumbnail
        return playlistArt ?? (size <= 52 ? thumbnail : nil) ?? track?.artwork ?? detail?.artwork
    }

    var body: some View {
        Group {
            if let id = track?.id, id.isDemo, let index = Int(id.rawValue.suffix(11)) {
                Image(String(format: "DemoSleeve%02d", index)).resizable().scaledToFit()
            } else if let remote, remote.url == url {
                Image(nsImage: remote.image).resizable().scaledToFit()
            } else if let track, !track.artist.isEmpty, track.artwork == nil {
                let index = track.id.rawValue.utf8.reduce(0) { ($0 * 31 + Int($1)) % 997 }
                let ink = Ink.sounds[index % Ink.sounds.count]
                LinearGradient(colors: [ink.wash, ink.line], startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay {
                        Circle().stroke(ink.text.opacity(0.16), lineWidth: size * 0.16).scaleEffect(1.14)
                        Circle().fill(ink.wash).padding(size * 0.22)
                        Text(track.artist.prefix(1).uppercased())
                            .font(.system(size: size * 0.33, weight: .bold, design: .serif)).foregroundStyle(ink.text)
                    }
            } else {
                LinearGradient(colors: [Ink.butter, Ink.rose], startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay {
                        Image(systemName: "music.note").font(.system(size: size * 0.32, weight: .medium))
                            .foregroundStyle(Ink.action.opacity(0.66))
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size > 52 ? 8 : 4, style: .continuous))
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url else {
                remote = nil
                return
            }
            if let image = await browser.artwork.image(at: url), !Task.isCancelled {
                remote = (url, image)
            }
        }
    }
}

struct PressStyle: ButtonStyle {
    var prominent = false
    var selected = false
    var compact = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .padding(.horizontal, prominent ? 20 : (compact ? 10 : 14))
            .frame(minHeight: prominent ? 39 : (compact ? 29 : 34))
            .foregroundStyle(prominent ? Ink.onAction : selected ? Ink.action : Ink.type)
            .background(prominent ? Ink.action : selected ? Ink.action.opacity(0.12) : Ink.glaze, in: Capsule())
            .overlay {
                Capsule().strokeBorder(selected ? Ink.action.opacity(0.55) : Ink.type.opacity(0.09))
                if hover { Capsule().fill(Ink.type.opacity(0.065)) }
            }.clipShape(Capsule())
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(enabled ? 1 : 0.48)
            .onHover { hover = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hover)
    }
}

extension Ink {
    struct SoundColor {
        let text: Color
        let line: Color
        let wash: Color
    }

    private static func swatch(_ value: Int) -> Color { tone(value, value) }
    static let sounds = [
        SoundColor(text: swatch(0x126661), line: swatch(0x37ADA1), wash: swatch(0xB4E8D9)),
        SoundColor(text: swatch(0xAD3422), line: swatch(0xEB6842), wash: swatch(0xFFD1AB)),
        SoundColor(text: swatch(0x31548D), line: swatch(0x608BDF), wash: swatch(0xC0DDF9)),
        SoundColor(text: swatch(0x703C86), line: swatch(0xAD6CC0), wash: swatch(0xEBC6F1)),
    ]
    static let mapSpacing: CGFloat = 16
    static let pathMotion: Animation = .easeOut(duration: 0.2)
    static func moodFont(small: Bool) -> Font {
        .system(size: small ? 20 : 27, weight: .semibold, design: .serif)
    }
    static let mapLabel = Font.system(size: 11, weight: .bold)
    static let mapDetail = Font.system(size: 13, weight: .medium)
}
