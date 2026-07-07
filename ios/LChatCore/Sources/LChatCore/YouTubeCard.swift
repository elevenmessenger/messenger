import SwiftUI
import WebKit

// The click-to-play YouTube card (chat.js buildYouTubeCard): the video's own
// thumbnail (i.ytimg.com) with a play badge; clicking swaps in a contained
// youtube-nocookie embed, autoplaying. The embed is the one webview the native
// feed keeps — it's YouTube's player for YouTube's content, nothing of ours
// (the same iframe the web feed uses; zero E2E surface).
public struct YouTubeCard: View {
    public let id: String
    public let start: Int
    /// When set, clicking hands (id, start, card frame in window coords) to
    /// the container — the Mac zooms the player up into the lightbox. When
    /// nil, the embed swaps in place (the web's behaviour).
    public let onPlay: ((String, Int, CGRect) -> Void)?

    @State private var playing = false
    @State private var globalFrame = CGRect.zero

    public init(id: String, start: Int, onPlay: ((String, Int, CGRect) -> Void)? = nil) {
        self.id = id
        self.start = start
        self.onPlay = onPlay
    }

    private var width: CGFloat { 340 }
    private var height: CGFloat { 340 * 9 / 16 }

    @State private var thumb: PlatformImage?

    public var body: some View {
        Group {
            if playing {
                YouTubeEmbedView(id: id, start: start)
            } else {
                Button {
                    if let onPlay {
                        onPlay(id, start, globalFrame)
                    } else {
                        playing = true
                    }
                } label: {
                    ZStack {
                        Color.black
                        // Our own cached loader, NOT AsyncImage — reattached
                        // rows (switch chats and back) left AsyncImage stuck
                        // on its black placeholder until a rematerialise.
                        if let thumb {
                            Image(platform: thumb).resizable().scaledToFill()
                        }
                        Image(systemName: "play.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.white)
                            .padding(16)
                            .background(Circle().fill(.black.opacity(0.55)))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: width, height: height)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { globalFrame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in globalFrame = f }
        })
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .task(id: id) {
            if thumb == nil { thumb = await YouTubeThumbCache.shared.image(for: id) }
        }
    }
}

// One decoded poster per video, shared by every card that shows it.
@MainActor
final class YouTubeThumbCache {
    static let shared = YouTubeThumbCache()
    private var images: [String: PlatformImage] = [:]
    private var inFlight: [String: Task<PlatformImage?, Never>] = [:]

    func image(for id: String) async -> PlatformImage? {
        if let hit = images[id] { return hit }
        if let task = inFlight[id] { return await task.value }
        guard let url = URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg") else { return nil }
        let task = Task.detached { () -> PlatformImage? in
            guard let (data, resp) = try? await URLSession.shared.data(from: url),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return PlatformImage(data: data)
        }
        inFlight[id] = task
        let img = await task.value
        inFlight.removeValue(forKey: id)
        if let img { images[id] = img }
        return img
    }
}

/// The playable embed, shell + iframe — public so the Mac lightbox can host
/// the same player the inline card uses.
public struct YouTubeEmbedView: View {
    public let id: String
    public let start: Int

    public init(id: String, start: Int) {
        self.id = id
        self.start = start
    }

    public var body: some View {
        YouTubeEmbed(url: embedURL)
    }

    private var embedURL: URL {
        var s = "https://www.youtube-nocookie.com/embed/\(id)?autoplay=1&rel=0&playsinline=1"
        if start > 0 { s += "&start=\(start)" }
        return URL(string: s)!
    }
}

// The embed must live in an iframe on a page with a real https origin — loading
// the embed URL as the top-level document gives the player no parent origin and
// it refuses with "Error 153: Video player configuration error". This shell +
// baseURL is exactly the situation the web feed's iframe is in.
func youtubeEmbedHTML(_ embedURL: URL) -> String {
    """
    <!doctype html><html><head><meta name="viewport" content="initial-scale=1">
    <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}
    iframe{border:0;width:100%;height:100%}</style></head>
    <body><iframe src="\(embedURL.absoluteString)"
      allow="autoplay; encrypted-media; fullscreen" allowfullscreen></iframe></body></html>
    """
}

let youtubeEmbedBase = URL(string: "https://www.youtube-nocookie.com")!

// The minimal embed host — inline playback only, no navigation surface.
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
private struct YouTubeEmbed: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: embedConfig())
        web.setValue(false, forKey: "drawsBackground")
        web.loadHTMLString(youtubeEmbedHTML(url), baseURL: youtubeEmbedBase)
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {}
}
#else
private struct YouTubeEmbed: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: embedConfig())
        web.isOpaque = false
        web.loadHTMLString(youtubeEmbedHTML(url), baseURL: youtubeEmbedBase)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
}
#endif

private func embedConfig() -> WKWebViewConfiguration {
    let cfg = WKWebViewConfiguration()
    cfg.allowsInlineMediaPlayback()
    cfg.mediaTypesRequiringUserActionForPlayback = []
    return cfg
}

private extension WKWebViewConfiguration {
    func allowsInlineMediaPlayback() {
        #if !os(macOS)
        allowsInlineMediaPlayback = true
        #endif
    }
}
