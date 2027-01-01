package product_prompt_contract

import agent_domain.*
import agent_product.*
import tool_runtime.*
import agent_testkit.FixtureModelPort
import std.collection.*
import std.fs.*
import std.io.*

func verifyAutomaticSkillRuns(product: ProductRuntime, probe: FixtureModelPort, session: SessionId, cacheKey: String): Unit {
    let automatic = product.request("review product changes", sessionId: Some(session))
    expect(automatic.initializeContext && automatic.contextSnapshot.contributions().isEmpty(), "automatic selection is deferred to the real Run")
    let automaticResult = product.client.start(automatic, {_ => ()})
    retirePromptRequest(automatic)
    expect(automaticResult.isOk(), "automatic Skill Run completes" + match (automaticResult) {
        case Result.Err(error) => ": " + error.describe()
        case Result.Ok(_) => ""
    })
    let frozen = promptStoredContext(product, automatic.runId)
    expect(promptContribution(frozen, "reviewer").getOrThrow().references()[0].content.isNone(), "references remain lazy")
    expect(probe.withLastRequest159({ view => view.systemContains159("REVIEWER-INSTRUCTIONS") &&
        !view.systemContains159("REFERENCE-MUST-STAY-LAZY") && view.cacheMatches159(ModelCachePolicy.StablePrefix, cacheKey) }),
        "automatic instructions reach Core without changing stable cache identity")
    let unrelated = product.request("compute seven plus nine", sessionId: Some(session))
    let unrelatedResult = product.client.start(unrelated, {_ => ()})
    retirePromptRequest(unrelated)
    expect(unrelatedResult.isOk(), "unrelated next Run completes" + match (unrelatedResult) {
        case Result.Err(error) => ": " + error.describe()
        case Result.Ok(_) => ""
    })
    expect(!promptHasSelected(promptStoredContext(product, unrelated.runId)), "a new Run does not inherit prior selections")
    expect(probe.withLastRequest159({ view => !view.systemContains159("REVIEWER-INSTRUCTIONS") &&
        view.cacheMatches159(ModelCachePolicy.StablePrefix, cacheKey) }),
        "the subsequent Run omits inactive instructions and preserves stable cache identity")
}

func verifyAutomaticSkillDiscovery(temporary: String): Unit {
    let settings = temporary + "/settings"; let workspace = temporary + "/workspace"
    let directory = settings + "/skills/local-review"
    Directory.create(directory + "/references", recursive: true); Directory.create(workspace, recursive: true)
    let header = "---\nname: local-review\ndescription: Review code changes\n---\n"
    File.writeTo(directory + "/SKILL.md", (header + "FROZEN-INSTRUCTIONS").toArray())
    File.writeTo(directory + "/references/checklist.md", "LAZY-REFERENCE".toArray())
    promptConfigureReadScopes(settings)
    let product = openProduct(config: ProductConfig(settingsRoot: settings, stateRoot: temporary + "/state", workspaceRoot: workspace,
        fixture: true, approvalMode: ApprovalMode.Yolo, distributionRoot: promptDistributionRoot())).value().getOrThrow()
    try {
        promptSelectSkillRoots(product)
        let first = promptSelectedContext(product, "$local-review")
        expect(promptContribution(first, "local-review").getOrThrow().content.contains("FROZEN-INSTRUCTIONS"), "actual approved body is frozen")
        File.writeTo(directory + "/SKILL.md", (header + "NEW-INSTRUCTIONS").toArray())
        expect(promptContribution(first, "local-review").getOrThrow().content.contains("FROZEN-INSTRUCTIONS"), "editing cannot mutate the existing snapshot")
        let explicit = product.request("unrelated", contextSnapshot: Some(first))
        try {
            expect(!explicit.initializeContext && product.client.start(explicit, { _ => () }).isOk(), "explicit immutable context bypasses automatic reads")
        } finally {
            retirePromptRequest(explicit)
        }
        expect(product.fixtureProbe.getOrThrow().withLastRequest159({ view => view.systemContains159("FROZEN-INSTRUCTIONS") }), "explicit context does not reload source")
        let second = promptSelectedContext(product, "$local-review")
        expect(promptContribution(second, "local-review").getOrThrow().content.contains("NEW-INSTRUCTIONS"), "later Run refreshes exact body")
        expect(promptReference(product, first, "local-review", "checklist.md", "automatic-reference") == "LAZY-REFERENCE", "lazy canonical read preserves old declaration")
        expect(promptContribution(first, "local-review").getOrThrow().references()[0].content.isNone(), "tool output does not mutate context snapshot")
        expect(!promptHasSelected(promptSelectedContext(product, "compute seven plus nine")), "unrelated task keeps no selection")
        let bytes = ArrayList<Byte>(); for (byte in header.toArray()) { bytes.add(byte) }; bytes.add(255)
        File.writeTo(directory + "/SKILL.md", bytes.toArray())
        let invalid = promptSelectedContext(product, "$local-review")
        expect(!promptHasSelected(invalid) && product.fixtureProbe.getOrThrow().withLastRequest159({ view => view.systemContains159("Review code changes") }),
            "bounded header metadata remains visible but observed invalid UTF8 body is not activated")
        File.writeTo(directory + "/SKILL.md", "---\nname: incomplete\ndescription: no delimiter".toArray())
        let incomplete = promptSelectedContext(product, "$local-review")
        expect(!promptHasSelected(incomplete), "unterminated frontmatter is not discoverable")
    } finally { product.close() }
}
