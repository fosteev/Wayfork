import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WayforkCore

/// Settings › Rules: Direction A Split Workspace (docs/design/prototype/rules-split.html).
struct RulesSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedView: RulesWorkspaceSelection = .list(nil)
    @State private var search = ""
    @State private var selectedRules: Set<UUID> = []
    @State private var editing: RuleEditState?
    @State private var renamingListID: UUID?
    @State private var flashRuleID: UUID?
    @State private var flashTask: Task<Void, Never>?
    @State private var error: String?
    @State private var showNewList = false

    private var directLists: [RuleList] {
        model.store.lists.filter { $0.target == .exit(.direct) }
    }

    private var priorityLists: [RuleList] {
        model.store.lists.filter { $0.target != .exit(.direct) }
    }

    private var orderedLists: [RuleList] {
        directLists + priorityLists
    }

    private var activeList: RuleList? {
        switch selectedView {
        case .recent, .search:
            return nil
        case .list(let id):
            if let id, let found = model.store.list(id: id) { return found }
            return orderedLists.first
        }
    }

    private var trimmedSearch: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            HStack(spacing: 0) {
                RulesRailView(
                    directLists: directLists,
                    priorityLists: priorityLists,
                    selectedView: activeSelection,
                    search: $search,
                    onSelectList: { id in
                        search = ""
                        selectedView = .list(id)
                        selectedRules.removeAll()
                        editing = nil
                        renamingListID = nil
                        error = nil
                    },
                    onSelectRecent: {
                        search = ""
                        selectedView = .recent
                        selectedRules.removeAll()
                        editing = nil
                        renamingListID = nil
                        error = nil
                    },
                    onNewList: { showNewList = true },
                    onDropRules: { ids, listID in
                        model.moveRules(ids, to: listID)
                        selectedRules.subtract(ids)
                    }
                )
                .frame(width: 234)

                Divider()

                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if model.listRouteUndo != nil {
                ListRouteUndoView()
                    .shadow(color: Color.black.opacity(0.18), radius: 10, y: 4)
                    .padding(.bottom, 14)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .focusable()
        .focusEffectDisabled()
        .onDeleteCommand {
            guard editing == nil, renamingListID == nil, !selectedRules.isEmpty else { return }
            let ids = selectedRules
            model.update { $0.rules.removeAll { ids.contains($0.id) } }
            selectedRules.removeAll()
        }
        .onChange(of: model.store.lists.map(\.id)) { _, ids in
            if case .list(let current) = selectedView,
                let current, !ids.contains(current)
            {
                selectedView = .list(orderedLists.first?.id)
            }
        }
        .sheet(isPresented: $showNewList) {
            NewRuleListSheet(onCreated: { id in
                search = ""
                selectedView = .list(id)
            })
        }
    }

    private var activeSelection: RulesWorkspaceSelection {
        if !trimmedSearch.isEmpty { return .search }
        switch selectedView {
        case .recent: return .recent
        case .list: return .list(activeList?.id)
        case .search: return .search
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if !trimmedSearch.isEmpty {
            RulesSearchDetailView(
                query: trimmedSearch,
                selectedRules: $selectedRules,
                error: $error,
                onClear: { search = "" },
                onJump: jumpToRule
            )
        } else if case .recent = selectedView {
            RecentSitesDetailView(
                orderedLists: orderedLists,
                error: $error,
                onNewListForHost: { host in
                    model.pendingListInput = model.recentRulePattern(host)
                    showNewList = true
                }
            )
        } else if let list = activeList {
            RuleListDetailView(
                list: list,
                priorityLists: priorityLists,
                orderedLists: orderedLists,
                selectedRules: $selectedRules,
                editing: $editing,
                renamingListID: $renamingListID,
                flashRuleID: flashRuleID,
                error: $error,
                onJump: jumpToRule
            )
        } else {
            RulesEmptyStateView(
                title: "No rule lists yet",
                message:
                    "Create a list for sites and apps that share a tunnel, like AI Services, Work, or Banks.",
                actionTitle: "New list",
                action: { showNewList = true }
            )
        }
    }

    private func jumpToRule(listID: UUID, ruleID: UUID) {
        search = ""
        selectedView = .list(listID)
        selectedRules = [ruleID]
        flashRuleID = ruleID
        flashTask?.cancel()
        flashTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled, flashRuleID == ruleID else { return }
            flashRuleID = nil
        }
    }
}

private enum RulesWorkspaceSelection: Equatable {
    case list(UUID?)
    case recent
    case search
}

struct RuleEditState: Equatable {
    var ruleID: UUID?
    var listID: UUID
    var text: String
    var match: RuleMatch
    var network: RuleNetwork? = nil
}

@MainActor
private func selectRule(_ id: UUID, in selected: inout Set<UUID>) {
    if NSEvent.modifierFlags.contains(.command) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    } else if selected.count == 1 && selected.contains(id) {
        selected.removeAll()
    } else {
        selected = [id]
    }
}

// MARK: - Left Rail

private struct RulesRailView: View {
    @Environment(AppModel.self) private var model
    let directLists: [RuleList]
    let priorityLists: [RuleList]
    let selectedView: RulesWorkspaceSelection
    @Binding var search: String
    let onSelectList: (UUID) -> Void
    let onSelectRecent: () -> Void
    let onNewList: () -> Void
    let onDropRules: (Set<UUID>, UUID) -> Void

    @State private var endDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            // Search + New list
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    TextField("Search or test site…", text: $search)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear search")
                    }
                }
                .padding(.horizontal, 7)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .textBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                        )
                )

                Button(action: onNewList) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("New list")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if !directLists.isEmpty {
                        railSectionHeader(title: "Direct first", hint: "Always wins")
                        ForEach(directLists) { list in
                            RailListItem(
                                list: list,
                                rank: nil,
                                isDirect: true,
                                isSelected: selectedView == .list(list.id),
                                draggable: false,
                                onSelect: { onSelectList(list.id) },
                                onDropRules: { onDropRules($0, list.id) },
                                onReorderBefore: nil
                            )
                        }
                    }

                    railSectionHeader(title: "Priority lists", hint: "Drag to reorder")
                    if priorityLists.isEmpty {
                        Text("No tunnel lists yet")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(Array(priorityLists.enumerated()), id: \.element.id) {
                            index, list in
                            RailListItem(
                                list: list,
                                rank: index + 1,
                                isDirect: false,
                                isSelected: selectedView == .list(list.id),
                                draggable: true,
                                onSelect: { onSelectList(list.id) },
                                onDropRules: { onDropRules($0, list.id) },
                                onReorderBefore: { draggedID in
                                    model.reorderRuleList(draggedID, before: list.id)
                                }
                            )
                        }
                        Color.clear
                            .frame(height: 8)
                            .overlay(alignment: .top) {
                                if endDropTargeted {
                                    Capsule()
                                        .fill(Color.accentColor)
                                        .frame(height: 2)
                                        .padding(.horizontal, 6)
                                }
                            }
                            .contentShape(Rectangle())
                            .dropDestination(for: String.self) { items, _ in
                                guard let value = items.first, value.hasPrefix("list:"),
                                    let id = UUID(uuidString: String(value.dropFirst(5)))
                                else { return false }
                                model.update { try? $0.reorderList(id, to: $0.lists.count - 1) }
                                return true
                            } isTargeted: {
                                endDropTargeted = $0
                            }
                    }

                    railSectionHeader(title: "Discovery", hint: nil)
                        .padding(.top, 4)

                    Button(action: onSelectRecent) {
                        HStack(spacing: 7) {
                            Image(systemName: "clock")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(width: 15)
                            Text("Recent sites")
                                .font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            RailRecentBadge()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(railSelectionBackground(selected: selectedView == .recent))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }

            Divider()

            RailFallbackFooter()
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    private func railSectionHeader(title: String, hint: String?) -> some View {
        HStack {
            Text(title)
            Spacer()
            if let hint { Text(hint) }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 3)
    }
}

@ViewBuilder
private func railSelectionBackground(selected: Bool, hovered: Bool = false) -> some View {
    if selected {
        RoundedRectangle(cornerRadius: 7)
            .fill(Color(nsColor: .textBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.05), radius: 1.5, y: 1)
    } else if hovered {
        RoundedRectangle(cornerRadius: 7)
            .fill(Color.primary.opacity(0.05))
    } else {
        Color.clear
    }
}

private struct RailListItem: View {
    @Environment(AppModel.self) private var model
    let list: RuleList
    let rank: Int?
    let isDirect: Bool
    let isSelected: Bool
    let draggable: Bool
    let onSelect: () -> Void
    let onDropRules: (Set<UUID>) -> Void
    let onReorderBefore: ((UUID) -> Void)?

