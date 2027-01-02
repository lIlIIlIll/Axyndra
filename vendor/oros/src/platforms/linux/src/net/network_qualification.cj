package oros_linux.net

/* Replaced only in the source-bound qualification build. */
const ObserveNetworkFences: Bool = false
func noteNetworkEndpointFenced(): Unit {}
func noteNetworkEndpointCloseFollower(): Unit {}

/*
 * The staged-shutdown window exists so a qualification run can prove that an
 * acquisition which is charged but not submitted still withdraws under a fence.
 * Shipping never holds one: the window closes immediately, so an ordinary
 * acquisition is never delayed by an observation point.
 */
func holdStagedShutdown(): Unit {}

/* Shipping has no fence observer, so the notification has nothing to report. */
func noteNetworkShutdownFenced(): Unit {}

/*
 * Connect/accept hand-off observation. Shipping never arms a stage, so the
 * hand-off runs straight through: the guard is a constant-folded `false`.
 */
const ObserveHandOffStages: Bool = false
func handOffPark(_: Int32, _: Int32): Unit {}
func noteHandOffAbandon(_: Bool): Unit {}

/* The dispatcher's park, submission and EOF observations have no witness. */
func noteNetworkHintPark(): Unit {}
func noteNetworkHintEof(): Unit {}
func noteNetworkRequestSubmitted(): Unit {}

/*
 * Registry witness. Shipping has no observation point here: the park closes
 * immediately and neither record callback has anything to report.
 */
func holdSubmittedBeforeReturn(): Unit {}
func noteNetworkRecordObserved(_: Bool): Unit {}
func noteNetworkRecordUnregistered(): Unit {}

/* A refused submission's rollback has no witness in shipping. */
func noteNetworkRefusalRollback(_: Bool, _: Int64): Unit {}
func noteNetworkHintRead(): Unit {}
func noteNetworkManagedWait(_: Bool, _: Int64, _: Int64): Unit {}
func readNetworkHintForQualification(read: () -> Int64): Int64 { read() }
func noteNetworkShutdownFollower(): Unit {}
func checkNetworkStorageForQualification(_: String): Unit {}
