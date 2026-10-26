import CryptoKit
import Foundation
import XCTest
@testable import LChatCore

// 🤖 Approve-from-device wire contract, read from the SOURCE TREE — the same
// home/test/approve.vectors.json the web (home/test/approvals.test.mjs) and
// the Go relay (home/approvals_test.go) run. HomeApproval must derive the
// same commitment and code, open the web-sealed name and hand-over, and
// refuse a hand-over that isn't from the committed approver key.
final class ApproveVectorTests: XCTestCase {
    private static var url: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
            .appending(path: "home/test/approve.vectors.json")
    }

    private func root() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.url)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func fixture() throws -> [String: String] {
        try XCTUnwrap(try root()["fixture"] as? [String: String], "vector file has no fixture")
    }

    private func bytes(_ f: [String: String], _ k: String) throws -> Data {
        try XCTUnwrap(Data(base64urlEncoded: try XCTUnwrap(f[k], "fixture.\(k) missing")))
    }

    private func priv(_ f: [String: String], _ k: String) throws -> P256.KeyAgreement.PrivateKey {
        try P256.KeyAgreement.PrivateKey(derRepresentation: try bytes(f, k))
    }

    func testCommitmentAndCode() throws {
        let f = try fixture()
        let commit = HomeApproval.commit(pubN: try bytes(f, "pubN"), nonceN: try bytes(f, "nonceN"))
        XCTAssertEqual(commit.base64urlEncodedString(), f["commit"])
        let code = HomeApproval.code(pubN: try bytes(f, "pubN"), nonceN: try bytes(f, "nonceN"),
                                     pubA: try bytes(f, "pubA"), nonceA: try bytes(f, "nonceA"))
        XCTAssertEqual(code, f["code"])
        XCTAssertEqual(HomeApproval.formatted("012345"), "012 345")
    }

    func testDigestToCodeEdges() throws {
        let rows = try XCTUnwrap(try root()["digestToCode"] as? [[String: String]])
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            let hex = try XCTUnwrap(row["digestHead"])
            var d = Data()
            var i = hex.startIndex
            while i < hex.endIndex {
                let j = hex.index(i, offsetBy: 2)
                d.append(UInt8(hex[i..<j], radix: 16)!)
                i = j
            }
            XCTAssertEqual(HomeApproval.code(fromDigest: d), row["code"], hex)
        }
    }

    func testOpensWebSealedNameAndHandover() throws {
        let f = try fixture()
        XCTAssertEqual(HomeApproval.openLabel(try XCTUnwrap(f["sealedLabel"]), privA: try priv(f, "privAPkcs8")),
                       f["label"])
        let dek = try HomeApproval.openHandover(wrapB64: try XCTUnwrap(f["wrap"]),
                                                privN: try priv(f, "privNPkcs8"), pubA: try bytes(f, "pubA"))
        XCTAssertEqual(dek.withUnsafeBytes { Data($0) }, try bytes(f, "dekRaw"))
    }

    func testRefusesAHandoverNotFromTheCommittedApprover() throws {
        let f = try fixture()
        // A relay's own key, wrapping a DEK of its choosing to pubN.
        let relay = P256.KeyAgreement.PrivateKey()
        let forged = try HomeApproval.wrapForNewDevice(dek: SymmetricKey(size: .bits256),
                                                       pubN: try bytes(f, "pubN"), privA: relay)
        XCTAssertThrowsError(try HomeApproval.openHandover(wrapB64: forged, privN: try priv(f, "privNPkcs8"),
                                                           pubA: try bytes(f, "pubA")))
    }

    func testSwiftApproverRoundTripsWithTheWebFormat() throws {
        let n = P256.KeyAgreement.PrivateKey()
        let a = P256.KeyAgreement.PrivateKey()
        let dek = SymmetricKey(size: .bits256)
        let wrap = try HomeApproval.wrapForNewDevice(dek: dek, pubN: n.publicKey.x963Representation, privA: a)
        // The web opens this with unwrapWithPrivateKey: plain ECIES, sender = pubA.
        XCTAssertEqual(try ECIES.unwrapBytes(wrappedB64: wrap, priv: n), dek.withUnsafeBytes { Data($0) })
        let back = try HomeApproval.openHandover(wrapB64: wrap, privN: n, pubA: a.publicKey.x963Representation)
        XCTAssertEqual(back.withUnsafeBytes { Data($0) }, dek.withUnsafeBytes { Data($0) })
        let sealed = try HomeApproval.sealLabel("iPhone", pubAB64: a.publicKey.x963Representation.base64urlEncodedString())
        XCTAssertEqual(HomeApproval.openLabel(sealed, privA: a), "iPhone")
    }
}
