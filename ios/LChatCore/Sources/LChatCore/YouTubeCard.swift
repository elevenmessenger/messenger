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

    @State private var playing = false

    public init(id: String, start: Int) {
        self.id = id
        self.start = start
    }

    private var width: CGFloat { 340 }
    private var height: CGFloat { 340 * 9 / 16 }

    public var body: some View {
        Group {
            if playing {
                YouTubeEmbed(url: embedURL)
            } else {
                Button {
                    playing = true
                } label: {
                    ZStack {
                        Color.black
                        AsyncImage(url: URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Color.black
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
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var embedURL: URL {
        var s = "https://www.youtube-nocookie.com/embed/\(id)?autoplay=1&rel=0&playsinline=1"
        if start > 0 { s += "&start=\(start)" }
        return URL(string: s)!
    }
}

// The minimal embed host — inline playback only, no navigation surface.
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
private struct YouTubeEmbed: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: embedConfig())
        web.setValue(false, forKey: "drawsBackground")
        web.load(URLRequest(url: url))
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
        web.load(URLRequest(url: url))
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
