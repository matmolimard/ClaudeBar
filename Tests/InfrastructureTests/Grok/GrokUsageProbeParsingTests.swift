import Foundation
import Testing
@testable import Infrastructure
@testable import Domain

@Suite("GrokUsageProbe Parsing Tests")
struct GrokUsageProbeParsingTests {

    // MARK: - Real API Response

    @Test
    func `parse real SuperGrok billing response`() throws {
        // Actual response from cli-chat-proxy.grok.com/v1/billing
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 15000 },
                "used": { "val": 1787 },
                "onDemandCap": { "val": 0 },
                "billingPeriodStart": "2026-07-01T00:00:00+00:00",
                "billingPeriodEnd": "2026-08-01T00:00:00+00:00",
                "history": [
                    { "billingCycle": { "year": 2026, "month": 6 }, "includedUsed": { "val": 0 }, "onDemandUsed": { "val": 0 }, "totalUsed": { "val": 0 } }
                ]
            }
        }
        """.data(using: .utf8)!

        let snapshot = try GrokUsageProbe.parseBilling(json)

        #expect(snapshot.providerId == "grok")
        #expect(snapshot.quotas.count == 1)

        let quota = snapshot.quotas[0]
        #expect(quota.quotaType == .timeLimit("Monthly"))
        // (15000 - 1787) / 15000 * 100 = 88.0866...
        #expect(abs(quota.percentRemaining - 88.087) < 0.01)
        #expect(quota.resetText == "1787/15000 credits")
        #expect(quota.resetsAt != nil)
    }

    // MARK: - Percentage Math

    @Test
    func `maps percentage correctly for half-used quota`() throws {
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 1000 },
                "used": { "val": 500 },
                "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!

        let snapshot = try GrokUsageProbe.parseBilling(json)

        #expect(snapshot.quotas.count == 1)
        #expect(abs(snapshot.quotas[0].percentRemaining - 50.0) < 0.01)
        #expect(snapshot.quotas[0].resetText == "500/1000 credits")
    }

    // MARK: - Depleted & Over-limit

    @Test
    func `parse depleted quota`() throws {
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 15000 },
                "used": { "val": 15000 },
                "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!

        let snapshot = try GrokUsageProbe.parseBilling(json)

        #expect(snapshot.quotas.count == 1)
        #expect(snapshot.quotas[0].percentRemaining == 0)
        #expect(snapshot.quotas[0].resetText == "15000/15000 credits")
    }

    @Test
    func `parse over-limit usage clamps to zero`() throws {
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 15000 },
                "used": { "val": 16000 },
                "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!

        let snapshot = try GrokUsageProbe.parseBilling(json)

        #expect(snapshot.quotas.count == 1)
        #expect(snapshot.quotas[0].percentRemaining == 0)
    }

    // MARK: - Numeric Type Handling

    @Test
    func `parse val fields as doubles`() throws {
        // JSONSerialization may surface numbers as Double
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 15000.0 },
                "used": { "val": 1787.0 },
                "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!

        let snapshot = try GrokUsageProbe.parseBilling(json)

        #expect(snapshot.quotas.count == 1)
        #expect(abs(snapshot.quotas[0].percentRemaining - 88.087) < 0.01)
        #expect(snapshot.quotas[0].resetText == "1787/15000 credits")
    }

    // MARK: - Reset Time

    @Test
    func `parse reset time with timezone offset`() throws {
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 100 },
                "used": { "val": 10 },
                "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!

        let snapshot = try GrokUsageProbe.parseBilling(json)
        #expect(snapshot.quotas[0].resetsAt != nil)
    }

    @Test
    func `parse reset time with Z suffix`() throws {
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 100 },
                "used": { "val": 10 },
                "billingPeriodEnd": "2026-08-01T00:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let snapshot = try GrokUsageProbe.parseBilling(json)
        #expect(snapshot.quotas[0].resetsAt != nil)
    }

    @Test
    func `missing reset time still yields quota`() throws {
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 100 },
                "used": { "val": 10 }
            }
        }
        """.data(using: .utf8)!

        let snapshot = try GrokUsageProbe.parseBilling(json)
        #expect(snapshot.quotas.count == 1)
        #expect(snapshot.quotas[0].resetsAt == nil)
    }

    // MARK: - Error Cases

    @Test
    func `parse empty response throws error`() {
        let json = "{}".data(using: .utf8)!

        #expect(throws: ProbeError.self) {
            try GrokUsageProbe.parseBilling(json)
        }
    }

    @Test
    func `parse invalid json throws error`() {
        let json = "not json".data(using: .utf8)!

        #expect(throws: ProbeError.self) {
            try GrokUsageProbe.parseBilling(json)
        }
    }

    @Test
    func `parse response with no config throws error`() {
        let json = """
        { "something": "else" }
        """.data(using: .utf8)!

        #expect(throws: ProbeError.self) {
            try GrokUsageProbe.parseBilling(json)
        }
    }

    @Test
    func `parse zero monthly limit throws error`() {
        // Avoid divide-by-zero; treat as no usable data
        let json = """
        {
            "config": {
                "monthlyLimit": { "val": 0 },
                "used": { "val": 0 },
                "billingPeriodEnd": "2026-08-01T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!

        #expect(throws: ProbeError.self) {
            try GrokUsageProbe.parseBilling(json)
        }
    }
}
