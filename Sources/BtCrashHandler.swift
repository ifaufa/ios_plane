import Foundation

/// 未捕获的 ObjC 异常写诊断日志（C++ 异常由 BtBridge 的 std::set_terminate 负责）
func btUncaughtExceptionHandler(_ exception: NSException) {
    DiagnosticsLog.write("[崩溃] NSException " + exception.name.rawValue
                         + ": " + (exception.reason ?? ""))
}
