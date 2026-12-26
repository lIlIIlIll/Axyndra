package agent_core

import agent_domain.*
import agent_runtime.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ContextReadOwnerTests {
    @TestCase
    func cancellationRequiresMatchingRunEpochAndProjection(): Unit {
        let projection = InvocationContextProjection()
        let digest = contextReadProjectionDigest(projection)
        let run = RunId("cancelled-run")
        let active: ActiveRunControl159 = (ThreadId("thread"), SemanticTurnId("turn"), run, 7,
            RunState.Running, projection, LaneId("main"))
        let source = CancellationSource()
        @Assert(checkContextReadOwner(active, run, 7, digest, source.token).isOk())
        @Assert(source.cancel(reason: Some(CancellationReason(CancellationReasonKind.User,
            "run.cancelled", "operator stopped the run", cancelledAtMillis: agentUtcMillis()))))
        let failure = { id: RunId, epoch: Int64, expected: String =>
            match (checkContextReadOwner(active, id, epoch, expected, source.token)) {
                case Result.Err(error) => error
                case Result.Ok(_) => throw IllegalStateException("cancelled context read was admitted")
            }
        }
        let cancelled = failure(run, 7, digest)
        @Expect(cancelled.kind == AgentErrorKind.Cancelled)
        @Expect(cancelled.code, "run.cancelled")
        @Expect(cancelled.message, "operator stopped the run")
        for (error in [failure(RunId("other"), 7, digest), failure(run, 6, digest),
            failure(run, 7, modelPolicySha256Text("different projection"))]) {
            @Expect(error.kind == AgentErrorKind.Conflict)
            @Expect(error.code, "context.update_stale")
        }
    }
}
