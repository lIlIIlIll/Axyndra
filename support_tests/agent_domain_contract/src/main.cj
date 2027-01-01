package agent_domain_contract

import json_support.*

import oros.json.*

import std.collection.*
import agent_domain.*


main(): Int64 {
    let ok: Result<String> = Result.Ok("ready")
    expect(ok.isOk(), "Result.Ok is observable")
    expect(ok.value().getOrThrow() == "ready", "Result.Ok exposes its value")
    let error = AgentError(
        AgentErrorKind.Timeout,
        "model.timeout",
        "model request timed out",
        retryable: true,
        fallbackAllowed: true,
        fields: [ErrorField("provider", "fixture")]
    )
    let failed: Result<String> = Result.Err(error)
    expect(failed.isError(), "Result.Err is observable")
    expect(
        failed.error().getOrThrow().code == "model.timeout",
        "Result.Err exposes its structured error"
    )
    expect(error.field("provider") == Some("fixture"),
           "AgentError exposes structured fields")

    let nested = objectValue([
        ValueField("name", textValue("echo")),
        ValueField("enabled", boolValue(true)),
        ValueField("limits", listValue([integerValue(1), integerValue(2)]))
    ])
    expect(nested.unifiedKind == ValueKind.Object, "structured object value")
    expect(match (nested.field("name")) {
        case Some(value) => value.text == "echo"
        case None => false
    }, "structured value lookup")


    let deniedPolicy = parseNetworkPolicy(objectValue([
        ValueField("mode", textValue("denied"))
    ])).value().getOrThrow()
    expect(deniedPolicy.mode == NetworkPolicyMode.Denied &&
        deniedPolicy.egress.isEmpty() && deniedPolicy.publish.isEmpty(),
        "network policy defaults to an explicit denied value")
    let proxyPolicy = parseNetworkPolicy(objectValue([
        ValueField("mode", textValue("proxy")),
        ValueField("egress", listValue([
            objectValue([
                ValueField("host", textValue("API.Example.com.")),
                ValueField("port", integerValue(443)),
                ValueField("private_addresses", listValue([]))
            ])
        ])),
        ValueField("publish", listValue([]))
    ])).value().getOrThrow()
    expect(proxyPolicy.mode == NetworkPolicyMode.Mediated &&
        proxyPolicy.egress[0].host == "api.example.com" &&
        proxyPolicy.egress[0].port == 443u16,
        "proxy rules normalize host and retain the exact port")
    expect(networkPolicyCapabilityResources(proxyPolicy).size == 1 &&
        networkPolicyCapabilityResources(proxyPolicy)[0] ==
            "[\"egress\",\"api.example.com\",443,[]]",
        "network capability resources are derived from the frozen rule")
    expect(parseNetworkPolicy(objectValue([
        ValueField("mode", textValue("denied")),
        ValueField("egress", listValue([]))
    ])).isError(), "denied policy rejects network rule fields")
    expect(parseNetworkPolicy(objectValue([
        ValueField("mode", textValue("proxy")),
        ValueField("egress", listValue([
            objectValue([
                ValueField("host", textValue("127.0.0.1")),
                ValueField("port", integerValue(80)),
                ValueField("private_addresses", listValue([]))
            ])
        ]))
    ])).isError(), "proxy policy rejects private destinations without exception")
    expect(parseNetworkPolicy(boolValue(true)).isError(),
        "boolean network authorization is not accepted")
    expect(networkPoliciesEqual(proxyPolicy, parseNetworkPolicy(
        networkPolicyCanonicalValue(proxyPolicy)
    ).value().getOrThrow()), "canonical network policy round trip is stable")
    let tooManyRules = ArrayList<NetworkEgressRule>()
    for (_ in 0..(NETWORK_GATEWAY_MAX_RULES + 1)) {
        tooManyRules.add(NetworkEgressRule("api.example.com", 443u16))
    }
    expect(rejects({ => NetworkPolicy(
        NetworkPolicyMode.Mediated,
        egress: tooManyRules.toArray()
    ) }), "network policy rejects more rules than the native gateway")
    let tooManyPrivateAddresses = ArrayList<String>()
    for (index in 0..(NETWORK_GATEWAY_MAX_PRIVATE_ADDRESSES + 1)) {
        tooManyPrivateAddresses.add("10.0.0." + (index + 1).toString())
    }
    let tooManyPrivateRule = NetworkEgressRule(
        "api.example.com",
        443u16,
        privateAddresses: tooManyPrivateAddresses.toArray()
    )
    expect(rejects({ => NetworkPolicy(
        NetworkPolicyMode.Mediated,
        egress: [tooManyPrivateRule]
    ) }), "network policy rejects too many private-address exceptions")
    let capabilities = CapabilitySet(values: [
        Capability(
            CapabilityKind.WorkspaceRead,
            resource: "src/main.cj"
        ),
        Capability(CapabilityKind.Delegate)
    ])
    expect(capabilities.allows(
        CapabilityKind.WorkspaceRead, resource: "src/main.cj"
    ), "resource capability")
    expect(!capabilities.allows(
        CapabilityKind.WorkspaceWrite, resource: "src/main.cj"
    ), "missing capability is denied")

    let budget = ResourceBudget(maxWorkTurns: Some(3), maxChildren: 1)
    expect(budget.maxWorkTurns == Some(3) && budget.maxChildren == 1,
           "resource budget")
    expect(rejects({ => ResourceBudget(maxWorkTurns: Some(-1)) }),
           "invalid budget rejected")

    let runId = RunId("run-1")
    let sessionId = SessionId("session-1")
    let snapshot = RunSnapshot(
        runId, sessionId, RunState.Running, sequence: 2
    )
    expect(snapshot.status == RunState.Running, "run snapshot")
    let event = AgentEvent(
        EventMeta(1, TraceId("agent-domain-contract"), runId),
        AgentEventPayload.RunStarted
    )
    let page = EventPage([event], 2)
    expect(page.events.size == 1 && page.nextSequence == 2,
           "typed event page")


    let partialBudget = ThinkingCapabilities(
        ThinkingControlMode.Budget,
        supportedLevels: [ThinkingLevel.Low, ThinkingLevel.Medium, ThinkingLevel.High]
    )
    expect(partialBudget.budgetTiers.size == 3 &&
        partialBudget.budgetFor(ThinkingLevel.Low) == Some(2048) &&
        partialBudget.budgetFor(ThinkingLevel.Medium) == Some(8192) &&
        partialBudget.budgetFor(ThinkingLevel.High) == Some(16384),
        "budget defaults project over exactly the supported levels")
    expect(rejects({ => ThinkingCapabilities(
        ThinkingControlMode.Budget,
        supportedLevels: [ThinkingLevel.Low, ThinkingLevel.Medium],
        budgetTiers: [
            ThinkingBudgetTier(ThinkingLevel.Low, 2048),
            ThinkingBudgetTier(ThinkingLevel.High, 16384)
        ]
    ) }), "budget tiers cannot contain unsupported levels")
    expect(rejects({ => ThinkingCapabilities(
        ThinkingControlMode.Budget,
        supportedLevels: [ThinkingLevel.Low, ThinkingLevel.Medium],
        budgetTiers: [
            ThinkingBudgetTier(ThinkingLevel.Low, 8192),
            ThinkingBudgetTier(ThinkingLevel.Medium, 2048)
        ]
    ) }), "budget tiers are monotonic non-decreasing")

    let budgetSnapshot = ModelExecutionCapabilitiesSnapshot(
        "budget-model",
        ThinkingCapabilities(
            ThinkingControlMode.Budget,
            supportedLevels: canonicalNonOffThinkingLevels()
        ),
        16384,
        endpointMaxOutputTokens: Some(12000)
    )
    let requested = RequestedModelPolicy(
        ThinkingLevel.High,
        RequestOutputBudget(32768, minVisibleResponseTokens: 1024)
    )
    let resolved = resolveModelAttemptPolicy(
        AttemptPolicyInput(requested, budgetSnapshot)
    ).value().getOrThrow()
    expect(resolved.output.effectiveWireLimit == 12000 &&
        isThinking(resolved.thinking.effective, ThinkingLevel.Medium) &&
        resolved.decisionReserveTokens == 1024,
        "output limits and available thinking budget resolve independently")
    expect(resolved.output.constraints.size == 2 &&
        resolved.thinking.constraints.size == 1,
        "only effective constraints are recorded in canonical order")

    let toggle = resolveModelAttemptPolicy(AttemptPolicyInput(
        RequestedModelPolicy(ThinkingLevel.Max, RequestOutputBudget(4096)),
        ModelExecutionCapabilitiesSnapshot(
            "toggle-model", ThinkingCapabilities(ThinkingControlMode.Toggle), 4096
        )
    )).value().getOrThrow()
    expect(isThinking(toggle.thinking.effective, ThinkingLevel.Max),
        "toggle accepts non-Off intent without inventing effort granularity")

    let insufficient = resolveModelAttemptPolicy(AttemptPolicyInput(
        RequestedModelPolicy(
            ThinkingLevel.Low,
            RequestOutputBudget(1500, minVisibleResponseTokens: 1024)
        ),
        budgetSnapshot
    ))
    expect(insufficient.isError() &&
        insufficient.error().getOrThrow().code == "model.thinking_policy_incompatible",
        "budget insufficiency fails before provider I/O instead of silently disabling thinking")

    let effortSnapshot = ModelExecutionCapabilitiesSnapshot(
        "effort-model",
        ThinkingCapabilities(
            ThinkingControlMode.Effort,
            supportedLevels: [ThinkingLevel.Low, ThinkingLevel.High, ThinkingLevel.Max]
        ),
        4096
    )
    let recoveredHigh = resolveModelAttemptPolicy(AttemptPolicyInput(
        RequestedModelPolicy(
            ThinkingLevel.Max,
            RequestOutputBudget(4096),
            userRequestedThinking: Some(ThinkingLevel.Max),
            thinkingSource: ThinkingPreferenceSource.ExplicitUser
        ),
        effortSnapshot,
        recoveryCeiling: nextLowerThinkingCeiling(effortSnapshot, ThinkingLevel.Max)
    )).value().getOrThrow()
    let recoveredOff = resolveModelAttemptPolicy(AttemptPolicyInput(
        RequestedModelPolicy(ThinkingLevel.Low, RequestOutputBudget(4096)),
        effortSnapshot,
        recoveryCeiling: Some(ThinkingLevel.Off)
    )).value().getOrThrow()
    expect(recoveredHigh.thinking.effective == ThinkingLevel.High &&
        recoveredHigh.userRequestedThinking == Some(ThinkingLevel.Max) &&
        recoveredHigh.thinkingSource == ThinkingPreferenceSource.ExplicitUser &&
        recoveredOff.thinking.effective == ThinkingLevel.Off &&
        recoveredOff.thinking.budgetTokens.isNone(),
        "recovery ceiling follows real supported levels without rewriting requested policy")
    expect(rejects({ => ModelUsage(outputTokens: 3, reasoningTokens: 4) }),
        "reasoning usage is a subset of output usage and cannot be double counted")
    expect(rejects({ => ModelUsage(
        outputTokens: 3,
        source: ModelUsageSource.ProviderFinal
    ) }), "provider usage source requires typed terminal evidence")
    let evidencedUsage = ModelUsage(
        outputTokens: 3,
        reasoningTokens: 2,
        source: ModelUsageSource.ProviderStreamFinal,
        evidence: Some(ModelUsageEvidence(
            "openai_chat_completions", "finish_reason", providerResponseId: "response-1"
        ))
    )
    expect(evidencedUsage.reasoningTokens == 2 &&
        evidencedUsage.evidence.getOrThrow().providerResponseId == "response-1",
        "provider usage records source and terminal evidence without double counting reasoning")

    let repeated = resolveModelAttemptPolicy(
        AttemptPolicyInput(requested, budgetSnapshot)
    ).value().getOrThrow()
    expect(canonicalResolvedModelRequestPolicy(resolved) ==
        canonicalResolvedModelRequestPolicy(repeated),
        "resolver v1 has byte-identical canonical output for identical normalized input")
    expect(budgetSnapshot.capabilityFingerprint.size == 64,
        "capability snapshot materializes a SHA-256 fingerprint")
    expect(rejects({ => ModelExecutionCapabilitiesSnapshot(
        "budget-model", budgetSnapshot.thinking, 16384,
        endpointMaxOutputTokens: Some(12000), capabilityFingerprint: "corrupt"
    ) }), "snapshot fingerprint validates only its persisted normalized payload")
    assertModelPolicySha256Vectors()
    assertContinuationObservationJsonContract()
    println("agent_domain contract passed")
    0
}

