//
//  ThermalMonitor.swift
//  ThermalForge
//
//  Polling engine that reads temperatures and applies fan profiles.
//
//  Dual-cadence design:
//  - Thermal tick (100ms): read temps, calculate curve, apply ramp governor, write fan speed
//  - Monitor tick (2s): process capture, anomaly detection, history logging
//

import Darwin
import Foundation

// MARK: - Fan Commands

public enum FanCommand: Equatable {
    case setMax
    case setRPM(Float)
    case setFan(index: Int, rpm: Float)
    case resetAuto

    /// A hold keeps fans at a manual setting (so an unsupervised one-shot could
    /// be reverted by the watchdog); resetAuto hands control back and isn't held.
    public var isHold: Bool {
        switch self {
        case .setMax, .setRPM, .setFan: return true
        case .resetAuto: return false
        }
    }

    /// Per-fan commands need the 0.1.5 `setfan` socket verb; older daemons
    /// reject them, so the router must version-gate and fall back to direct SMC.
    public var isPerFan: Bool {
        if case .setFan = self { return true }
        return false
    }
}

// MARK: - Monitor State

public enum MonitorState: Equatable {
    case idle
    case active(profileName: String)
    case safetyOverride
}

// MARK: - Thermal Monitor

/// `@unchecked Sendable`: mutable state is confined to `queue`; callers read it only
/// through `onUpdate`, and the callbacks are set before `start()`.
public final class ThermalMonitor: @unchecked Sendable {
    private var timer: DispatchSourceTimer?

    /// The monitor's work queue. Internal (not private) so unit tests can run
    /// tick() ON the queue and use a sync hop as a barrier behind async work.
    let queue = DispatchQueue(label: "com.thermalforge.monitor")

    /// Hardware status source — injected so unit tests can script fan modes
    /// without SMC; production always passes the fanControl-backed reader.
    private let readStatus: () throws -> ThermalStatus

    public private(set) var activeProfile: FanProfile
    public private(set) var state: MonitorState = .idle
    public private(set) var latestStatus: ThermalStatus?

    // MARK: - Tick Timing

    /// Thermal tick interval in seconds. Fan control runs at this rate.
    private let tickInterval: Float

    /// Monitor cadence: process capture + anomaly detection every N thermal ticks.
    /// At 100ms thermal tick, 20 × 0.1s = 2 seconds.
    private static let monitorCadence = 20

    /// UI update cadence: onUpdate fires at most every N thermal ticks,
    /// plus immediately on a visible change (profile/state) via StatusPushGate.
    /// At 100ms thermal tick, 10 × 0.1s = 1 second — the menu bar re-renders
    /// on every push (MenuBarExtra view graph + NSStatusItem snapshot), and a
    /// faster cadence spends most of an open menu's lifetime mid-rebuild,
    /// which can eat picker taps (see StatusPushGate).
    private static let uiUpdateCadence = 10

    private var tickCounter = 0

    /// Decides when onUpdate pushes: 1s cadence, immediate on visible change.
    private var pushGate = StatusPushGate(intervalTicks: uiUpdateCadence)

    // MARK: - Fan State

    private var lastAppliedRPMPercent: Float = 0
    private var fansCurrentlyRunning = false

    /// Hands-off handback retry cadence: while the hardware still reads manual
    /// on every 100ms tick, retry resetAuto at 1Hz — a healthy handback
    /// confirms on the next tick, and a 10Hz retry would only hammer the
    /// daemon. Internal for unit tests.
    static let handsOffRetryCadence = 10

    /// Default length of a handback watch.
    public static let handbackWatchSeconds: Float = 10

    /// Ticks remaining in an armed handback watch (see armHandbackWatch).
    private var handbackTicksLeft = 0
    private var sustainedAboveCount = 0
    /// Confirms the fans-off release with sustained cold instead of releasing
    /// on the first below-stopTemp tick. See FanOffGate.
    private var fanOffGate = FanOffGate()

    // MARK: - Smart Profile State

    private var tempHistory: [Float] = []

    // MARK: - Anomaly Detection

    /// Two-tier spike/drop detector (2s and 30s windows) with a 60s report
    /// cooldown — P-core peaks oscillate ±5°C at normal load, and a
    /// cooldown-less detector logs an event every few seconds all day.
    /// See AnomalyGate.
    private var anomalyGate = AnomalyGate()
    private var isCalibrating = false

