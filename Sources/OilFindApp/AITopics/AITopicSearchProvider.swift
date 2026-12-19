import AppKit
import OilFindCore

final class AITopicSearchProvider: AdditionalSearchProvider {
    private static let topicsCategory = "topics"
    private static let orcaCategory = "orca"
    private let manager: AITopicManager
    private let icons = AITopicIcons()
    private var chinese: Bool { L10n.chinese }
    var onChange: (() -> Void)?
    var isEnabled: Bool { manager.isEnabled }
    var placeholder: String { L10n.text("topicsPlaceholder", chinese: chinese) }
    var title: String { L10n.text("topicsTitle", chinese: chinese) }
    var status: String? {
        manager.failed ? L10n.text("topicsSyncFailed", chinese: chinese) : manager.indexing ? L10n.text("topicsBuildingShort", chinese: chinese) : nil
    }
    /// Orca gets its own filter, but only where the CLI exists.
    var categories: [AdditionalSearchCategory] {
        var result = [AdditionalSearchCategory(id: Self.topicsCategory, title: title)]
        if AITopicOrca.executable() != nil {
            result.append(AdditionalSearchCategory(id: Self.orcaCategory, title: "Orca", placeholder: L10n.text("topicsOrcaPlaceholder", chinese: chinese)))
        }
        return result
    }
    init(manager: AITopicManager) {
        self.manager = manager
        manager.onChange = { [weak self] in self?.onChange?() }
        manager.onAvailabilityChange = { [weak self] in self?.onChange?() }
    }
    func visibilityChanged(_ visible: Bool) {
        manager.visibilityChanged(visible)
        // Warm the terminal cache while the panel is open, so menus know about live Orca sessions.
        if visible { AITopicOrca.refresh() }
    }
    func backgroundIndexingChanged(_ busy: Bool) { manager.backgroundIndexingChanged(busy) }
    func availableItems(from items: [AdditionalSearchItem]) -> [AdditionalSearchItem] {
        guard isEnabled else { return [] }
        let scopes = Set(manager.enabledProviders.map(\.rawValue))
        // Terminal rows carry no provider scope; they live and die with the provider itself.
        return items.filter { item in item.availabilityScope.map(scopes.contains) ?? true }
    }
    func prepareSearch(_ query: Query, isCancelled: @escaping () -> Bool) -> () throws -> [AdditionalSearchItem] {
        // Legacy entry point: topics only. The mixed list is requested explicitly with a nil category.
        prepareSearch(query, category: categories.first, isCancelled: isCancelled)
    }
    func prepareSearch(_ query: Query, category: AdditionalSearchCategory?, isCancelled: @escaping () -> Bool) -> () throws -> [AdditionalSearchItem] {
        let images = Dictionary(uniqueKeysWithValues: AITopicProvider.allCases.map { ($0, icons.image($0)) })
        let terminal = Theme.symbol("terminal", size: 19, weight: .regular)
        let chinese = chinese
        let terms = AITopicIndex.fold(query.raw).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let selected = category?.id
        return { [manager] in
            // A nil category means the file filters are active: Orca sessions join the mixed list.
            // The Orca filter asks the CLI directly; other lists reuse the last snapshot so typing never blocks.
            let terminals = selected == Self.orcaCategory ? AITopicOrca.liveTerminals() : AITopicOrca.displayTerminals()
            var items: [AdditionalSearchItem] = []
            if selected == nil || selected == Self.topicsCategory {
                let found = try manager.readSearch(query.raw, isCancelled: isCancelled)
                if isCancelled() { return [] }
                items += Self.topicItems(found.topics, manager: manager, images: images, chinese: chinese, terms: terms,
                                         terminals: terminals, isCancelled: isCancelled)
            }
            if (selected == nil || selected == Self.orcaCategory) && !isCancelled() {
                items += Self.terminalItems(terminals, chinese: chinese, terms: terms, images: images, terminal: terminal, isCancelled: isCancelled)
            }
            return items
        }
    }
    private static func topicItems(_ topics: [AITopic], manager: AITopicManager, images: [AITopicProvider: NSImage], chinese: Bool,
                                   terms: [String], terminals: [AITopicOrca.Terminal], isCancelled: () -> Bool) -> [AdditionalSearchItem] {
        topics.map { topic in
            let topicKey = topic.key
            // A live terminal is what makes the Orca capsule honest: the session really runs there.
            let badge = AITopicOrca.terminal(for: topic, in: terminals) == nil ? nil : "Orca"
            let actions = { () -> [AdditionalSearchAction] in
                let preferred = manager.openTarget
                var definitions: [(AdditionalSearchAction.Kind, String)] = [(.open, "topicsOpen")]
                // Offer the other surface only when the two would actually differ.
                if AITopicOrca.cachedTerminal(for: topic) != nil {
                    definitions.append(preferred == .app ? (.openOrca, "topicsOpenOrca") : (.openApp, "topicsOpenApp"))
                }
                definitions.append(contentsOf: [(.copy, "topicsCopyResume"), (.copyName, "topicsCopyTitle")])
                return definitions.map { (kind: AdditionalSearchAction.Kind, label: String) in
                    AdditionalSearchAction(kind: kind, title: L10n.text(label, chinese: chinese)) { completion in
                        manager.resolve(topicKey) { current in
                            guard let current else { completion(false); return }
                            switch kind {
                            case .open: Self.open(current, target: preferred, fallback: true, completion: completion)
                            case .openApp: completion(AITopicActions.open(current))
                            case .openOrca: Self.open(current, target: .orca, fallback: false, completion: completion)
                            case .copy:
                                AITopicActions.copyResume(current)
                                completion(true)
                            case .copyName:
                                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(current.title, forType: .string); completion(true)
                            }
                        }
                    }
                }
            }
            let project = topic.project.isEmpty ? "" : " · " + URL(fileURLWithPath: topic.project).lastPathComponent
            return AdditionalSearchItem(id: topicKey, title: topic.title.isEmpty ? L10n.text("topicsUntitled", chinese: chinese) : topic.title,
                detail: topic.excerpt, location: topic.provider.name + project, modified: Date(timeIntervalSince1970: topic.modified),
                icon: images[topic.provider]!, relevance: relevance(topic, terms: terms), availabilityScope: topic.provider.rawValue,
                badge: badge, actions: actions)
        }
    }
    private static func terminalItems(_ terminals: [AITopicOrca.Terminal], chinese: Bool, terms: [String],
                                      images: [AITopicProvider: NSImage], terminal: NSImage, isCancelled: () -> Bool) -> [AdditionalSearchItem] {
        terminals.compactMap { entry -> AdditionalSearchItem? in
            if isCancelled() { return nil }
            let haystack = AITopicIndex.fold([entry.title, entry.agent, entry.worktreePath].joined(separator: " "))
            guard terms.allSatisfy({ haystack.contains($0) }) else { return nil }
            let handle = entry.handle
            let project = entry.worktreePath.isEmpty ? "" : URL(fileURLWithPath: entry.worktreePath).lastPathComponent
            let provider = AITopicProvider.allCases.first { entry.agent.lowercased() == $0.rawValue }
            let actions = { () -> [AdditionalSearchAction] in
                // Return and double-click perform the .open action, so the jump is registered under it.
                [AdditionalSearchAction(kind: .open, title: L10n.text("topicsOpenOrca", chinese: chinese)) { completion in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let focused = AITopicOrca.focus(handle: handle)
                        DispatchQueue.main.async {
                            if focused { AITopicOrca.raiseHost(); completion(true) } else { completion(false) }
                        }
                    }
                 },
                 AdditionalSearchAction(kind: .copyName, title: L10n.text("topicsCopyTitle", chinese: chinese)) { completion in
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(entry.title, forType: .string); completion(true)
                 }]
            }
            return AdditionalSearchItem(id: "orca:" + handle, title: entry.title.isEmpty ? entry.agent : entry.title,
                detail: [project, entry.agent].filter { !$0.isEmpty }.joined(separator: " · "), location: project.isEmpty ? handle : project,
                modified: entry.lastOutput > 0 ? Date(timeIntervalSince1970: entry.lastOutput / 1000) : Date(),
                icon: provider.map { images[$0]! } ?? terminal, relevance: relevance(entry, terms: terms), actions: actions)
        }
    }
    /// Opens the topic in its Orca terminal. The default target falls back to the app; an explicit
    /// request does not, so a stale pane never silently opens a different surface.
    private static func open(_ topic: AITopic, target: AITopicOpenTarget, fallback: Bool, completion: @escaping (Bool) -> Void) {
        guard target == .orca else { completion(AITopicActions.open(topic)); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let focused = AITopicOrca.focus(topic)
            DispatchQueue.main.async {
                if focused { AITopicOrca.raiseHost(); completion(true) }
                else { completion(fallback ? AITopicActions.open(topic) : false) }
            }
        }
    }
    private static func relevance(_ entry: AITopicOrca.Terminal, terms: [String]) -> Int32 {
        guard !terms.isEmpty else { return 0 }
        let title = AITopicIndex.fold(entry.title)
        let scores = terms.map { term -> Int in
            if title == term { return 1000 }
            if title.hasPrefix(term) { return 800 }
            if title.range(of: term) != nil { return 600 }
            return 250
        }
        let average = scores.reduce(0, +) / max(1, scores.count)
        return Int32(average)
    }
    private static func relevance(_ topic: AITopic, terms: [String]) -> Int32 {
        let title = AITopicIndex.fold(topic.title)
        guard !terms.isEmpty else { return 0 }
        let scores = terms.map { term -> Int in
            if title == term { return 1000 }
            if title.hasPrefix(term) { return 800 }
            if title.range(of: term) != nil { return 600 }
            return 250
        }
        let length = max(0, title.utf8.count - terms.reduce(0) { $0 + $1.utf8.count })
        let age = Date().timeIntervalSince1970 - topic.modified
        let recent = age <= 86400 ? 60 : age <= 604800 ? 45 : age <= 2592000 ? 30 : age <= 31536000 ? 10 : 0
        let average: Int = scores.reduce(0, +) / scores.count
        let lengthPenalty: Int = 2 * min(length, 64)
        let rank: Int = average - lengthPenalty + 60 + recent
        return Int32(rank)
    }
}
