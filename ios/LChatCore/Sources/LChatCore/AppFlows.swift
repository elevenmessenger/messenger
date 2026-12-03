import Foundation

// 🤖 Loads the bundled conversation-script documents (Flows/<name>.json —
// byte-derived copies of web/static/apps/<name>.flow.js, drift-gated by
// test/flow.test.mjs) for the native flow interpreter (FlowEngine).
public enum AppFlows {
    public static func flow(_ name: String) -> FlowJSON? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Flows"),
              let data = try? Data(contentsOf: url) else { return nil }
        return FlowJSON.parse(data)
    }
}

// 🤖 The brand mark for Eleven-the-guide's threads: the app icon (the purple
// "11" tile — web parity: welcome.js wears /static/icon-192.png), bundled per
// the each-surface-embeds-its-own-copy convention in AGENTS.md. Eleven has no
// gender and no face — the mark is the product's, worn where an avatar goes.
public enum ElevenBrand {
    public static let icon: PlatformImage? = {
        guard let url = Bundle.module.url(forResource: "icon-192", withExtension: "png", subdirectory: "Icons"),
              let data = try? Data(contentsOf: url) else { return nil }
        return PlatformImage(data: data)
    }()
}
