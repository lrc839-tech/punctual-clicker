import Foundation
import CoreGraphics

@main struct PhoneMinuteValidationPolicyTests {
    static func main() throws {
        var passed = 0
        func expect(_ value: Bool, _ message: String) throws {
            if !value { throw NSError(domain:"PhoneMinuteValidationPolicyTests",code:1,userInfo:[NSLocalizedDescriptionKey:message]) }
            passed += 1
        }
        let minute = 1_793_664_000.0
        try expect(PhoneMinuteValidationPolicy.nextMinute(after:minute+10) == minute+60, "下一整分错误")
        try expect(PhoneMinuteValidationPolicy.nextMinute(after:minute+51) == minute+120, "临近整分没有预留准备时间")
        try expect(PhoneMinuteValidationPolicy.nextMinute(after:minute+50) == minute+60, "10秒准备边界错误")
        try expect(PhoneMinuteValidationPolicy.nextMinute(after:minute+60) == minute+120, "正好整分必须选择未来")
        let selected = try PhoneMinuteValidationPolicy.selectedMinute(minute+120.9,now:minute+20)
        try expect(selected == minute+120, "所设时间未固定整分")
        for value in [minute, minute+60, minute+200_000] {
            do {
                _ = try PhoneMinuteValidationPolicy.selectedMinute(value,now:minute+55)
                throw NSError(domain:"unexpectedAccepted",code:1)
            } catch let error as NSError { try expect(error.domain != "unexpectedAccepted", "过期/准备不足/过远目标被接受") }
        }
        let center = PhoneMinuteValidationPolicy.defaultPoint(in:CGRect(x:-600,y:100,width:326,height:719))
        try expect(center == CGPoint(x:-437,y:459.5), "镜像中心应跟随窗口而非桌面固定坐标")
        try expect(PhoneMinuteValidationPolicy.defaultPoint(in:CGRect(x:0,y:0,width:719,height:326)) == nil, "异常横向窗口不能作手机页面")
        let gate = PhonePageInputReadiness()
        try expect(gate.permitsInput(at:100), "普通任务不应依赖网页")
        gate.requirePhone(verifiedAt:100)
        try expect(gate.permitsInput(at:200), "新鲜手机就绪未允许测试")
        try expect(!gate.permitsInput(at:2_000_000_101), "旧心跳不能继续允许点击")
        gate.invalidate(); try expect(!gate.permitsInput(at:200), "离开网页未撤销点击")
        gate.stop(); try expect(gate.permitsInput(at:200), "测试结束影响了普通点击")

        let advance = try PhoneMinuteValidationSettings(compensationText:" 201 ", source:" 单／双区域提前补偿 ")
        let zero = try PhoneMinuteValidationSettings(compensationText:"0", source:"零补偿基线")
        let delayed = try PhoneMinuteValidationSettings(compensationText:"-201", source:"延后验证")
        let maximum = try PhoneMinuteValidationSettings(compensationText:"5000", source:"边界验证")
        try expect(advance.compensationMs == 201 && advance.holdMs == 8, "补偿或按住时长未冻结")
        try expect(advance.source == "单／双区域提前补偿", "补偿来源未记录")
        try expect(abs(advance.plannedUpEpoch(for:100)-99.799)<0.000001, "正201ms应提前抬起，不改目标整分")
        try expect(abs(advance.plannedDownEpoch(for:100)-99.791)<0.000001, "按下应再减去8ms按住时长")
        try expect(advance.hasDispatchLead(targetEpoch:100,now:99.440), "351ms准备时间应允许")
        try expect(!advance.hasDispatchLead(targetEpoch:100,now:99.442), "349ms不能继续调度提前点击")
        try expect(zero.plannedUpEpoch(for:100) == 100, "零补偿基线不应改变抬起目标")
        try expect(abs(zero.plannedDownEpoch(for:100)-99.992)<0.000001, "零补偿仍应考虑按住时长")
        try expect(abs(delayed.plannedUpEpoch(for:100)-100.201)<0.000001, "负补偿应延后抬起")
        try expect(abs(delayed.plannedDownEpoch(for:100)-100.193)<0.000001, "负补偿按下时刻错误")
        try expect(abs(delayed.receiptDeadlineEpoch(for:100)-115.201)<0.000001, "负补偿必须从延后抬起后预留回执时间")
        try expect(advance.receiptDeadlineEpoch(for:100) == 115, "正补偿不应把回执截止提前到整分之前")
        try expect(maximum.hasDispatchLead(targetEpoch:100,now:94.641), "+5000边界准备时间未按首次按下计算")
        try expect(!maximum.hasDispatchLead(targetEpoch:100,now:94.643), "+5000补偿不能在不足350ms时启动")
        try expect(PhoneMinuteValidationPolicy.nextMinute(after:minute+57,minimumLead:0,settings:maximum) == minute+120, "自动整分未避开提前补偿后的过近派发")
        try expect(PhoneMinuteValidationPolicy.nextMinute(after:minute+57,minimumLead:0,settings:zero) == minute+60, "零补偿不应错误跳过可调度整分")
        let compensatedMinute = try PhoneMinuteValidationPolicy.selectedMinute(minute+120.9,now:minute+20,settings:advance)
        try expect(compensatedMinute == minute+120, "补偿不能修改用来比较的整分目标")
        for text in ["nan", "NaN", "inf", "-inf", "5000.001", "-5000.001", "", "abc"] {
            do {
                _ = try PhoneMinuteValidationSettings(compensationText:text,source:"校验")
                throw NSError(domain:"unexpectedAccepted",code:1)
            } catch let error as NSError { try expect(error.domain == "PhoneMinuteValidation", "补偿非法值被接受：\(text)") }
        }
        for hold in [Double.nan, Double.infinity, 0, 500.001] {
            do {
                _ = try PhoneMinuteValidationSettings(compensationText:"201",source:"校验",holdMs:hold)
                throw NSError(domain:"unexpectedAccepted",code:1)
            } catch let error as NSError { try expect(error.domain == "PhoneMinuteValidation", "按住非法值被接受") }
        }
        try expect(!advance.hasDispatchLead(targetEpoch:Double.nan,now:100), "非有限目标被接受")
        try expect(!advance.hasDispatchLead(targetEpoch:100,now:Double.nan), "非有限当前时间被接受")
        print("PhoneMinuteValidationPolicyTests: \(passed) checks passed; policy only, no clicks.")
    }
}
