import AppKit
import Carbon

/// IMK 经常收不到 flagsChanged。全局监听只在 IMK 没接到同一下时补上，不做防抖。
enum ShiftTapMonitor {
    private static var monitor: Any?
    private(set) static var meifengSelected = false
    private static let notificationTarget = InputSourceObserver()

    static func install() {
        guard monitor == nil else { return }
        refreshSelected()
        // 后台输入法进程默认会合并或挂起分布式通知，必须立即投递，避免切回玫枫后缓存长期停在 false。
        DistributedNotificationCenter.default().addObserver(
            notificationTarget,
            selector: #selector(InputSourceObserver.inputSourceChanged),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { event in
            let run = {
                guard isMeifengActiveOrSelected() else { return }
                MeifengInputController.applyShiftFlags(event, source: .globalMonitor)
            }
            if Thread.isMainThread {
                run()
            } else {
                DispatchQueue.main.async(execute: run)
            }
        }
        if monitor == nil {
            IMEAppDelegate.appendLaunchLog("ShiftTapMonitor: addGlobalMonitorForEvents returned nil")
        }
    }

    static func refreshSelected() {
        meifengSelected = isSelectedInTIS()
    }

    private static func isMeifengActiveOrSelected() -> Bool {
        if MeifengInputController.hasActiveServer {
            return true
        }
        refreshSelected()
        return meifengSelected
    }

    private static func isSelectedInTIS() -> Bool {
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return false
        }
        let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
        return id.hasPrefix("cn.kylebing.inputmethod.meifengwubi")
    }
}

private final class InputSourceObserver: NSObject {
    @objc func inputSourceChanged() {
        let run = {
            ShiftTapMonitor.refreshSelected()
            if !ShiftTapMonitor.meifengSelected {
                MeifengInputController.noteInputSourceInactive()
            }
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }
}