    /// Rebuilt safety governor — pressure-primary with per-class thresholds and
    /// seconds-based persistence (measured elapsed time, so a cadence change
    /// can't rescale the windows). See SafetyGovernor.
    private var safetyGovernor = SafetyGovernor()
    private var lastGovernorTick: Date?

    // MARK: - Process Buffer

    /// Rolling buffer — captures what was running BEFORE a spike.
    /// 15 snapshots × 2 seconds = 30 seconds of pre-spike history.
    private var processBuffer: [(timestamp: String, processes: String)] = []
    private let isoFormatter = ISO8601DateFormatter()

    /// Call this to suppress anomaly logging during calibration
    public func setCalibrating(_ value: Bool) {
        queue.async { self.isCalibrating = value }
    }
    private var calibration: CalibrationData? = {
        guard let data = CalibrationData.load() else { return nil }
        if let error = data.validationError {
            TFLogger.shared.error("Calibration data rejected: \(error)")
            return nil
        }
        return data
    }()

    /// Called on UI update cadence (every 500ms) with updated status
    public var onUpdate: ((ThermalStatus, FanProfile, MonitorState) -> Void)?
    /// Called when a fan command needs to be executed (may require privilege)
    public var onFanCommand: ((FanCommand) throws -> Void)?

    public convenience init(fanControl: FanControl, profile: FanProfile = .silent) {
        self.init(profile: profile, readStatus: { try fanControl.status() })
    }

    init(profile: FanProfile = .silent,
         readStatus: @escaping () throws -> ThermalStatus) {
        self.activeProfile = profile
        self.tickInterval = 0.1
        self.fanOffGate = FanOffGate(tickInterval: tickInterval)
        self.readStatus = readStatus
    }

    // MARK: - Lifecycle

