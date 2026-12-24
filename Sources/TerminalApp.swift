import AppKit

/// 창을 찾아갈 줄 아는 터미널 앱. 앱마다 다른 AppleScript 말을 여기에만 둔다.
///
/// 차례가 곧 묻는 차례다.
enum TerminalApp: String, CaseIterable {
    case terminal = "com.apple.Terminal"
    case iTerm2 = "com.googlecode.iterm2"

    /// 묻기 전에 반드시 본다. 꺼진 앱에 물으면 macOS 가 그 앱을 켜고, 안 깔린 앱이면
    /// 스크립트가 컴파일되지 않는다.
    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: rawValue).isEmpty
    }

    /// 이 앱을 제어해도 되는지, 묻지 않고 이미 허락받았는지만 본다.
    var mayAutomate: Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: rawValue)
        guard let desc = target.aeDesc else { return false }
        return AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, false) == noErr
    }

    /// 이 tty 를 가진 탭을 앞으로 가져오고 "moved" 를, 없으면 "notfound" 를 돌려주는 스크립트.
    ///
    /// 창마다 `try` 를 한 겹 더 두른다. Terminal 의 창 목록에는 id 도 이름도 없는 `item`
    /// 이 섞여 들 때가 있고, 그 창의 `tabs` 를 읽으면 -1728 로 스크립트 전체가 죽는다.
    /// 그러면 그 창 **뒤에** 있는 세션은 모두 못 가고 앞에 있는 세션만 가서, 「어떤 줄은
    /// 되고 어떤 줄은 안 된다」로 보인다.
    func raiseScript(tty: String) -> String {
        switch self {
        case .terminal:
            return """
            tell application "Terminal"
                repeat with w in windows
                    try
                        repeat with t in tabs of w
                            try
                                if (tty of t) is "\(tty)" then
                                    set selected of t to true
                                    set index of w to 1
                                    activate
                                    return "moved"
                                end if
                            end try
                        end repeat
                    end try
                end repeat
            end tell
            return "notfound"
            """
        case .iTerm2:
            // 탭 하나가 여러 칸(session)으로 나뉠 수 있어 한 겹 더 들어간다.
            //
            // 창은 **마지막에** 앞으로 꺼낸다. `w` 는 「앞에서 몇 번째 창」이라, 먼저 꺼내면
            // 순번이 밀려 `t` 와 `s` 가 다른 창의 것을 가리킨다.
            // 탭은 칸보다 먼저 고른다. 뒤집으면 뒤에 있던 탭에서 칸 선택이 풀린다 (둘 다 실측).
            return """
            tell application id "\(rawValue)"
                repeat with w in windows
                    try
                        repeat with t in tabs of w
                            repeat with s in sessions of t
                                try
                                    if (tty of s) is "\(tty)" then
                                        select t
                                        select s
                                        select w
                                        activate
                                        return "moved"
                                    end if
                                end try
                            end repeat
                        end repeat
                    end try
                end repeat
            end tell
            return "notfound"
            """
        }
    }

    /// 맨 앞 창에서 지금 보고 있는 탭의 tty. 대답이 늦으면 1초에서 끊는다.
    var frontTTYScript: String {
        let ask: String
        switch self {
        case .terminal: ask = "tell application \"Terminal\" to return tty of selected tab of front window"
        case .iTerm2:   ask = "tell application id \"\(rawValue)\" to return tty of current session of current window"
        }
        return """
        with timeout of 1 second
            \(ask)
        end timeout
        """
    }
}
