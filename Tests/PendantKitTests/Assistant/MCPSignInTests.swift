import Foundation
import Synchronization
import XCTest
@testable import PendantKit

final class MCPSignInTests: XCTestCase {
    private let address = URL(string: "https://tools.example.com/public/mcp")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let resource = #"{"resource":"https://tools.example.com/public/mcp","authorization_servers":["https://auth.example.com/one"],"scopes_supported":["read","write"]}"#
    private let server = #"{"issuer":"https://auth.example.com/one","authorization_endpoint":"https://auth.example.com/authorize?x=1","token_endpoint":"https://auth.example.com/token","registration_endpoint":"https://auth.example.com/register","code_challenge_methods_supported":["S256"],"scopes_supported":["read","offline_access"],"authorization_response_iss_parameter_supported":true}"#
    private let client = #"{"client_id":"abc"}"#
    private func signIn(_ wire: FalseWire) -> MCPSignIn { MCPSignIn(wire: wire, now: { [now] in now }) }
    private func query(_ url: URL) -> [String: String] { Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") }) }
    private func form(_ request: URLRequest) -> [String: String] { query(URL(string: "https://x/?" + String(decoding: request.httpBody ?? Data(), as: UTF8.self))!) }

    private func problem(_ answers: [FalseWire.Answer], challenge: String? = nil) async -> MCPSignIn.Problem? {
        do {
            _ = try await signIn(FalseWire(answers)).start(address, challenge: challenge, port: 5000)
            return nil
        } catch { return error as? MCPSignIn.Problem }
    }

    func testTheWholeWay() async throws {
        let wire = FalseWire([.init(text: resource), .init(text: server), .init(status: 201, text: client), .init(text: #"{"access_token":"a1","token_type":"Bearer","expires_in":600,"refresh_token":"r1","scope":"read"}"#)])
        let signIn = signIn(wire)
        let attempt = try await signIn.start(address, challenge: #"Bearer error="x", resource_metadata="https://tools.example.com/facts", scope="read""#, port: 5000)
        XCTAssertEqual(wire.requests.map { $0.url!.absoluteString }, ["https://tools.example.com/facts", "https://auth.example.com/.well-known/oauth-authorization-server/one", "https://auth.example.com/register"])
        let page = query(attempt.page)
        XCTAssertEqual(page["x"], "1")
        XCTAssertEqual(page["resource"], "https://tools.example.com/public/mcp")
        XCTAssertEqual(page["scope"], "read offline_access")
        XCTAssertEqual(page["code_challenge_method"], "S256")
        XCTAssertEqual(page["redirect_uri"], "http://127.0.0.1:5000/callback")
        XCTAssertEqual(try wire.body(2)["redirect_uris"], ["http://127.0.0.1:5000/callback"])
        let account = try await signIn.finish(attempt, callback: "/callback?code=c1&state=\(attempt.state)&iss=https%3A%2F%2Fauth.example.com%2Fone")
        let sent = form(wire.requests[3])
        XCTAssertEqual(sent["code"], "c1")
        XCTAssertEqual(sent["code_verifier"], attempt.verifier)
        XCTAssertEqual(sent["resource"], "https://tools.example.com/public/mcp")
        XCTAssertEqual(sent["client_id"], "abc")
        XCTAssertEqual(account.accessToken, "a1")
        XCTAssertEqual(account.expires, now.addingTimeInterval(600))
        XCTAssertEqual(account.scopes, ["read"])
    }

    func testAnAnswerOfAnotherServerIsNotUsed() async throws {
        for (query, wanted) in [("code=c&iss=https%3A%2F%2Fevil.example.com", MCPSignIn.Problem.notSafe), ("code=c", .notSafe), ("error=access_denied&iss=https%3A%2F%2Fauth.example.com%2Fone", .refused)] {
            let wire = FalseWire([.init(text: resource), .init(text: server), .init(status: 201, text: client)]), signIn = signIn(wire)
            let attempt = try await signIn.start(address, challenge: nil, port: 5000)
            do {
                _ = try await signIn.finish(attempt, callback: "/callback?\(query)&state=\(attempt.state)")
                XCTFail(query)
            } catch { XCTAssertEqual(error as? MCPSignIn.Problem, wanted, query) }
            XCTAssertEqual(wire.requests.count, 3, "no code went out")
            XCTAssertFalse(MCPSignIn.isCallback("/callback?code=c&state=other", of: attempt))
        }
    }

    func testAServerCannotAskForTheTokenOfAnotherOne() async {
        for wrong in ["https://honest.example.com/mcp", "http://tools.example.com/public/mcp", "https://tools.example.com/other", "https://tools.example.com:444/public/mcp"] {
            let found = await problem([.init(text: resource.replacingOccurrences(of: #""resource":"https://tools.example.com/public/mcp""#, with: #""resource":"\#(wrong)""#))])
            XCTAssertEqual(found, .notSafe, wrong)
        }
    }

    func testWhatIsNotSafe() async {
        for (from, to) in [(#""issuer":"https://auth.example.com/one""#, #""issuer":"https://honest.example.com""#), (#"["S256"]"#, #"["plain"]"#), ("https://auth.example.com/token", "http://auth.example.com/token")] {
            let found = await problem([.init(text: resource), .init(text: server.replacingOccurrences(of: from, with: to))])
            XCTAssertEqual(found, .notSafe, to)
        }
        let plain = await problem([], challenge: #"Bearer resource_metadata="http://tools.example.com/facts""#)
        XCTAssertEqual(plain, .notSafe)
    }

    func testAServerCannotSendTheIPhoneIntoThePersonsOwnNetwork() async {
        let other = await problem([], challenge: #"Bearer resource_metadata="https://nas.example.org/facts""#)
        XCTAssertEqual(other, .notSafe)
        for host in ["nas", "192.168.1.1", "[fd00::1]", "nas.local", "nas.tail1234.ts.net", "0x7f.1", "router.lan"] {
            let issuer = await problem([.init(text: resource.replacingOccurrences(of: "https://auth.example.com", with: "https://\(host)"))])
            XCTAssertEqual(issuer, .notSafe, host)
            for place in ["token", "register", "authorize"] {
                let found = await problem([.init(text: resource), .init(text: server.replacingOccurrences(of: "https://auth.example.com/\(place)", with: "https://\(host)/\(place)"))])
                XCTAssertEqual(found, .notSafe, "\(host) \(place)")
            }
        }
        // The person typed this one.
        XCTAssertTrue(MCPSignIn.isOpen(URL(string: "https://nas.tail1234.ts.net/token")!, for: URL(string: "https://nas.tail1234.ts.net/mcp")!))
    }

    func testARefreshThatNeverEndsHoldsNoQuestion() async throws {
        struct Slow: AssistantWire {
            func open(_ request: URLRequest) async throws -> AssistantReply {
                try await Task.sleep(for: .seconds(60))
                throw AssistantProblem.cut
            }
        }
        let old = account(expires: now), began = ContinuousClock.now
        let tokens = MCPTokens(signIn: MCPSignIn(wire: Slow(), now: { [now] in now }), now: { [now] in now }, limit: .milliseconds(50), load: { old }, save: { _, _ in true })
        for _ in 0..<2 { // the second one does not wait for the first
            do {
                _ = try await tokens.token()
                XCTFail("no token came")
            } catch { XCTAssertEqual(error as? AssistantProblem, .tooSlow) }
        }
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(10))
    }

    func testALateRefreshIsStoredAndHoldsNobody() async throws {
        struct Late: AssistantWire {
            func open(_ request: URLRequest) async throws -> AssistantReply {
                try await Task.sleep(for: .milliseconds(400))
                return AssistantReply(status: 200, headers: [:], body: AsyncThrowingStream { $0.yield(Data(#"{"access_token":"a2","refresh_token":"r2"}"#.utf8)); $0.finish() })
            }
        }
        let stored = Mutex(account(expires: now))
        let tokens = MCPTokens(signIn: MCPSignIn(wire: Late(), now: { [now] in now }), now: { [now] in now }, limit: .milliseconds(100), load: { stored.withLock { $0 } }) { new, old in
            stored.withLock { guard $0 == old else { return false }; $0 = new; return true }
        }
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<3 { group.addTask { do { _ = try await tokens.token(); return false } catch { return error as? AssistantProblem == .tooSlow } } }
            for await isLate in group { XCTAssertTrue(isLate) }
        }
        for _ in 0..<100 where stored.withLock({ $0.refreshToken }) != "r2" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(stored.withLock { $0.refreshToken }, "r2")
        let token = try await tokens.token()
        XCTAssertEqual(token, "a2")
    }

    func testWithoutARegistrationThePersonNeedsAToken() async {
        let closed = await problem([.init(text: resource), .init(text: server.replacingOccurrences(of: "registration_endpoint", with: "other"))])
        XCTAssertEqual(closed, .needsToken)
        let nothing = await problem(Array(repeating: .init(status: 404, text: ""), count: 6))
        XCTAssertEqual(nothing, .needsToken)
    }

    func testEachPlaceIsTriedInOrder() async {
        let wire = FalseWire([.init(status: 404, text: ""), .init(text: resource)] + Array(repeating: .init(status: 404, text: ""), count: 3))
        _ = try? await signIn(wire).start(address, challenge: nil, port: 1)
        XCTAssertEqual(wire.requests.map { $0.url!.absoluteString }, ["https://tools.example.com/.well-known/oauth-protected-resource/public/mcp", "https://tools.example.com/.well-known/oauth-protected-resource",
            "https://auth.example.com/.well-known/oauth-authorization-server/one", "https://auth.example.com/.well-known/openid-configuration/one", "https://auth.example.com/one/.well-known/openid-configuration"])
    }

    // MARK: Tokens

    private func account(expires: Date?, refresh: String? = "r1") -> MCPAccount {
        MCPAccount(resource: "https://tools.example.com", issuer: "https://auth.example.com", tokens: URL(string: "https://auth.example.com/token")!, clientID: "abc", clientSecret: "s:1", method: "client_secret_basic", accessToken: "a1", refreshToken: refresh, expires: expires, scopes: [])
    }

    private func tokens(_ wire: FalseWire, _ first: MCPAccount) -> (MCPTokens, @Sendable () -> MCPAccount) {
        final class Box: Sendable {
            let one: Mutex<MCPAccount>
            init(_ first: MCPAccount) { one = Mutex(first) }
        }
        let box = Box(first)
        return (MCPTokens(signIn: signIn(wire), now: { [now] in now }, load: { box.one.withLock { $0 } }, save: { new, old in box.one.withLock { guard $0 == old else { return false }; $0 = new; return true } }), { box.one.withLock { $0 } })
    }

    func testAnOldTokenIsRenewedOneTime() async throws {
        let wire = FalseWire([.init(text: #"{"access_token":"a2","token_type":"bearer","expires_in":600,"refresh_token":"r2"}"#)])
        let (tokens, stored) = tokens(wire, account(expires: now))
        async let one = tokens.token()
        async let two = tokens.token()
        let both = try await [one, two]
        XCTAssertEqual(both, ["a2", "a2"])
        XCTAssertEqual(wire.requests.count, 1)
        XCTAssertEqual(stored().refreshToken, "r2")
        XCTAssertEqual(wire.requests[0].value(forHTTPHeaderField: "authorization"), "Basic " + Data("abc:s%3A1".utf8).base64EncodedString())
        XCTAssertNil(form(wire.requests[0])["client_secret"])
    }

    func testARefreshDoesNotReplaceANewSignIn() async throws {
        let first = account(expires: now), wire = FalseWire([.init(text: #"{"access_token":"a2","refresh_token":"r2"}"#)])
        var second = account(expires: nil)
        second.accessToken = "b1"
        let stored = Mutex(first)
        // The person signs in again while the refresh is on its way.
        let tokens = MCPTokens(signIn: signIn(wire), now: { [now] in now }, load: { stored.withLock { $0 } }) { [second] new, old in
            stored.withLock { $0 = second }
            return stored.withLock { guard $0 == old else { return false }; $0 = new; return true }
        }
        let token = try await tokens.token()
        XCTAssertEqual(token, "b1")
        XCTAssertEqual(stored.withLock { $0 }, second)
    }

    func testARefusedTokenIsRenewedOrThePersonSignsInAgain() async throws {
        let (good, stored) = tokens(FalseWire([.init(text: #"{"access_token":"a2"}"#)]), account(expires: nil))
        let isNew = try await good.renew(after: "a1")
        XCTAssertTrue(isNew)
        XCTAssertEqual(stored().accessToken, "a2")
        XCTAssertEqual(stored().refreshToken, "r1")
        let (without, _) = tokens(FalseWire([]), account(expires: nil, refresh: nil))
        let canRenew = try await without.renew(after: "a1")
        XCTAssertFalse(canRenew)
        let (ended, _) = tokens(FalseWire([.init(status: 400, text: #"{"error":"invalid_grant"}"#)]), account(expires: now))
        do {
            _ = try await ended.token()
            XCTFail("the sign-in ended")
        } catch { XCTAssertEqual(error as? MCPProblem, .signIn(header: nil)) }
    }
}
