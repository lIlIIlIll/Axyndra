package product_contract

import std.collection.*
import std.env.*
import std.fs.*
import std.io.*
import std.sync.*
import process4cj as process

// Original Native Registry aliases retain their paid high-water mark. Each
// scenario therefore runs a whole real process lifetime, without resetting
// its bank, changing its quota or substituting a cleanup acknowledgement.
func runPlanExecutionProductContracts(parent: String): Unit {
    for (mode in ["primary", "drain", "unknown", "revision", "process-scope", "native-shell-refusal", "request-custody"]) {
        planProductRunCaseProcess204(mode, parent)
    }
}

private class PlanProductBatchState204 {
    let lock = Mutex()
    var nextIndex: Int64 = 0
    var firstError: ?Exception = None<Exception>
}

func planProductRunCaseBatch204(cases: Array<String>, parent: String, maxConcurrency!: Int64 = 4): Unit {
    if (cases.isEmpty()) { return }
    let workerCount = if (maxConcurrency < 1) { 1 } else if (maxConcurrency > cases.size) { cases.size } else { maxConcurrency }
    let state = PlanProductBatchState204()
    let workers = ArrayList<Future<Unit>>()
    for (_ in 0..workerCount) {
        workers.add(spawn {
            while (true) {
                var selected: ?String = None<String>
                state.lock.lock()
                try {
                    if (state.firstError.isNone() && state.nextIndex < cases.size) {
                        selected = Some(cases[state.nextIndex])
                        state.nextIndex += 1
                    }
                } finally { state.lock.unlock() }
                match (selected) {
                    case Some(mode) =>
                        try {
                            planProductRunCaseProcess204(mode, parent)
                        } catch (error: Exception) {
                            state.lock.lock()
                            try {
                                if (state.firstError.isNone()) { state.firstError = Some(error) }
                            } finally { state.lock.unlock() }
                        }
                    case None => break
                }
            }
        })
    }
    for (worker in workers) { worker.get() }
    match (state.firstError) {
        case Some(error) => throw error
        case None => ()
    }
}

func planProductWorkerMode204(): ?String {
    match (getVariable("AXYNDRA_PLAN_PRODUCT_CASE204")) {
        case Some(value) =>
            if (!["primary", "drain", "unknown", "revision", "process-scope", "native-shell-refusal", "request-custody",
                "tool-contracts", "eval-contracts", "process-remediation", "approval-classification",
                "application-contracts", "application-modes", "application-agents", "process-hub", "guarded-hub-process", "guarded-and-async", "guarded-task", "async-task",
                "subagent-cancellation", "session-lifecycle", "hybrid-compaction", "session-archive-reset",
                "network-and-session-catalog", "ai-approval", "child-authority",
                "child-failure-cancel", "child-approval-output", "child-approval-cancel-ai", "child-approval-cancel-manual"].contains(value)) {
                throw IllegalArgumentException("unknown product plan contract case") }
            Some(value)
        case None => None<String>
    }
}

