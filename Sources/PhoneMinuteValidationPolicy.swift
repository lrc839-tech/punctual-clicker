import Foundation
import CoreGraphics

/// The input thread never performs HTTP. The main thread renews this short
/// lease only after a fresh, visible phone-page heartbeat.
final class PhonePageInputReadiness: @unchecked Sendable {
    private let lock = NSLock()
    private var required = false
    private var until: UInt64 = 0
    func requirePhone(verifiedAt now: UInt64) {
        lock.lock(); required = true; until = now + 2_000_000_000; lock.unlock()
    }
    func invalidate() { lock.lock(); if required { until = 0 }; lock.unlock() }
    func stop() { lock.lock(); required = false; until = 0; lock.unlock() }
    func permitsInput(at now: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }; return !required || now <= until
    }
}

/// Captured once when a minute validation is requested. Later field edits or
/// mode changes cannot silently alter this run's timing or attribution.
struct PhoneMinuteValidationSettings: Equatable {
    let compensationMs: Double
    let holdMs: Double
    let source: String

    init(compensationText: String, source: String, holdMs: Double = 8) throws {
        let text = compensationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let compensation = Double(text), compensation.isFinite,
              (-5000...5000).contains(compensation) else {
            throw Self.invalid("提前补偿请填 −5000～5000 毫秒的有限数值；正数提前，负数延后。")
        }
        guard holdMs.isFinite, (0.5...500).contains(holdMs) else {
            throw Self.invalid("鼠标按住时长请填 0.5～500 毫秒的有限数值。")
        }
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { throw Self.invalid("缺少本轮提前补偿来源。") }
        self.compensationMs = compensation; self.holdMs = holdMs; self.source = source
    }

    /// The target remains the original NTP whole minute. Compensation advances
    /// (or delays) only the actual input schedule, never the comparison target.
    func plannedUpEpoch(for targetEpoch: Double) -> Double {
        targetEpoch - compensationMs / 1000
    }
    func plannedDownEpoch(for targetEpoch: Double) -> Double {
        targetEpoch - (compensationMs + holdMs) / 1000
    }
    func hasDispatchLead(targetEpoch: Double, now: Double, minimumLead: Double = 0.350) -> Bool {
        guard targetEpoch.isFinite, now.isFinite, minimumLead.isFinite, minimumLead >= 0 else { return false }
        return plannedDownEpoch(for: targetEpoch) - now >= minimumLead
    }
    func minimumTargetLead(minimumPressLead: Double = 0.350) -> Double {
        max(0, (compensationMs + holdMs) / 1000) + minimumPressLead
    }
    /// Negative compensation can intentionally release after the target, so a
    /// receipt timeout must not expire before that delayed release plus grace.
    func receiptDeadlineEpoch(for targetEpoch: Double, graceSeconds: Double = 15) -> Double {
        max(targetEpoch, plannedUpEpoch(for: targetEpoch)) + graceSeconds
    }
    private static func invalid(_ message: String) -> NSError {
        NSError(domain: "PhoneMinuteValidation", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Only the scheduling/geometry decisions used by the phone minute test.
/// The phone records its callback time independently of this policy.
enum PhoneMinuteValidationPolicy {
    static func nextMinute(after now: Double, minimumLead: Double = 10,
                           settings: PhoneMinuteValidationSettings? = nil) -> Double {
        let next = (floor(now / 60) + 1) * 60
        let requiredLead = max(minimumLead, settings?.minimumTargetLead() ?? 0)
        return next - now >= requiredLead ? next : next + 60
    }

    static func selectedMinute(_ epoch: Double, now: Double,
                               settings: PhoneMinuteValidationSettings? = nil) throws -> Double {
        let minute = floor(epoch / 60) * 60
        let requiredLead = max(8, settings?.minimumTargetLead() ?? 0)
        guard minute.isFinite, now.isFinite, minute - now >= requiredLead, minute - now <= 172_800 else {
            throw NSError(domain: "PhoneMinuteValidation", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "所设整分已过期或准备时间不足。请点‘下一整分单击校验’，或设为至少 8 秒之后、48 小时以内的整分。"])
        }
        return minute
    }

    static func defaultPoint(in frame: CGRect) -> CGPoint? {
        guard frame.width >= 200, frame.height >= 400, frame.height > frame.width,
              frame.width.isFinite, frame.height.isFinite else { return nil }
        return CGPoint(x: frame.midX, y: frame.midY)
    }
}
