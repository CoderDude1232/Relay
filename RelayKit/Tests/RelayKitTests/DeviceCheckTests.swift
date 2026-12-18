//
//  DeviceCheckTests.swift
//  RelayKitTests
//

import Foundation
@testable import RelayKit
import Testing

@Suite struct DeviceCheckTests {
    actor Counter {
        var calls = 0
        func next() -> Data { calls += 1; return Data("token-\(calls)".utf8) }
    }

    @Test func whenRequestsCarryAToken() async {
        let check = RelayDeviceCheck()
        #expect(await check.token(forPath: "/v1/accounts", authenticated: false) == nil) // no provider yet
        let counter = Counter()
        await check.setProvider { await counter.next() }

        // Sign-in routes always; other anonymous ones never.
        #expect(await check.token(forPath: "/v1/accounts", authenticated: false) != nil)
        #expect(await check.token(forPath: "/v1/email/verify", authenticated: false) != nil)
        #expect(await check.token(forPath: "/v1/messages/sealed", authenticated: false) == nil)
        #expect(await check.token(forPath: "/v1/device-check/appeals", authenticated: false) != nil)
        #expect(await check.token(forPath: "/v1/device-check/appeals/x/redeem", authenticated: false) != nil)
        #expect(await check.token(forPath: "/v1/device-check/appeals/x/status", authenticated: false) == nil)
        #expect(await counter.calls == 1) // reused within a sign-in

        // Authenticated: once, then not again until asked.
        #expect(await check.token(forPath: "/v1/keys/count", authenticated: true) != nil)
        #expect(await check.token(forPath: "/v1/keys/count", authenticated: true) == nil)
        await check.sendNextTime()
        #expect(await check.token(forPath: "/v1/keys/count", authenticated: true) != nil)
    }

    @Test func refusalsNamedInPlainWords() {
        #expect(RelayAPIError.http(status: 403, message: "account suspended").errorDescription == "This account has been suspended.")
        #expect(RelayAPIError.http(status: 403, message: "device not allowed").errorDescription == "This iPhone can't be used with Relay.")
    }
}
