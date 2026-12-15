import SwiftUI
import WayforkCore

/// Choice produced by `ExitPickerButton` / `ExitPickerPopover`.
enum ExitPickerChoice: Hashable {
    case useListRoute
    case exit(RuleTarget)
    case everythingElse
}

/// Reusable trigger + searchable `.popover` picker for exits (groups, tunnels, Direct, and
/// optionally *Same as Everything else* / *Use list route*).
struct ExitPickerButton<Label: View>: View {
    let selected: ExitPickerChoice?
    var includeEverythingElse = false
    var useListRouteName: String? = nil
    var arrowEdge: Edge = .bottom
    let onSelect: (ExitPickerChoice) -> Void
    @ViewBuilder let label: () -> Label

    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            label()
        }
        .popover(isPresented: $isPresented, arrowEdge: arrowEdge) {
            ExitPickerPopover(
                selected: selected,
                includeEverythingElse: includeEverythingElse,
                useListRouteName: useListRouteName,
                onSelect: { choice in
                    isPresented = false
                    onSelect(choice)
                },
                onDismiss: { isPresented = false }
            )
        }
    }
}

/// Searchable list-route dropdown used in Settings › Rules and New list sheet.
struct ListExitPicker: View {
    @Environment(AppModel.self) private var model
    let target: RuleListTarget
    let select: (RuleListTarget) -> Void