func isThinking(left: ThinkingLevel, right: ThinkingLevel): Bool {
    thinkingRank(left) == thinkingRank(right)
}

func thinkingRank(value: ThinkingLevel): Int64 {
    match (value) {
        case ThinkingLevel.Off => 0
        case ThinkingLevel.Minimal => 1
        case ThinkingLevel.Low => 2
        case ThinkingLevel.Medium => 3
        case ThinkingLevel.High => 4
        case ThinkingLevel.XHigh => 5
        case ThinkingLevel.Max => 6
    }
}

func expect(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalStateException(message) }
}

func rejects(action: () -> Unit): Bool {
    try {
        action()
        false
    } catch (_: IllegalArgumentException) {
        true
    }
}


// Descriptive observation data only. This public DTO grants no Run, claim,
// document read, Provider request or Store admission.
func contractContinuationObservationFixture(): AgentValue {
    let digest = String.fromUtf8(Array<Byte>(64, repeat: b'a'))
    let fields = ArrayList<ValueField>([
        ValueField("schema", textValue("axyndra.continuation-document-observation/v1")),
        ValueField("package_digest", textValue("sha256:" + digest)), ValueField("provider_generation", textValue("1")),
        ValueField("anchor_run_id", textValue("")), ValueField("anchor_claim_sha256", textValue("")),
        ValueField("observed_at_millis", integerValue(0)), ValueField("total_tokens", integerValue(0))])
    for (name in ["owner_digest", "original_document_sha256", "document_sha256", "selector_sha256", "query_sha256",
        "reply_sha256", "configuration_digest", "anchor_document_sha256"]) { fields.add(ValueField(name, textValue(digest))) }
    for (name in ["original_operation_id", "document_operation_id", "anchor_operation_id"]) { fields.add(ValueField(name, textValue("actual-operation"))) }
    for (name in ["original_receipt_id", "document_receipt_id"]) { fields.add(ValueField(name, textValue("actual-receipt"))) }
    for (name in ["original_run_id", "document_run_id"]) { fields.add(ValueField(name, textValue("actual-run"))) }
    fields.add(ValueField("provider", textValue("propose"))); fields.add(ValueField("parent_tool", textValue("plugin.axyndra:workflow.goal")))
    for (name in ["original_epoch", "original_revision", "document_epoch", "document_revision", "anchor_revision"]) {
        fields.add(ValueField(name, integerValue(1))) }
    let mutation = objectValue([ValueField("operation_id", textValue("actual-operation")), ValueField("receipt_id", textValue("actual-receipt")),
        ValueField("run_id", textValue("actual-run")), ValueField("epoch", integerValue(1)), ValueField("revision", integerValue(1)),
        ValueField("expected_sha256", textValue(digest)), ValueField("document_sha256", textValue(digest)),
        ValueField("plan_sha256", textValue(digest)), ValueField("result_sha256", textValue(digest))])
    fields.add(ValueField("chain", listValue([objectValue([ValueField("mutation", mutation),
        ValueField("query_sha256", textValue(digest)), ValueField("reply_sha256", textValue(digest))])])))
    objectValue(fields.toArray())
}

