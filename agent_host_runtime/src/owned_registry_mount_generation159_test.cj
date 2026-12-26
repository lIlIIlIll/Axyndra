package agent_host_runtime

import agent_domain.*
import agent_extension_runtime.{PluginPackageLaunchError, reserveNativeControlMetadata, nativeControlMetadataUsage113}
import std.unittest.*
import std.unittest.testmacro.*

private func tryCopyGrowth159(data: HostRegistryMountData159, bytes: Int64): Bool {
    try { data.reserveCopiedRuntimeBytes(bytes); true }
    catch (error: PluginPackageLaunchError) {
        if (error.code != "plugin.runtime_copy_capacity") { throw error }
        false
    }
}

// Use the production mount holder and both process-wide budgets.
@Test
class HostRegistryMountData159Tests {
    @TestCase
    func frozenRuntimeCopiesStayChargedUntilTheHostRetires(): Unit {
        let root = reserveNativeControlMetadata(65536)
        try {
            // The first derivation adds the root's own ledger header. Compare
            // the same single-owner ledger before and after dispatch.
            root.deriveRetainedLease().close()
            let baseline = root.retainedCustodyUsage113()[0]
            let data = hostRetainRegistryMountData159(root.deriveRetainedLease())
            let other = hostRetainRegistryMountData159(root.deriveRetainedLease())
            let mount = root.retainedCustodyUsage113()[0]
            let before = nativeControlMetadataUsage113()
            let copies = runtimeCopyCharge159()
            try {
                data.reserveCopiedRuntimeBytes(4096)
                @Expect(runtimeCopyCharge159(), copies + 16777216)
                data.reserveCopiedRuntimeBytes(9437184)
                other.reserveCopiedRuntimeBytes(67108864)
                let charged = copies + 2 * (4096 + 9437184 + 67108864)
                @Expect(runtimeCopyCharge159(), charged)
                @Expect(!tryCopyGrowth159(data, 83886080))
                data.returnedLaunch159()
                other.retiredDispatch159()
                @Expect(runtimeCopyCharge159(), charged)
                @Expect(nativeControlMetadataUsage113()[1], before[1])
                @Expect(nativeControlMetadataUsage113()[0], before[0])
                @Expect(root.retainedCustodyUsage113()[0], mount)
            } finally {
                data.returnedLaunch159(); data.retiredDispatch159()
                other.retiredDispatch159(); other.returnedLaunch159()
            }
            @Expect(runtimeCopyCharge159(), copies)
            @Expect(nativeControlMetadataUsage113()[1], before[1])
            @Expect(nativeControlMetadataUsage113()[0], before[0])
            @Expect(root.retainedCustodyUsage113()[0], baseline)
        } finally { root.close() }
    }

    @TestCase
    func fullCopyBudgetRefusesNewWorkerWithoutBorrowingLogicalCapacity(): Unit {
        let root = reserveNativeControlMetadata(65536)
        let held = hostRetainRegistryMountData159(root.deriveRetainedLease())
        let next = hostRetainRegistryMountData159(root.deriveRetainedLease())
        try {
            let logical = nativeControlMetadataUsage113()
            held.reserveCopiedRuntimeBytes(136 * 1024 * 1024)
            held.returnedLaunch159()
            @Expect(!tryCopyGrowth159(next, 1))
            @Expect(nativeControlMetadataUsage113()[1], logical[1])
            @Expect(nativeControlMetadataUsage113()[0], logical[0])
            held.retiredDispatch159()
            @Expect(tryCopyGrowth159(next, 1))
            @Expect(runtimeCopyCharge159(), 16777216)
        } finally {
            held.returnedLaunch159(); held.retiredDispatch159()
            next.returnedLaunch159(); next.retiredDispatch159()
            root.close()
        }
        @Expect(runtimeCopyCharge159(), 0)
    }

    @TestCase
    func concurrentMountGrowthCannotSpendTheSameCopyCapacityTwice(): Unit {
        let root = reserveNativeControlMetadata(65536)
        let first = hostRetainRegistryMountData159(root.deriveRetainedLease())
        let second = hostRetainRegistryMountData159(root.deriveRetainedLease())
        try {
            // Both hold a 16 MiB floor. Only one can grow to 256 MiB.
            first.reserveCopiedRuntimeBytes(1)
            second.reserveCopiedRuntimeBytes(1)
            let growth: Int64 = 128 * 1024 * 1024 - 1
            let attempt = spawn { => tryCopyGrowth159(first, growth) }
            let secondWon = tryCopyGrowth159(second, growth)
            let firstWon = attempt.get()
            @Assert(firstWon != secondWon)
            let winner = if (firstWon) { first } else { second }
            let loser = if (firstWon) { second } else { first }
            @Expect(runtimeCopyCharge159(), 272 * 1024 * 1024)
            @Expect(!tryCopyGrowth159(winner, 1))
            winner.returnedLaunch159()
            @Expect(!tryCopyGrowth159(loser, growth))
            winner.retiredDispatch159()
            @Expect(tryCopyGrowth159(loser, growth))
            @Expect(runtimeCopyCharge159(), 256 * 1024 * 1024)
        } finally {
            first.returnedLaunch159(); first.retiredDispatch159()
            second.returnedLaunch159(); second.retiredDispatch159()
            root.close()
        }
        @Expect(runtimeCopyCharge159(), 0)
    }