    @State private var hovered = false
    @State private var dropTargeted = false

    private var ruleCount: Int {
        model.store.rules(in: list.id).count
    }

    var body: some View {
        let content = Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 7) {
                    Group {
                        if isDirect {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.green)
                        } else if let rank {
                            Text("\(rank)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(width: 15, alignment: .center)

                    RoundedRectangle(cornerRadius: 3)
                        .fill(ListIcon.color(for: list))
                        .frame(width: 9, height: 9)

                    Text(list.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    RailListTrafficMeta(
                        listID: list.id, isEnabled: list.isEnabled, ruleCount: ruleCount)
                }

                RailListExitSubtitle(list: list)
                    .padding(.leading, 22)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ZStack {
                    railSelectionBackground(selected: isSelected, hovered: hovered)
                    if dropTargeted {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Color.accentColor.opacity(0.14))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(Color.accentColor, lineWidth: 1.5)
                            )
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(list.isEnabled ? 1 : 0.54)
        .help(list.name)
        .onHover { hovered = $0 }
        .dropDestination(for: String.self) { items, _ in
            guard let value = items.first else { return false }
            if value.hasPrefix("list:"), let onReorderBefore,
                let id = UUID(uuidString: String(value.dropFirst(5))),
                id != list.id
            {
                onReorderBefore(id)
                return true
            }
            if value.hasPrefix("rows:") {
                let ids = parseRowIDs(value)
                guard !ids.isEmpty else { return false }
                onDropRules(ids)
                return true
            }
            return false
        } isTargeted: {
            dropTargeted = $0
        }

        if draggable {
            content.draggable("list:\(list.id.uuidString)")
        } else {
            content
        }
    }
}

/// Observes `model.traffic` in isolation so only this tiny label updates every second.
private struct RailListTrafficMeta: View {
    @Environment(AppModel.self) private var model
    let listID: UUID
    let isEnabled: Bool
    let ruleCount: Int

    private var aggregateDown: Double {
        guard model.globalState.isRunning, isEnabled, let traffic = model.traffic else { return 0 }
        var total = 0.0
        for rule in model.store.rules(in: listID) where rule.isEnabled {
            if let counters = traffic.counters(forRule: rule.id) {
                total += counters.downBytesPerSecond
            }
        }
        return total
    }

    var body: some View {
        let down = aggregateDown
        Text(down > 0 ? "\(compactRate(down))/s" : "\(ruleCount)")
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

/// Observes exit status / latency in isolation for a rail list item.
private struct RailListExitSubtitle: View {
    @Environment(AppModel.self) private var model
    let list: RuleList

    var body: some View {
        let resolved = model.store.resolvedTarget(list.target)
        let warning = list.isEnabled ? model.listExitWarning(resolved) : nil
        let isError = warning != nil
        HStack(spacing: 5) {
            ExitStatusDot(
                target: resolved, isRunning: model.globalState.isRunning, isError: isError)
            Text(subtitle(resolved: resolved, warning: warning))
                .font(.system(size: 11))
                .foregroundStyle(isError ? .red : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func subtitle(resolved: RuleTarget, warning: String?) -> String {
        if !list.isEnabled { return "Paused" }
        if case .everythingElse = list.target {
            let fallbackName = resolved.isDirect ? "Direct" : model.targetName(resolved)
            return "Fallback (\(fallbackName))"
        }
        let name = resolved.isDirect ? "Direct" : model.targetName(resolved)
        if warning != nil { return "\(name) · offline" }
        if model.globalState.isRunning, let ms = exitLatency(resolved, model: model) {
            return "\(name) · \(ms)ms"
        }
        return name
    }
}

/// Observes `model.traffic` in isolation for the Discovery › Recent badge.
private struct RailRecentBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if !model.globalState.isRunning {
            Text("Off")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else {
            let count = model.recentHosts.count
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.accentColor.opacity(0.14))
                    )
            } else {
                Text("0")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct RailFallbackFooter: View {
    @Environment(AppModel.self) private var model

    private var defaultTarget: RuleTarget {
        guard let id = model.store.defaultTunnelID else { return .direct }
        return model.store.group(id: id) != nil ? .group(id) : .tunnel(id)
    }

    var body: some View {
        let target = defaultTarget
        let isError = model.defaultTunnelIssue != nil || model.listExitWarning(target) != nil
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Everything else")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("Fallback")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            ExitPickerButton(
                selected: .exit(target),
                arrowEdge: .top,
                onSelect: { choice in
                    if case .exit(let exit) = choice {
                        model.setDefaultTunnel(exit.exitID)
                    }
                }
            ) {
                HStack(spacing: 6) {
                    ExitStatusDot(
                        target: target, isRunning: model.globalState.isRunning, isError: isError)
                    Text(
                        model.store.defaultTunnelID.map {
                            model.store.exitName(id: $0) ?? "Missing exit"
                        } ?? "Direct"
                    )
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    if case .group(let id) = target,
                        let group = model.store.group(id: id),
                        let member = model.activeMember(of: group)
                    {
                        Text(member.name)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if model.defaultTunnelIssue != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(
                model.listExitWarning(target)
                    ?? (model.store.defaultTunnelID.flatMap { model.store.exitName(id: $0) }
                        ?? "Direct")
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.025))
    }
}

// MARK: - Active List Detail Pane

private struct RuleListDetailView: View {
    @Environment(AppModel.self) private var model
    let list: RuleList
    let priorityLists: [RuleList]
    let orderedLists: [RuleList]
    @Binding var selectedRules: Set<UUID>
    @Binding var editing: RuleEditState?
    @Binding var renamingListID: UUID?
    let flashRuleID: UUID?
    @Binding var error: String?
    let onJump: (UUID, UUID) -> Void

    @State private var showColorPopover = false
    @State private var renameDraft = ""
    @State private var addDraft = ""
    @State private var appDropTargeted = false
    @FocusState private var renameFocused: Bool

    private var rows: [Rule] {
        model.store.rules(in: list.id)
    }

    private var isDirect: Bool {
        list.target == .exit(.direct)
    }

    private var priorityIndex: Int? {
        priorityLists.firstIndex { $0.id == list.id }
    }

    private var subtitle: String {
        let countText = StatusText.count(rows.count, "rule")
        if isDirect {
            return "Direct · checked first · \(countText)"
        }
        if let idx = priorityIndex {
            return "Priority #\(idx + 1) of \(priorityLists.count) · \(countText)"
        }
        return countText
    }

    private var selectedInList: [Rule] {
        rows.filter { selectedRules.contains($0.id) }
    }

    var body: some View {
        GeometryReader { geo in
            let compactTraffic = geo.size.width < 510
            VStack(spacing: 0) {
                header
                Divider()
                statusBanner
                if rows.isEmpty {
                    RulesEmptyStateView(
                        title: "No sites or apps in \(list.name)",
                        message:
                            "Type a domain or IP range below, drop an application from Finder, or drag rules here from another list.",
                        actionTitle: nil,
                        action: nil
                    )
                    .contentShape(Rectangle())
                    .dropDestination(for: String.self) { items, _ in
                        moveDroppedRows(items, before: nil)
                    }
                } else {
                    RuleTableHeader(compactTraffic: compactTraffic)
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { rule in
                                RuleRowView(
                                    rule: rule,
                                    group: list,
                                    issues: model.ruleIssues[rule.id] ?? [],
                                    isSelected: selectedRules.contains(rule.id),
                                    isFlashing: flashRuleID == rule.id,
                                    compactTraffic: compactTraffic,
                                    editing: Binding(
                                        get: { editing?.ruleID == rule.id ? editing : nil },
                                        set: { editing = $0 }
                                    ),
                                    error: $error,
                                    selectedRules: $selectedRules,
                                    select: { selectRule(rule.id, in: &selectedRules) },
                                    onJump: onJump,
                                    onDropBefore: { items in
                                        moveDroppedRows(items, before: rule.id)
                                    }
                                )
                                Divider().opacity(0.65)
                            }
                        }
                    }
                }

                if let error {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                            .lineLimit(2)
                        Spacer()
                        Button {
                            self.error = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.08))
                }

                Divider()
                if selectedInList.count >= 2 {
                    bulkActionBar
                } else {
                    quickAddBar
                }
            }
            .overlay {
                if appDropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                let apps = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "app" }
                guard !apps.isEmpty else { return false }
                for app in apps {
                    error = model.addRule(pattern: app.path, match: .app, listID: list.id)
                    if error == nil { model.tickGuideCard(.appRule) }
                }
                return true
            } isTargeted: {
                appDropTargeted = $0
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                showColorPopover.toggle()
            } label: {
                ListIcon(list: list, size: 26, cornerRadius: 6)
            }
            .buttonStyle(.plain)
            .help("Change list color")
            .popover(isPresented: $showColorPopover, arrowEdge: .bottom) {
                ListColorSwatchPopover(selected: list.color) { color in
                    error = model.editRuleList(list.id) { $0.color = color }
                    showColorPopover = false
                }
            }

            VStack(alignment: .leading, spacing: 1) {
                if renamingListID == list.id {
                    TextField("List name", text: $renameDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: 220)
                        .focused($renameFocused)
                        .onAppear { renameFocused = true }
                        .onSubmit {
                            let trimmed = renameDraft.trimmingCharacters(
                                in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                error = model.editRuleList(list.id) { $0.name = trimmed }
                            }
                            if error == nil { renamingListID = nil }
                        }
                        .onExitCommand { renamingListID = nil }
                } else {
                    Text(list.name)
                        .font(.system(size: 15.5, weight: .bold))
                        .lineLimit(1)
                        .help("Double-click to rename")
                        .onTapGesture(count: 2) {
                            renameDraft = list.name
                            renamingListID = list.id
                        }
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let batch = model.batchProbe, batch.listID == list.id {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                    Text("\(batch.completed)/\(batch.total)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Button("Stop") {
                        model.stopBatchProbe()
                    }
                    .controlSize(.small)
                    .help("Stop testing sites in \(list.name)")
                }
            } else {
                let testAllDisabled = model.batchProbeDisabledReason(for: list)
                Button("Test all") {
                    model.runBatchProbe(for: list)
                }
                .controlSize(.small)
                .disabled(testAllDisabled != nil)
                .help(testAllDisabled ?? "Test all enabled sites in \(list.name)")
            }

            ListExitPicker(target: list.target) { model.changeListRoute(list.id, to: $0) }
                .frame(maxWidth: 200)

            Toggle(
                "Enable \(list.name)",
                isOn: Binding(
                    get: { list.isEnabled },
                    set: { value in error = model.editRuleList(list.id) { $0.isEnabled = value } }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .help(list.isEnabled ? "Pause list" : "Resume list")

            Menu {
                Button("Rename…") {
                    renameDraft = list.name
                    renamingListID = list.id
                }
                Toggle(
                    "Show in menu bar",
                    isOn: Binding(
                        get: { list.showInMenu },
                        set: { value in
                            error = model.editRuleList(list.id) { $0.showInMenu = value }
                        }
                    )
                )
                if let idx = priorityIndex {
                    Divider()
                    Button("Move priority up") {
                        guard idx > 0 else { return }
                        model.reorderRuleList(list.id, before: priorityLists[idx - 1].id)
                    }
                    .disabled(idx == 0)
                    Button("Move priority down") {
                        guard idx + 1 < priorityLists.count else { return }
                        if idx + 2 < priorityLists.count {
                            model.reorderRuleList(list.id, before: priorityLists[idx + 2].id)
                        } else {
                            model.update { try? $0.reorderList(list.id, to: $0.lists.count - 1) }
                        }
                    }
                    .disabled(idx + 1 >= priorityLists.count)
                }
                Divider()
                Button("Delete list…", role: .destructive) {
                    model.deleteRuleList(list.id)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13))
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("List options")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var statusBanner: some View {
        if !list.isEnabled {
            HStack(spacing: 8) {
                Text(
                    "Paused — rules in this list (including pins) are skipped; traffic falls through to lower lists."
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Resume") {
                    error = model.editRuleList(list.id) { $0.isEnabled = true }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.035))
            Divider()
        } else {
            ListExitWarningBanner(list: list)
        }
    }

    private var bulkActionBar: some View {
        let allPaused = selectedInList.allSatisfy { !$0.isEnabled }
        let selectedIDs = Set(selectedInList.map(\.id))
        let others = orderedLists.filter { $0.id != list.id }
        return HStack(spacing: 8) {
            Text("\(selectedInList.count) rules selected")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Spacer(minLength: 4)
            if !others.isEmpty {
                Menu("Move to list") {
                    ForEach(others) { other in
                        Button(other.name) {
                            model.moveRules(selectedIDs, to: other.id)
                            selectedRules.subtract(selectedIDs)
                        }
                    }
                }
                .controlSize(.small)
                .fixedSize()
            }
            Button(allPaused ? "Resume" : "Pause") {
                model.update { store in
                    for idx in store.rules.indices where selectedIDs.contains(store.rules[idx].id) {
                        store.rules[idx].isEnabled = allPaused
                    }
                }
                selectedRules.subtract(selectedIDs)
            }
            .controlSize(.small)
            Button("Delete", role: .destructive) {
                model.update { $0.rules.removeAll { selectedIDs.contains($0.id) } }
                selectedRules.subtract(selectedIDs)
            }
            .controlSize(.small)
            Button("Done") {
                selectedRules.removeAll()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(0.11))
    }

    private var quickAddBar: some View {
        let trimmed = addDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let inferred: RuleMatch? = trimmed.isEmpty ? nil : RulePattern.inferMatch(trimmed)
        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                TextField("Add site, *.wildcard, or 10.0.0.0/24", text: $addDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit(commitQuickAdd)
                    .onChange(of: addDraft) { _, value in
                        if let pattern = fakeIPReplacement(value, model: model) {
                            addDraft = pattern
                        }
                    }
                if let inferred {
                    Text(shortMatchBadge(inferred))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.accentColor.opacity(0.12))
                        )
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .textBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.primary.opacity(0.16), lineWidth: 1)
                    )
            )

            Button("Add", action: commitQuickAdd)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(trimmed.isEmpty)

            Button("App…", action: chooseApplication)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.025))
    }

    private func commitQuickAdd() {
        let trimmed = addDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let match = RulePattern.inferControlMatch(trimmed)
        let message = model.addRule(pattern: trimmed, match: match, listID: list.id)
        error = message
        if message == nil {
            addDraft = ""
        }
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        error = model.addRule(pattern: url.path, match: .app, listID: list.id)
        if error == nil { model.tickGuideCard(.appRule) }
    }

    private func moveDroppedRows(_ items: [String], before target: UUID?) -> Bool {
        guard let value = items.first, value.hasPrefix("rows:") else { return false }
        let ids = parseRowIDs(value)
        guard !ids.isEmpty else { return false }
        model.moveRules(ids, to: list.id, before: target)
        return true
    }
}

/// Isolated subview so exit warning checks that read live tunnel/group state do not invalidate the
/// rule editor.
private struct ListExitWarningBanner: View {
    @Environment(AppModel.self) private var model
    let list: RuleList

    var body: some View {
        let resolved = model.store.resolvedTarget(list.target)
        if let warning = model.listExitWarning(resolved) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    Text("Exit \(warning)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    ExitPickerButton(
                        selected: {
                            switch list.target {
                            case .exit(let exit): .exit(exit)
                            case .everythingElse: .everythingElse
                            }
                        }(),
                        includeEverythingElse: true,
                        onSelect: { choice in
                            switch choice {
                            case .exit(let exit): model.changeListRoute(list.id, to: .exit(exit))
                            case .everythingElse:
                                model.changeListRoute(list.id, to: .everythingElse)
                            case .useListRoute: break
                            }
                        }
                    ) {
                        HStack(spacing: 4) {
                            Text("Switch route…")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.1))
                Divider()
            }
        }
    }
}

// MARK: - Rules Table & Row

private enum SplitRuleColumns {
    static let checkbox: CGFloat = 18
    static let traitsWide: CGFloat = 132
    static let traitsCompact: CGFloat = 114
    static let trafficWide: CGFloat = 118
    static let trafficCompact: CGFloat = 74
    static let test: CGFloat = 46
    static let more: CGFloat = 24
    static let searchListCol: CGFloat = 158
}

private struct RuleTableHeader: View {
    let compactTraffic: Bool

    var body: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: SplitRuleColumns.checkbox, height: 1)
            Text("Site or app").frame(maxWidth: .infinity, alignment: .leading)
            Text("Match & scope")
                .frame(
                    width: compactTraffic
                        ? SplitRuleColumns.traitsCompact : SplitRuleColumns.traitsWide,
                    alignment: .leading
                )
            Text("Traffic")
                .frame(
                    width: compactTraffic
                        ? SplitRuleColumns.trafficCompact : SplitRuleColumns.trafficWide,
                    alignment: .trailing
                )
            Color.clear.frame(width: SplitRuleColumns.test, height: 1)
            Color.clear.frame(width: SplitRuleColumns.more, height: 1)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(height: 26)
        .background(Color.primary.opacity(0.025))
    }
}

/// Observe traffic only in this cell so the rest of the rule editor does not read the
/// once-per-second snapshot. Columns stay fixed as values change.
private struct RuleTrafficView: View {
    @Environment(AppModel.self) private var model
    let ruleID: UUID
    let isActive: Bool
    let compact: Bool

