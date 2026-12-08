@preconcurrency import ApplicationServices
import Foundation
import os.log

enum TeamsMuteReader {
    private static let logger = Logger(
        subsystem: "com.meetingtranscriber",
        category: "TeamsMuteReader"
    )

    nonisolated static func read(pid: pid_t) -> Bool? {
        readSnapshot(pid: pid, captureCaptions: false).muted
    }

    nonisolated static func readSnapshot(pid: pid_t, captureCaptions: Bool) -> TeamsAXSnapshot {
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + 0.8

        guard AXIsProcessTrusted() else {
            logger.warning("Teams AX: PERMISSION_DENIED pid=\(pid)")
            return TeamsAXSnapshot(muted: nil, captions: nil)
        }

        guard pid > 0 else {
            logger.warning("Teams AX: INVALID_PID pid=\(pid)")
            return TeamsAXSnapshot(muted: nil, captions: nil)
        }

        let root = AXUIElementCreateApplication(pid)

        // AUTO_TEAMS_CAPTIONS_V5
        if UserDefaults.standard.bool(
            forKey: "TeamsAutoEnableCaptions"
        ) {
            TeamsAutoCaptions.schedule(pid: pid)
        }


        var states = Set<Bool>()
        var visited = 0
        var matches = 0
        var failure: String?
        var windowCount = 0
        var captionGroups = 0
        var captions: [TeamsCaption] = []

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

        func walk(_ element: AXUIElement, depth: Int, insideCaptions: Bool = false) -> String? {
            guard failure == nil else { return nil }

            guard depth <= 50 else {
                failure = "DEPTH_LIMIT"
                return nil
            }

            guard visited < 15000 else {
                failure = "NODE_LIMIT"
                return nil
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

            let isCaptionRoot = captureCaptions && role == "AXGroup"
                && text(element, "AXTitle") == "Live Captions"
            if isCaptionRoot { captionGroups += 1 }
            let inside = insideCaptions || isCaptionRoot
            var directTexts: [String] = []
            if let children = attr(element, "AXChildren") as? [AXUIElement] {
                for child in children {
                    if let value = walk(child, depth: depth + 1, insideCaptions: inside) {
                        if directTexts.count < 3 { directTexts.append(value) }
                    }
                }
            }
            if inside, role == "AXGroup", directTexts.count == 2, captions.count < 128 {
                captions.append(TeamsCaption(speaker: directTexts[0], text: directTexts[1]))
            }
            if inside, role == "AXStaticText", let value = text(element, "AXValue"), !value.isEmpty {
                return String(value.prefix(4096))
            }
            return nil
        }

        _ = AXUIElementSetMessagingTimeout(root, 0.2)

        let windows = attr(
            root,
            "AXWindows"
        ) as? [AXUIElement] ?? []

        windowCount = windows.count

        if windows.isEmpty {
            _ = walk(root, depth: 0)
        } else {
            for window in windows {
                _ = walk(window, depth: 0)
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
            if visited < 100 {
                TeamsAutoCaptions.recover(pid: pid)
            }
        }

        logger.info("""
        Teams AX: \(reason, privacy: .public) \
        pid=\(pid) \
        windows=\(windowCount) \
        nodes=\(visited) \
        matches=\(matches) \
        elapsed=\(elapsed)ms
        """)

        return TeamsAXSnapshot(muted: result, captions: failure == nil && captionGroups == 1 ? captions : nil)
    }
}


// MARK: - Automatic Teams captions

enum TeamsAutoCaptions {
    private static let queue = DispatchQueue(
        label: "com.meetingtranscriber.auto-captions"
    )

    private static let logger = Logger(
        subsystem: "com.meetingtranscriber",
        category: "TeamsAutoCaptions"
    )

    private final class State: @unchecked Sendable {
        var lastRun: Double = -100
        var attempted = false
        var menuOpened = false
        var menuAttempts = 0
        var menuTime: Double = -100
        var sessionStarted: Double = -100
        var sessionActive = false
        var recoveryAttempted = false
        var recoveryFallbackAttempted = false
        var pid: pid_t = 0
    }

    private static let state = State()

    nonisolated static func begin(pid: pid_t) {
        queue.async {
            state.pid = pid
            state.sessionActive = true
            state.attempted = false
            state.menuOpened = false
            state.menuAttempts = 0
            state.menuTime = -100
            state.sessionStarted = ProcessInfo.processInfo.systemUptime
            state.recoveryAttempted = false
            state.recoveryFallbackAttempted = false
            state.lastRun = -100
            logger.info("Teams captions: SESSION_START")
        }
    }

    nonisolated static func end() {
        queue.async {
            guard state.sessionActive else { return }
            state.sessionActive = false
            logger.info("Teams captions: SESSION_END")
        }
    }

    nonisolated static func recover(pid: pid_t) {
        queue.async {
            guard state.sessionActive,
                  state.pid == pid,
                  AXIsProcessTrusted()
            else { return }

            let root = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(root, 0.2)

            let attribute: String

            if !state.recoveryAttempted {
                state.recoveryAttempted = true
                attribute = "AXManualAccessibility"
            } else if !state.recoveryFallbackAttempted {
                state.recoveryFallbackAttempted = true
                attribute = "AXEnhancedUserInterface"
            } else {
                return
            }

            let result = AXUIElementSetAttributeValue(
                root,
                attribute as CFString,
                kCFBooleanTrue
            )

            logger.info(
                "Teams AX recovery: \(attribute, privacy: .public) result=\(result.rawValue)"
            )
        }
    }

    nonisolated static func schedule(pid: pid_t) {
        queue.async {
            let now = ProcessInfo.processInfo.systemUptime

            guard state.sessionActive,
                  state.pid == pid else { return }

            guard now - state.sessionStarted >= 5 else { return }
            let interval: Double = state.attempted ? 5 : 2

            guard now - state.lastRun >= interval else {
                return
            }

            state.lastRun = now
            inspect(pid: pid)
        }
    }

    private static func inspect(pid: pid_t) {
        guard AXIsProcessTrusted(), pid > 0 else {
            return
        }

        let root = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(root, 0.2)

        let deadline =
            ProcessInfo.processInfo.systemUptime + 1.5

        var failed = false
        var count = 0

        func attr(
            _ e: AXUIElement,
            _ key: String
        ) -> CFTypeRef? {
            guard !failed,
                  ProcessInfo.processInfo.systemUptime < deadline
            else {
                failed = true
                return nil
            }

            var v: CFTypeRef?

            let result = AXUIElementCopyAttributeValue(
                e, key as CFString, &v
            )

            if result == .cannotComplete ||
                result == .invalidUIElement ||
                result == .apiDisabled {
                failed = true
            }

            return result == .success ? v : nil
        }

        func title(_ e: AXUIElement) -> String {
            attr(e, "AXTitle") as? String ?? ""
        }

        guard let windows =
            attr(root, "AXWindows") as? [AXUIElement]
        else { return }

        var candidates: [AXUIElement] = []
        var captionsVisible = false
        var moreButtons: [AXUIElement] = []
        var captionMenuItems: [AXUIElement] = []
        var meetingWindows = 0

        for window in windows {
            var leave = false
            var captions: [AXUIElement] = []
            var visible = false
            var more: [AXUIElement] = []
            var menuItems: [AXUIElement] = []

            func walk(_ e: AXUIElement, _ depth: Int) {
                guard !failed else { return }

                guard depth <= 50, count < 15000 else {
                    failed = true
                    return
                }

                count += 1

                let role = attr(e, "AXRole") as? String ?? ""

                if role == "AXButton" ||
                    role == "AXGroup" ||
                    role == "AXPopUpButton" ||
                    role == "AXMenuItem" {
                    let t = title(e)

                    if role == "AXPopUpButton" && t == "More" {
                        if (attr(e, "AXEnabled") as? Bool) == true {
                            more.append(e)
                        }
                    }

                    if role == "AXMenuItem" && t == "Captions" {
                        if (attr(e, "AXEnabled") as? Bool) == true {
                            menuItems.append(e)
                        }
                    }

                    if role == "AXButton" && t == "Leave" {
                        leave = true
                    }

                    if role == "AXButton" && t == "Captions" {
                        if (attr(e, "AXEnabled") as? Bool) == true {
                            captions.append(e)
                        }
                    }

                    if t == "Hide live captions" ||
                        (role == "AXGroup" && t == "Live Captions") {
                        visible = true
                    }
                }

                if let children =
                    attr(e, "AXChildren") as? [AXUIElement] {
                    for child in children {
                        walk(child, depth + 1)
                    }
                }
            }

            walk(window, 0)

            if leave {
                meetingWindows += 1
                candidates.append(contentsOf: captions)
                moreButtons.append(contentsOf: more)
                captionMenuItems.append(contentsOf: menuItems)
                captionsVisible = captionsVisible || visible
            }
        }

        guard !failed else {
            logger.info("Teams captions: AX_SCAN_INCOMPLETE")
            return
        }

        if captionsVisible {
            logger.info("Teams captions: ACTIVE")
            return
        }


        guard meetingWindows == 1 else {
            logger.info("Teams captions: AMBIGUOUS_MEETING")
            return
        }

        guard !state.attempted else {
            logger.info("Teams captions: AWAITING_VERIFICATION")
            return
        }

        if captionMenuItems.count == 1 {
            state.attempted = true

            let result = AXUIElementPerformAction(
                captionMenuItems[0],
                "AXPress" as CFString
            )

            logger.info(
                "Teams captions: MENU_CAPTIONS result=\(result.rawValue)"
            )
            return
        }

        if candidates.count == 1 {
            state.attempted = true

            let result = AXUIElementPerformAction(
                candidates[0],
                "AXPress" as CFString
            )

            logger.info(
                "Teams captions: DIRECT_CAPTIONS result=\(result.rawValue)"
            )
            return
        }

        if candidates.isEmpty &&
            captionMenuItems.isEmpty &&
            moreButtons.count == 1 &&
            state.menuAttempts < 3 &&
            (!state.menuOpened || ProcessInfo.processInfo.systemUptime - state.menuTime >= 12) {

            state.menuOpened = true
            state.menuAttempts += 1
            state.menuTime = ProcessInfo.processInfo.systemUptime

            let result = AXUIElementPerformAction(
                moreButtons[0],
                "AXPress" as CFString
            )

            logger.info(
                "Teams captions: OPEN_MORE result=\(result.rawValue)"
            )
            return
        }

        logger.info("""
        Teams captions: NO_UNIQUE_TARGET \
        windows=\(meetingWindows) \
        direct=\(candidates.count) \
        more=\(moreButtons.count) \
        menu=\(captionMenuItems.count)
        """)

    }
}
