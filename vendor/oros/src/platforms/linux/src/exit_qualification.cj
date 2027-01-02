package oros_linux

/* Replaced only in the source-bound qualification build. */
const ObserveLinuxExit: Bool = false
func noteCombinedShutdownFollower(): Unit {}
func holdStreamDestroy(_: Int32): Unit {}
func checkStreamDispatcherStart(_: CPointer<Unit>): Unit {}
func checkFileDispatcherStart(): Unit {}
func noteFileStartupRolledBack(): Unit {}
func checkStreamAuthorityPreparation(): Unit {}
func noteFileDriverReady(_: LinuxEngine): Unit {}
func noteCombinedStopped(): Unit {}
func recordStreamAllocationFailure(_: Exception): Unit {}
func noteStreamFault(_: Int64): Unit {}
func noteStreamNotifyFault(): Unit {}
func noteStreamTeardownCaller(): Unit {}
func noteStreamDestroyDone(): Unit {}
func noteStreamJoinPending(): Unit {}
