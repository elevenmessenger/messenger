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
