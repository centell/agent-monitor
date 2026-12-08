import Foundation

/// 세션을 **무리**로 묶는 기준.
///
/// 한 사람이 여러 프로젝트를 동시에 돌리면 세션이 열 개를 넘고, 「기다리는 것 위로」
/// 정렬만으로는 a 프로젝트의 일꾼과 b 프로젝트의 일꾼이 섞여 줄을 선다. 무리를 지으면
/// 같은 일을 하는 세션이 한 덩어리로 모인다.
///
/// 무엇이 같은 일인지는 쓰는 사람마다 다르다. 이름 규칙(`a-base` · `a-w1`)으로 가르는
/// 사람도 있고, 저장소로 충분한 사람도 있다. 그래서 손잡이로 내놓는다.
enum FamilyRule: String, CaseIterable, Identifiable {
    /// 묶지 않는다. 예전 그대로 «기다리는 것 위로» 한 줄로 선다.
    case off
    /// 이름의 마지막 `-` 앞이 같으면 한 무리 (`vcrm-base` · `vcrm-w1` → `vcrm`).
    case name
    /// 같은 저장소에서 돌면 한 무리. worktree 는 본 저장소로 모인다 (`RowTint.repoKey`).
    case repo
    /// 저장소도 같고 이름 앞머리도 같아야 한 무리.
    case both

    var id: String { rawValue }
    var label: String {
        switch self {
        case .off:  return S.familyOff
        case .name: return S.familyByName
        case .repo: return S.familyByRepo
        case .both: return S.familyByBoth
        }
    }
}

/// 덩어리를 어떤 차례로 세울 것인가.
///
/// 기다림을 따르면 손이 필요한 무리가 위로 오지만, 상태가 바뀔 때마다 덩어리가 자리를
/// 옮긴다. 무리를 «자리»로 기억하는 사람에게는 그 움직임이 오히려 헷갈린다. 둘 중 무엇이
/// 중한지는 보는 사람이 정한다.
enum FamilyOrder: String, CaseIterable, Identifiable {
    /// 그 무리에서 가장 앞에 서는 세션의 자리 — 오래 기다린 무리가 위로 온다.
    case attention
    /// 무리 이름순으로 고정. 혼자인 세션은 맨 아래에 모은다.
    case name

    var id: String { rawValue }
    var label: String {
        switch self {
        case .attention: return S.familyOrderAttention
        case .name:      return S.familyOrderName
        }
    }
}

/// 목록의 한 덩어리. `label` 이 없으면 무리가 아니라 **혼자인 세션들**을 모아 둔 것이다.
struct FamilyBlock<Item> {
    let label: String?
    let items: [Item]
}

enum SessionFamilies {

    /// 부모로 읽는 꼬리. 이 이름을 가진 세션이 무리의 맨 위에 선다.
    static let parentSuffix = "base"

    // MARK: 이름 규칙

    /// 이름의 앞머리 — 마지막 `-` 앞까지. 앞이나 뒤가 비면 앞머리가 없다.
    ///
    /// **마지막** `-` 으로 자른다. 프로젝트 이름에 `-` 가 들어가도(`agent-monitor-w1`)
    /// 무리 이름이 잘려 나가지 않는다. 꼬리에 `-` 를 넣는 이름(`a-w1-fix`)은 드물다.
    static func stem(of name: String) -> String? {
        guard let dash = name.lastIndex(of: "-") else { return nil }
        let head = name[..<dash]
        let tail = name[name.index(after: dash)...]
        guard !head.isEmpty, !tail.isEmpty else { return nil }
        return String(head)
    }

    /// 이름의 꼬리 — 마지막 `-` 뒤. 앞머리가 없으면 꼬리도 없다.
    static func tail(of name: String) -> String? {
        guard stem(of: name) != nil, let dash = name.lastIndex(of: "-") else { return nil }
        return String(name[name.index(after: dash)...])
    }

    // MARK: 열쇠와 이름표

    /// 이 세션이 속한 무리의 열쇠와 머리줄에 적을 이름. 무리에 들 수 없으면 nil.
    static func key(for session: Session, rule: FamilyRule) -> (key: String, label: String)? {
        switch rule {
        case .off:
            return nil
        case .name:
            guard let stem = ownStem(of: session) else { return nil }
            return (stem, stem)
        case .repo:
            guard let repo = RowTint.repoKey(for: session.cwd) else { return nil }
            return (repo, repoLabel(repo))
        case .both:
            guard let stem = ownStem(of: session),
                  let repo = RowTint.repoKey(for: session.cwd) else { return nil }
            // 경로에 NUL 은 못 들어가므로 둘을 이어도 서로 섞이지 않는다.
            return (repo + "\u{0}" + stem, stem)
        }
    }

    /// 사람이 붙인 이름의 앞머리. **이름이 곧 폴더 이름이면 없다.**
    ///
    /// 이름을 안 붙인 세션은 출처가 폴더 이름을 대신 적는다 (`ClaudeCodeSource`). 그 이름을
    /// 자르면 `agent-monitor` 와 `agent-site` 가 「agent」 한 무리로 엉뚱하게 묶인다.
    /// 폴더 이름은 무리를 말해 주지 않는다 — 같은 폴더끼리 묶고 싶으면 「저장소」가 그 일이다.
    static func ownStem(of session: Session) -> String? {
        if !session.cwd.isEmpty, session.name == URL(fileURLWithPath: session.cwd).lastPathComponent {
            return nil
        }
        return stem(of: session.name)
    }

