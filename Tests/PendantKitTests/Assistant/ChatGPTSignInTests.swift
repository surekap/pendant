import Foundation
import Synchronization
import XCTest
@testable import PendantKit
#if canImport(Security)
import Security
#endif

final class ChatGPTSignInTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let scopes = "openid chatgpt.tokens.use.direct"

    private func idToken(client: String = "oaiapp_1", nonce: String, issuer: String = "https://auth.openai.com", expires: Int = 1_800_003_600, subject: String = "me") -> String {
        let body: JSONValue = ["iss": .string(issuer), "aud": .string(client), "nonce": .string(nonce), "exp": .int(expires), "sub": .string(subject)]
        return "h." + ChatGPTSignIn.base64URL(try! body.encoded()) + ".s"
    }

    private func tokens(_ id: String, scope: String? = nil) -> String { #"{"access_token":"a1","refresh_token":"r1","id_token":"\#(id)","expires_in":3600,"scope":"\#(scope ?? scopes)"}"# }

    private func signIn(_ wire: FalseWire, isSigned: Bool = true) -> ChatGPTSignIn { ChatGPTSignIn(wire: wire, now: { [now] in now }, isSigned: { _, _ in isSigned }) }
    private func callback(_ attempt: ChatGPTSignIn.Attempt, client: String? = "oaiapp_1", state: String? = nil) -> String {
        "/auth/callback?code=c0de&scope=a+b&state=\(state ?? attempt.state)" + (client.map { "&client_id=\($0)" } ?? "")
    }

    private func finish(_ attempt: ChatGPTSignIn.Attempt, _ callback: String, _ answer: String, isSigned: Bool = true) async -> Result<ChatGPTAccount, any Error> {
        do { return .success(try await signIn(FalseWire([.init(text: answer), .init(text: #"{"keys":[]}"#)]), isSigned: isSigned).finish(attempt, callback: callback)) } catch { return .failure(error) }
    }

    func testThePage() throws {
        let host = UUID(), attempt = ChatGPTSignIn.start(host: host, port: 5_000)
        let items = Dictionary(uniqueKeysWithValues: URLComponents(url: attempt.page, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(items["client_id"], "dynamic_agent_client")
        XCTAssertEqual(items["agent_name_hint"], "Chinwaggle")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:5000/auth/callback")
        XCTAssertEqual(items["ext_agent_host_id"], "urn:uuid:\(host.uuidString.lowercased())")
        XCTAssertEqual(items["code_challenge"]?.count, 43)
        XCTAssertFalse(attempt.page.absoluteString.contains(attempt.verifier))
        XCTAssertNotEqual(attempt.state, ChatGPTSignIn.start(host: host, port: 5_000).state)
    }

    func testANewAccount() async throws {
        let attempt = ChatGPTSignIn.start(host: UUID(), port: 5_000)
        let account = try await finish(attempt, callback(attempt), tokens(idToken(nonce: attempt.nonce))).get()
        XCTAssertEqual([account.clientID, account.subject, account.accessToken, account.refreshToken], ["oaiapp_1", "me", "a1", "r1"])
        XCTAssertEqual(account.expires, now.addingTimeInterval(3_600))
    }

    func testWhatIsRefused() async throws {
        let attempt = ChatGPTSignIn.start(host: UUID(), port: 5_000), good = tokens(idToken(nonce: attempt.nonce))
        func check(_ callback: String, _ answer: String, isSigned: Bool = true, _ wanted: ChatGPTSignIn.Problem, line: UInt = #line) async {
            guard case .failure(let error) = await finish(attempt, callback, answer, isSigned: isSigned) else { return XCTFail("accepted", line: line) }
            XCTAssertEqual(error as? ChatGPTSignIn.Problem, wanted, line: line)
        }
        await check(callback(attempt, state: "other"), good, .wrongAnswer)
        await check(callback(attempt, client: nil), good, .wrongAnswer)
        await check(callback(attempt, client: "dynamic_agent_client"), good, .wrongAnswer)
        await check("/auth/callback?error=access_denied&state=\(attempt.state)", good, .refused)
        await check(callback(attempt), good, isSigned: false, .wrongAnswer)
        await check(callback(attempt), tokens(idToken(nonce: "old")), .wrongAnswer)
        await check(callback(attempt), tokens(idToken(client: "x", nonce: attempt.nonce)), .wrongAnswer)
        await check(callback(attempt), tokens(idToken(nonce: attempt.nonce, issuer: "https://example.com")), .wrongAnswer)
        await check(callback(attempt), tokens(idToken(nonce: attempt.nonce, expires: 1_799_999_000)), .wrongAnswer)
        await check(callback(attempt), tokens(idToken(nonce: attempt.nonce), scope: "openid"), .noPlanUse)
    }

    func testAnotherAccountDoesNotReplaceThisOne() async {
        let old = ChatGPTAccount(clientID: "oaiapp_1", subject: "me", idToken: "i", accessToken: "a", refreshToken: "r", expires: now)
        let attempt = ChatGPTSignIn.start(host: UUID(), port: 5_000, account: old)
        XCTAssertTrue(attempt.page.absoluteString.contains("id_token_hint=i"))
        XCTAssertFalse(attempt.page.absoluteString.contains("agent_name_hint"))
        guard case .failure(let error) = await finish(attempt, callback(attempt, client: nil), tokens(idToken(nonce: attempt.nonce, subject: "other"))) else { return XCTFail("accepted") }
        XCTAssertEqual(error as? ChatGPTSignIn.Problem, .otherAccount)
        guard case .failure = await finish(attempt, callback(attempt, client: "oaiapp_2"), tokens(idToken(nonce: attempt.nonce))) else { return XCTFail("accepted") }
        guard case .success = await finish(attempt, callback(attempt, client: nil), tokens(idToken(nonce: attempt.nonce))) else { return XCTFail("refused") }
    }

    func testOnlyTheRealCallbackCounts() {
        let attempt = ChatGPTSignIn.start(host: UUID(), port: 5_000)
        for other in ["/favicon.ico", "/auth/callback", "/auth/callback?state=x", "/auth/callback?state=\(attempt.state)&state=x", "/other?state=\(attempt.state)"] { XCTAssertFalse(ChatGPTSignIn.isCallback(other, of: attempt), other) }
        XCTAssertTrue(ChatGPTSignIn.isCallback(callback(attempt), of: attempt))
    }

    // MARK: The tokens

    private final class Shelf: Sendable { let account: Mutex<ChatGPTAccount?>; let isFull = Mutex(false); init(_ account: ChatGPTAccount?) { self.account = Mutex(account) } }

    private func shelf(expires: TimeInterval) -> Shelf { Shelf(.init(clientID: "c", subject: "me", idToken: "i", accessToken: "old", refreshToken: "r0", expires: now.addingTimeInterval(expires))) }
    private func tokens(_ wire: FalseWire, _ shelf: Shelf) -> ChatGPTTokens {
        ChatGPTTokens(signIn: signIn(wire), now: { [now] in now }, load: { shelf.account.withLock { $0 } }, save: { new in
            if shelf.isFull.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
            shelf.account.withLock { $0 = new }
        })
    }
    private let fresh = #"{"access_token":"new","refresh_token":"r1","expires_in":3600}"#

    func testOneRefreshForTwoRequests() async throws {
        let wire = FalseWire([.init(text: fresh)]), shelf = shelf(expires: 10), tokens = tokens(wire, shelf)
        async let one = tokens.token(), two = tokens.token()
        let both = try await [one, two]
        XCTAssertEqual(both, ["new", "new"])
        XCTAssertEqual(wire.requests.count, 1)
        XCTAssertEqual(shelf.account.withLock { $0?.refreshToken }, "r1")
        let third = try await tokens.token()
        XCTAssertEqual(third, "new")
    }

    /// The old refresh token is of no use any more, so the new one must not get lost.
    func testATokenThatCannotBeStoredIsKept() async throws {
        let wire = FalseWire([.init(text: fresh)]), shelf = shelf(expires: 10), tokens = tokens(wire, shelf)
        shelf.isFull.withLock { $0 = true }
        do { _ = try await tokens.token(); XCTFail("no error") } catch {}
        shelf.isFull.withLock { $0 = false }
        let next = try await tokens.token()
        XCTAssertEqual(next, "new")
        XCTAssertEqual(wire.requests.count, 1)
    }

    func testAnEndedSignIn() async {
        let tokens = tokens(FalseWire([.init(status: 400, text: #"{"error":"invalid_grant"}"#)]), shelf(expires: 10))
        do { _ = try await tokens.token(); XCTFail("no error") } catch { XCTAssertEqual(error as? AssistantProblem, .notSignedIn) }
    }

    // MARK: The signature

    #if canImport(Security)
    func testTheSignature() throws {
        let key = try XCTUnwrap(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        // PKCS #1: 30 82 xx xx, 02 82 01 01 00 <256 bytes>, 02 03 <3 bytes>
        let der = try XCTUnwrap(SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil) as Data?), n = der.subdata(in: 9..<265), e = der.suffix(3)
        let head = ChatGPTSignIn.base64URL(Data(#"{"alg":"RS256","kid":"k"}"#.utf8)), text = "\(head).e30"
        let signature = try XCTUnwrap(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(text.utf8) as CFData, nil) as Data?)
        func keys(_ kid: String) -> JSONValue { ["keys": [["kty": "RSA", "kid": .string(kid), "n": .string(ChatGPTSignIn.base64URL(n)), "e": .string(ChatGPTSignIn.base64URL(Data(e)))]]] }
        let token = text + "." + ChatGPTSignIn.base64URL(signature)
        XCTAssertTrue(ChatGPTSignIn.isSigned(token, keys("k")))
        XCTAssertFalse(ChatGPTSignIn.isSigned(token, keys("other")))
        XCTAssertFalse(ChatGPTSignIn.isSigned("\(head).e31.\(ChatGPTSignIn.base64URL(signature))", keys("k")))
        let none = ChatGPTSignIn.base64URL(Data(#"{"alg":"none","kid":"k"}"#.utf8))
        XCTAssertFalse(ChatGPTSignIn.isSigned("\(none).e30.", keys("k")))
    }
    #endif
}
