import Foundation

// 🤖 Loads the bundled app schemas (Schemas/<app>.json — byte-identical copies
// of the canonical web/static/apps/schemas/*.json, drift-gated by
// test/schema-engine.test.mjs). An app id with a schema here renders natively
// via SchemaAppView; every other mini-app keeps its webview surface.
@MainActor
public enum AppSchemaRegistry {
    private static var cache: [String: AppJSON?] = [:]

    public static func schema(for appId: String) -> AppJSON? {
        if let cached = cache[appId] { return cached }
        var loaded: AppJSON? = nil
        if let url = Bundle.module.url(forResource: appId, withExtension: "json", subdirectory: "Schemas"),
           let data = try? Data(contentsOf: url),
           let json = AppJSON.parse(data),
           case .object = json {
            loaded = json
        }
        cache[appId] = loaded
        return loaded
    }

    public static func hasSchema(for appId: String?) -> Bool {
        guard let appId, !appId.isEmpty else { return false }
        return schema(for: appId) != nil
    }
}
