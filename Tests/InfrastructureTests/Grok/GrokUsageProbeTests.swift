import Testing
import Foundation
import Mockable
@testable import Infrastructure
@testable import Domain

@Suite
struct GrokUsageProbeTests {

    // MARK: - Helpers

    /// Writes a Grok CLI `auth.json` (composite-key shape) to a temp file and
    /// returns its path. The token lives under `.key` of the first entry.
    private func writeAuthFile(token: String = "test-access-token") throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("auth.json")

        let json: [String: Any] = [
            "https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828": [
                "key": token,
                "refresh_token": "refresh-xyz",
                "auth_mode": "Oidc",
                "email": "user@example.com"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: url)
        return url.path
    }

    private func billingResponse() -> Data {
        """
        {
            "config": {
                "monthlyLimit": { "val": 15000 },
                "used": { "val": 1787 },
                "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!
    }

    // MARK: - Availability

    @Test
    func `isAvailable returns false when auth file missing`() async {
        let probe = GrokUsageProbe(
            networkClient: MockNetworkClient(),
            authPathOverride: "/nonexistent/path/auth.json"
        )
        #expect(await probe.isAvailable() == false)
    }

    @Test
    func `isAvailable returns true when auth file present`() async throws {
        let path = try writeAuthFile()
        let probe = GrokUsageProbe(networkClient: MockNetworkClient(), authPathOverride: path)
        #expect(await probe.isAvailable() == true)
    }

    // MARK: - Probe

    @Test
    func `probe throws cliNotFound when auth file missing`() async {
        let probe = GrokUsageProbe(
            networkClient: MockNetworkClient(),
            authPathOverride: "/nonexistent/path/auth.json"
        )

        await #expect(throws: ProbeError.self) {
            try await probe.probe()
        }
    }

    @Test
    func `probe returns snapshot on success`() async throws {
        let path = try writeAuthFile()
        let mock = MockNetworkClient()
        given(mock)
            .request(.any)
            .willReturn((billingResponse(), HTTPURLResponse(url: URL(string: "https://cli-chat-proxy.grok.com/v1/billing")!, statusCode: 200, httpVersion: nil, headerFields: nil)!))

        let probe = GrokUsageProbe(networkClient: mock, authPathOverride: path)
        let snapshot = try await probe.probe()

        #expect(snapshot.providerId == "grok")
        #expect(snapshot.quotas.count == 1)
        #expect(abs(snapshot.quotas[0].percentRemaining - 88.087) < 0.01)
    }

    @Test
    func `probe sends Bearer authorization header`() async throws {
        let path = try writeAuthFile(token: "secret-token-123")
        let mock = MockNetworkClient()
        given(mock)
            .request(.any)
            .willProduce { request in
                let auth = request.value(forHTTPHeaderField: "Authorization")
                #expect(auth == "Bearer secret-token-123")
                return (self.billingResponse(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

        let probe = GrokUsageProbe(networkClient: mock, authPathOverride: path)
        _ = try await probe.probe()
    }

    @Test
    func `probe throws sessionExpired on 401`() async throws {
        let path = try writeAuthFile()
        let mock = MockNetworkClient()
        given(mock)
            .request(.any)
            .willReturn((Data(), HTTPURLResponse(url: URL(string: "https://cli-chat-proxy.grok.com/v1/billing")!, statusCode: 401, httpVersion: nil, headerFields: nil)!))

        let probe = GrokUsageProbe(networkClient: mock, authPathOverride: path)

        await #expect(throws: ProbeError.sessionExpired(hint: nil)) {
            try await probe.probe()
        }
    }

    @Test
    func `probe throws authenticationRequired on 403`() async throws {
        let path = try writeAuthFile()
        let mock = MockNetworkClient()
        given(mock)
            .request(.any)
            .willReturn((Data(), HTTPURLResponse(url: URL(string: "https://cli-chat-proxy.grok.com/v1/billing")!, statusCode: 403, httpVersion: nil, headerFields: nil)!))

        let probe = GrokUsageProbe(networkClient: mock, authPathOverride: path)

        await #expect(throws: ProbeError.authenticationRequired) {
            try await probe.probe()
        }
    }

    @Test
    func `probe throws authenticationRequired when token missing from auth file`() async throws {
        // auth.json exists but has no usable `.key`
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("auth.json")
        let data = try JSONSerialization.data(withJSONObject: ["some-key": ["refresh_token": "x"]])
        try data.write(to: url)

        let probe = GrokUsageProbe(networkClient: MockNetworkClient(), authPathOverride: url.path)

        await #expect(throws: ProbeError.authenticationRequired) {
            try await probe.probe()
        }
    }
}
