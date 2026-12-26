package agent_product

import agent_domain.*

// Called only after the Native physical process and stream helpers returned.
// The start cell owns the original token and records return of the actual
// gateway release. Releasing the handle's copy alone leaves the cell held.
func releaseDirectOwnedNetwork180(cell: DirectOwnedStartCell180): Result<Unit> {
    cell.releaseAfterActualOpenedJoin180()
    Result.Ok(())
}
