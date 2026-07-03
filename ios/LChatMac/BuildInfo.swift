import Foundation

struct BuildInfo {
    #if GIT_SHA
    static let gitSha = String(stringLiteral: GIT_SHA).prefix(7)
    #else
    static let gitSha = "unknown"
    #endif

    static let versionString: String = {
        let bundle = Bundle.main
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (build \(build))"
    }()

    static var buildDescription: String {
        "Eleven \(versionString)\nGit: \(gitSha)"
    }
}
