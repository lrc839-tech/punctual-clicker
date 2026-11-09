import Foundation

@main enum ImmediateStartHotkeyTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static var passed = 0
    static func expect(_ condition: Bool, _ text: String) throws {
        if !condition { throw Failure(description: text) }
    }
    static func check(_ title: String, _ body: () throws -> Void) throws {
        try body(); passed += 1; print("PASS \(title)")
    }
    static func key(_ state: inout ImmediateStartKeyDecision, _ code: UInt16 = 21,
                    down: Bool = true, repeated: Bool = false, modified: Bool = false,
                    enabled: Bool = true, scope: Bool = true, ready: Bool = true) -> ImmediateStartKeyDecision.Result {
        state.handle(code: code, isDown: down, isRepeat: repeated, hasForbiddenModifiers: modified,
                     enabled: enabled, canCapture: scope, canStart: ready)
    }
    static func main() throws {
        try check("主键盘 4 首次按下只请求一次启动") {
            var s = ImmediateStartKeyDecision()
            let first = key(&s)
            try expect(first.consume && first.requestStart, "没有捕获主键盘4")
            try expect(key(&s, repeated:true) == .init(consume:true,requestStart:false), "按住重复启动")
            try expect(key(&s) == .init(consume:true,requestStart:false), "重复down再次启动")
        }
        try check("数字键盘 4 使用相同启动语义") {
            var s = ImmediateStartKeyDecision()
            try expect(key(&s,86).requestStart, "数字键盘4未启动")
            try expect(!key(&s,86,repeated:true).requestStart, "数字键盘4重复启动")
        }
        try check("匹配 keyUp 被消耗且之后可再次启动") {
            var s = ImmediateStartKeyDecision(); _ = key(&s)
            try expect(key(&s,down:false) == .init(consume:true,requestStart:false), "keyUp泄露")
            try expect(s.captured.isEmpty && key(&s).requestStart, "松开后不能再次启动")
        }
        try check("没有捕获过的 keyUp 正常通过") {
            var s = ImmediateStartKeyDecision()
            try expect(key(&s,down:false) == .init(consume:false,requestStart:false), "吞了未配对keyUp")
        }
        try check("无首次按下的自动重复只排空不启动") {
            var s = ImmediateStartKeyDecision()
            try expect(key(&s,repeated:true) == .init(consume:true,requestStart:false), "旧重复错误启动")
            try expect(key(&s,down:false).consume, "旧重复keyup泄露")
            try expect(key(&s).requestStart, "旧重复松开后未恢复")
        }
        try check("1/2/3/Esc及其他按键完全通过") {
            var s = ImmediateStartKeyDecision()
            for code: UInt16 in [18,19,20,22,53,83,84,85,UInt16.max] {
                try expect(key(&s,code) == .init(consume:false,requestStart:false), "干预其他按键\(code)")
            }
        }
        try check("关闭快捷键时不捕获新按键") {
            var s = ImmediateStartKeyDecision()
            try expect(key(&s,enabled:false) == .init(consume:false,requestStart:false), "关闭时仍拦截")
            try expect(s.captured.isEmpty, "关闭时创建held状态")
        }
        try check("离开作用域或编辑参数时保留普通数字输入") {
            var s = ImmediateStartKeyDecision()
            try expect(key(&s,scope:false) == .init(consume:false,requestStart:false), "作用域外吞4")
            try expect(!key(&s,down:false,scope:false).consume, "作用域外吞keyup")
        }
        try check("运行或忙碌时消耗4但不重复启动") {
            var s = ImmediateStartKeyDecision()
            try expect(key(&s,ready:false) == .init(consume:true,requestStart:false), "忙碌时泄露或重启")
            try expect(!key(&s,repeated:true,ready:true).requestStart, "运行结束后同一按住状态重新启动")
        }
        try check("带修饰键的新4按下和松开均正常通过") {
            var s = ImmediateStartKeyDecision()
            try expect(key(&s,modified:true) == .init(consume:false,requestStart:false), "组合键被拦截")
            try expect(!key(&s,down:false,modified:true).consume, "组合键keyup被拦截")
        }
        try check("捕获后改变修饰键不泄露配对释放") {
            var s = ImmediateStartKeyDecision(); _ = key(&s)
            try expect(key(&s,repeated:true,modified:true).consume, "修饰键改变后重复泄露")
            try expect(key(&s,down:false,modified:true).consume && s.captured.isEmpty, "修饰键改变后keyup泄露")
        }
        try check("捕获后失去前台仍排空重复和释放") {
            var s = ImmediateStartKeyDecision(); _ = key(&s)
            try expect(key(&s,repeated:true,scope:false) == .init(consume:true,requestStart:false), "失焦重复泄露")
            try expect(key(&s,down:false,scope:false).consume && s.captured.isEmpty, "失焦释放泄露")
        }
        try check("模式关闭期间已按住4不能启动且释放仍被排空") {
            var s = ImmediateStartKeyDecision(); _ = key(&s)
            try expect(key(&s,repeated:true,enabled:false).consume, "禁用后重复泄露")
            try expect(key(&s,down:false,enabled:false).consume && s.captured.isEmpty, "禁用后keyup泄露")
        }
        try check("重新启用时旧按住状态不会变成新启动") {
            var s = ImmediateStartKeyDecision(); _ = key(&s)
            _ = key(&s,repeated:true,enabled:false)
            try expect(!key(&s,repeated:true,enabled:true).requestStart, "启用时旧按住错误启动")
            _ = key(&s,down:false); try expect(key(&s).requestStart, "重新启用后不能用")
        }
        try check("主键盘与小键盘按住状态独立配对") {
            var s = ImmediateStartKeyDecision(); _ = key(&s)
            _ = key(&s,86,ready:false)
            try expect(s.captured == [21,86], "两种4没有独立配对")
            _ = key(&s,down:false)
            try expect(s.captured == [86], "释放主键盘4清掉了小键盘状态")
            try expect(!key(&s,86,repeated:true).requestStart, "小键盘按住状态重复启动")
            _ = key(&s,86,down:false); try expect(s.captured.isEmpty, "小键盘释放未清理")
        }
        try check("系统禁用后清理键状态且不能在disabled状态重启") {
            var s = ImmediateStartKeyDecision(); _ = key(&s); s.clear()
            try expect(s.captured.isEmpty && !key(&s,enabled:false).requestStart, "失效后仍可启动")
        }
        print("ImmediateStartHotkeyTests: \(passed) checks passed; pure key decisions only, no event tap or real input.")
    }
}
