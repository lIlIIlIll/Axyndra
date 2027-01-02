package oros_linux

import oros.io.EngineLimits
import std.net.TcpSocket

/* Replaced only in the source-bound qualification build. */
const ObserveProcess: Bool = false
func noteProcessDescriptor(_: Int64, _: Int32): Unit {}
func noteProcessDiscard(_: Int32, _: Int32): Unit {}
func checkProcessAttachment(_: Int64, _: Int32): Unit {}
func noteProcessReap(): Unit {}
func noteProcessBeforeCommit(_: Bool): Unit {}
func noteProcessAfterCommit(_: Bool): Unit {}
func noteProcessStagesSnapshotted(): Unit {}
func noteToolBeforeSubmit(): Unit {}
func noteProcessCaptureTaskExited(): Unit {}
func noteProcessBeforeCaptureExit(): Unit {}
func noteProcessBeforeReferenceReturn(): Unit {}
func checkProcessChildrenAllocation(): Unit {}
func noteProcessRollback(_: Int64, _: Int64, _: Bool): Unit {}
func noteProcessShutdownCaller(): Unit {}
func noteProcessAdmissionFenced(): Unit {}
func noteProcessWakeSample(_: CPointer<Unit>, _: TcpSocket): Unit {}
func noteProcessDispatchEnded(): Unit {}

/* Shipping keeps the caller's own reservation: this choice is never disguised
 * as a tuning knob, so an operator's limits are used exactly as given. */
func processIOCapacity(defaults: EngineLimits): EngineLimits { defaults }
