package oros.io

/* Shipping hosts allocate each operation normally; there is no refusal hook. */
class OnDemandStorage <: CompletionStorage {
    public func prepare(): Unit {}
}

/* Constant-folded out of the shipping host. */
const ObserveQualificationLedger: Bool = false
func installQualificationLedger(_: () -> (Int64, Int64, Bool)): Unit {}
func recordQualificationSlotRefusal(_: Int64, _: Int64, _: Int64): Unit {}
func recordQualificationBudgetRefusal(_: String, _: Int64, _: Int64, _: Int64): Unit {}
func recordQualificationAttach(): Unit {}
func recordQualificationInvoke(): Unit {}