func planProductWorkerMain204(mode: String): Int64 {
    let parent = getVariable("AXYNDRA_PLAN_PRODUCT_ROOT204").getOrThrow()
    let useExactRoot = (getVariable("AXYNDRA_PLAN_PRODUCT_EXACT_ROOT204") ?? "") == "1"
    let root = if (useExactRoot) { parent } else { Directory.createTemp(parent).toString() }
    var complete = false
    try {
        match (mode) {
            case "primary" => runPlanExecutionPrimaryContract204(root)
            case "drain" => runPlanHardBudgetDrainContract(root)
            case "unknown" => runPlanUnknownMutationStopsContract(root)
            case "revision" => runPlanRevisionControlContract(root)
            case "process-scope" => runPlanProcessScopeContract(root)
            case "native-shell-refusal" => runPlanNativeShellRefusalContract(root)
            case "request-custody" => runPlanRequestCustodyProductContract204(root)
            case "tool-contracts" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runToolContracts(root)
            case "eval-contracts" => runIsolatedEvalContracts(root)
            case "process-remediation" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runProcessRemediationContracts(root)
            case "approval-classification" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runWriteApprovalClassificationContracts(root)
                runReadApprovalClassificationContracts(root)
            case "application-contracts" =>
                prepareContractFiles(root)
                runApplicationContracts(root)
            case "application-modes" =>
                prepareContractFiles(root)
                runApplicationModesContracts(root)
            case "application-agents" =>
                prepareContractFiles(root)
                runApplicationAgentsContracts(root)
            case "process-hub" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runProcessHubProcessContract(root, runGuardedSubprocess: useExactRoot)
            case "guarded-hub-process" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runGuardedProcessHubContract(root)
            case "guarded-and-async" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runGuardedAndAsyncContracts(root)
            case "guarded-task" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runGuardedTaskContract(root)
            case "async-task" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runAsyncTaskContract(root)
            case "subagent-cancellation" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runSubagentCancellationProcessContract(root)
            case "session-lifecycle" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runSessionLifecycleProcessContract(root, runNestedSubprocesses: useExactRoot)
            case "hybrid-compaction" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runHybridCompactionSummaryContracts(root)
            case "session-archive-reset" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runSessionArchiveResetProcessContract(root)
            case "network-and-session-catalog" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runNetworkApprovalProductContracts(root)
                runSessionCatalogContracts(root)
            case "ai-approval" =>
                if (!useExactRoot) { prepareContractFiles(root) }
                runAiApprovalContracts(root)
                runApprovalReviewerFailureContracts(root)
            case "child-authority" => runChildAuthorityContracts(root, runSubprocesses: useExactRoot)
            case "child-failure-cancel" => runChildFailureAndCancellationContract(root)
            case "child-approval-output" => runChildApprovalOutputContract(root)
            case "child-approval-cancel-ai" => runChildApprovalCancellationContract(root, true)
            case "child-approval-cancel-manual" => runChildApprovalCancellationContract(root, false)
            case _ => throw IllegalArgumentException("unknown product plan contract case")
        }
        complete = true
    } finally { if (complete && !useExactRoot) { let _ = removeIfExists(root, recursive: true) } }
    if (!useExactRoot) { println("product-plan-process case=" + mode + " completed=true") }
    0
}

func productRunContractProcess204(mode: String, root: String): Unit {
    planProductRunCaseProcess204(mode, root, exactRoot: true)
}

func planProductRunCaseProcess204(mode: String, parent: String, exactRoot!: Bool = false): Unit {
    let environment = HashMap<String, String>()
    for ((name, value) in getVariables()) {
        if (name != "AXYNDRA_PRODUCT_CONTRACT_SCOPE") { environment[name] = value }
    }
    environment["AXYNDRA_PLAN_PRODUCT_CASE204"] = mode
    environment["AXYNDRA_PLAN_PRODUCT_ROOT204"] = canonicalize(Path(parent)).toString()
    if (exactRoot) { environment["AXYNDRA_PLAN_PRODUCT_EXACT_ROOT204"] = "1" }
    else { let _ = environment.remove("AXYNDRA_PLAN_PRODUCT_EXACT_ROOT204") }
    var output: ?Future<Array<Byte>> = None<Future<Array<Byte>>>
    var error: ?Future<Array<Byte>> = None<Future<Array<Byte>>>
    var code: Int64 = -1
    var stdout: Array<Byte> = []
    var stderr: Array<Byte> = []
    var waited = false
    let child = process.startProcess(process.ProcessCommand(canonicalize(Path("/proc/self/exe")).toString(),
        workingDirectory: canonicalize(Path(".")).toString(), environment: environment, maxOutputBytes: 16384))
    try {
        // Reader construction is inside the same physical child cleanup
        // frame. A second-spawn failure must join the first real reader too.
        output = Some(spawn { planProductDrainPipe204(child.stdout) })
        error = Some(spawn { planProductDrainPipe204(child.stderr) })
        code = child.wait().code
        waited = true
    } finally {
        try {
            if (!waited) {
                // This is the fixture's actual child process, not a business
                // operation or a synthetic completion acknowledgement.
                try { let _ = child.terminate(force: true) }
                finally { let _ = child.wait() }
            }
        } finally {
            try { match (output) { case Some(value) => stdout = value.get(); case None => () } }
            finally {
                try { match (error) { case Some(value) => stderr = value.get(); case None => () } }
                finally { child.close() }
            }
        }
    }
    if (code != 0) {
        println(String.fromUtf8(stdout).replace(parent, "<fixture>"))
        println(String.fromUtf8(stderr).replace(parent, "<fixture>"))
    }
    expect(code == 0, "independent real Product contract process " + mode + " completed with status " + code.toString())
    if (!exactRoot) { println("product-plan-process case=" + mode + " joined=true") }
}

private func planProductDrainPipe204(stream: InputStream): Array<Byte> {
    let buffer = Array<Byte>(4096, repeat: 0)
    let output = ArrayList<Byte>()
    while (true) {
        let count = stream.read(buffer)
        if (count <= 0) { break }
        for (index in 0..count where output.size < 16384) { output.add(buffer[index]) }
    }
    output.toArray()
}
