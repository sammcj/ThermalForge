//
//  DaemonInvariantsTests.swift
//  ThermalForge
//
//  Phase 3 invariants, tested hardware-free via the extracted decision types:
//  the token-bucket rate limiter (burst / refill / ramp-never-trips / flood) and
//  the thermal-floor decision (engage only for a below-max hold while overheating,
//  restore only past the hysteresis point, thresholds mirrored from FanProfile).
//

import Foundation
import Testing

@testable import ThermalForgeCore

@Suite("Daemon invariants (Phase 3)")
struct DaemonInvariantsTests {

    // MARK: - Rate limiter

    @Test("burst up to capacity, then rate-limited, then refills at the rate")
    func rateLimiterBucket() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var rl = RateLimiter(capacity: 20, refillPerSecond: 10, now: t0)

        for _ in 0..<20 { let ok = rl.allow(now: t0); #expect(ok) }   // full burst
        let drained = rl.allow(now: t0); #expect(drained == false)   // no time elapsed

        // After 1s, ~10 tokens are back.
        let t1 = t0.addingTimeInterval(1.0)
        var allowed = 0
        for _ in 0..<20 { if rl.allow(now: t1) { allowed += 1 } }
        #expect(allowed == 10)
        let stillDenied = rl.allow(now: t1); #expect(stillDenied == false)
    }

    @Test("a steady ~10/s ramp (the pump's coalesced rate) never trips")
    func rateLimiterRampNeverTrips() {
        var t = Date(timeIntervalSinceReferenceDate: 0)
        var rl = RateLimiter(capacity: 20, refillPerSecond: 10, now: t)
        for _ in 0..<100 {                 // 10s of 10/s, spaced 100ms
            let ok = rl.allow(now: t)
            #expect(ok)
            t = t.addingTimeInterval(0.1)
        }
    }

    @Test("an instantaneous flood is capped at the burst size")
    func rateLimiterFloodThrottled() {
        let t = Date(timeIntervalSinceReferenceDate: 0)
        var rl = RateLimiter(capacity: 20, refillPerSecond: 10, now: t)
        var allowed = 0
        for _ in 0..<1000 { if rl.allow(now: t) { allowed += 1 } }
        #expect(allowed == 20)
    }

    // MARK: - Wake re-apply

    @Test("a wake re-apply runs only if the captured hold is still current and not suspended")
    func wakeReapplyRechecksHold() {
        #expect(WakeReapply.shouldApply(captured: "set 2000", current: "set 2000", safetySuspended: false))
        // Released during the 2s delay (e.g. Smart sent auto): replaying would pin the fans.
        #expect(!WakeReapply.shouldApply(captured: "set 2000", current: nil, safetySuspended: false))
        // Replaced by a newer hold: the newer one is already applied.
        #expect(!WakeReapply.shouldApply(captured: "set 2000", current: "set 3000", safetySuspended: false))
        // Governor holds the fans at max: replaying would drop them while hot.
        #expect(!WakeReapply.shouldApply(captured: "set 2000", current: "set 2000", safetySuspended: true))
    }
}