    var body: some View {
        let resolved = model.store.resolvedTarget(target)
        let isError = model.listExitWarning(resolved) != nil
        ExitPickerButton(
            selected: selectedChoice,
            includeEverythingElse: true,
            onSelect: { choice in
                switch choice {
                case .exit(let exit): select(.exit(exit))
                case .everythingElse: select(.everythingElse)
                case .useListRoute: break
                }
            }
        ) {
            HStack(spacing: 5) {
                ExitStatusDot(
                    target: resolved,
                    isRunning: model.globalState.isRunning,
                    isError: isError
                )
                if case .everythingElse = target {
                    Text("Everything else").lineLimit(1)
                } else {
                    Text(model.listTargetName(target)).lineLimit(1)
                }
                if case .exit(.group(let id)) = target,
                    let group = model.store.group(id: id),
                    let member = model.activeMember(of: group)
                {
                    Text(member.name)
                        .foregroundStyle(.secondary)
                        .font(.system(size: 10))
                        .lineLimit(1)
                }
                if target == .everythingElse {
                    Text(model.targetName(resolved))
                        .foregroundStyle(.secondary)
                        .font(.system(size: 10))
                        .lineLimit(1)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize(horizontal: false, vertical: true)
        .help("Route via · \(model.listTargetName(target))")
    }

    private var selectedChoice: ExitPickerChoice {
        switch target {
        case .exit(let exit): .exit(exit)
        case .everythingElse: .everythingElse
        }
    }
}

/// Compact dot reflecting a resolved target's live status in picker triggers and rows.
struct ExitStatusDot: View {
    let target: RuleTarget
    let isRunning: Bool
    let isError: Bool

    var body: some View {
        Group {
            if !isRunning {
                Circle().fill(Color.secondary.opacity(0.45))
            } else if isError {
                Circle().fill(Color.red)
            } else {
                switch target {
                case .direct:
                    Circle().stroke(Color.secondary, lineWidth: 1.4)
                case .group:
                    RoundedRectangle(cornerRadius: 2).fill(Color.accentColor)
                case .tunnel:
                    Circle().fill(Color.green)
                }
            }
        }
        .frame(width: 7, height: 7)
    }
}

// MARK: - Popover Content

private struct ExitPickerPopover: View {
    @Environment(AppModel.self) private var model
    let selected: ExitPickerChoice?
    let includeEverythingElse: Bool
    let useListRouteName: String?
    let onSelect: (ExitPickerChoice) -> Void
    let onDismiss: () -> Void

    @State private var query = ""
    @State private var highlighted: ExitPickerChoice?
    @State private var stableListHeight: CGFloat = 0
    @FocusState private var searchFocused: Bool

    private let popoverWidth: CGFloat = 296
    private let maxListHeight: CGFloat = 320

    private var resolvedDefaultName: String {
        model.targetName(model.store.resolvedTarget(.everythingElse))
    }

    private var matchesUseListRoute: Bool {
        guard let useListRouteName else { return false }
        return ExitPickerFilter.matches(
            query: query,
            fields: ["Use list route", useListRouteName]
        )
    }

    private var matchingGroups: [TunnelGroup] {
        model.store.groups.filter { group in
            var fields = [group.name, "group"]
            if let member = model.activeMember(of: group) {
                fields.append(member.name)
            }
            return ExitPickerFilter.matches(query: query, fields: fields)
        }
    }

    private var matchingTunnels: [Tunnel] {
        model.store.tunnels.filter { tunnel in
            ExitPickerFilter.matches(
                query: query,
                fields: [tunnel.name, StatusText.typeBadge(tunnel.kind)]
            )
        }
    }

    private var matchesDirect: Bool {
        ExitPickerFilter.matches(query: query, fields: ["Direct"])
    }

    private var matchesEverythingElse: Bool {
        guard includeEverythingElse else { return false }
        return ExitPickerFilter.matches(
            query: query,
            fields: ["Same as Everything else", "default", "fallback", resolvedDefaultName]
        )
    }

    private var orderedChoices: [ExitPickerChoice] {
        var result: [ExitPickerChoice] = []
        if matchesUseListRoute { result.append(.useListRoute) }
        result.append(contentsOf: matchingGroups.map { .exit(.group($0.id)) })
        result.append(contentsOf: matchingTunnels.map { .exit(.tunnel($0.id)) })
        if matchesDirect { result.append(.exit(.direct)) }
        if matchesEverythingElse { result.append(.everythingElse) }
        return result
    }

    private var estimatedHeight: CGFloat {
        let rows = max(orderedChoices.count, 1)
        return min(CGFloat(rows) * 32 + 48, maxListHeight)
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                searchBar
                Divider()
                ScrollView {
                    listContent
                        .padding(6)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: ExitPickerHeightKey.self,
                                    value: geo.size.height
                                )
                            }
                        )
                }
                .frame(
                    height: min(
                        stableListHeight > 0 ? stableListHeight : estimatedHeight, maxListHeight)
                )
                .onPreferenceChange(ExitPickerHeightKey.self) { height in
                    guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return
                    }
                    let clamped = min(height, maxListHeight)
                    if abs(clamped - stableListHeight) > 0.5 {
                        stableListHeight = clamped
                    }
                }
            }
            .frame(width: popoverWidth)
            .onAppear {
                searchFocused = true
                if let selected, orderedChoices.contains(selected) {
                    highlighted = selected
                    proxy.scrollTo(selected, anchor: .center)
                } else {
                    highlighted = orderedChoices.first
                }
            }
            .onChange(of: query) { _, newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty, let selected, orderedChoices.contains(selected) {
                    highlighted = selected
                } else {
                    highlighted = orderedChoices.first
                }
            }
            .onKeyPress(.downArrow) {
                moveHighlight(by: 1, proxy: proxy)
                return .handled
            }
            .onKeyPress(.upArrow) {
                moveHighlight(by: -1, proxy: proxy)
                return .handled
            }
            .onKeyPress(.escape) {
                onDismiss()
                return .handled
            }
            .onKeyPress(.return) {
                commitHighlighted()
                return .handled
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
            TextField("Search tunnels and groups…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($searchFocused)
                .onSubmit { commitHighlighted() }
            if !query.isEmpty {
                Button {
                    query = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var listContent: some View {
        let choices = orderedChoices
        if choices.isEmpty {
            VStack(spacing: 6) {
                Text("No matching exits")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if !query.isEmpty {
                    Button("Clear search") {
                        query = ""
                        searchFocused = true
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11.5))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                if matchesUseListRoute, let useListRouteName {
                    optionRow(choice: .useListRoute) {
                        HStack(spacing: 7) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .frame(width: 12)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Use list route")
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                Text(useListRouteName)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            checkmarkSlot(for: .useListRoute)
                        }
                    }
                    if !matchingGroups.isEmpty || !matchingTunnels.isEmpty || matchesDirect
                        || matchesEverythingElse
                    {
                        Divider().padding(.vertical, 4)
                    }
                }

                if !matchingGroups.isEmpty {
                    sectionHeader("Groups")
                    ForEach(matchingGroups) { group in
                        groupRow(group)
                    }
                }

                if !matchingTunnels.isEmpty {
                    if !matchingGroups.isEmpty {
                        Divider().padding(.vertical, 4)
                    }
                    sectionHeader("Tunnels")
                    ForEach(matchingTunnels) { tunnel in
                        tunnelRow(tunnel)
                    }
                }

                if matchesDirect || matchesEverythingElse {
                    if !matchingGroups.isEmpty || !matchingTunnels.isEmpty {
                        Divider().padding(.vertical, 4)
                    }
                    if matchesDirect {
                        optionRow(choice: .exit(.direct)) {
                            HStack(spacing: 7) {
                                Image(systemName: "network")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 12)
                                Text("Direct")
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                checkmarkSlot(for: .exit(.direct))
                            }
                        }
                    }
                    if matchesEverythingElse {
                        optionRow(choice: .everythingElse) {
                            HStack(spacing: 7) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 12)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Same as Everything else")
                                        .font(.system(size: 12))
                                        .lineLimit(1)
                                    Text("Now: \(resolvedDefaultName)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                checkmarkSlot(for: .everythingElse)
                            }
                        }
                    }
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 3)
            .padding(.bottom, 2)
    }

    private func groupRow(_ group: TunnelGroup) -> some View {
        let choice = ExitPickerChoice.exit(.group(group.id))
        let warning = model.listExitWarning(.group(group.id))
        let summary = model.groupRowSummary(for: group)
        let activeMember = model.activeMember(of: group)
        let latency = model.latency(for: group)
        return optionRow(choice: choice, tooltip: warning) {
            HStack(spacing: 7) {
                StatusGlyphView(glyph: summary.glyph, size: 8)
                    .frame(width: 12)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(group.name)
                            .font(.system(size: 12))
                            .foregroundStyle(warning == nil ? Color.primary : Color.secondary)
                            .lineLimit(1)
                        if let activeMember {
                            Text(activeMember.name)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    if let shortWarning = shortWarningText(warning) {
                        Text(shortWarning)
                            .font(.system(size: 10.5))
                            .foregroundStyle(summary.isError ? Color.red : Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if latency != nil {
                    LatencyLabel(sample: latency, fontSize: 11)
                }
                checkmarkSlot(for: choice)
            }
        }
    }

    private func tunnelRow(_ tunnel: Tunnel) -> some View {
        let choice = ExitPickerChoice.exit(.tunnel(tunnel.id))
        let warning = model.listExitWarning(.tunnel(tunnel.id))
        let summary = model.rowSummary(for: tunnel)
        let latency = model.latency(for: tunnel)
        return optionRow(choice: choice, tooltip: warning) {
            HStack(spacing: 7) {
                StatusGlyphView(glyph: summary.glyph, size: 8)
                    .frame(width: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tunnel.name)
                        .font(.system(size: 12))
                        .foregroundStyle(warning == nil ? Color.primary : Color.secondary)
                        .lineLimit(1)
                    if let shortWarning = shortWarningText(warning) {
                        Text(shortWarning)
                            .font(.system(size: 10.5))
                            .foregroundStyle(summary.isError ? Color.red : Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if latency != nil {
                    LatencyLabel(sample: latency, fontSize: 11)
                }
                checkmarkSlot(for: choice)
            }
        }
    }

    private func optionRow<Content: View>(
        choice: ExitPickerChoice,
        tooltip: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isHighlighted = highlighted == choice
        return Button {
            onSelect(choice)
        } label: {
            content()
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isHighlighted ? Color.accentColor.opacity(0.14) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(choice)
        .onHover { hovering in
            if hovering { highlighted = choice }
        }
        .help(tooltip ?? "")
    }

    private func checkmarkSlot(for choice: ExitPickerChoice) -> some View {
        Group {
            if selected == choice {
                Image(systemName: "checkmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            } else {
                Color.clear
            }
        }
        .frame(width: 14, height: 14)
    }

    private func shortWarningText(_ warning: String?) -> String? {
        guard let warning else { return nil }
        return warning.components(separatedBy: " — ").first ?? warning
    }

    private func moveHighlight(by delta: Int, proxy: ScrollViewProxy) {
        let choices = orderedChoices
        guard let next = ExitPickerFilter.step(from: highlighted, delta: delta, in: choices) else {
            return
        }
        highlighted = next
        proxy.scrollTo(next, anchor: .center)
    }

    private func commitHighlighted() {
        let choices = orderedChoices
        if let highlighted, choices.contains(highlighted) {
            onSelect(highlighted)
        } else if let first = choices.first {
            onSelect(first)
        }
    }
}

private struct ExitPickerHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
