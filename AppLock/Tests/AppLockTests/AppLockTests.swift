//
//  AppLockTests.swift
//  AppLockTests
//
//  The lock as a state machine, through its interface, with fakes for the
//  Keychain, the database, the relay and Face ID. PBKDF2 runs for real
//  (600k rounds), so each PIN costs a few tenths of a second.
//

import Foundation
import SecureStorage
import Testing

@testable import AppLock

@MainActor
@Suite struct AppLockTests {

    // MARK: Forget mode

    @Test func backgroundInForgetModeClosesForgetsAndClears() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .forget, pin: "2468")
        #expect(lock.mode == .forget)
        #expect(try h.keychain.hasSealedDatabaseKey())

        lock.didEnterBackground(inCall: false)

        // Closed first, with the key still there, then the key goes, then the copies.
        #expect(h.database.events == [.close, .clearCopies])
        #expect(h.database.keyPresentAtClose == [true])
        #expect(!h.keychain.hasMasterKey)
        #expect(try h.keychain.isDatabaseKeyForgotten())
        #expect(lock.state.pinLocked)
        #expect(h.presenter.states.last?.pinLocked == true)

        // Next launch: the database stays shut until the PIN.
        let relaunched = h.launch()
        #expect(!relaunched.mayOpenDatabase())
        #expect(relaunched.state.pinLocked)
    }

    @Test func forgetModeNeverForgetsWithoutASealedCopy() async throws {
        let h = Harness { $0.set(PinLockMode.forget.rawValue, forKey: AppLockDefaults.pinLockMode) }
        let lock = h.launch()
        lock.didEnterBackground(inCall: false)
        #expect(h.database.events.isEmpty)
        #expect(h.keychain.hasMasterKey)
    }

    @Test func forgetModeUnlocksWithTheRightPinAndCountsWrongOnes() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .forget, pin: "2468")
        lock.didEnterBackground(inCall: false)

        #expect(await lock.unlock(.pin("1111")) == .wrong(attemptsLeft: 9))
        #expect(await lock.unlock(.pin("1112")) == .wrong(attemptsLeft: 8))
        #expect(lock.state.pinLocked)
        #expect(!h.keychain.hasMasterKey)
        #expect(!h.database.events.contains(.reopen))

        #expect(await lock.unlock(.pin("2468")) == .unlocked)
        #expect(!lock.state.pinLocked)
        #expect(h.keychain.hasMasterKey)
        #expect(h.database.events.last == .reopen)
    }

    @Test func forgetModeNeedsTheRelay() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .forget, pin: "2468")
        lock.didEnterBackground(inCall: false)
        h.relay.offline = true
        #expect(await lock.unlock(.pin("2468")) == .needsInternet)
        #expect(lock.state.pinLocked)
    }

    @Test func aKeyTheRelayDeletedErasesThisDevice() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .forget, pin: "2468")
        lock.didEnterBackground(inCall: false)
        try await h.relay.deleteKey()
        #expect(await lock.unlock(.pin("2468")) == .erased)
        #expect(h.database.events.last == .wipe)
    }

    // MARK: Ask mode

    @Test func askModeLocksAndNothingOpensUntilThePin() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .ask, pin: "1357")

        lock.didEnterBackground(inCall: false)
        #expect(h.database.events == [.close, .clearCopies])
        #expect(h.keychain.hasMasterKey)  // Ask keeps the key
        #expect(lock.state.pinLocked)

        // A launch in the background (a push, say) leaves the database shut.
        let relaunched = h.launch()
        #expect(relaunched.state.pinLocked)
        #expect(!relaunched.mayOpenDatabase())

        #expect(await lock.unlock(.pin("0000")) == .wrong(attemptsLeft: nil))
        #expect(lock.state.pinLocked)
        #expect(h.database.events == [.close, .clearCopies])

        #expect(await lock.unlock(.pin("1357")) == .unlocked)
        #expect(!lock.state.pinLocked)
        #expect(h.database.events == [.close, .clearCopies, .reopen])
    }

    @Test func noLockingDuringACall() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .ask, pin: "1357")
        lock.didEnterBackground(inCall: true)
        #expect(h.database.events.isEmpty)
        #expect(!lock.state.pinLocked)
    }

    @Test func wrongPinsAreCountedThenBackedOff() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .ask, pin: "1357")
        lock.didEnterBackground(inCall: false)

        for _ in 0..<AppLock.freeAttempts {
            #expect(await lock.unlock(.pin("0000")) == .wrong(attemptsLeft: nil))
        }
        #expect(h.keychain.secret(AppLock.Item.failures) == Data("3".utf8))
        // The fourth wrong PIN starts the backoff: 30 s.
        let until = h.clock.now.addingTimeInterval(30)
        #expect(await lock.unlock(.pin("0000")) == .waitUntil(until))
        // Even the right PIN waits it out.
        #expect(await lock.unlock(.pin("1357")) == .waitUntil(until))
        #expect(lock.state.pinLocked)

        // The count survives a relaunch, and doubles.
        h.clock.advance(31)
        let relaunched = h.launch()
        #expect(await relaunched.unlock(.pin("0000")) == .waitUntil(h.clock.now.addingTimeInterval(60)))

        // The right PIN resets it.
        h.clock.advance(61)
        #expect(await relaunched.unlock(.pin("1357")) == .unlocked)
        #expect(h.keychain.secret(AppLock.Item.failures) == nil)
    }

    // MARK: Distress PIN

    @Test func distressPinWipesEverything() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .forget, pin: "2468")
        try await lock.setDistressPin("9999")
        #expect(lock.hasDistressPin)
        lock.didEnterBackground(inCall: false)

        #expect(await lock.unlock(.pin("9999")) == .unlocked)
        #expect(h.relay.calls.suffix(2) == [.deleteKey, .emergencyWipe])
        #expect(h.database.events.last == .wipe)
        #expect(!h.database.events.contains(.reopen))
        #expect(lock.mode == .off)
        #expect(!lock.hasDistressPin)
        #expect(!lock.state.pinLocked)
        #expect(h.defaults.string(forKey: AppLockDefaults.pinLockMode) == "off")
    }

    @Test func distressPinIsCheckedBeforeTheRelay() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .forget, pin: "2468")
        try await lock.setDistressPin("9999")
        lock.didEnterBackground(inCall: false)
        let before = h.relay.calls
        _ = await lock.unlock(.pin("9999"))
        // No PIN attempt was sent: the relay can't tell which PIN was used.
        #expect(!h.relay.calls.dropFirst(before.count).contains(.evaluate))
    }

    @Test func distressPinMustDifferFromTheRelayPin() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .ask, pin: "1357")
        await #expect(throws: AppLock.SetupError.sameAsDistress) { try await lock.setDistressPin("1357") }
        try await lock.setDistressPin("9999")
        await #expect(throws: AppLock.SetupError.sameAsDistress) { try await lock.setUp(mode: .ask, pin: "9999") }
    }

    // MARK: Face ID screen lock

    @Test func faceIDTimeoutLocks() async throws {
        let h = Harness {
            $0.set(true, forKey: AppLockDefaults.screenLockEnabled)
            $0.set(60, forKey: AppLockDefaults.screenLockTimeout)
        }
        h.authenticator.succeeds = false
        let lock = h.launch()
        // Cold launch starts locked.
        #expect(lock.state.screenLocked)
        lock.sceneDidAppear()
        await settle()
        #expect(h.authenticator.asked == 1)
        #expect(lock.state.screenLocked)

        h.authenticator.succeeds = true
        #expect(await lock.unlock(.biometrics) == .unlocked)
        #expect(!lock.state.screenLocked)

        // Back within the timeout: still open.
        lock.willResignActive()
        h.clock.advance(59)
        lock.didBecomeActive()
        #expect(!lock.state.screenLocked)

        // Away longer: locked, and Face ID is asked.
        lock.willResignActive()
        h.clock.advance(60)
        h.authenticator.succeeds = false
        let asked = h.authenticator.asked
        lock.didBecomeActive()
        #expect(lock.state.screenLocked)
        #expect(h.presenter.states.last?.screenLocked == true)
        await settle()
        #expect(h.authenticator.asked == asked + 1)
        #expect(lock.state.screenLocked)
    }

    @Test func screenLockOffNeverLocks() async throws {
        let h = Harness()
        let lock = h.launch()
        #expect(!lock.state.screenLocked)
        lock.willResignActive()
        h.clock.advance(10_000)
        lock.didBecomeActive()
        #expect(!lock.state.screenLocked)
    }

    @Test func appSwitcherShieldFollowsTheLifecycle() {
        let h = Harness()
        let lock = h.launch()
        lock.willResignActive()
        #expect(h.presenter.obscured)
        lock.didBecomeActive()
        #expect(!h.presenter.obscured)
    }

    // MARK: Panic Mode control

    @Test func panicControlLocksHiddenChatsOncePerPress() {
        let h = Harness()
        h.panicControl.requestedAt = 100  // a press from before this launch
        let lock = h.launch()
        lock.didBecomeActive()
        #expect(h.hiddenChats.locked == 0)

        h.panicControl.requestedAt = 200
        lock.panicControlFired()
        #expect(h.hiddenChats.locked == 1)
        // The same press seen again on coming back: once only.
        lock.didBecomeActive()
        #expect(h.hiddenChats.locked == 1)

        // Pressed while suspended: caught on coming back.
        h.panicControl.requestedAt = 300
        lock.didBecomeActive()
        #expect(h.hiddenChats.locked == 2)
    }

    // MARK: Off

    @Test func turningOffOpensAndForgetsTheChecks() async throws {
        let h = Harness()
        let lock = h.launch()
        try await lock.setUp(mode: .forget, pin: "2468")
        try await lock.turnOff()
        #expect(lock.mode == .off)
        #expect(!(try h.keychain.hasSealedDatabaseKey()))
        #expect(h.relay.calls.last == .deleteKey)
        lock.didEnterBackground(inCall: false)
        #expect(h.database.events.isEmpty)
        #expect(!lock.state.pinLocked)
        #expect(h.launch().mayOpenDatabase())
    }

    /// Lets tasks the lock started run.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}