func contractContinuationObservationRejected(value: AgentValue): Bool {
    try { let _ = ContinuationDocumentObservation(value); false } catch (_: Exception) { true }
}

func assertContinuationObservationJsonContract(): Unit {
    let source = contractContinuationObservationFixture()
    source.put("provider", textValue("propose\"quoted\n雪"))
    let expected = canonicalAgentValue(source)
    // The old canonical-framing-as-JSON implementation fails this first
    // construction, before any of its observation guards can be assessed.
    let frozen = ContinuationDocumentObservation(source)
    expect(canonicalAgentValue(frozen.value()) == expected,
        "continuation observation JSON round trip preserves escaped and nested identity")
    source.field("chain").getOrThrow().items[0].field("mutation").getOrThrow().put("revision", integerValue(8))
    expect(canonicalAgentValue(frozen.value()) == expected,
        "continuation observation retains a defensive copy of nested mutation data")
    let returned = frozen.value(); returned.put("owner_digest", textValue("changed"))
    expect(canonicalAgentValue(frozen.value()) == expected,
        "continuation observation returned data cannot mutate its frozen identity")
    let digest = String.fromUtf8(Array<Byte>(64, repeat: b'a'))
    let old = ContinuationRunOrigin("thread", "main", "axyndra:workflow", "goal", "allowance", digest, digest,
        "prior", "next", "turn-next", "continuation-next", digest, digest, 1, 1, 0, 2)
    let oldValue = continuationRunOriginValue(old)
    expect(httpIntentText(oldValue, "schema") == "axyndra.continuation-run/v1" &&
        oldValue.field("document_observation").isNone() && sameContinuationRunOrigin(old, continuationRunOriginFromValue(oldValue)),
        "legacy continuation origin retains its exact v1 descriptor round trip")
    let newer = ContinuationRunOrigin("thread", "main", "axyndra:workflow", "goal", "allowance", digest, digest,
        "prior", "next", "turn-next", "continuation-next", digest, digest, 1, 1, 0, 2,
        documentObservation: Some(frozen))
    let newerValue = continuationRunOriginValue(newer)
    expect(httpIntentText(newerValue, "schema") == "axyndra.continuation-run/v2" &&
        sameContinuationRunOrigin(newer, continuationRunOriginFromValue(newerValue)) && !sameContinuationRunOrigin(old, newer),
        "observed continuation origin round trips the bounded JSON descriptor without changing canonical equality")
    for (mode in ["gap", "duplicate", "anchor", "type", "future", "unknown", "digest", "oversize"]) {
        let value = contractContinuationObservationFixture()
        if (mode == "gap") { value.put("document_revision", integerValue(2)) }
        else if (mode == "duplicate") { let item = value.field("chain").getOrThrow().items[0]; value.put("chain", listValue([item, item])) }
        else if (mode == "anchor") { value.put("anchor_operation_id", textValue("another-operation")) }
        else if (mode == "type") { value.field("chain").getOrThrow().items[0].field("mutation").getOrThrow().put("revision", textValue("1")) }
        else if (mode == "future") { value.put("schema", textValue("axyndra.continuation-document-observation/future")) }
        else if (mode == "unknown") { value.put("authority", boolValue(true)) }
        else if (mode == "digest") { value.put("owner_digest", textValue("malformed")) }
        else { value.put("provider", textValue(String.fromUtf8(Array<Byte>(524289, repeat: b'x')))) }
        expect(contractContinuationObservationRejected(value), "continuation observation retains original " + mode + " rejection")
    }
    let priorAnchor = contractContinuationObservationFixture()
    priorAnchor.put("anchor_run_id", textValue("completed-prior-continuation"))
    expect(contractContinuationObservationRejected(priorAnchor), "a prior continuation descriptor requires an exact anchor digest")
    priorAnchor.put("anchor_claim_sha256", priorAnchor.field("owner_digest").getOrThrow())
    expect(!contractContinuationObservationRejected(priorAnchor),
        "a complete prior anchor remains descriptive data whose actual claim must still be checked by Store")
}
