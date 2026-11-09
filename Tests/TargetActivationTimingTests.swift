import Foundation

@main enum TargetActivationTimingTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static var passed = 0

    @inline(never) static func reproducesOldUnderflow(now: UInt64, startedAt: UInt64) -> Bool {
        let oldExpression = now.subtractingReportingOverflow(startedAt)
        return oldExpression.overflow && oldExpression.partialValue == UInt64.max - 1_082
    }

    static func check(_ title: String, expected: Bool,
                      front: Bool = false, confirmed: Bool = false,
                      start: UInt64, now: UInt64, timeout: UInt64 = 750_000_000) throws {
        let actual = TargetActivationTiming.shouldStop(isFrontmost: front, wasConfirmed: confirmed,
            startedAt: start, now: now, timeoutNs: timeout)
        guard actual == expected else { throw Failure(description: title) }
        passed += 1; print("PASS \(title)")
    }

    static func main() throws {
        // The crash's x8 register is -1083 represented as UInt64. The old
        // subtraction would overflow for this exact sample ordering.
        let tickNow: UInt64 = 144_000_000_000
        let activationStarted = tickNow + 1_083
        guard reproducesOldUnderflow(now: tickNow, startedAt: activationStarted) else {
            throw Failure(description: "崩溃寄存器值与旧减法下溢条件不一致")
        }
        passed += 1; print("PASS 旧表达式的下溢和 -1083 寄存器值可确定复现，不触发进程崩溃")
        try check("同 tick 采样早于激活开始 1083ns 时继续等待", expected: false,
                  start: activationStarted, now: tickNow)
        try check("最小倒序 100→101 不下溢", expected: false, start: 101, now: 100)
        try check("激活刚开始仍等待", expected: false, start: 100, now: 100)
        try check("750ms 前一纳秒仍等待", expected: false, start: 100, now: 750_000_099)
        try check("正好 750ms 保持旧版严格大于语义", expected: false, start: 100, now: 750_000_100)
        try check("750ms 后一纳秒才超时停止", expected: true, start: 100, now: 750_000_101)
        try check("751ms 未激活则停止", expected: true, start: 100, now: 751_000_100)
        try check("已在前台不会因超时停止", expected: false, front: true,
                  start: 0, now: UInt64.max)
        try check("已经确认前台再失焦立即停止", expected: true, confirmed: true,
                  start: 100, now: 100)
        try check("已经确认失焦不受倒序采样影响", expected: true, confirmed: true,
                  start: UInt64.max, now: 0)
        try check("确认且仍在前台不停止", expected: false, front: true, confirmed: true,
                  start: UInt64.max, now: 0)
        try check("零时钟起点有效", expected: false, start: 0, now: 0)
        try check("UInt64.max 同时刻不溢出", expected: false,
                  start: UInt64.max, now: UInt64.max)
        try check("UInt64.max 前的精确超时边界", expected: false,
                  start: UInt64.max - 750_000_000, now: UInt64.max)
        try check("UInt64.max 前的超时后一纳秒", expected: true,
                  start: UInt64.max - 750_000_001, now: UInt64.max)
        try check("完整 UInt64 范围的正向间隔安全", expected: true,
                  start: 0, now: UInt64.max)
        try check("完整 UInt64 范围倒序安全", expected: false,
                  start: UInt64.max, now: 0)
        try check("零超时仍允许同一时刻", expected: false, start: 10, now: 10, timeout: 0)
        try check("零超时在下一纳秒停止", expected: true, start: 10, now: 11, timeout: 0)
        try check("最大超时永不因减法或边界溢出", expected: false,
                  start: 0, now: UInt64.max, timeout: UInt64.max)
        print("TargetActivationTimingTests: \(passed) checks passed; no UI or system clicks.")
    }
}
