import Foundation

public enum ControlDoctorError: Error, Sendable, Hashable {
    case invalidTarget(String)
    case invalidProcess(String)
}

public enum ControlDoctor {
    public static func evaluate(_ input: ControlDoctorInput) throws -> ControlDoctorReply {
        guard
            let query = RuleTrace.parseDiagnosticQuery(
                target: input.target, process: input.process, network: input.network)
        else {
            if let proc = input.process,
                RuleTrace.parseDiagnosticQuery(target: input.target) != nil
            {
                throw ControlDoctorError.invalidProcess(proc)
            }
            throw ControlDoctorError.invalidTarget(input.target)
        }

        let resolverIssue: Bool
        if let override = input.status?.resolverOverride {
            switch override {
            case .shadowed, .failed: resolverIssue = true
            case .off, .active: resolverIssue = false
            }
        } else {
            resolverIssue = false
        }

        let trace = RuleTrace.diagnose(
            query,
            in: input.store,
            missingSecrets: input.missingSecrets,
            blockListAvailable: input.blockListAvailable,
            resolverShadowedOrFailed: resolverIssue
        )

        let (planSync, runtimeVerified) = evaluatePlanSync(input: input)
        let observed = planSync == "in_sync" ? input.observation?.observed : nil
        let observedAmbiguous =
            planSync == "in_sync" && input.observation?.ambiguous == true ? true : nil

        let simulation = ControlDoctorSimulationRunner.simulateSingleEnable(
            trace: trace,
            in: input.store,
            missingSecrets: input.missingSecrets,
            blockListAvailable: input.blockListAvailable,
            bundlePath: input.bundlePath
        )

        var caveats = trace.caveats
        if input.desiredOn, let status = input.status, let effTarget = trace.effectiveTarget {
            appendRuntimeTunnelCaveats(
                target: effTarget, reason: trace.effectiveReason,
                store: input.store, status: status, into: &caveats)
        }

        let effective = buildEffective(trace: trace, observed: observed, input: input)
        let code = resolveCode(
            input: input, trace: trace, planSync: planSync,
            simulation: simulation, observed: observed, observedAmbiguous: observedAmbiguous,
            effective: effective)
        let stateRef = computeStateRef(
            query: query, trace: trace, simulation: simulation,
            store: input.store, missingSecrets: input.missingSecrets)
        let next = resolveNext(
            code: code, input: input, trace: trace,
            simulation: simulation, stateRef: stateRef)

        return ControlDoctorReply(
            schemaVersion: ControlCatalog.currentSchemaVersion,
            ok: true,
            code: code,
            target: query.normalizedTarget,
            query: ControlDoctorQueryInfo(
                host: query.kind == .domain ? query.normalizedTarget : nil,
                ip: query.kind == .ip ? query.normalizedTarget : nil,
                app: query.kind == .app ? query.normalizedTarget : nil,
                network: query.network?.rawValue,
                process: query.process
            ),
            configured: trace.configured,
            effective: effective,
            skipped: trace.skipped,
            planSync: planSync,
            runtimeVerified: runtimeVerified,
            configuredPlanHash: input.offline ? nil : input.configuredPlanHash,
            appliedPlanHash: input.offline ? nil : input.status?.planHash,
            simulation: simulation,
            observed: observed,
            observedAmbiguous: observedAmbiguous,
            stateRef: stateRef,
            missingDiscriminators: trace.missingDiscriminators,
            ambiguousNames: trace.ambiguousNames,
            policyUncertain: trace.policyUncertain,
            dnsUncertain: trace.dnsUncertain,
            caveats: caveats,
            tcp: trace.tcpOutcome,
            udp: trace.udpOutcome,
            next: next
        )
    }

    private static func evaluatePlanSync(input: ControlDoctorInput) -> (String, Bool) {
        if input.offline { return ("offline", false) }
        guard input.desiredOn else { return ("off", false) }
        guard let status = input.status, status.engine.isRunning else {
            return ("unavailable", false)
        }
        guard let applied = status.planHash, let expected = input.configuredPlanHash else {
            return ("unavailable", false)
        }
        if applied == expected { return ("in_sync", true) }
        return ("stale", false)
    }
}
