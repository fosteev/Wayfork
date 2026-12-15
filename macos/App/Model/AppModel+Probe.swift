import Foundation
import WayforkCore

/// In-memory UI state for one on-demand host probe (F14 / L2); never persisted or logged.
enum HostProbeState: Equatable {
    case running(host: String, exitName: String)
    case reachable(host: String, exitName: String, memberName: String?, milliseconds: Int)
    case failed(host: String, exitName: String, reason: String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// Progress of a sequential "Test all" run across one rule list.
struct BatchProbeProgress: Equatable {
    var listID: UUID
    var completed: Int
    var total: Int
}

extension AppModel {
    static func ruleProbeKey(_ id: UUID) -> String {
        "rule:\(id.uuidString)"
    }

    static func traceProbeKey(host: String, target: RuleTarget) -> String {
        "trace:\(host)|\(target.outboundTag)"
    }

    var isProbing: Bool {
        activeProbeKey != nil || batchProbe != nil
    }

    func probeState(for key: String) -> HostProbeState? {
        probeStates[key]
    }

    func clearProbe(for key: String) {
        probeStates.removeValue(forKey: key)
    }

    func stopBatchProbe() {
        batchProbeTask?.cancel()
        batchProbeTask = nil
        batchProbe = nil
        if let key = activeProbeKey {
            if probeStates[key]?.isRunning == true {
                probeStates.removeValue(forKey: key)
            }
            activeProbeKey = nil
        }
    }

    func clearAllProbes() {
        stopBatchProbe()
        probeStates.removeAll()
    }

    /// Why a Test button targeting `target` cannot run right now, or nil when ready.
    func probeDisabledReason(for target: RuleTarget) -> String? {
        if !globalState.isRunning {
            return "Turn Wayfork on to test"
        }
        if isProbing {
            return "Another test is already running"
        }
        return probeExitInactiveReason(for: target)
    }

    /// Why "Test all" for `list` cannot run right now, or nil when ready.
    func batchProbeDisabledReason(for list: RuleList) -> String? {
        if !globalState.isRunning {
            return "Turn Wayfork on to test"
        }
        if isProbing {
            return "Another test is already running"
        }
        let rules = store.rules(in: list.id)
        let testable = rules.filter { $0.isEnabled && $0.probeHost != nil }
        if testable.isEmpty {
            if rules.contains(where: { $0.probeHost != nil }) {
                return "All sites in this list are paused"
            }
            return "No testable sites in this list"
        }
        let listExit = store.resolvedTarget(list.target)
        let hasActiveExit = testable.contains { rule in
            probeExitInactiveReason(for: rule.target ?? listExit) == nil
        }
        if !hasActiveExit {
            return probeExitInactiveReason(for: listExit) ?? "Exit is not active"
        }
        return nil
    }

    /// Whether `target` is absent from the running engine (off, missing secret, or OpenVPN
    /// not connected); nil when sing-box has an active outbound for it.
    private func probeExitInactiveReason(for target: RuleTarget) -> String? {
        switch target {
        case .direct:
            return nil
        case .tunnel(let id):
            guard let tunnel = store.tunnel(id: id) else { return "Tunnel is missing" }
            if !tunnel.isEnabled { return "\(tunnel.name) is off" }
            if missingSecrets.contains(id) { return "\(tunnel.name) needs its secret" }
            if case .openVPN = tunnel.kind {
                let state = status?.tunnels[id.uuidString.lowercased()]
                if case .connected = state { return nil }
                return "\(tunnel.name) is not connected"
            }
            return nil
        case .group(let id):
            guard let group = store.group(id: id) else { return "Group is missing" }
            if !group.isEnabled { return "\(group.name) is off" }
            let available = RuleValidator.availableExitIDs(store, missingSecrets: missingSecrets)
            if !available.contains(id) { return "\(group.name) has no usable tunnel" }
            return nil
        }
    }

    /// Sends one on-demand HTTPS delay probe for `host` through `target` via the daemon.
    func runHostProbe(key: String, host: String, target: RuleTarget) {
        guard !isProbing else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeSingleProbe(key: key, host: host, target: target)
        }
    }

    /// Sequentially probes every enabled testable site rule in `list`.
    func runBatchProbe(for list: RuleList) {
        guard batchProbeDisabledReason(for: list) == nil else { return }
        let listExit = store.resolvedTarget(list.target)
        let items: [(key: String, host: String, target: RuleTarget)] = store.rules(in: list.id)
            .compactMap { rule in
                guard rule.isEnabled, let host = rule.probeHost else { return nil }
                return (
                    key: Self.ruleProbeKey(rule.id),
                    host: host,
                    target: rule.target ?? listExit
                )
            }
        guard !items.isEmpty else { return }

        for item in items {
            probeStates.removeValue(forKey: item.key)
        }
        batchProbe = BatchProbeProgress(listID: list.id, completed: 0, total: items.count)
        let listID = list.id
        batchProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.batchProbe?.listID == listID {
                    self.batchProbe = nil
                    self.batchProbeTask = nil
                }
            }
            for (index, item) in items.enumerated() {
                guard !Task.isCancelled, self.batchProbe?.listID == listID else { return }
                await self.executeSingleProbe(
                    key: item.key, host: item.host, target: item.target)
                guard !Task.isCancelled, self.batchProbe?.listID == listID else { return }
                self.batchProbe = BatchProbeProgress(
                    listID: listID, completed: index + 1, total: items.count)
            }
        }
    }

    private func executeSingleProbe(key: String, host: String, target: RuleTarget) async {
        let exitName = target.isDirect ? "Direct" : targetName(target)
        if !globalState.isRunning {
            probeStates[key] = .failed(
                host: host, exitName: exitName, reason: "Turn Wayfork on to test")
            return
        }
        if let inactive = probeExitInactiveReason(for: target) {
            probeStates[key] = .failed(host: host, exitName: exitName, reason: inactive)
            return
        }

        activeProbeKey = key
        probeStates[key] = .running(host: host, exitName: exitName)
        let request = ProbeRequest(host: host, exitTag: target.outboundTag)
        defer {
            if activeProbeKey == key { activeProbeKey = nil }
        }
        do {
            let result = try await client.probe(request)
            guard !Task.isCancelled, activeProbeKey == key else { return }
            if result.ok, let ms = result.milliseconds {
                let memberName = result.activeMember
                    .flatMap(UUID.init(uuidString:))
                    .flatMap { store.tunnel(id: $0)?.name }
                probeStates[key] = .reachable(
                    host: host, exitName: exitName, memberName: memberName, milliseconds: ms)
            } else {
                let reason = formatProbeFailure(result, target: target, exitName: exitName)
                probeStates[key] = .failed(host: host, exitName: exitName, reason: reason)
            }
        } catch {
            guard !Task.isCancelled, activeProbeKey == key else { return }
            probeStates[key] = .failed(
                host: host, exitName: exitName, reason: error.localizedDescription)
        }
    }

    private func formatProbeFailure(
        _ result: ProbeResult, target: RuleTarget, exitName: String
    ) -> String {
        let sample = exitLatencySample(for: target)
        let timeoutSec = Int(LatencyProbe.onDemandTimeout)
        switch result.error {
        case .notRunning:
            return "Wayfork is not running"
        case .busy:
            return "Another test is already running"
        case .invalidHost:
            return "Not a valid hostname"
        case .invalidExit:
            return result.message ?? "\(exitName) is not active right now"
        case .timeout:
            if let ms = sample?.milliseconds {
                return "no answer in \(timeoutSec) s — \(exitName) itself is fine (\(ms) ms)"
            }
            if sample?.unreachable == true {
                return "\(exitName) is not reachable right now"
            }
            return "no answer in \(timeoutSec) s"
        case .failed, nil:
            if sample?.unreachable == true {
                return "\(exitName) is not reachable right now"
            }
            if let ms = sample?.milliseconds {
                if let detail = result.message, !detail.isEmpty {
                    return "\(detail) — \(exitName) itself is fine (\(ms) ms)"
                }
                return "no answer from the site — \(exitName) itself is fine (\(ms) ms)"
            }
            return result.message ?? "connection failed"
        }
    }

    private func exitLatencySample(for target: RuleTarget) -> LatencySample? {
        switch target {
        case .direct:
            return nil
        case .tunnel(let id):
            guard let tunnel = store.tunnel(id: id) else { return nil }
            return latency(for: tunnel)
        case .group(let id):
            guard let group = store.group(id: id), let member = activeMember(of: group) else {
                return nil
            }
            return latency(for: member)
        }
    }
}
