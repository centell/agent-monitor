import AppKit

final class MenuBarController: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let source: SessionSource
    /// 문서용 그림을 찍는 중인가. 잴 것도 남길 것도 없다.
    private let demo: Bool
    private let interval: TimeInterval
    private var statusItem: NSStatusItem!
    private var timer: Timer?

    /// 메뉴가 열려 있는 동안에는 항목을 갈아 끼우지 않는다. 읽는 중에 목록이
    /// 흔들리면 누르려던 줄이 다른 줄로 바뀐다.
    private var menuIsOpen = false
    private var sessions: [Session] = []
    private let sampler = MetricsSampler()
    private var systemMemory: SystemMemory?
    private let settings = Settings.shared

    /// 쓰임새를 쌓아 두는 곳. **메뉴바 앱만** 기록한다 — 표본 사이 간격이 곧 시간의 단위라,
    /// 한 번 훑고 죽는 `--list` 같은 실행이 끼어들면 그 단위가 뒤죽박죽이 된다.
    private let stats = StatsRecorder()

    init(source: SessionSource, demo: Bool = false, interval: TimeInterval = 2) {
        self.source = source
        self.demo = demo
        self.interval = interval
    }

    // MARK: 수명주기

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // Dock 에 뜨지 않는다
        applyAppearance()

        // 툴팁이 뜰 때까지 기다리는 시간(밀리초).
        //
        // 기본값은 3초에 가깝다. 그건 «덧붙이는 설명» 을 전제한 값이라, 목록을 연 이유
        // 그 자체를 담은 여기서는 너무 길다. 반대로 0.3초는 눌러야 할 줄로 내려가는 길에
        // 지나친 줄마다 말풍선이 터져 시끄러웠다. 실측으로 그 사이에 앉혔다 —
        // 머무르면 나오고, 지나가면 안 나오는 값.
        //
        // `register` 로 넣는다 — 저장하지 않고 이번 실행에만 얹는 것이라 사용자가 맥 전체에
        // 맞춰 둔 값을 우리가 덮어써 남기지 않는다.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 800])

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        // 메뉴가 생긴 뒤에 한 번 더 건다 — 위에서 걸 때는 걸 메뉴가 아직 없었다.
        applyAppearance()

        // 알림을 누르면 **지금** 목록에서 찾는다. 알린 때의 세션을 들고 있으면 그새 이어진
        // 세션의 창을 못 찾는다.
        Notifier.shared.sessionLookup = { [weak self] id, hostPid in
            self?.sessions.first { $0.id == id } ?? self?.sessions.first { $0.hostPid == hostPid }
        }
        if !demo { Notifier.shared.start() }

        // 재부팅 뒤면 끊길 때 살아 있던 세션을 다시 열 목록으로 올린다. 첫 훑기보다 먼저 —
        // 훑기가 기록을 새로 쓰면 「재부팅 전에 적힌 것」이라는 단서가 사라진다.
        if !demo { SessionReopen.shared.launched() }

        refresh()
        restartTimer()
        restartHoverWatch()
        // 지난번에 띄워 두셨으면 그대로 다시 띄운다. 상시 창은 껐다 켤 때마다 다시
        // 찾아 켜야 하면 «상시» 가 아니다.
        FloatingPanelController.shared.sync()

        // 갱신 주기 같은 설정은 즉시 반영돼야 한다.
        NotificationCenter.default.addObserver(
            forName: Settings.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.applyAppearance()
            self?.restartTimer()
            self?.restartHoverWatch()
            FloatingPanelController.shared.sync()
            if self?.demo == false { Notifier.shared.requestIfWanted() }  // 방금 켰으면 권한을 이때 묻는다
            self?.refresh()
        }
    }

    /// 밝게 볼지 어둡게 볼지를 **앱 전체에** 건다.
    ///
    /// 창마다 따로 걸지 않는다. 메뉴·상시 창·설정창·툴팁이 다 여기 딸려 있어서, 한 군데씩
    /// 걸면 새 창이 생길 때마다 거는 것을 잊는 자리가 하나씩 는다.
    /// 「시스템 따름」은 `nil` 이다 — 지금 시스템이 어느 쪽인지 읽어다 박으면 그 뒤에
    /// 시스템이 뒤집혀도 안 따라간다.
    ///
    /// **메뉴만은 앱 전체를 안 따른다.** 메뉴바에서 떨어지는 메뉴는 `NSApp.appearance` 가
    /// 아니라 **메뉴바의 모양**(= 시스템)을 따른다. 시스템은 밝은데 앱을 어둡게 두면
    /// 상시 창만 어두워지고 메뉴는 밝게 남았다. 그래서 메뉴에는 따로 한 번 더 건다.
    private func applyAppearance() {
        NSApp.appearance = settings.appearance.nsAppearance
        statusItem?.menu?.appearance = settings.appearance.nsAppearance
    }

    // MARK: 올리면 열기

    /// 커서가 메뉴바 숫자 위에 머무는지 지켜보는 눈.
    ///
    /// **트래킹 영역을 쓰지 않는다.** 상태바 버튼은 시스템이 쥔 창에 살아서 `NSTrackingArea`
    /// 를 붙여도 들어옴이 배달되지 않는다 (실측). 대신 커서 위치를 그때그때 묻는다 —
    /// 상시 창이 얼어야 할지 판단할 때 이미 쓰는 것과 같은 수다.
    private var hoverWatch: Timer?
    private var hoverSince: Date?
    /// 열 준비가 되었는가. **메뉴를 닫은 뒤 커서가 버튼을 떠날 때까지 다시 열지 않는다.**
    /// 없으면 닫는 순간 커서가 아직 버튼 위라 곧바로 다시 열려 빠져나갈 수 없다.
    private var hoverArmed = true

    private func restartHoverWatch() {
        hoverWatch?.invalidate()
        hoverWatch = nil
        hoverSince = nil
        hoverArmed = true
        guard settings.hoverOpensMenu else { return }
        // 꺼져 있으면 타이머 자체를 안 만든다. 안 쓰는 손잡이가 초당 스무 번 돌 이유가 없다.
        //
        // 주기가 곧 「즉시」의 바닥이다 — 0초를 골라도 확인은 이 간격으로만 오므로
        // 그만큼은 늦는다. 50ms 는 손이 못 느끼는 폭이면서 초당 스무 번이라 값이 싸다.
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.hoverTick() }
        RunLoop.main.add(t, forMode: .common)
        hoverWatch = t
    }

    /// 메뉴바 숫자가 화면에서 차지하는 칸.
    private var statusButtonRect: NSRect? {
        guard let b = statusItem.button, let w = b.window else { return nil }
        return w.convertToScreen(b.convert(b.bounds, to: nil))
    }

    private func hoverTick() {
        guard !menuIsOpen, let rect = statusButtonRect else { return }
        let inside = rect.contains(NSEvent.mouseLocation)
        guard inside else {
            // 떠났으니 다시 열 준비를 한다.
            hoverSince = nil
            hoverArmed = true
            return
        }
        guard hoverArmed else { return }
        // 들어온 시각을 적고 **그 자리에서 바로** 재 본다. 적고 다음 차례에 재면
        // 「즉시」(0초)를 골라도 한 번의 주기만큼 늘 늦는다.
        if hoverSince == nil { hoverSince = Date() }
        guard let since = hoverSince,
              Date().timeIntervalSince(since) >= settings.hoverDelay else { return }
        hoverArmed = false
        // 눌린 것과 **똑같은 길**로 연다. 따로 띄우면 붙어 있는 메뉴와 두 갈래가 되고,
        // 언젠가 한쪽만 고쳐진다.
        statusItem.button?.performClick(nil)
    }

    /// 설정된 주기로 타이머를 다시 건다.
    private func restartTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: settings.refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(t, forMode: .common)    // 메뉴가 열려 있어도 제목은 계속 갱신된다
        timer = t
    }

    // MARK: 갱신

    private func refresh() {
        sessions = scanned()
        // 지어낸 세션은 기록에 남기지 않는다. 한 번 섞이면 그 통계는 영영 못 믿는다.
        if settings.recordStats && !demo { stats.record(sessions: sessions, memory: systemMemory) }
        // 지어낸 세션으로는 울리지 않는다.
        if !demo { Notifier.shared.observe(sessions) }
        // 다시 열 세션을 계속 적는다. 정전처럼 「저장하고 닫기」를 못 누른 경우의 대비다.
        if !demo { SessionReopen.shared.record(sessions) }
        // 새 판이 나왔는지는 하루에 한 번만 본다. 여기서 불려도 대개 그 자리에서 돌아선다 —
        // 그래서 타이머를 하나 더 두지 않는다.
        if !demo { UpdateCheck.shared.check() }
        updateTitle()
        // 메뉴는 여기서 짓지 않는다. 닫혀 있는 동안 지어 봐야 아무도 안 보고, 열리는
        // 순간 `menuWillOpen` 이 어차피 통째로 다시 짓는다. 열려 있는 동안에도 안 짓는다 —
        // 읽는 중에 목록이 흔들리면 누르려던 줄이 다른 줄로 바뀐다.
        // (실측: 닫힌 채로 2초마다 다시 짓는 일이 이 앱이 쓰던 CPU 의 30% 였다.)
        // 상시 창은 스스로 훑지 않는다. 방금 잰 것을 그대로 건넨다 — 두 번 재면 값이
        // 두 배로 들고, 더 나쁘게는 쓰임새 기록의 시간 단위가 뒤틀린다.
        FloatingPanelController.shared.update(sessions: sessions, memory: systemMemory)
    }

    /// 앱이 내려갈 때 진행 중이던 대기를 적는다.
    ///
    /// 없으면 껐다 켤 때마다 «가장 오래 기다린 것» 이 통째로 사라진다. 남는 것은 짧은
    /// 대기뿐이라, 기록이 실제보다 늘 낙관적으로 보인다.
    func applicationWillTerminate(_ notification: Notification) {
        guard !demo else { return }
        stats.finish()
    }

    /// 한 번 훑어 화면에 낼 차례까지 맞춘다.
    ///
    /// **훑는 길이 둘이다** — 타이머와 «메뉴를 여는 순간». 토큰 원장의 문을 그중 한
    /// 곳에서만 열었더니, 스위치를 켜고 타이머가 돌기 전에 메뉴를 열면 그 판만
    /// «—» 로 나왔다. 훑기와 문 여는 일을 한 곳에 묶어 두 길이 갈라질 자리를 없앤다.
    private func scanned() -> [Session] {
        TokenLedger.shared.countsCumulative = settings.showTokens
        TokenLedger.shared.wantsTokens = settings.showTokens || settings.showContext
        guard !demo else {
            systemMemory = DemoSource.systemMemory
            return source.scan().sortedForDisplay()
        }
        return measured(source.scan()).sortedForDisplay()
    }

    /// 세션마다 프로세스 트리의 메모리·CPU 를 붙인다.
    private func measured(_ scanned: [Session]) -> [Session] {
        let metrics = sampler.sample(pids: scanned.map(\.hostPid))
        systemMemory = MetricsSampler.systemMemory()
        return scanned.map { session in
            var copy = session
            copy.metrics = metrics[session.hostPid]
            return copy
        }
    }

    /// 메뉴바에는 숫자만 둔다. 세션이 몇 개든 제목 길이가 자라지 않는다.
    ///
    /// 강조에 색을 쓰지 않는다. 메뉴바의 배경은 사용자의 배경화면이라 어떤 색을 골라도
    /// 누군가의 화면에서는 묻힌다. 실제로 파란 배경화면 위에서 `controlAccentColor`(파랑)가
    /// 보이지 않았다. 시스템이 밝기에 맞춰 뒤집어 주는 `labelColor` 만 쓰고,
    /// 강조는 **굵기와 글자**로 한다.
    private func updateTitle() {
        guard let button = statusItem.button else { return }
        let waiting = sessions.attentionCount
        let total = sessions.count

        // 기다리는 것이 있으면 굵게, 없으면 보통. 0일 때만 흐리게 한다.
        let hasWaiting = waiting > 0
        let font = NSFont.monospacedDigitSystemFont(
            ofSize: NSFont.systemFontSize,
            weight: hasWaiting ? .bold : .regular
        )
        let title = NSMutableAttributedString(
            string: "\(waiting)/\(total)",
            attributes: [
                .font: font,
                .foregroundColor: hasWaiting ? NSColor.labelColor : NSColor.secondaryLabelColor,
            ]
        )
        button.attributedTitle = title
        button.toolTip = S.menuTooltip(waiting: waiting, total: total)
    }

    // MARK: 메뉴

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        sessions = scanned()                                    // 열기 직전 값으로 그린다
        updateTitle()
        rebuildMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        // 닫는 순간 커서는 대개 아직 버튼 위다. 떠날 때까지 잠가 두지 않으면
        // 곧바로 다시 열려서 빠져나갈 수가 없다.
        hoverSince = nil
        hoverArmed = false
    }

    private func rebuildMenu() {
        guard let menu = statusItem.menu else { return }
        menu.removeAllItems()

        if sessions.isEmpty {
            menu.addItem(disabledRow(S.noSessions))
        } else {
            let formatter = RowFormatter(settings: settings,
                                         nameWidth: RowFormatter.nameWidth(for: sessions))
            // 무리로 묶기를 켰으면 덩어리 차례로 다시 세운다 (`SessionFamilies`).
            // 꺼 두었으면 덩어리는 하나뿐이고 차례도 그대로다.
            let rule = settings.familyRule
            let blocks = rule == .off
                ? [FamilyBlock(label: nil, items: sessions)]
                : SessionFamilies.arrange(sessions, rule: rule, order: settings.familyOrder)
            let ordered = blocks.flatMap(\.items)
            // 칸은 **목록을 통째로 보고** 세운다. 한 줄씩 그리면 그 칸에서 가장 넓은
            // 글이 얼마나 넓은지를 알 수 없어 정지점을 못 정한다 (`RowTypesetter`).
            let texts = RowTypesetter.rows(for: ordered, formatter: formatter)
            let groups = settings.tintRepo
                ? RowTint.groupColors(for: sessions, among: sessions, rule: rule) : [:]
            var blockStarts: [Int: FamilyBlock<Session>] = [:]
            var offset = 0
            for block in blocks { blockStarts[offset] = block; offset += block.items.count }
            var previousNeededAttention: Bool?
            var currentBlockLabeled = false
            // 강조는 뷰의 `bounds` 를 칠하므로 **뷰의 폭이 곧 강조의 폭**이다. 뷰는 제 글자
            // 길이에 맞춰 태어나는데(`SessionRowView`), 줄은 알맹이가 있는 마지막 칸에서
            // 끊기므로(`SessionRowStyle.draft`) 칸을 하나 더 가진 줄만 넓어진다. 그대로 두면
            // **강조 사각형의 길이가 줄마다 달라진다.** 상시 창은 이미 맞추고 있었다
            // (`FloatingPanelController`) — 메뉴만 빠져 있었다.
            var rowViews: [NSView] = []

            for (index, (session, text)) in zip(ordered, texts).enumerated() {
                // 손이 필요한 줄과 그렇지 않은 줄 사이에만 선을 하나 긋는다.
                // 접는 것이 아니라 가르는 것이다.
                //
                // 고정한 것은 무리를 새로 만들지 않는다. 같은 무리 안에서 위로 갈 뿐이다 —
                // 바탕색이 이미 「이건 내가 꽂은 것」을 말하고 있어서, 선까지 그으면
                // 한 가지를 두 번 말하면서 목록만 잘게 쪼개진다.
                //
                // 무리로 묶었으면 선은 덩어리 사이에 긋고 머리줄을 단다. 이름표 있는 덩어리
                // 안에서는 기다림 선을 긋지 않는다 — 머리줄의 「대기 n」이 말하고, 선을 또
                // 그으면 무리가 쪼개진다. 혼자인 줄끼리 모인 덩어리는 예전처럼 가른다.
                if let block = blockStarts[index], rule != .off {
                    if index > 0 { menu.addItem(.separator()) }
                    if let label = block.label {
                        menu.addItem(disabledRow(S.familyHeader(label, count: block.items.count,
                                                                waiting: block.items.attentionCount)))
                    }
                    previousNeededAttention = nil
                    currentBlockLabeled = block.label != nil
                }
                if !currentBlockLabeled {
                    let needs = session.state.needsAttention
                    if let previous = previousNeededAttention, previous != needs {
                        menu.addItem(.separator())
                    }
                    previousNeededAttention = needs
                }
                let item = row(for: session, text: text, groupColor: groups[session.id])
                if let view = item.view { rowViews.append(view) }
                menu.addItem(item)
            }

            // 가장 넓은 줄에 나머지를 맞춘다. 메뉴 전체의 폭은 어차피 그 줄이 정하므로
            // 넓어지는 것은 없고, 좁던 줄의 강조만 제 길이를 찾는다.
            if let width = rowViews.map(\.frame.width).max() {
                for view in rowViews {
                    view.setFrameSize(NSSize(width: width, height: view.frame.height))
                }
            }
        }

        // 시스템 요약 — 「지금 이 맥이 쪼들리나」에 답하는 줄.
        if settings.showSummary, let memory = systemMemory {
            menu.addItem(.separator())
            let agentBytes = sessions.compactMap { $0.metrics?.memoryBytes }.reduce(0, +)
            menu.addItem(disabledRow(MetricFormat.systemSummary(memory, agentBytes: agentBytes)))
        }

        // 새 판이 있을 때만 줄이 하나 는다. 없으면 메뉴는 어제와 같은 모양이다.
        if let update = UpdateCheck.shared.found {
            menu.addItem(.separator())
            let item = NSMenuItem(title: S.updateReady(update.version),
                                  action: #selector(installUpdate), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        if !demo { addReopenItems(to: menu) }

        menu.addItem(.separator())
        // 창을 여닫는 문. 항목 하나가 양쪽을 겸한다 — 「열기」와 「닫기」가 따로 있으면
        // 지금 떠 있는지를 메뉴가 아니라 화면을 보고 판단해야 한다.
        let panelItem = NSMenuItem(title: settings.panelOpen ? S.panelHideItem : S.panelShowItem,
                                   action: #selector(togglePanel), keyEquivalent: "")
        panelItem.target = self
        menu.addItem(panelItem)

        // 애드온이 제 창을 내놓았을 때만 선다. 없는 판에는 항목 자체가 없다 — 켤 수도
        // 없는 문을 보여 주면 그 판을 쓰는 사람이 제 앱이 모자란다는 말을 듣게 된다.
        //
        // **상시 창 바로 아래.** 둘 다 「창을 연다」라 한 묶음이고, 그 아래의 설정·끝내기와는
        // 결이 다르다.
        for (index, window) in Addon.windows.enumerated() {
            let item = NSMenuItem(title: window.label,
                                  action: #selector(openAddonWindow(_:)), keyEquivalent: "")
            item.target = self
            // 어느 창인지를 항목에 붙여 둔다. 제목으로 되찾으면 이름이 같은 애드온 둘이
            // 서로의 창을 연다.
            item.tag = index
            menu.addItem(item)
        }

        // 세션 줄이 커스텀 뷰라 단축키 칸이 그 줄들을 밀지 않는다. 그래서 단축키를 그대로 쓴다.
        let preferences = NSMenuItem(title: S.settingsItem, action: #selector(openSettings), keyEquivalent: ",")
        preferences.target = self
        menu.addItem(preferences)
        let quit = NSMenuItem(title: S.quitItem, action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    // MARK: 저장하고 닫기 · 다시 열기

    /// 세 갈래 중 지금 맞는 것만 선다 — 닫기를 기다리는 중 · 다시 열 목록 · 저장하고 닫기.
    private func addReopenItems(to menu: NSMenu) {
        let reopen = SessionReopen.shared
        menu.addItem(.separator())

        if !reopen.closing.isEmpty {
            menu.addItem(disabledRow(S.closingLine(reopen.closing.count)))
            menu.addItem(action(S.closingNowItem, #selector(closeNow)))
            menu.addItem(action(S.closingCancelItem, #selector(cancelClosing)))
        }

        let pending = reopen.pending(live: sessions)
        if !pending.isEmpty {
            let item = NSMenuItem(title: S.reopenItem(pending.count), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.autoenablesItems = false
            for saved in pending {
                let entry = action(reopenTitle(saved), #selector(reopenOne(_:)))
                // 순번이 아니라 id 로 단다. 메뉴를 그린 뒤 하나가 살아나면 순번이 밀린다.
                entry.representedObject = saved.id
                if !saved.droppedArgs.isEmpty { entry.toolTip = S.reopenDropped(saved.droppedArgs) }
                sub.addItem(entry)
            }
            sub.addItem(.separator())
            sub.addItem(action(S.reopenAll, #selector(reopenAll)))
            // 하나만 지우는 길. 열기와 같은 줄에 달면 눌렀다가 열려 버리므로 따로 묶는다.
            if pending.count > 1 {
                let removeItem = NSMenuItem(title: S.reopenRemoveOne, action: nil, keyEquivalent: "")
                let removeMenu = NSMenu()
                removeMenu.autoenablesItems = false
                for saved in pending {
                    let entry = action(reopenTitle(saved), #selector(removeOne(_:)))
                    entry.representedObject = saved.id
                    removeMenu.addItem(entry)
                }
                removeItem.submenu = removeMenu
                sub.addItem(removeItem)
            }
            sub.addItem(action(S.reopenDismiss, #selector(dismissReopen)))
            item.submenu = sub
            menu.addItem(item)
        }

        if reopen.closing.isEmpty, sessions.contains(where: SessionReopen.closable) {
            menu.addItem(action(S.saveCloseItem, #selector(saveAndCloseAll)))
        }
    }

    /// 다시 열 세션 한 줄: 이름 · 폴더 · 끊길 때 작업 중이었는지 · 안 붙인 옵션.
    private func reopenTitle(_ saved: SavedSession) -> String {
        let folder = (saved.cwd as NSString).abbreviatingWithTildeInPath
        var parts = [saved.name, folder]
        if saved.source != "claude" { parts.append(saved.source) }
        if saved.background { parts.append(S.reopenBackground) }
        if saved.wasWorking { parts.append(S.reopenWasWorking) }
        if !saved.droppedArgs.isEmpty { parts.append(S.reopenDropped(saved.droppedArgs)) }
        return parts.joined(separator: "  ·  ")
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func reopenOne(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let saved = SessionReopen.shared.pending(live: sessions).first(where: { $0.id == id }) else { return }
        reopen([saved])
    }

    @objc private func reopenAll() {
        reopen(SessionReopen.shared.pending(live: sessions))
    }

    private func reopen(_ list: [SavedSession]) { SessionReopen.shared.openAll(list) }

    @objc private func dismissReopen() { SessionReopen.shared.dismiss() }

    @objc private func removeOne(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        SessionReopen.shared.remove(id: id)
    }

    /// 저장은 누르는 순간 한다. 닫기는 확인을 받고 한다.
    @objc private func saveAndCloseAll() {
        let live = scanned()
        let closable = live.filter(SessionReopen.closable)
        guard !closable.isEmpty else { return }
        let working = closable.filter { $0.state != .idle }

        NSApp.activate(ignoringOtherApps: true)
        let box = NSAlert()
        box.messageText = S.saveCloseTitle(closable.count)
        var body = S.saveCloseBody
        if !working.isEmpty { body += "\n\n" + S.saveCloseWorking(working.map(\.name)) }
        if live.contains(where: { !$0.runsInApp && $0.source == "codex" }) { body += "\n\n" + S.saveCloseCodexNote }
        box.informativeText = body
        // 작업 중인 것이 있을 때만 「끝나면 닫기」가 선다. 맨 앞 단추가 기본값이다.
        if !working.isEmpty { box.addButton(withTitle: S.saveCloseWait) }
        box.addButton(withTitle: S.saveCloseNow)
        box.addButton(withTitle: S.addonCancel)

        let answer = box.runModal()
        let first = NSApplication.ModalResponse.alertFirstButtonReturn
        let second = NSApplication.ModalResponse.alertSecondButtonReturn
        let wait: Bool
        if working.isEmpty {
            guard answer == first else { return }
            wait = false
        } else {
            guard answer == first || answer == second else { return }
            wait = answer == first
        }
        // 상자가 떠 있던 사이 세션이 끝나고 pid 가 재사용됐을 수 있다. 다시 훑은 것으로
        // 저장하고 닫는다 — 신호는 늘 지금 살아 있는 그 세션에게만 간다.
        let now = scanned()
        SessionReopen.shared.save(now)
        SessionReopen.shared.close(now.filter(SessionReopen.closable), waitForWork: wait)
        refresh()
    }

    @objc private func closeNow() {
        SessionReopen.shared.closeNow(scanned())
    }

    @objc private func cancelClosing() { SessionReopen.shared.cancelClosing() }

    /// 줄의 생김새(굵기·색·툴팁)는 상시 창과 한 벌을 쓴다 — `SessionRowStyle`.
    /// 다 짜인 글을 받는다. 여기서 만들면 그 줄 하나만 보게 되어 칸이 안 맞는다.
    private func row(for session: Session, text: NSAttributedString,
                     groupColor: NSColor?) -> NSMenuItem {
        // 누르면 그 세션이 사는 곳으로 간다 — 터미널 창이거나, 앱이거나.
        let canJump = SessionJump.canJump(session)
        let item = NSMenuItem()
        let view = SessionRowView(
            text: text,
            enabled: canJump,
            pinned: session.isPinned,
            groupColor: groupColor,
            onClick: { [weak self] in self?.jump(to: session) },
            onRightClick: { [weak self] _ in self?.togglePin(for: session) }
        )
        let tip = SessionRowStyle.tooltip(for: session, settings: settings)
        // 툴팁은 **뷰**에 단다.
        //
        // 항목에 커스텀 뷰가 붙으면 AppKit 은 그 칸을 통째로 뷰에 넘기므로, 항목에 매단
        // `toolTip` 은 뜰 자리가 없다. 커스텀 뷰로 바꾼 뒤로 경로·안내 툴팁이 조용히
        // 죽어 있었던 것이 이 때문이다.
        view.toolTip = tip
        item.toolTip = tip
        item.view = view
        return item
    }

    /// 우클릭 — 이 세션을 고정하거나 푼다.
    ///
    /// 메뉴를 열어 둔 채 목록을 다시 그리는 **유일한** 자리다. 평소에는 읽는 중에 줄이
    /// 흔들리면 누르려던 줄이 다른 줄로 바뀌므로 막아 두지만, 이건 주인이 방금 스스로
    /// 바꾼 것이라 결과가 그 자리에서 보여야 한다.
    private func togglePin(for session: Session) {
        settings.togglePin(session.id)
        // 설정 알림이 이미 다시 훑어 두었을 수 있지만, 순서를 여기서 한 번 더 확정한다.
        sessions = sessions.sortedForDisplay()
        rebuildMenu()
    }

    private func jump(to session: Session) {
        SessionJump.report(SessionJump.jump(to: session), sessionName: session.name)
    }

    /// 누를 수 없는 안내 줄. 줄바꿈이 든 글도 그대로 그린다.
    private func disabledRow(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        item.attributedTitle = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.menuFont(ofSize: 0),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        )
        item.isEnabled = false
        return item
    }

    /// 상시 창을 켜고 끈다. 실제로 여닫는 일은 설정 알림을 타고
    /// `FloatingPanelController.sync()` 한 곳에서만 일어난다.
    @objc private func togglePanel() { settings.panelOpen.toggle() }

    /// 누르셨을 때만 받기 시작한다. 여기까지 오기 전에는 한 바이트도 안 받는다.
    @objc private func installUpdate() {
        guard let update = UpdateCheck.shared.found else { return }
        UpdateCheck.shared.offer(update)
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show { [weak self] in self?.sessions ?? [] }
    }

    /// 애드온의 창을 연다. **훑는 일은 여기서 하지 않는다** — 이미 훑어 둔 것을 읽는
    /// 손만 건넨다. 창이 스스로 훑으면 재는 값이 두 배로 들고 쓰임새 기록의 표본 간격이
    /// 뒤틀린다 (`FloatingPanelController` 와 같은 까닭).
    @objc private func openAddonWindow(_ sender: NSMenuItem) {
        // 메뉴를 세운 뒤에 애드온이 바뀔 일은 없지만, 없는 자리를 집으면 창 대신 죽는다.
        guard Addon.windows.indices.contains(sender.tag) else { return }
        AddonWindowController.shared.show(Addon.windows[sender.tag]) { [weak self] in
            self?.sessions ?? []
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: 표시

    static func elapsed(_ seconds: TimeInterval?) -> String {
        guard let s = seconds, s >= 0 else { return "—" }
        if s < 60 { return "\(Int(s))s" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        return "\(Int(s / 86400))d"
    }

}

