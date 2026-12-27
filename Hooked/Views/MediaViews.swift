import AVKit
import ImageIO
import SwiftUI

private struct SessionIdKey: EnvironmentKey { static let defaultValue = "" }

extension EnvironmentValues {
    /// The open session: /api/user-file only serves files its transcript handed to the user.
    var sessionId: String {
        get { self[SessionIdKey.self] }
        set { self[SessionIdKey.self] = newValue }
    }
}

/// Downscaled on decode: a conversation can hold dozens of full-size screenshots.
private enum ImageCache {
    nonisolated(unsafe) static let shared: NSCache<NSURL, UIImage> = {
        let c = NSCache<NSURL, UIImage>()
        c.totalCostLimit = 128 << 20
        return c
    }()

    static func decode(_ data: Data, maxPixel: Int = 2048) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

/// An image of the hooked server, fetched with the device token (AsyncImage sends none).
struct RemoteImage: View {
    let url: URL?
    var contentMode: ContentMode = .fit
    /// Caps the height by narrowing the image, so it never overflows in a scroll view.
    var maxHeight: CGFloat?
    @Environment(AppModel.self) private var app
    @State private var image: UIImage?
    @State private var failed = false

    init(url: URL?, contentMode: ContentMode = .fit, maxHeight: CGFloat? = nil) {
        self.url = url
        self.contentMode = contentMode
        self.maxHeight = maxHeight
        _image = State(initialValue: url.flatMap { ImageCache.shared.object(forKey: $0 as NSURL) })
    }

    var body: some View {
        content.task(id: url) { await load() }
    }

    @ViewBuilder private var content: some View {
        if let image {
            let img = Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            if let maxHeight, image.size.height > 0 {
                img.frame(maxWidth: maxHeight * image.size.width / image.size.height)
            } else {
                img
            }
        } else {
            ZStack {
                Theme.panel
                if failed { Image(systemName: "photo").foregroundStyle(Theme.muted) } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: maxHeight == nil ? .infinity : nil)
            .frame(height: maxHeight.map { min($0, 160) })
        }
    }

    private func load() async {
        guard let url, let client = app.client else { failed = true; return }
        if let hit = ImageCache.shared.object(forKey: url as NSURL) { image = hit; return }
        image = nil
        failed = false
        do {
            let data = try await client.data(at: url)
            guard let img = await Task.detached(operation: { ImageCache.decode(data) }).value else { throw HookedError.badURL }
            ImageCache.shared.setObject(img, forKey: url as NSURL, cost: Int(img.size.width * img.size.height * img.scale * img.scale * 4))
            image = img
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}

/// Full-screen photo with pinch to zoom and double tap to reset.
struct ImageViewer: View {
    let url: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            RemoteImage(url: url)
                .scaleEffect(scale * pinch)
                .gesture(MagnifyGesture().updating($pinch) { v, st, _ in st = v.magnification }
                    .onEnded { v in scale = min(max(scale * v.magnification, 1), 6) })
                .onTapGesture(count: 2) { withAnimation { scale = scale > 1 ? 1 : 2.5 } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 30)).symbolRenderingMode(.palette).foregroundStyle(.white, .white.opacity(0.25))
            }
            .padding()
            .accessibilityLabel("Close")
        }
    }
}

/// What a tool handed to the user: a show_* card or the images of a SendUserFile.
struct ToolMedia: View {
    let tool: Tool

    var body: some View {
        if let show = tool.show {
            ShowWorkCard(show: show)
        } else if let send = tool.send {
            VStack(alignment: .leading, spacing: 6) {
                if let caption = send.caption { Text(caption).font(.system(size: 13)).foregroundStyle(Theme.ink) }
                MessageThumbnails(paths: send.images, source: .sent)
            }
        }
    }
}

/// A picture or recording of the agent's work, with what changed and the checks it ran.
struct ShowWorkCard: View {
    let show: ShowWork
    @Environment(AppModel.self) private var app
    @Environment(\.sessionId) private var session
    @State private var zoomed: String?

    private var icon: String {
        switch show.kind {
        case "video": return "film"
        case "audio": return "waveform"
        default: return "photo"
        }
    }

    private func url(_ path: String) -> URL? { app.client?.userFileURL(session: session, path: path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: icon).font(.system(size: 12)).foregroundStyle(Theme.muted)
                Text(show.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(3)
                Spacer(minLength: 4)
                if let page = show.url {
                    Link(destination: page) { Image(systemName: "safari").font(.system(size: 14)) }
                        .accessibilityLabel("Open page")
                }
            }
            if let before = show.compare {
                HStack(alignment: .top, spacing: 8) {
                    figure("Before", before)
                    figure("After", show.path)
                }
            } else {
                media(show.path)
            }
            ForEach(Array(show.changes.enumerated()), id: \.offset) { _, c in
                Text(verbatim: "• \(stamp(c.at))\(c.title)\(c.detail.map { " — \($0)" } ?? "")")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.ink)
            }
            ForEach(Array(show.checks.enumerated()), id: \.offset) { _, c in
                let style = StateStyle.of(c.ok ? .working : .attention)
                Text(verbatim: "\(c.ok ? "✓" : "✗") \(stamp(c.at))\(c.label)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(style.ink)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(style.soft, in: Capsule())
            }
        }
        .padding(10)
        .background(Theme.panel.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .fullScreenCover(item: Binding(get: { zoomed.map(ZoomTarget.init) }, set: { zoomed = $0?.id })) { t in
            ImageViewer(url: url(t.id))
        }
    }

    private func figure(_ label: String, _ path: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.muted)
            media(path, maxHeight: 220)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func media(_ path: String, maxHeight: CGFloat = 360) -> some View {
        if show.kind == "image" {
            Button { zoomed = path } label: {
                RemoteImage(url: url(path), maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(show.title) full screen")
        } else {
            MediaPlayer(url: url(path), audio: show.kind == "audio")
        }
    }

    /// "1:05 " for a moment in the recording; images have none.
    private func stamp(_ at: Double?) -> String {
        guard let at, show.kind != "image" else { return "" }
        return String(format: "%d:%02d ", Int(at) / 60, Int(at) % 60)
    }

    private struct ZoomTarget: Identifiable { let id: String }
}

/// A recording streamed from the server; the player is only made on the first tap.
struct MediaPlayer: View {
    let url: URL?
    let audio: Bool
    @Environment(AppModel.self) private var app
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                PlayerView(player: player)
            } else {
                Button { start() } label: {
                    ZStack {
                        Color.black.opacity(0.85)
                        Image(systemName: "play.circle.fill").font(.system(size: audio ? 32 : 44)).foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
                .disabled(url == nil)
                .accessibilityLabel(audio ? "Play audio" : "Play video")
            }
        }
        .aspectRatio(audio ? 3.2 : 16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        // Bounded: probed with an infinite width, the ratio would report an infinite height.
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear { player?.pause() }
    }

    private func start() {
        guard let url else { return }
        // Plays with the silent switch on, like any video app.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        let headers = app.client?.authHeaders ?? [:]
        let asset = AVURLAsset(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player = p
        p.play()
    }
}

private struct PlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let c = AVPlayerViewController()
        c.player = player
        c.videoGravity = .resizeAspect
        return c
    }

    func updateUIViewController(_ c: AVPlayerViewController, context: Context) {
        if c.player !== player { c.player = player }
    }
}