    private var counters: TrafficCounters? {
        guard model.globalState.isRunning, isActive else { return nil }
        return model.traffic?.counters(forRule: ruleID)
    }

    var body: some View {
        let sample = counters
        Group {
            if let sample {
                if sample.isIdle {
                    Text("0 B/s")
                        .foregroundStyle(.tertiary)
                } else {
                    HStack(spacing: 6) {
                        if sample.downBytesPerSecond > 0 || sample.upBytesPerSecond == 0 || !compact
                        {
                            HStack(spacing: 1) {
                                Text("↓").foregroundStyle(.tertiary)
                                Text(compactRate(sample.downBytesPerSecond))
                                    .fontWeight(.medium)
                                    .foregroundStyle(.primary)
                            }
                        }
                        if sample.upBytesPerSecond > 0
                            && (!compact || sample.downBytesPerSecond == 0)
                        {
                            HStack(spacing: 1) {
                                Text("↑").foregroundStyle(.tertiary)
                                Text(compactRate(sample.upBytesPerSecond))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else {
                Text("—")
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 11.5))
        .monospacedDigit()
        .lineLimit(1)
        .frame(
            width: compact ? SplitRuleColumns.trafficCompact : SplitRuleColumns.trafficWide,
            alignment: .trailing
        )
        .help(tooltip(for: sample))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Rule traffic: \(TrafficFormat.rateLabel(sample))")
    }

    private func tooltip(for sample: TrafficCounters?) -> String {
        guard let sample else {
            return
                "Traffic unavailable while off, paused, without a fresh sample, or with an older helper."
        }
        if sample.isIdle && sample.downTotal == 0 && sample.upTotal == 0 {
            return "Observed idle · 0 B/s"
        }
        return
            "Download \(TrafficFormat.rate(sample.downBytesPerSecond)) · Upload \(TrafficFormat.rate(sample.upBytesPerSecond))\n\(TrafficFormat.tooltip(sample))"
    }
}

private struct RuleRowView: View {
    @Environment(AppModel.self) private var model
    let rule: Rule
    let group: RuleList
    let issues: [RuleIssue]
    let isSelected: Bool
    let isFlashing: Bool
    let compactTraffic: Bool
    @Binding var editing: RuleEditState?
    @Binding var error: String?
    @Binding var selectedRules: Set<UUID>
    let select: () -> Void
    let onJump: (UUID, UUID) -> Void
    let onDropBefore: ([String]) -> Bool

    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var dropTargeted = false
    @State private var editingNote = false
    @State private var noteDraft = ""

    private var shadowedIssueTarget: UUID? {
        for issue in issues {
            if case .shadowed(let by) = issue { return by }
        }
        return nil
    }

    private var effectiveTarget: RuleTarget {
        rule.target ?? model.store.resolvedTarget(group.target)
    }

    private var probeKey: String {
        AppModel.ruleProbeKey(rule.id)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Toggle(
                "Enabled",
                isOn: Binding(
                    get: { rule.isEnabled },
                    set: { model.setRuleEnabled(id: rule.id, $0) }
                )
            )
            .toggleStyle(.checkbox)
            .labelsHidden()
            .frame(width: SplitRuleColumns.checkbox)

            patternColumn
                .frame(maxWidth: .infinity, alignment: .leading)

            traitsColumn
                .frame(
                    width: compactTraffic
                        ? SplitRuleColumns.traitsCompact : SplitRuleColumns.traitsWide,
                    alignment: .leading
                )

            RuleTrafficView(
                ruleID: rule.id,
                isActive: group.isEnabled && rule.isEnabled,
                compact: compactTraffic
            )

            if let host = rule.probeHost {
                RuleProbeButton(
                    host: host,
                    target: effectiveTarget,
                    probeKey: probeKey,
                    isRowHighlighted: hovered || isSelected
                )
                .frame(width: SplitRuleColumns.test, alignment: .trailing)
            } else {
                Color.clear.frame(width: SplitRuleColumns.test, height: 1)
            }

            Menu {
                rowMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: SplitRuleColumns.more, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: SplitRuleColumns.more)
            .opacity(hovered || isSelected ? 1 : 0)
            .help("Actions for \(rule.pattern)")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 5)
        .frame(minHeight: 36)
        .opacity(rule.isEnabled && group.isEnabled ? 1 : 0.48)
        .background(rowBackground)
        .overlay(alignment: .top) {
            if dropTargeted {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
                    .padding(.horizontal, 12)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if !rule.isApp { startEditing() } }
        .onTapGesture { select() }
        .onHover { hovered = $0 }
        .draggable(dragPayload)
        .dropDestination(for: String.self) { items, _ in
            onDropBefore(items)
        } isTargeted: {
            dropTargeted = $0
        }
        .popover(isPresented: $editingNote, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(
                    "Note for \(rule.isApp ? AppBundleInfo.info(for: rule.pattern).name : rule.pattern)"
                )
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
                TextField("Why is this rule here?", text: $noteDraft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                HStack {
                    Spacer()
                    Button("Cancel") { editingNote = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Save") {
                        model.setRuleNote(id: rule.id, note: noteDraft)
                        editingNote = false
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
            .frame(width: 300)
        }
        .contextMenu { rowMenuItems }
    }

    @ViewBuilder
    private var rowBackground: some View {
        if isFlashing {
            Color.orange.opacity(0.16)
        } else if isSelected {
            Color.accentColor.opacity(0.13)
        } else if hovered {
            Color.primary.opacity(0.04)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var patternColumn: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let binding = Binding($editing) {
                TextField("example.com or 10.0.0.0/24", text: binding.text)
                    .font(.system(size: 12, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand {
                        editing = nil
                        error = nil
                    }
                    .onAppear { focused = true }
                    .onChange(of: binding.wrappedValue.text) { _, text in
                        if let pattern = fakeIPReplacement(text, model: model) {
                            binding.wrappedValue.text = pattern
                            return
                        }
                        binding.wrappedValue.match = inferredMatch(
                            text, current: binding.wrappedValue.match)
                    }
            } else {
                HStack(spacing: 6) {
                    if rule.isApp {
                        AppRuleLabel(path: rule.pattern)
                            .layoutPriority(1)
                    } else {
                        Text(rule.pattern)
                            .font(.system(size: 12.5, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(rule.pattern)
                            .layoutPriority(1)
                    }

                    if let target = rule.target {
                        ExitPickerButton(
                            selected: .exit(target),
                            useListRouteName: model.listTargetName(group.target),
                            onSelect: { choice in
                                switch choice {
                                case .useListRoute: model.pinRule(rule.id, to: nil)
                                case .exit(let exit): model.pinRule(rule.id, to: exit)
                                case .everythingElse: break
                                }
                            }
                        ) {
                            HStack(spacing: 3) {
                                Image(systemName: "pin")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text(target.isDirect ? "Direct" : model.targetName(target))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color.primary.opacity(0.22), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help("Pinned exit — stays even if list route changes")
                    }

                    inlineWarningTags
                }
            }

            if let by = shadowedIssueTarget {
                shadowedDiagnosticLine(by: by)
            }

            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                if case .tunnelDisabled = issue {
                    Text("Inert — \(model.targetName(model.store.target(for: rule))) is off")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if case .missingSecret = issue {
                    Text("Not used — exit needs its secret")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if let note = rule.note, !note.isEmpty {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(note)
            }

            if let probeHost = rule.probeHost, let probeState = model.probeState(for: probeKey) {
                HostProbeStatusLine(
                    state: probeState,
                    retryDisabledReason: model.probeDisabledReason(for: effectiveTarget),
                    onRetry: {
                        model.runHostProbe(key: probeKey, host: probeHost, target: effectiveTarget)
                    },
                    onDismiss: { model.clearProbe(for: probeKey) }
                )
            }
        }
    }

    @ViewBuilder
    private var inlineWarningTags: some View {
        if rule.isApp, !AppBundleInfo.info(for: rule.pattern).exists {
            CompactTag(text: "app not found", tint: .orange)
                .help("\(rule.pattern) is missing; the rule matches again once it is back")
        }
        ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
            switch issue {
            case .coversLocalNetwork(let interface, let network):
                CompactTag(text: "LAN overlap", tint: .orange)
                    .help(
                        "Covers your LAN (\(interface), \(network)); devices in it go through the tunnel while Wayfork is on"
                    )
            case .coversTunnelServer(let name):
                CompactTag(text: "tunnel server", tint: .red)
                    .help("This covers \(name)'s own server — its traffic would loop")
            case .duplicate:
                CompactTag(text: "duplicate", tint: .orange)
                    .help("Same pattern and match as an earlier rule of this list")
            case .tunnelMissing:
                CompactTag(text: "no tunnel", tint: .red)
            case .shadowed, .tunnelDisabled, .missingSecret:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func shadowedDiagnosticLine(by: UUID) -> some View {
        let earlier = model.store.rules.first { $0.id == by }
        let listName =
            earlier?.listID.flatMap { model.store.list(id: $0)?.name } ?? "an earlier list"
        HStack(spacing: 6) {
            Text("Shadowed by \(listName)")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .lineLimit(1)
            if let earlier, let listID = earlier.listID {
                Button("Show →") {
                    onJump(listID, earlier.id)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
            }
        }
    }

    @ViewBuilder
    private var traitsColumn: some View {
        if rule.isApp {
            QuietNetworkMenu(selection: networkBinding)
        } else if rule.isIP {
            HStack(spacing: 4) {
                CompactTag(text: "IP", tint: nil)
                QuietNetworkMenu(selection: networkBinding)
            }
        } else {
            QuietMatchMenu(
                selection: Binding(
                    get: { rule.match },
                    set: { error = model.updateRule(id: rule.id, pattern: rule.pattern, match: $0) }
                )
            )
        }
    }

    private var networkBinding: Binding<RuleNetwork?> {
        Binding(
            get: { rule.network },
            set: { error = model.setNetwork(id: rule.id, $0) }
        )
    }

    @ViewBuilder
    private var rowMenuItems: some View {
        if let host = rule.probeHost {
            Button("Test \(host)") {
                model.runHostProbe(key: probeKey, host: host, target: effectiveTarget)
            }
            .disabled(model.probeDisabledReason(for: effectiveTarget) != nil)
            Divider()
        }
        if rule.isApp {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rule.pattern)])
            }
            .disabled(!AppBundleInfo.info(for: rule.pattern).exists)
        } else {
            Button("Edit pattern") { startEditing() }
        }
        Button((rule.note ?? "").isEmpty ? "Add note…" : "Edit note…") {
            noteDraft = rule.note ?? ""
            editingNote = true
        }
        Divider()
        Menu("Pin exit for this rule") {
            Button {
                model.pinRule(rule.id, to: nil)
            } label: {
                let prefix = rule.target == nil ? "✓ " : ""
                Text("\(prefix)Use list route (\(model.listTargetName(group.target)))")
            }
            Divider()
            ConcreteExitChoices(selected: rule.target) { model.pinRule(rule.id, to: $0) }
        }
        if rule.target != nil {
            Button("Use list route") { model.pinRule(rule.id, to: nil) }
        }
        let others = model.store.lists.filter { $0.id != group.id }
        if !others.isEmpty {
            Menu("Move to list") {
                ForEach(others) { other in
                    Button(other.name) {
                        let ids = selectedRules.contains(rule.id) ? selectedRules : [rule.id]
                        model.moveRules(ids, to: other.id)
                        selectedRules.subtract(ids)
                    }
                }
            }
        }
        Divider()
        Button("Delete rule", role: .destructive) {
            let ids = selectedRules.contains(rule.id) ? selectedRules : [rule.id]
            model.update { $0.rules.removeAll { ids.contains($0.id) } }
            selectedRules.subtract(ids)
        }
    }

    private var dragPayload: String {
        let ids = selectedRules.contains(rule.id) ? selectedRules : [rule.id]
        return "rows:" + ids.map(\.uuidString).sorted().joined(separator: ",")
    }

    private func startEditing() {
        error = nil
        editing = RuleEditState(
            ruleID: rule.id, listID: group.id, text: rule.pattern, match: rule.match)
    }

    private func commit() {
        guard let editing else { return }
        if let message = model.updateRule(id: rule.id, pattern: editing.text, match: editing.match)
        {
            error = message
        } else {
            error = nil
            self.editing = nil
        }
    }
}

private struct QuietMatchMenu: View {
    @Binding var selection: RuleMatch
    @State private var hovered = false

    var body: some View {
        Menu {
            ForEach(RuleMatch.typedCases, id: \.self) { kind in
                Button {
                    selection = kind
                } label: {
                    Text((selection == kind ? "✓ " : "") + shortMatchLabel(kind))
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(shortMatchLabel(selection))
                    .font(.system(size: 11.5, weight: selection == .suffix ? .regular : .medium))
                    .foregroundStyle(selection == .suffix ? .secondary : .primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(hovered ? Color.primary.opacity(0.06) : Color.clear)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
    }
}

private struct QuietNetworkMenu: View {
    @Binding var selection: RuleNetwork?
    @State private var hovered = false

    var body: some View {
        Menu {
            Button {
                selection = nil
            } label: {
                Text((selection == nil ? "✓ " : "") + "TCP + UDP")
            }
            Button {
                selection = .tcp
            } label: {
                Text((selection == .tcp ? "✓ " : "") + "TCP only")
            }
            Button {
                selection = .udp
            } label: {
                Text((selection == .udp ? "✓ " : "") + "UDP only")
            }
        } label: {
            HStack(spacing: 3) {
                Text(networkLabel(selection))
                    .font(.system(size: 11.5, weight: selection == nil ? .regular : .medium))
                    .foregroundStyle(selection == nil ? .secondary : .primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(hovered ? Color.primary.opacity(0.06) : Color.clear)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("UDP carries calls, voice and games; TCP carries everything else.")
        .onHover { hovered = $0 }
    }

    private func networkLabel(_ network: RuleNetwork?) -> String {
        switch network {
        case nil: "TCP + UDP"
        case .tcp: "TCP only"
        case .udp: "UDP only"
        }
    }
}

private struct CompactTag: View {
    let text: String
    let tint: Color?

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill((tint ?? Color.primary).opacity(tint == nil ? 0.06 : 0.14))
            )
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - On-Demand Host Probe

private struct RuleProbeButton: View {
    @Environment(AppModel.self) private var model
    let host: String
    let target: RuleTarget
    let probeKey: String
    let isRowHighlighted: Bool

    @State private var buttonHovered = false

    private var probeState: HostProbeState? {
        model.probeState(for: probeKey)
    }

    private var exitName: String {
        target.isDirect ? "Direct" : model.targetName(target)
    }

    var body: some View {
        let disabledReason = model.probeDisabledReason(for: target)
        if probeState?.isRunning == true {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
                .frame(height: 20)
                .help("Testing \(host) via \(exitName)…")
        } else {
            Button {
                model.runHostProbe(key: probeKey, host: host, target: target)
            } label: {
                Text("Test")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        disabledReason != nil
                            ? AnyShapeStyle(.tertiary)
                            : buttonHovered
                                ? AnyShapeStyle(Color.accentColor)
                                : isRowHighlighted
                                    ? AnyShapeStyle(.primary)
                                    : AnyShapeStyle(.secondary)
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(
                                buttonHovered && disabledReason == nil
                                    ? Color.accentColor.opacity(0.12)
                                    : Color.primary.opacity(isRowHighlighted ? 0.06 : 0.03)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(
                                        buttonHovered && disabledReason == nil
                                            ? Color.accentColor.opacity(0.35)
                                            : Color.primary.opacity(isRowHighlighted ? 0.16 : 0.09),
                                        lineWidth: 0.75
                                    )
                            )
                    )
            }
            .buttonStyle(.plain)
            .disabled(disabledReason != nil)
            .onHover { buttonHovered = $0 }
            .help(disabledReason ?? "Test \(host) via \(exitName)")
        }
    }
}

private struct HostProbeStatusLine: View {
    let state: HostProbeState
    let retryDisabledReason: String?
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            switch state {
            case .running(let host, let exitName):
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.65)
                Text("Testing \(host) via \(exitName)…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            case .reachable(_, let exitName, let memberName, let ms):
                let via = memberName.map { "\(exitName) (\($0))" } ?? exitName
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.green)
                Text("Reachable · \(ms) ms via \(via)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                dismissButton
            case .failed(_, _, let reason):
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                Text("Failed · \(reason)")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .help(reason)
                if retryDisabledReason == nil {
                    Button("Retry", action: onRetry)
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                dismissButton
            }
        }
    }

    private var dismissButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
        .help("Dismiss test result")
    }
}

// MARK: - Search & Route Trace View

private struct RulesSearchDetailView: View {
    @Environment(AppModel.self) private var model
    let query: String
    @Binding var selectedRules: Set<UUID>
    @Binding var error: String?
    let onClear: () -> Void
    let onJump: (UUID, UUID) -> Void

    private var routedExitIDs: Set<UUID> {
        RuleValidator.availableExitIDs(model.store, missingSecrets: model.missingSecrets)
    }

    private var trace: RuleTraceResult? {
        RuleTrace.evaluate(query, in: model.store, routedExitIDs: routedExitIDs)
    }

    private var hits: [(list: RuleList, rule: Rule)] {
        let needle = query.lowercased()
        let direct = model.store.lists.filter { $0.target == .exit(.direct) }
        let regular = model.store.lists.filter { $0.target != .exit(.direct) }
        var out: [(RuleList, Rule)] = []
        for list in direct + regular {
            for rule in model.store.rules(in: list.id) {
                let matches =
                    rule.pattern.lowercased().contains(needle)
                    || (rule.note ?? "").lowercased().contains(needle)
                    || (rule.isApp
                        && AppBundleInfo.info(for: rule.pattern).name.lowercased().contains(needle))
                    || list.name.lowercased().contains(needle)
                if matches { out.append((list, rule)) }
            }
        }
        return out
    }

    var body: some View {
        GeometryReader { geo in
            let compactTraffic = geo.size.width < 510
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Search & Route Trace")
                            .font(.system(size: 15.5, weight: .bold))
                        Text(
                            "\(StatusText.count(hits.count, "matching rule")) for “\(query)”"
                        )
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Done", action: onClear)
                        .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                Divider()

                if let trace {
                    RouteTraceVerdictCard(trace: trace, onJump: onJump)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                }

                HStack(spacing: 8) {
                    Color.clear.frame(width: SplitRuleColumns.checkbox, height: 1)
                    Text("Site or app").frame(maxWidth: .infinity, alignment: .leading)
                    Text("List → Exit")
                        .frame(width: SplitRuleColumns.searchListCol, alignment: .leading)
                    Text("Traffic")
                        .frame(
                            width: compactTraffic
                                ? SplitRuleColumns.trafficCompact : SplitRuleColumns.trafficWide,
                            alignment: .trailing
                        )
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 16)
                .padding(.trailing, 14)
                .frame(height: 26)
                .background(Color.primary.opacity(0.025))

                Divider()

                if hits.isEmpty {
                    RulesEmptyStateView(
                        title: "No rules match “\(query)”",
                        message: trace != nil
                            ? "You can still see above where \(trace!.query) would route right now, or clear search to add it to a list."
                            : "Try a different site, app, or list name, or type a full domain or IPv4 address to trace its route.",
                        actionTitle: nil,
                        action: nil
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(hits, id: \.rule.id) { item in
                                SearchRuleHitRow(
                                    list: item.list,
                                    rule: item.rule,
                                    issues: model.ruleIssues[item.rule.id] ?? [],
                                    compactTraffic: compactTraffic,
                                    onJump: onJump
                                )
                                Divider().opacity(0.65)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct RouteTraceVerdictCard: View {
    @Environment(AppModel.self) private var model
    let trace: RuleTraceResult
    let onJump: (UUID, UUID) -> Void

    private var exitName: String {
        trace.target.isDirect ? "Direct" : model.targetName(trace.target)
    }

    private var winningList: RuleList? {
        trace.winner.flatMap { model.store.list(id: $0.listID) }
    }

    private var probeKey: String {
        AppModel.traceProbeKey(host: trace.query, target: trace.target)
    }

    var body: some View {
        let isDirect = trace.target.isDirect
        let tint: Color = isDirect ? .green : .accentColor
        let probeState = trace.kind == .domain ? model.probeState(for: probeKey) : nil
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                ExitStatusDot(
                    target: trace.target,
                    isRunning: model.globalState.isRunning,
                    isError: model.listExitWarning(trace.target) != nil
                )
                Text(trace.query)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                Text("→")
                    .foregroundStyle(.secondary)
                Text(exitName)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                CompactTag(text: winningList?.name ?? "Fallback", tint: nil)
                Spacer(minLength: 4)
                if trace.kind == .domain {
                    RuleProbeButton(
                        host: trace.query,
                        target: trace.target,
                        probeKey: probeKey,
                        isRowHighlighted: true
                    )
                }
                if let winner = trace.winner {
                    Button("Show →") {
                        onJump(winner.listID, winner.rule.id)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }
            }

            Text(detailSentence)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.leading, 14)

            if let caveat = caveatSentence {
                Text(caveat)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .padding(.leading, 14)
            }

            if let probeState {
                HostProbeStatusLine(
                    state: probeState,
                    retryDisabledReason: model.probeDisabledReason(for: trace.target),
                    onRetry: {
                        model.runHostProbe(
                            key: probeKey, host: trace.query, target: trace.target)
                    },
                    onDismiss: { model.clearProbe(for: probeKey) }
                )
                .padding(.leading, 14)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(tint.opacity(0.11))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(tint.opacity(0.25), lineWidth: 1)
                )
        )
    }

    private var detailSentence: String {
        guard let winner = trace.winner else {
            return "No active rule matched — falls through to Everything else (\(exitName))."
        }
        let scope =
            winner.rule.network.map { " · \($0.rawValue.uppercased()) only" } ?? ""
        var text =
            "Matched \(winner.rule.pattern) (\(shortMatchBadge(winner.rule.match))\(scope))."
        if let firstLater = trace.laterMatches.first {
            let laterList = model.store.list(id: firstLater.listID)?.name ?? "another list"
            if trace.hasTransportNarrowing {
                text += " Other transport continues to \(laterList)."
            } else if trace.laterMatches.count == 1 {
                text += " Later match in \(laterList) is shadowed."
            } else {
                text +=
                    " Later matches in \(laterList) (+\(trace.laterMatches.count - 1) more) are shadowed."
            }
        }
        return text
    }

    private var caveatSentence: String? {
        if trace.hasRelevantAppRules && trace.hasTransportNarrowing {
            return
                "Static trace ignores process and transport — earlier app rules or the other transport protocol may route some connections differently."
        }
        if trace.hasRelevantAppRules {
            return
                "Active app rules earlier in priority may route connections from those apps differently."
        }
        if trace.hasTransportNarrowing, let net = trace.winner?.rule.network {
            let other = net == .tcp ? "UDP" : "TCP"
            return "Only \(net.rawValue.uppercased()) matches this rule; \(other) falls through."
        }
        return nil
    }
}

private struct SearchRuleHitRow: View {
    @Environment(AppModel.self) private var model
    let list: RuleList
    let rule: Rule
    let issues: [RuleIssue]
    let compactTraffic: Bool
    let onJump: (UUID, UUID) -> Void

    @State private var hovered = false

    private var shadowedBy: UUID? {
        for issue in issues {
            if case .shadowed(let by) = issue { return by }
        }
        return nil
    }

    private var effectiveExitName: String {
        let target = rule.target ?? model.store.resolvedTarget(list.target)
        return target.isDirect ? "Direct" : model.targetName(target)
    }

    var body: some View {
        HStack(spacing: 8) {
            Toggle(
                "Enabled",
                isOn: Binding(
                    get: { rule.isEnabled },
                    set: { model.setRuleEnabled(id: rule.id, $0) }
                )
            )
            .toggleStyle(.checkbox)
            .labelsHidden()
            .frame(width: SplitRuleColumns.checkbox)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if rule.isApp {
                        AppRuleLabel(path: rule.pattern)
                    } else {
                        Text(rule.pattern)
                            .font(.system(size: 12.5, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(rule.pattern)
                    }
                    if let by = shadowedBy,
                        let earlier = model.store.rules.first(where: { $0.id == by }),
                        let listID = earlier.listID
                    {
                        Button {
                            onJump(listID, earlier.id)
                        } label: {
                            CompactTag(text: "shadowed", tint: .orange)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let note = rule.note, !note.isEmpty {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                onJump(list.id, rule.id)
            } label: {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(ListIcon.color(for: list))
                        .frame(width: 8, height: 8)
                    Text("\(list.name) → \(effectiveExitName)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .frame(width: SplitRuleColumns.searchListCol, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hovered ? Color.primary.opacity(0.06) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .help("Open \(list.name)")

            RuleTrafficView(
                ruleID: rule.id,
                isActive: list.isEnabled && rule.isEnabled,
                compact: compactTraffic
            )
        }
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .padding(.vertical, 5)
        .frame(minHeight: 36)
        .opacity(rule.isEnabled && list.isEnabled ? 1 : 0.48)
        .background(hovered ? Color.primary.opacity(0.04) : Color.clear)
        .onHover { hovered = $0 }
    }
}

// MARK: - Recent Sites Detail View

private struct RecentSitesDetailView: View {
    @Environment(AppModel.self) private var model
    let orderedLists: [RuleList]
    @Binding var error: String?
    let onNewListForHost: (String) -> Void

    private var preferredList: RuleList? {
        if let id = model.preferredRuleListID, let found = model.store.list(id: id) {
            return found
        }
        return orderedLists.first
    }

    var body: some View {
        let rows = model.recentHosts
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Recent sites")
                        .font(.system(size: 15.5, weight: .bold))
                    Text(
                        model.globalState.isRunning
                            ? "Unmatched domains seen in the last 5 minutes"
                            : "Turn Wayfork on to see recent connections"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            Divider()

            if !model.globalState.isRunning {
                RulesEmptyStateView(
                    title: "Wayfork is off",
                    message:
                        "Turn Wayfork on to capture unmatched sites and add them to lists in one click.",
                    actionTitle: nil,
                    action: nil
                )
            } else if rows.isEmpty {
                RulesEmptyStateView(
                    title: "Nothing new in the last 5 minutes",
                    message:
                        "Unmatched sites you visit appear here so you can route them without typing domains by hand.",
                    actionTitle: nil,
                    action: nil
                )
            } else {
                HStack(spacing: 8) {
                    Text("Domain").frame(maxWidth: .infinity, alignment: .leading)
                    Text("App").frame(width: 92, alignment: .leading)
                    Text("Seen").frame(width: 68, alignment: .leading)
                    Text("Add to list").frame(width: 170, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .frame(height: 26)
                .background(Color.primary.opacity(0.025))

                Divider()

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            RecentSplitRow(
                                row: row,
                                preferredList: preferredList,
                                orderedLists: orderedLists,
                                error: $error,
                                onNewList: { onNewListForHost(row.host) }
                            )
                            Divider().opacity(0.65)
                        }
                    }
                }
            }
        }
    }
}

private struct RecentSplitRow: View {
    @Environment(AppModel.self) private var model
    let row: RecentHost
    let preferredList: RuleList?
    let orderedLists: [RuleList]
    @Binding var error: String?
    let onNewList: () -> Void
    @State private var hovered = false

    var body: some View {
        let process = AppModel.recentProcess(row.processPath)
        HStack(spacing: 8) {
            Text(row.host)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.host)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 5) {
                if !process.name.isEmpty {
                    Image(nsImage: process.icon)
                        .resizable()
                        .frame(width: 14, height: 14)
                }
                Text(process.name.isEmpty ? "—" : process.name)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 92, alignment: .leading)

            Text(relativeTime(from: row.lastSeen))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(width: 68, alignment: .leading)

            HStack(spacing: 2) {
                Spacer(minLength: 0)
                if let target = preferredList {
                    HStack(spacing: 0) {
                        Button {
                            add(to: target)
                        } label: {
                            Text("+ \(target.name)")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Menu {
                            Text("Add \(model.recentRulePattern(row.host)) to list…")
                            ForEach(orderedLists) { list in
                                Button("\(list.name) · \(model.listTargetName(list.target))") {
                                    add(to: list)
                                }
                            }
                            Divider()
                            Button("New list…", action: onNewList)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 18, height: 22)
                        }
                        .menuStyle(.borderedButton)
                        .menuIndicator(.hidden)
                        .controlSize(.small)
                        .fixedSize()
                    }
                } else {
                    Button("+ New list", action: onNewList)
                        .controlSize(.small)
                }

                Button {
                    model.hideRecent(row.host)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .opacity(hovered ? 1 : 0)
                .help("Hide until the next Turn On")
            }
            .frame(width: 170, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 36)
        .background(hovered ? Color.primary.opacity(0.04) : Color.clear)
        .onHover { hovered = $0 }
    }

    private func add(to list: RuleList) {
        let message = model.quickAdd(input: model.recentRulePattern(row.host), listID: list.id)
        error = message
        if message == nil {
            model.hideRecent(row.host)
            model.tickGuideCard(.popoverRule)
        }
    }

    private func relativeTime(from date: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s ago" }
        return "\(seconds / 60)m ago"
    }
}

private struct RulesEmptyStateView: View {
    let title: String
    let message: String
    let actionTitle: String?
    let action: (() -> Void)?

    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 4)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ListColorSwatchPopover: View {
    let selected: Int?
    let onSelect: (Int?) -> Void

    private let names = ["Orange", "Blue", "Green", "Purple", "Pink", "Teal", "Red", "Gray"]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("List color")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(26), spacing: 6), count: 4),
                spacing: 6
            ) {
                ForEach(0..<8, id: \.self) { index in
                    Button {
                        onSelect(index)
                    } label: {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(ListIcon.colors[index])
                            .frame(width: 26, height: 26)
                            .overlay {
                                if selected == index {
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Color.primary, lineWidth: 2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help(names[index])
                }
            }
            Divider()
            Button {
                onSelect(nil)
            } label: {
                HStack {
                    Text(selected == nil ? "✓ Automatic" : "Automatic")
                        .font(.system(size: 12))
                    Spacer()
                }
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .frame(width: 146)
    }
}

// MARK: - Formatting & Parsing Helpers

private func compactRate(_ bytesPerSecond: Double) -> String {
    let clamped = bytesPerSecond.isFinite ? max(0, bytesPerSecond) : 0
    var value = clamped
    let units = ["B", "K", "M", "G", "T", "P"]
    var unit = 0
    while value >= 999.5, unit < units.count - 1 {
        value /= 1000
        unit += 1
    }
    if unit == 0 { return "\(UInt64(value.rounded()))B" }
    let text = value < 9.95 ? String(format: "%.1f", value) : String(format: "%.0f", value)
    return "\(text)\(units[unit])"
}

private func shortMatchBadge(_ match: RuleMatch) -> String {
    switch match {
    case .suffix: "subdomains"
    case .exact: "exact"
    case .wildcard: "wildcard"
    case .ip: "IP range"
    case .app: "app"
    }
}

private func shortMatchLabel(_ match: RuleMatch) -> String {
    switch match {
    case .suffix: "subdomains"
    case .exact: "exact only"
    case .wildcard: "wildcard"
    case .ip: "IP range"
    case .app: "app"
    }
}

private func parseRowIDs(_ payload: String) -> Set<UUID> {
    guard payload.hasPrefix("rows:") else { return [] }
    return Set(
        payload.dropFirst(5).split(separator: ",").compactMap { UUID(uuidString: String($0)) }
    )
}

@MainActor
private func exitLatency(_ target: RuleTarget, model: AppModel) -> Int? {
    switch target {
    case .direct:
        return nil
    case .tunnel(let id):
        return model.store.tunnel(id: id).flatMap { model.latency(for: $0)?.milliseconds }
    case .group(let id):
        return model.store.group(id: id).flatMap { model.latency(for: $0)?.milliseconds }
    }
}

/// A fake IP pasted into a pattern field turns into the wildcard rule of the name behind it
/// (`FakeIP`); nil when the text is anything else or the name is unknown.
@MainActor
private func fakeIPReplacement(_ text: String, model: AppModel) -> String? {
    if case .pattern(let pattern, _)? = FakeIP.translate(text, index: model.fakeIPs) {
        return pattern
    }
    return nil
}

/// Match to use after typing (F11): `*` → wildcard, an address or subnet → IP, and back to
/// suffix when an IP is edited into a name; Exact and Wildcard are otherwise left alone.
private func inferredMatch(_ text: String, current: RuleMatch) -> RuleMatch {
    switch RulePattern.inferMatch(text) {
    case .wildcard: .wildcard
    case .ip: .ip
    default: current == .ip ? .suffix : current
    }
}

// MARK: - Shared Components (PopoverView & NewRuleListSheet)

// Shared with the popover: choosing an exit always goes through the same model edit.
struct ListExitMenu: View {
    @Environment(AppModel.self) private var model
    let target: RuleListTarget
    let select: (RuleListTarget) -> Void

    var body: some View {
        Menu {
            ConcreteExitChoices(
                selected: {
                    if case .exit(let exit) = target { return exit }
                    return nil
                }()
            ) { select(.exit($0)) }
            Divider()
            Button {
                select(.everythingElse)
            } label: {
                Label(
                    "Same as Everything else",
                    systemImage: target == .everythingElse ? "checkmark" : "arrow.turn.down.right")
            }
            Text("Now: \(model.targetName(model.store.resolvedTarget(.everythingElse)))")
        } label: {
            HStack(spacing: 4) {
                if case .everythingElse = target {
                    Text("Everything else")
                } else {
                    Text(model.listTargetName(target)).lineLimit(1)
                }
                if case .exit(.group(let id)) = target,
                    let group = model.store.group(id: id),
                    let member = model.activeMember(of: group)
                {
                    Text(member.name).foregroundStyle(.secondary).font(.system(size: 10)).lineLimit(
                        1)
                }
                if target == .everythingElse {
                    Text(model.targetName(model.store.resolvedTarget(target)))
                        .foregroundStyle(.secondary).font(.system(size: 10)).lineLimit(1)
                }
            }
        }
        .controlSize(.small).fixedSize(horizontal: false, vertical: true)
        .help("Route via · \(model.listTargetName(target))")
    }
}

struct ConcreteExitChoices: View {
    @Environment(AppModel.self) private var model
    let selected: RuleTarget?
    let select: (RuleTarget) -> Void

    var body: some View {
        if !model.store.groups.isEmpty {
            Text("Groups")
            ForEach(model.store.groups) { group in
                Button {
                    select(.group(group.id))
                } label: {
                    HStack {
                        Text(exitTitle(group.name, target: .group(group.id)))
                            .foregroundStyle(
                                model.listExitWarning(.group(group.id)) == nil
                                    ? Color.primary : Color.secondary)
                        if let member = model.activeMember(of: group) { Text(member.name) }
                        LatencyLabel(sample: model.latency(for: group))
                    }
                }
            }
            Divider()
        }
        Text("Tunnels")
        ForEach(model.store.tunnels) { tunnel in tunnelButton(tunnel) }
        Divider()
        Button {
            select(.direct)
        } label: {
            Label("Direct", systemImage: selected == .direct ? "checkmark" : "network")
        }
    }

    private func tunnelButton(_ tunnel: Tunnel) -> some View {
        Button {
            select(.tunnel(tunnel.id))
        } label: {
            HStack {
                Text(exitTitle(tunnel.name, target: .tunnel(tunnel.id)))
                    .foregroundStyle(
                        model.listExitWarning(.tunnel(tunnel.id)) == nil
                            ? Color.primary : Color.secondary)
                LatencyLabel(sample: model.latency(for: tunnel))
            }
        }
    }

    private func exitTitle(_ name: String, target: RuleTarget) -> String {
        (selected == target ? "✓ " : "") + name
            + (model.listExitWarning(target).map { " — \($0)" } ?? "")
    }
}

struct ListRouteUndoView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let undo = model.listRouteUndo {
            HStack(spacing: 12) {
                Text(undo.message).font(.system(size: 11.5)).lineLimit(1)
                Spacer(minLength: 8)
                Button("Undo") { model.undoListRoute() }.buttonStyle(.link)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(GroupBackground())
        }
    }
}

struct ListIcon: View {
    let list: RuleList
    var size: CGFloat = 20
    var cornerRadius: CGFloat = 4
    static let colors: [Color] = [.orange, .blue, .green, .purple, .pink, .teal, .red, .gray]

    static func color(for list: RuleList) -> Color {
        let index = list.color ?? Int(list.name.utf8.reduce(0) { ($0 + Int($1)) % 8 })
        return Self.colors[max(0, min(7, index))]
    }

    var body: some View {
        Text(String(list.name.prefix(1)).uppercased())
            .font(.system(size: size * 0.52, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Self.color(for: list), in: RoundedRectangle(cornerRadius: cornerRadius))
    }
}

struct ListColorChoices: View {
    let select: (Int?) -> Void
    private let names = ["Orange", "Blue", "Green", "Purple", "Pink", "Teal", "Red", "Gray"]
    var body: some View {
        Button("Automatic color") { select(nil) }
        ForEach(0..<8) { index in Button(names[index]) { select(index) } }
    }
}

struct NewRuleListSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var onCreated: ((UUID) -> Void)? = nil
    @State private var name = ""
    @State private var color: Int?
    @State private var target: RuleListTarget = .everythingElse
    @State private var input = ""
    @State private var rows: [Rule] = []
    @State private var recentSelection: Set<String> = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New list").font(.system(size: 17, weight: .semibold))
            HStack(spacing: 10) {
                Text("Name").frame(width: 80, alignment: .trailing)
                Menu {
                    ListColorChoices { color = $0 }
                } label: {
                    ListIcon(
                        list: RuleList(
                            name: name.isEmpty ? "L" : name, color: color, target: target))
                }.menuStyle(.borderlessButton).frame(width: 24)
                TextField("e.g. Notion", text: $name).textFieldStyle(.roundedBorder)
            }
            HStack(spacing: 10) {
                Text("Route via").frame(width: 80, alignment: .trailing)
                ListExitPicker(target: target) { target = $0 }
                Spacer()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Sites and apps").fontWeight(.medium)
                    FlowLayoutChips(
                        tokens: rows.map(\.pattern),
                        remove: { token in
                            rows.removeAll { $0.pattern == token }
                        },
                        hint: { token in
                            rows.first { $0.pattern == token }.map {
                                StatusText.matchWord($0.match)
                            } ?? ""
                        })
                    HStack {
                        TextField("Type a site, IP address, or drop an app", text: $input)
                            .textFieldStyle(.roundedBorder).onSubmit { _ = addInput() }
                            .onChange(of: input) {
                                if input.hasSuffix(",") {
                                    input.removeLast()
                                    _ = addInput()
                                }
                            }
                        Button("Choose App…", action: chooseApps).controlSize(.small)
                    }
                    .dropDestination(for: URL.self) { urls, _ in
                        let apps = urls.filter { $0.isFileURL && $0.pathExtension == "app" }
                        for app in apps { _ = addToken(app.path, match: .app) }
                        return !apps.isEmpty
                    }
                    Text("Return or comma adds a token. Domains include their subdomains.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Divider()
                    Text("From Recent — last 5 min").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if model.recentHosts.isEmpty {
                        Text("No recent sites").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    ForEach(model.recentHosts) { row in
                        Toggle(
                            isOn: Binding(
                                get: { recentSelection.contains(row.host) },
                                set: { selected in
                                    if selected {
                                        recentSelection.insert(row.host)
                                    } else {
                                        recentSelection.remove(row.host)
                                    }
                                })
                        ) {
                            HStack {
                                Text(row.host).lineLimit(1)
                                Spacer()
                                Text(AppModel.recentProcess(row.processPath).name).font(
                                    .system(size: 11)
                                ).foregroundStyle(.secondary)
                            }
                        }.toggleStyle(.checkbox)
                    }
                }.padding(2)
            }.frame(maxHeight: 280)
            if let error { Text(error).font(.system(size: 11)).foregroundStyle(.red) }
            HStack {
                Text(
                    target == .exit(.direct)
                        ? "Added to Direct first" : "Added to top of Priority lists"
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create", action: create).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 500)
            .onAppear {
                if !model.pendingListInput.isEmpty {
                    input = model.pendingListInput
                    model.pendingListInput = ""
                }
            }
    }

    private func addInput() -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return true }
        if addToken(text, match: RulePattern.inferControlMatch(text)) {
            input = ""
            return true
        }
        return false
    }

    private func addToken(_ text: String, match: RuleMatch) -> Bool {
        var text = text
        var match = match
        var inferred: RuleMatch? = match
        if let message = model.translateFakeIP(&text, match: &inferred) {
            error = message
            return false
        }
        match = inferred ?? match
        do {
            let pattern = try RulePattern.normalize(text, match: match)
            if !rows.contains(where: { $0.pattern == pattern && $0.match == match }) {
                rows.append(Rule(pattern: pattern, match: match))
            }
            error = nil
            return true
        } catch let failure as RulePatternError {
            error = RuleEditing.message(for: failure)
            return false
        } catch {
            self.error = "Invalid rule"
            return false
        }
    }

    private func chooseApps() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { _ = addToken(url.path, match: .app) }
    }

    private func create() {
        guard addInput() else { return }
        for host in recentSelection.sorted() {
            guard addToken(model.recentRulePattern(host), match: .suffix) else { return }
        }
        let existingIDs = Set(model.store.lists.map(\.id))
        error = model.createRuleList(name: name, color: color, target: target, rows: rows)
        if error == nil {
            if let created = model.store.lists.first(where: { !existingIDs.contains($0.id) }) {
                onCreated?(created.id)
            }
            dismiss()
        }
    }
}