    public func start(interval: TimeInterval = 0.1) {
        stop()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Arm a bounded handback watch. For the next `seconds`, hands-off ticks
    /// CONFIRM the handback to Apple auto against the hardware fan mode
    /// instead of assuming it from our own bookkeeping, retrying resetAuto
    /// while any fan still reads manual. Bounded, so a dead daemon or an
    /// external tool legitimately holding manual is never fought forever.
    public func armHandbackWatch(seconds: Float = ThermalMonitor.handbackWatchSeconds) {
        queue.async { [self] in
            handbackTicksLeft = Int(seconds / tickInterval)
        }
    }

    /// Update the active profile.
    public func switchProfile(_ profile: FanProfile) {
        queue.async { [self] in
            // Leaving a safety override for a profile that controls the fans: the new
            // curve ramps down from max. Dropping to minimum would leave a hot machine
            // under-cooled while the cleared governor needs 10-60s to trip again.
            let fromOverride = state == .safetyOverride && !profile.curve.handsOff
            activeProfile = profile
            lastAppliedRPMPercent = fromOverride ? 1.0 : 0
            fansCurrentlyRunning = fromOverride
            sustainedAboveCount = 0
            tickCounter = 0
            // The switch drops state to idle and hands the fans to the new curve; a
            // latch left over from a trip would stop the governor tripping again.
            safetyGovernor.clearLatch()

            if profile.id == "smart" {
                // Reset Smart state and reload calibration data
                tempHistory.removeAll()
                let loaded = CalibrationData.load()
                if let error = loaded?.validationError {
                    TFLogger.shared.error("Calibration data rejected on reload: \(error)")
                    calibration = nil
                } else {
                    calibration = loaded
                }
            }

            state = .idle
        }
    }

    // MARK: - Polling

    /// One thermal tick. Internal (not private) so unit tests can run it ON
    /// the monitor queue, where it is designed to run.
    func tick() {
        guard let status = try? readStatus() else { return }
        latestStatus = status

        // Peak CPU (TC/Tp) and GPU (TG/Tg) temperature, which drives the fan curves.
        // Safety reads status.safetySamples below.
        let maxTemp = status.safetyPeakTemp

        // Monitor cadence: process capture + anomaly detection (every 2 seconds)
        if tickCounter % Self.monitorCadence == 0 {
            monitorTick(status: status, maxTemp: maxTemp)
        }

        // Safety governor: pressure-primary with per-class, seconds-based backstops.
        var holding = false
        if case .active = state { holding = true }
        let now = Date()
        let elapsed = min(max(now.timeIntervalSince(lastGovernorTick ?? now.addingTimeInterval(-0.1)), 0.05), 2.0)
        lastGovernorTick = now
        switch safetyGovernor.evaluate(
            samples: status.safetySamples,
            pressure: ThermalPressureLevel(ProcessInfo.processInfo.thermalState),
            holdActive: holding,
            elapsed: elapsed
        ) {
        case .none:
            break
        case .engage(let reason):
            applyCommand(.setMax)
            state = .safetyOverride
            fansCurrentlyRunning = true
            lastAppliedRPMPercent = 1.0
            TFLogger.shared.safety("Floor engaged: \(reason) — fans at max")
        case .restore(let reason):
            TFLogger.shared.safety("Floor cleared: \(reason)")
            state = .idle
        case .stayAuto(let reason):
            TFLogger.shared.safety("Floor cleared after repeated trips: \(reason)")
            state = .idle
        }

        if state == .safetyOverride {
            if pushGate.shouldPush(tick: tickCounter, profileID: activeProfile.id, state: state) {
                onUpdate?(status, activeProfile, state)
            }
            tickCounter += 1
            return
        }

        // Sustained trigger: track consecutive ticks above start threshold.
        // Per-profile duration — converted to tick count at runtime.
        let startThreshold = activeProfile.curve.startTemp
        if maxTemp >= startThreshold {
            sustainedAboveCount += 1
        } else {
            sustainedAboveCount = 0
        }

        // Profile-specific logic
        if activeProfile.id == "smart" {
            tickSmart(status: status, peakTemp: maxTemp)
        } else {
            tickCurve(status: status, peakTemp: maxTemp)
        }

        // UI update at slower cadence (1s; immediate on visible change)
        if pushGate.shouldPush(tick: tickCounter, profileID: activeProfile.id, state: state) {
            onUpdate?(status, activeProfile, state)
        }

        tickCounter += 1
    }

    // MARK: - Monitor Cadence (every 2 seconds)

    /// Heavy operations: process capture + anomaly detection.
    /// Runs at 2-second intervals to avoid sysctl overhead at 100ms.
    private func monitorTick(status: ThermalStatus, maxTemp: Float) {
        // Rolling process buffer — always capturing, like a security camera
        let currentProcs = captureTopProcesses()
        let ts = isoFormatter.string(from: Date())
        processBuffer.append((timestamp: ts, processes: currentProcs))
        if processBuffer.count > 15 { processBuffer.removeFirst() }

        // Anomaly detection: two tiers (Tier 1: >5°C between 2s readings;
        // Tier 2: >10°C over 30s), decided by the pure AnomalyGate, both
        // rate-limited by its 60s report cooldown. The gate is fed EVERY
        // sample — the history stays warm even while calibration suppresses
        // reporting — so the first post-calibration sample compares against
        // a fresh reading, not a stale pre-calibration one.
        let anomalyEvent = anomalyGate.evaluate(temp: maxTemp)
        if !isCalibrating {
            func report(_ tier: String, _ window: String, from: Float, to: Float) {
                let delta = to - from
                let direction = delta > 0 ? "spike" : "drop"
                let fan0 = status.fans.first
                TFLogger.shared.info(
                    "\(tier) \(direction): \(String(format: "%.1f", from))→\(String(format: "%.1f", to))°C " +
                    "(\(String(format: "%+.1f", delta))°C in \(window)) | " +
                    "Fan0: \(fan0?.actualRPM ?? 0) RPM (\(fan0?.mode ?? "?")) | " +
                    "Profile: \(activeProfile.name)"
                )
            }

            switch anomalyEvent {
            case .instant(let from, let to):
                report("Instant", "2s", from: from, to: to)
                dumpProcessHistory()
            case .sustained(let from, let to):
                report("Sustained", "30s", from: from, to: to)
                dumpProcessHistory()
            case .none:
                break
            }
        }
    }

    /// Dump the rolling buffer on a reported event — shows what was running
    /// BEFORE it. Consecutive identical snapshots collapse to one line: an
    /// idle stretch used to cost 15 "  ts: idle" lines per event, which at
    /// one event every few seconds swamped the daily log (~200k lines/day).
    private func dumpProcessHistory() {
        TFLogger.shared.info("Pre-spike process history (last \(processBuffer.count * 2)s):")
        var idx = 0
        while idx < processBuffer.count {
            let entry = processBuffer[idx]
            var run = 1
            while idx + run < processBuffer.count, processBuffer[idx + run].processes == entry.processes {
                run += 1
            }
            if run == 1 {
                TFLogger.shared.info("  \(entry.timestamp): \(entry.processes)")
            } else {
                let last = processBuffer[idx + run - 1].timestamp
                TFLogger.shared.info("  \(entry.timestamp) → \(last): \(entry.processes) (×\(run))")
            }
            idx += run
        }
    }

    // MARK: - Smart Profile

    /// Target temperature ceiling — keep below this to avoid any throttling
    private static let smartCeiling: Float = 85.0
    /// Smart starts earlier than other profiles to get ahead of rising temps
    private static let smartFloor: Float = 53.0

    /// All profiles share the same off threshold — 50°C matches Apple's observed stop range
    private static let smartStopTemp: Float = 50.0

    private func tickSmart(status: ThermalStatus, peakTemp: Float) {
        // Sample temperature history at monitor cadence (2s) for stable rate-of-change
        if tickCounter % Self.monitorCadence == 0 {
            tempHistory.append(peakTemp)
            if tempHistory.count > 4 { tempHistory.removeFirst() }
        }

        let maxRPM = status.fans.first.map { Float($0.maxRPM) } ?? 7826
        let minRPM = status.fans.first.map { Float($0.minRPM) } ?? 2317
        let minPct = minRPM / maxRPM

        // Below stop threshold and fans running: turn off (with hysteresis)
        if peakTemp < Self.smartStopTemp && fansCurrentlyRunning && rateOfChange() <= 0 {
            applyCommand(.resetAuto)
            lastAppliedRPMPercent = 0
            fansCurrentlyRunning = false
            state = .idle
            TFLogger.shared.fan("Smart fans off: \(String(format: "%.1f", peakTemp))°C below \(Int(Self.smartStopTemp))°C")
            return
        }

        // Below floor and fans not running: stay off
        if peakTemp < Self.smartFloor && !fansCurrentlyRunning {
            return
        }

        // In hysteresis band (50-53°C): maintain current state
        if peakTemp >= Self.smartStopTemp && peakTemp < Self.smartFloor && !fansCurrentlyRunning {
            return
        }

        // Sustained trigger: per-profile duration
        let sustainedTicksNeeded = Int(activeProfile.curve.sustainedTriggerSec / tickInterval)
        if !fansCurrentlyRunning && sustainedAboveCount < sustainedTicksNeeded {
            if sustainedAboveCount == 1 {
                TFLogger.shared.fan("Sustained trigger: \(String(format: "%.1f", peakTemp))°C — waiting (\(sustainedAboveCount)/\(sustainedTicksNeeded)) [Smart]")
            }
            return
        }

        let rate = rateOfChange()
        var targetPct: Float

        if let cal = calibration, let calPct = cal.fanPercentForTemp(peakTemp) {
            // Calibrated: use machine-specific temp→fan lookup
            targetPct = calPct

            if rate > 0 {
                // Rising: boost proportionally to rate and proximity to ceiling
                let urgency = min(max((peakTemp - Self.smartFloor) / (Self.smartCeiling - Self.smartFloor), 0), 1)
                targetPct = min(targetPct + rate * 0.15 * (1 + urgency), 1.0)
            }
        } else {
            // Uncalibrated: S-curve (matches profile curveShape)
            let range = Self.smartCeiling - Self.smartFloor
            let position = min(max((peakTemp - Self.smartFloor) / range, 0), 1)
            targetPct = position * position * (3 - 2 * position)

            if rate > 0 {
                targetPct = min(targetPct + rate * 0.2, 1.0)
            }
        }

        if peakTemp > Self.smartCeiling {
            targetPct = 1.0
        }

        // Clamp to valid range, enforce minimum RPM
        targetPct = min(max(targetPct, 0), 1.0)
        if targetPct > 0 && targetPct < minPct {
            targetPct = minPct
        }

        // Ramp governors — per-profile rates, per-tick amounts
        let rampUp = activeProfile.curve.rampUpPerSec * tickInterval
        let rampDown = activeProfile.curve.rampDownPerSec * tickInterval

        if targetPct > lastAppliedRPMPercent {
            // Fans can't turn below their minimum: ramp from there, or every
            // step below it resends the same minimum RPM.
            targetPct = min(targetPct, max(lastAppliedRPMPercent, minPct) + rampUp)
        } else if targetPct < lastAppliedRPMPercent {
            targetPct = max(targetPct, lastAppliedRPMPercent - rampDown)
        }

        // Apply if changed meaningfully (threshold scaled for 100ms ticks)
        if abs(targetPct - lastAppliedRPMPercent) > 0.002 {
            let targetRPM = max(maxRPM * targetPct, minRPM)
            applyCommand(.setRPM(targetRPM))

            if !fansCurrentlyRunning {
                TFLogger.shared.fan("Smart fans on: \(Int(targetRPM)) RPM at \(String(format: "%.1f", peakTemp))°C")
            }

            lastAppliedRPMPercent = targetPct
            fansCurrentlyRunning = true
            state = .active(profileName: "Smart")
        } else if fansCurrentlyRunning {
            state = .active(profileName: "Smart")
        }
    }

    /// Temperature rate of change in °C per second (smoothed over history).
    /// History is sampled at monitor cadence (2s), so this covers ~8 seconds.
    private func rateOfChange() -> Float {
        guard tempHistory.count >= 2 else { return 0 }
        let oldest = tempHistory.first!
        let newest = tempHistory.last!
        // tempHistory sampled at monitor cadence (2s intervals)
        let seconds = Float(tempHistory.count - 1) * Float(Self.monitorCadence) * tickInterval
        return (newest - oldest) / seconds
    }

    // MARK: - Curve-Based Profiles

    private func tickCurve(status: ThermalStatus, peakTemp: Float) {
        let curve = activeProfile.curve
        let maxRPM = status.fans.first.map { Float($0.maxRPM) } ?? 7826
        let minRPM = status.fans.first.map { Float($0.minRPM) } ?? 2317

        // Hands-off profiles (Silent): don't control fans, just monitor. The
        // handback to Apple auto is CONFIRMED against the hardware fan mode,
        // not assumed from our own bookkeeping: a fan write already in flight
        // when the profile switched can land at the daemon AFTER the switch's
        // resetAuto and re-pin the fans in manual — switchProfile already
        // cleared fansCurrentlyRunning, so a flag-driven branch would never
        // correct the orphaned hold, and with the app alive and heartbeating
        // the daemon watchdog never reclaims it either: the fans stay pinned
        // in manual until quit. Supervision is bounded: the switch arms a
        // handback watch, and during the window a manual reading re-sends
        // resetAuto (rate-limited) — also catching a re-pin that lands after
        // the hardware briefly confirmed auto.
        if curve.handsOff {
            let watching = handbackTicksLeft > 0
            if watching { handbackTicksLeft -= 1 }
            if watching, status.fans.contains(where: { $0.mode == "manual" }) {
                if tickCounter % Self.handsOffRetryCadence == 0 {
                    applyCommand(.resetAuto)
                }
                state = .idle
            }
            return
        }

        // Fans-off gate — evaluated EVERY tick so the cold streak resets the
        // moment the peak leaves the stop band (an idle core's sensor cliff
        // can swing the peak across stopTemp on a 100ms scale).
        let offAction = fanOffGate.evaluate(temp: peakTemp, stopTemp: curve.stopTemp)

        // Get target from curve (now applies curve shape: easeIn, linear, easeOut, sCurve)
        var rawTarget: Float
        if let target = curve.targetPercent(at: peakTemp, fansCurrentlyRunning: fansCurrentlyRunning) {
            rawTarget = target
        } else if !fansCurrentlyRunning {
            // Curve says fans should be off — and they already are.
            return
        } else if offAction == .release {
            // Sustained cold confirmed — hand the fans back to Apple now.
            // The release is CONFIRMED, not instant: with stopTemp at
            // idle-core resting level, an instant release hands the fans to
            // Apple mid-ramp over and over (2,182 releases in three days of
            // logs, fans slamming 3000+→1300 RPM every 3-7 seconds).
            applyCommand(.resetAuto)
            fansCurrentlyRunning = false
            lastAppliedRPMPercent = 0
            state = .idle
            TFLogger.shared.fan("Fans off: \(String(format: "%.1f", peakTemp))°C sustained ≤\(Int(curve.stopTemp))°C for \(Int(FanProfile.stopSustainSeconds.rounded()))s [\(activeProfile.name)]")
            return
        } else {
            // Cold not yet sustained — hold at minimum, the same treatment
            // the hysteresis band gives. 0.001 signals that below.
            rawTarget = 0.001
        }

        // Sustained trigger: per-profile duration.
        // Converted to tick count at runtime based on tick interval.
        let sustainedTicksNeeded = Int(curve.sustainedTriggerSec / tickInterval)
        if !fansCurrentlyRunning && sustainedAboveCount < sustainedTicksNeeded {
            if sustainedAboveCount == 1 {
                TFLogger.shared.fan("Sustained trigger: \(String(format: "%.1f", peakTemp))°C — waiting (\(sustainedAboveCount)/\(sustainedTicksNeeded)) [\(activeProfile.name)]")
            }
            return
        }

        // 0.001 signals "keep at minimum" (hysteresis band)
        var targetPct = rawTarget <= 0.001 ? minRPM / maxRPM : rawTarget

        // Clamp to valid range
        targetPct = min(max(targetPct, minRPM / maxRPM), curve.maxRPMPercent)

        // Ramp governors — per-profile rates, per-tick amounts
        let rampUp = curve.rampUpPerSec * tickInterval
        let rampDown = curve.rampDownPerSec * tickInterval

        if targetPct > lastAppliedRPMPercent {
            if !curve.instantEngage {
                // Governed ramp-up, from the fans' minimum: below it every
                // step resends the same minimum RPM.
                targetPct = min(targetPct, max(lastAppliedRPMPercent, minRPM / maxRPM) + rampUp)
            }
            // instantEngage: skip governor, jump directly to target
        } else if targetPct < lastAppliedRPMPercent {
            // Ramp-down governor always applies (even for instantEngage profiles)
            targetPct = max(targetPct, lastAppliedRPMPercent - rampDown)
        }

        // Apply if changed meaningfully (threshold scaled for 100ms ticks)
        if abs(targetPct - lastAppliedRPMPercent) > 0.002 {
            let targetRPM = max(maxRPM * targetPct, minRPM)
            applyCommand(.setRPM(targetRPM))

            if !fansCurrentlyRunning {
                TFLogger.shared.fan("Fans on: \(Int(targetRPM)) RPM at \(String(format: "%.1f", peakTemp))°C [\(activeProfile.name)]")
            }

            lastAppliedRPMPercent = targetPct
            fansCurrentlyRunning = true
            state = .active(profileName: activeProfile.name)
        } else if fansCurrentlyRunning {
            state = .active(profileName: activeProfile.name)
        }
    }

    // MARK: - Process Capture

    /// Capture top 5 processes by CPU for anomaly logging
    private func captureTopProcesses() -> String {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return "unavailable" }

        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return "unavailable" }

        let actualCount = size / MemoryLayout<kinfo_proc>.stride
        var results: [(name: String, cpu: Double)] = []

        for i in 0..<actualCount {
            let proc = procs[i]
            let pid = proc.kp_proc.p_pid
            guard pid > 0 else { continue }

            let name = withUnsafePointer(to: proc.kp_proc.p_comm) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) {
                    String(cString: $0)
                }
            }

            guard !name.isEmpty, name != "kernel_task" else { continue }
            let cpuPct = Double(proc.kp_proc.p_pctcpu) / 100.0
            if cpuPct > 0.1 {
                results.append((name, cpuPct))
            }
        }

        let top5 = results.sorted { $0.cpu > $1.cpu }.prefix(5)
        if top5.isEmpty { return "idle" }
        return top5.map { "\($0.name)(\(String(format: "%.1f", $0.cpu))%)" }.joined(separator: ", ")
    }

    // MARK: - Helpers

    private func applyCommand(_ command: FanCommand) {
        do {
            try onFanCommand?(command)
        } catch {
            TFLogger.shared.error("Fan command failed: \(command) — \(error)")
        }
    }

}