    @TestCase
    func launchReturnAloneKeepsDispatchShareAndTheOriginalPhysicalFloor159(): Unit {
        let before = nativeControlMetadataUsage113()
        let root = reserveNativeControlMetadata(65536)
        try {
            let payment = root.deriveRetainedLease()
            let data = hostRetainRegistryMountData159(payment)
            let held = root.retainedCustodyUsage113()
            let bankHeld = nativeControlMetadataUsage113()
            @Expect(held[2], 2)
            @Expect(bankHeld[1] >= before[1] + 16777216)
            data.returnedLaunch159()
            let custodyActual159b1 = root.retainedCustodyUsage113()
            let custodyExpected159b1 = held
            @Expect(custodyActual159b1[0], custodyExpected159b1[0])
            @Expect(custodyActual159b1[1], custodyExpected159b1[1])
            @Expect(custodyActual159b1[2], custodyExpected159b1[2])
            let custodyActual159b2 = nativeControlMetadataUsage113()
            let custodyExpected159b2 = bankHeld
            @Expect(custodyActual159b2[0], custodyExpected159b2[0])
            @Expect(custodyActual159b2[1], custodyExpected159b2[1])
            data.retiredDispatch159()
            let released = root.retainedCustodyUsage113()
            @Expect(released[0], held[0] - 16384 - 1024)
            @Expect(released[1], held[1])
            @Expect(released[2], 1)
            let custodyActual159b3 = nativeControlMetadataUsage113()
            let custodyExpected159b3 = bankHeld
            @Expect(custodyActual159b3[0], custodyExpected159b3[0])
            @Expect(custodyActual159b3[1], custodyExpected159b3[1])
            var refused = false
            try { let _ = data.deriveError159(65536) }
            catch (_: LogicalJsonPayloadError) { refused = true }
            @Expect(refused)
            // Repeated acknowledgments cannot retire the parent's last share.
            data.returnedLaunch159(); data.retiredDispatch159()
            let custodyActual159b4 = root.retainedCustodyUsage113()
            let custodyExpected159b4 = released
            @Expect(custodyActual159b4[0], custodyExpected159b4[0])
            @Expect(custodyActual159b4[1], custodyExpected159b4[1])
            @Expect(custodyActual159b4[2], custodyExpected159b4[2])
        } finally { root.close() }
        let custodyActual159b5 = nativeControlMetadataUsage113()
        let custodyExpected159b5 = before
        @Expect(custodyActual159b5[0], custodyExpected159b5[0])
        @Expect(custodyActual159b5[1], custodyExpected159b5[1])
    }

    @TestCase
    func dispatchCollectionWaitsForLaunchFrameAndIndependentErrorOutlivesBoth159(): Unit {
        let before = nativeControlMetadataUsage113()
        let root = reserveNativeControlMetadata(65536)
        let payment = root.deriveRetainedLease()
        let data = hostRetainRegistryMountData159(payment)
        let errorData = data.deriveError159(65536)
        try {
            let held = root.retainedCustodyUsage113()
            let bankHeld = nativeControlMetadataUsage113()
            @Expect(held[2], 3)
            data.retiredDispatch159()
            let custodyActual159b6 = root.retainedCustodyUsage113()
            let custodyExpected159b6 = held
            @Expect(custodyActual159b6[0], custodyExpected159b6[0])
            @Expect(custodyActual159b6[1], custodyExpected159b6[1])
            @Expect(custodyActual159b6[2], custodyExpected159b6[2])
            data.returnedLaunch159()
            let errorStillHeld = root.retainedCustodyUsage113()
            @Expect(errorStillHeld[0], held[0] - 16384 - 1024)
            @Expect(errorStillHeld[1], held[1])
            @Expect(errorStillHeld[2], 2)
            root.close()
            @Expect(errorData.retainedCustodyUsage113()[2], 1)
            let custodyActual159b7 = nativeControlMetadataUsage113()
            let custodyExpected159b7 = bankHeld
            @Expect(custodyActual159b7[0], custodyExpected159b7[0])
            @Expect(custodyActual159b7[1], custodyExpected159b7[1])
            // The copied diagnostic belongs to its own real consumer.
            errorData.close()
            let custodyActual159b8 = nativeControlMetadataUsage113()
            let custodyExpected159b8 = before
            @Expect(custodyActual159b8[0], custodyExpected159b8[0])
            @Expect(custodyActual159b8[1], custodyExpected159b8[1])
        } finally { errorData.close(); root.close() }
    }
}
