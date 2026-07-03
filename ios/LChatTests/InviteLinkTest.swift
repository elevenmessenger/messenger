import Foundation

// Standalone gate for the invite-link parsing shared by both apps. Compiles the
// real InviteLink.swift and asserts the two entry points — OS-opened URLs and
// pasted links — accept/reject the right shapes, in particular that both the
// new "e1."-prefixed fragments and older unprefixed ones parse. Run via:
//
//   cd ios && swiftc -parse-as-library LChat/InviteLink.swift \
//     LChatTests/InviteLinkTest.swift -o /tmp/invitelink && /tmp/invitelink
//
@main
struct InviteLinkTest {
    static func main() {
        // parseJoinLink: new-format links, with and without the e1. prefix.
        expect(parseJoinLink("https://family.luan.chat/join/join#e1.abc123") != nil,
               "e1.-prefixed fragment parses")
        expect(parseJoinLink("https://family.luan.chat/join/join#abc123") != nil,
               "unprefixed fragment parses (older links)")
        expect(parseJoinLink("  https://h.luan.chat/join/x#e1.T \n") != nil,
               "whitespace is trimmed")
        expect(parseJoinLink("http://192.168.1.5:8080/join/x#e1.T")?.origin == "http://192.168.1.5:8080",
               "origin keeps scheme/host/port, drops path+fragment")
        expect(parseJoinLink("https://h.luan.chat/join/x#k=legacykey") == nil,
               "legacy #k= links are rejected")
        expect(parseJoinLink("https://h.luan.chat/join/x") == nil,
               "missing fragment is rejected")
        expect(parseJoinLink("https://h.luan.chat/other/x#e1.T") == nil,
               "non-/join/ path is rejected")
        expect(parseJoinLink("elevenmessenger://add?url=x") == nil,
               "custom scheme is not itself a join link")

        // inviteLink(fromOpenedURL:): the welcome page's custom-scheme form.
        let encoded = "https%3A%2F%2Ffamily.luan.chat%2Fjoin%2Fjoin%23e1.abc123"
        expect(opened("elevenmessenger://add?url=\(encoded)")
                   == "https://family.luan.chat/join/join#e1.abc123",
               "elevenmessenger://add unwraps + percent-decodes the url param")
        expect(opened("elevenmessenger://add") == nil,
               "custom scheme without a url param is rejected")
        expect(opened("elevenmessenger://other?url=\(encoded)") == nil,
               "custom scheme with an unknown host is rejected")

        // …and the universal-link form: the https invite passes straight through,
        // fragment intact.
        expect(opened("https://family.luan.chat/join/join#e1.abc123")
                   == "https://family.luan.chat/join/join#e1.abc123",
               "https universal link passes through with its fragment")
        expect(opened("ftp://h/join/x#e1.T") == nil,
               "other schemes are rejected")

        print("InviteLinkTest OK (\(passed) checks)")
    }

    static func opened(_ s: String) -> String? {
        URL(string: s).flatMap { inviteLink(fromOpenedURL: $0) }
    }

    static var passed = 0
    static func expect(_ ok: Bool, _ name: String) {
        guard ok else {
            FileHandle.standardError.write(Data("FAIL: \(name)\n".utf8))
            exit(1)
        }
        passed += 1
    }
}