    /// 저장소 열쇠(`…/agent-monitor/.git` 또는 디렉토리)에서 사람이 읽을 이름을 뽑는다.
    static func repoLabel(_ key: String) -> String {
        let url = URL(fileURLWithPath: key)
        return url.lastPathComponent == ".git"
            ? url.deletingLastPathComponent().lastPathComponent
            : url.lastPathComponent
    }

    /// 세션 목록을 덩어리로 나눈다. `sessions` 는 이미 보일 순서로 선 목록이다.
    static func arrange(_ sessions: [Session], rule: FamilyRule,
                        order: FamilyOrder = .attention) -> [FamilyBlock<Session>] {
        // 무리 안의 차례: 고정한 것 → 부모(`-base`) → 나머지.
        // 고정이 부모보다 앞선다 — 꽂은 줄이 덩어리 안에서 밀려나면 고정이 고정이 아니다.
        var blocks = arrange(sessions,
                             key: { key(for: $0, rule: rule) },
                             lead: { $0.pinnedToTop ? 0 : tail(of: $0.name) == parentSuffix ? 1 : 2 })
        if rule == .both { blocks = disambiguated(blocks) }
        return order == .name ? byLabel(blocks) : blocks
    }

    /// 무리 이름순으로 다시 세운다. 혼자인 세션은 한 덩어리로 모아 맨 아래에 둔다 —
    /// 이름표가 없으니 이름순 자리가 없다. 그 안의 차례는 받은 그대로다.
    static func byLabel<Item>(_ blocks: [FamilyBlock<Item>]) -> [FamilyBlock<Item>] {
        let families = blocks.filter { $0.label != nil }
            .sorted { $0.label!.localizedStandardCompare($1.label!) == .orderedAscending }
        let loners = blocks.filter { $0.label == nil }.flatMap(\.items)
        return loners.isEmpty ? families : families + [FamilyBlock(label: nil, items: loners)]
    }

    private static func disambiguated(_ blocks: [FamilyBlock<Session>]) -> [FamilyBlock<Session>] {
        // 「둘 다」는 저장소가 달라도 이름 앞머리가 같을 수 있다 (`fix-a` · `fix-b` 가 두 곳에).
        // 머리줄이 같으면 두 덩어리가 한 무리처럼 읽히므로, 겹칠 때만 저장소 이름을 덧붙인다.
        var seen: [String: Int] = [:]
        for label in blocks.compactMap(\.label) { seen[label, default: 0] += 1 }
        return blocks.map { block in
            guard let label = block.label, seen[label, default: 0] > 1,
                  let first = block.items.first,
                  let repo = RowTint.repoKey(for: first.cwd) else { return block }
            return FamilyBlock(label: "\(label) (\(repoLabel(repo)))", items: block.items)
        }
    }

    // MARK: 나누기

    /// 덩어리로 나눈다. 세션에 묶이지 않은 판이라 따로 시험할 수 있다.
    ///
    /// - **둘 이상 모인 무리만** 덩어리가 된다. 혼자인 열쇠는 무리가 아니다 — 머리줄을 달면
    ///   줄만 늘고 묶는 것이 없다.
    /// - 덩어리는 **그 무리에서 가장 먼저 서는 세션의 자리**에 선다. 받은 목록이 «기다리는
    ///   것 위로» 정렬돼 있으므로, 기다리는 세션이 있는 무리가 위로 떠오른다.
    /// - 무리 안에서는 `lead` 가 작은 것이 위, 같으면 받은 순서 그대로다.
    /// - 혼자인 세션은 제 자리에 선다. 이웃한 것끼리는 이름표 없는 한 덩어리로 합친다 —
    ///   혼자인 것마다 선을 그으면 목록이 잘게 쪼개진다.
    /// - 아무것도 무리를 못 지으면 덩어리 하나(이름표 없음)로 돌려준다 — 예전 모양 그대로다.
    static func arrange<Item>(_ items: [Item],
                              key: (Item) -> (key: String, label: String)?,
                              lead: (Item) -> Int) -> [FamilyBlock<Item>] {
        let keys = items.map(key)
        var count: [String: Int] = [:]
        for k in keys.compactMap({ $0?.key }) { count[k, default: 0] += 1 }

        var blocks: [(label: String?, key: String?, items: [Item])] = []
        var blockOf: [String: Int] = [:]
        for (item, k) in zip(items, keys) {
            if let k, count[k.key, default: 0] >= 2 {
                if let index = blockOf[k.key] {
                    blocks[index].items.append(item)
                } else {
                    blockOf[k.key] = blocks.count
                    blocks.append((k.label, k.key, [item]))
                }
            } else if let last = blocks.last, last.key == nil {
                blocks[blocks.count - 1].items.append(item)
            } else {
                blocks.append((nil, nil, [item]))
            }
        }

        return blocks.map { block in
            guard block.key != nil else { return FamilyBlock(label: nil, items: block.items) }
            // 앞세울 것을 앞으로. 같은 자리끼리는 받은 순서를 건드리지 않는다 (안정 정렬).
            let ranked = block.items.enumerated()
                .sorted { (lead($0.element), $0.offset) < (lead($1.element), $1.offset) }
                .map(\.element)
            return FamilyBlock(label: block.label, items: ranked)
        }
    }
}
