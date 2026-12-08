@preconcurrency import ApplicationServices
import Foundation
import os.log

enum TeamsMuteReader {
    private static let logger = Logger(
        subsystem: "com.meetingtranscriber",
        category: "TeamsMuteReader"
    )

    nonisolated static func read(pid: pid_t) -> Bool? {
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + 0.8

        guard AXIsProcessTrusted() else {
            logger.warning("Teams AX: PERMISSION_DENIED pid=\(pid)")
            return nil
        }

        guard pid > 0 else {
            logger.warning("Teams AX: INVALID_PID pid=\(pid)")
            return nil
        }

        let root = AXUIElementCreateApplication(pid)

        var states = Set<Bool>()
        var visited = 0
        var matches = 0
        var failure: String?
        var windowCount = 0

        func attr(
            _ element: AXUIElement,
            _ name: String
        ) -> CFTypeRef? {
            guard failure == nil else { return nil }

            guard ProcessInfo.processInfo.systemUptime < deadline else {
                failure = "TIMEOUT"
                return nil
            }

            var value: CFTypeRef?

            let result = AXUIElementCopyAttributeValue(
                element,
                name as CFString,
                &value
            )

            if result == .cannotComplete ||
                result == .invalidUIElement ||
                result == .apiDisabled {
                failure = "AX_ERROR_\(result.rawValue)"
            }

            return result == .success ? value : nil
        }

        func text(
            _ element: AXUIElement,
            _ name: String
        ) -> String? {
            guard let value = attr(element, name) else {
                return nil
            }

            return String(describing: value)
        }

        func walk(_ element: AXUIElement, depth: Int) {
            guard failure == nil else { return }

            guard depth <= 50 else {
                failure = "DEPTH_LIMIT"
                return
            }

            guard visited < 15000 else {
                failure = "NODE_LIMIT"
                return
            }

            visited += 1

            _ = AXUIElementSetMessagingTimeout(element, 0.2)

            let role = text(element, "AXRole")

            if role == "AXButton" {
                let title = text(element, "AXTitle")

                switch title {
                case "Unmute mic":
                    states.insert(true)
                    matches += 1

                case "Mute mic":
                    states.insert(false)
                    matches += 1

                default:
                    break
                }
            }

            if let children = attr(
                element,
                "AXChildren"
            ) as? [AXUIElement] {
                for child in children {
                    walk(child, depth: depth + 1)
                }
            }
        }

        _ = AXUIElementSetMessagingTimeout(root, 0.2)

        let windows = attr(
            root,
            "AXWindows"
        ) as? [AXUIElement] ?? []

        windowCount = windows.count

        if windows.isEmpty {
            walk(root, depth: 0)
        } else {
            for window in windows {
                walk(window, depth: 0)
            }
        }

        let elapsed = Int(
            (ProcessInfo.processInfo.systemUptime - start) * 1000
        )

        let result: Bool?
        let reason: String

        if let failure {
            result = nil
            reason = failure
        } else if states.count > 1 {
            result = nil
            reason = "CONFLICT"
        } else if let muted = states.first {
            result = muted
            reason = muted ? "MUTED" : "UNMUTED"
        } else {
            result = nil
            reason = "NO_MIC_BUTTON"
        }

        logger.info("""
        Teams AX: \(reason, privacy: .public) \
        pid=\(pid) \
        windows=\(windowCount) \
        nodes=\(visited) \
        matches=\(matches) \
        elapsed=\(elapsed)ms
        """)

        return result
    }
}
