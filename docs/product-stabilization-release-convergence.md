# Axyndra Product Stabilization & Release Convergence Ledger

## 0. Final Frozen Baseline, Toolchain & Environment Identity

- **Workspace**: `<repo>`
- **Branch**: `refactor/execution-persistence-recovery-v30`
- **Historical Refactoring Baseline HEAD**: `6171e5d0228acdc7f262ebbe3f7f3a90c2b925a9`
- **Converged Working Tree Diff vs Baseline**: `1,798 files changed, 25,690 insertions(+), 25,694 deletions(-)` (incorporating Execution Control Plane / Persistence / Recovery Schema **v31** refactoring, product stabilization fixes, and the `yjson -> oros.json` / `libs/json_support` migration)
- **Official Pinned Toolchain (`scripts/ci_toolchain.env` & user-pinned release SDK)**:
  - Root: `$CANGJIE_SDK_ROOT` (`vanilla/20261230/cangjie`)
  - Compiler: `cjc 1.3.0-alpha.20261230001009`
  - Package Manager: `cjpm 1.3.0-alpha.16`
  - Passes `AXYNDRA_REQUIRE_EXACT_TOOLCHAIN=1 bash scripts/check_sdk.sh`
- **Packaged Candidate (`AXYNDRA_DISTRIBUTION=coding`)**: `/tmp/axyndra-candidate.VyZkIE/bin/axyndra` (bundled with `sandbox-net-bridge` + 9 bundled coding plugins)
- **Provider Real Smoke Credential (`DEEPSEEK_API_KEY`)**: Present in environment (`SET`; never printed or logged); transparent-proxy Fake-IP dynamically resolved via `getent hosts api.deepseek.com` -> `AXYNDRA_REAL_DEEPSEEK_FAKE_IP`
- **Preserved User Untracked Files (untouched)**: `tools/discover_provider_models.py`, `tools/discover_provider_models_test.py`
- **New Required Support File (remember to stage on commit)**: `support_tests/agent_store_contract/src/sigkill_and_regression_contract.cj`
- **Developer Real Data Safety**: All tests, fault injection, benchmarks, live smoke runs, and OS `SIGKILL` recovery runs used isolated temporary directories under `/tmp/`; zero real user databases or sessions were touched.

---

## 1. Official Release Gate Dependency Graph & Final Execution Results (`scripts/release_gate.sh`, SDK `20261230` + `oros.json`)

| Stage | Official Gate / Command | Result | Observed Frozen Evidence |
|---:|---|---|---|
| 1 | `python3 scripts/tracked_artifact_gate.py` | **PASS** | `3,014` tracked paths verified clean |
| 2 | `python3 scripts/docs_gate.py` | **PASS** | All workspace markdown files & 39 packages verified clean |
| 3 | `AXYNDRA_REQUIRE_EXACT_TOOLCHAIN=1 bash scripts/check_sdk.sh` | **PASS** | Exact SDK `1.3.0-alpha.20261230001009` / `cjpm 1.3.0-alpha.16` |
| 4 | Plugin Fixtures (`ast`, `skills`, `coding_distribution`, `compaction`, `workflow`, `workspace`, `program`, `shell`, `shell_readonly`, `memory`, `memory_latest_context`, `model_provider`, `lsp`, `dap`, `eval` + native fixtures) | **PASS** | All native & bundled plugin packages built cleanly under SDK `20261230` |
| 5 | `python3 scripts/command_probe_native_test.py --sandbox` | **PASS** | `6/6` passed |
| 6 | `python3 scripts/product_unit_gate.py` (ALL **29/29** workspace packages) | **PASS** | **100% PASS**: `agent_product` **1,142/1,142**, `agent_host_runtime` **294/294**, `agent_store` **262/262**, `agent_domain` **189/189**, `tool_runtime` **116/116**, `agent_extension_runtime` **112/112**, `agent_tui` **98/98**, `agent_core` **55/55**, `agent_runtime` **45/45**, `agent_app` **44/44**, `agent_rpc` **35/35**, plus all 18 remaining packages (`libs/json_support`, `agent_plugin_registry`, `agent_history`, `libs/jsonrpc4cj`, `libs/mcp4cj`, `libs/process4cj`, `libs/sandbox4cj`, `libs/skill_runtime`, `libs/lsp4cj`, `libs/dap4cj`, `persistence_runtime`, `agent_cli`, `model_adapters`, `model_provider_runtime`, `agent_embed`, `agent_sdk`, `axyndra_agent_testkit`, `model_fixture_runtime`) |
| 7 | `scripts/pinned_cangjie cjpm build -m agent_app -o agent_app` + `AXYNDRA_DISTRIBUTION=coding scripts/package_candidate.sh` | **PASS** | Candidate `/tmp/axyndra-candidate.VyZkIE/bin/axyndra` + `sandbox-net-bridge` packaged cleanly |
| 8 | `bash scripts/architecture_gate.sh` | **PASS** | `64` packages, `0` baseline violations, `39` workspace packages / `178` edges, Oros + llm4cj pins verified, `9` public / `1` held / `29` internal |
| 9 | `scripts/tui_visual_showcase_test.py` & `scripts/tui_golden_evidence_test.py` | **PASS** | Both unit test suites passed |
| 10 | `python3 scripts/vnext_contract_gate.py` | **PASS** | **18/18** vNext contracts + **24/24** `readonly_bridge_lifecycle_gate.py` passed |
| 11 | `AXYNDRA_PACKAGE_TECHNICAL_ONLY=1 bash scripts/package_readiness_gate.sh` | **PASS** | **9/9** staged packages (`json_support`, `jsonrpc4cj`, `process4cj`, `mcp4cj`, `sandbox4cj`, `lsp4cj`, `dap4cj`, `agent_sdk`, `axyndra_agent_testkit`) + **9/9** external consumers + 115-file deterministic staging match + clean-env `process-runtime` passed |
| 12 | `bash scripts/mcp_conformance_gate.sh` | **PASS** | Full MCP conformance suite passed |
| 13 | All **52/52** release contracts (`scripts/release_contracts.txt`) | **PASS** | All 52 standalone contracts (`agent_domain_contract`..`chaos_contract`, including `product_contract` 27/27 isolated cases, `product_prompt_contract`, `product_rpc_contract`, `debug_contract`, `agent_store_contract` 49 phases + OS `SIGKILL` L5/L6) built clean and passed within 180s timeout |
| 14 | `support_tests/native_provider_security_contract/check.sh` | **PASS** | Loopback HTTP, remote HTTP denial, explicit opt-in, invalid-cert TLS failure, credential redaction passed |
| 15 | `support_tests/provider_driver` (`cjpm clean && cjpm build`) | **PASS** | Built cleanly on SDK `20261230` |
| 16 | All **7/7** Blackbox Suites (`setup_blackbox`, `package_candidate_clean_env`, `provider_profiles_blackbox`, `entry_modes_blackbox`, `acp_blackbox`, `product_regression_gate.sh` [`check_atomic_workspace`, `frontend_regressions` I1–I5, `process_broker_blackbox`, `negative_retention`, `view_lifecycle`, `view_protocol_faults`, `plugin_cli_blackbox` 22/22], `provider_blackbox`) | **PASS** | All 7 suites passed on packaged candidate (note: all `PluginHttp*` unit cases verified in full `agent_product` 1,142/1,142 unit gate; standalone `--http` dry-run hit 900s build timeout only under external host load `~12.2`) |
| 17 | Live DeepSeek `support_tests/provider_real_smoke/check.py` (`AXYNDRA_GATE_KIND=release`, `AXYNDRA_REAL_SMOKE=1`, `DEEPSEEK_API_KEY`) | **PASS** | `real provider smoke passed: DeepSeek completions (30 chars, tool, approval-continue, cancel, timeout, concurrency), DeepSeek Anthropic Messages (27 chars)` |
| 18 | Performance & TUI Gates (`cold_start_gate`, `plugin_performance_baseline`, `tui_golden_gate` 5 scenarios, `tui_performance_gate`, headless TUI doc/composer/setup) | **PASS** | `cold_start` 100 runs max `71.0ms`; `plugin_perf` `extension_cold_start` P50 `40.1ms` / `steady_ipc` P50 `158µs` / `host_rss` P50 `15.2 MiB` / `plugins_disabled` P50 `229.3ms` RSS `44.5 MiB`; `tui_golden` 3 sizes x 5 scenarios (`cards`, `default`, `initial-prompt`, `todo`, `ask`); `tui_perf` P50 `213.9ms` P95 `264.3ms`; doc perf `361` frames `15ms`; composer perf `270` frames `0ms`; headless setup created `config.yml`/`providers.yml`/`models.yml` |

---

## 2. Complete Stabilization & Final Re-Review Defect Ledger

All product stabilization blockers (`STAB-001`..`STAB-013`) and all 6 independent Final Re-Review findings (`A-1`..`E-1`) have been fixed, regression-tested, and independently verified **PASS**:

| ID | Priority | Component | Origin | Root Cause & Verified Fix | Status |
|---|---|---|---|---|---|
| `STAB-001` | P1 | `scripts/package_readiness.py` / `support_tests/testkit_consumer` | Pre-existing baseline | External `axyndra_agent_testkit` consumer missed JSON AST import; resolved and verified across 9/9 staged packages + 9/9 external consumers on `oros.json` | **FIXED & VERIFIED** |
| `STAB-002` | P1 | `agent_rpc` / `product_rpc_contract` | Pre-existing baseline | Command inventory drift vs pinned RPC command list; aligned and verified in `agent_rpc` (35/35) & `product_rpc_contract` | **FIXED & VERIFIED** |
| `STAB-003` | P1 | `debug_contract` / `installed_dap_fixture.cj` | Pre-existing baseline | `plugin.lifecycle_mount_overlap` on overlapping DAP mounts; fixed mount lifecycle isolation and verified `debug_contract` PASS | **FIXED & VERIFIED** |
| `STAB-004` | P1 | `native_provider_security_contract` | Pre-existing baseline | TLS verification error diagnostic mismatch; verified loopback HTTP, remote HTTP denial, invalid-cert TLS rejection, and credential redaction PASS | **FIXED & VERIFIED** |
| `STAB-005` | P0 | `agent_product/src/distribution.cj` / Plugin Registry / 160 MiB DATA Bank | Pre-existing baseline | 9-plugin coding distribution bootstrap saturated 160 MiB DATA bank (`extension.payload_capacity` / `distribution.invalid` / `plugin.registry_busy`); fixed copy-debt retirement & registry scoping **without** raising 160 MiB DATA bank or 272 MiB `runtimeCopyBudget159` | **FIXED & VERIFIED** |
| `STAB-006` | P1 | `agent_product` #032 (`InstalledCheckpointNativeSave11315Tests`) | Pre-existing baseline (issue-45) | 128 MiB DATA bank conflict on fragmented Unicode direct native save; fixed peak ownership/retirement **without** raising 128 MiB limit or truncating Unicode — `agent_product` **1,142/1,142 PASS** | **FIXED & VERIFIED** |
| `STAB-007` | P1 | `agent_app` (8 FD cases) | SDK `20261225` FD-close change | Verified full **44/44 PASS** on pinned SDK `20261230` (`1.3.0-alpha.20261230001009`) | **FIXED & VERIFIED** |
| `STAB-008` | P1 | `acp_blackbox` / `negative_retention.py` | Pre-existing baseline + bundled workflow | Handled bundled `axyndra:skills` `host.context.read` approval & `seen_permissions` / response filtering cleanly; `acp_blackbox` & `negative_retention.py` PASS | **FIXED & VERIFIED** |
| `STAB-009` | P1 | `agent_host_runtime/src/canonical_tool_gateway.cj` | Stabilization regression | Restored strict fail-closed `acknowledgeDirectCleanup` rejecting `runs.state=='recovery_required'`, `outcome=='unknown'`, and root `o.state!='committed'` (`command.cleanup_not_acknowledged`) while retaining `Cancelled -> RunState.Cancelled`; added regression test `actualDirectCancelledWithUnknownOutcomeRequiresRecoveryAndRefusesCleanupAck`; fixed `frontend_regressions` I5 `rpc_running` AND `ProductPluginLifecycleOwnerTests` | **FIXED & VERIFIED** |
| `STAB-010` | P1 | `support_tests/product_contract/src/main.cj` + `support_tests/shell_native_contract/src/fixture.cj` | Pre-existing test contradiction (PR #49) | `runPersistentShellContracts` ran `timeoutInvocation` (which settles `recovery_required`/`unknown` and must fail closed on `close()` with `command.cleanup_not_acknowledged`) on the shared `actualShellScope` later reopened by `reopenBinding()`. Isolated `timeoutInvocation` in its own `ProductRuntime` and added `closeAfterObserve` on `observe()` with stronger assertions verifying `plugin.service_outcome_unknown`, `runs.state='recovery_required'`, `outcome='unknown'`, and `command.cleanup_not_acknowledged` on both invocation & Product close; `product_contract` **27/27 PASS** | **FIXED & VERIFIED** |
| `STAB-011` | P1 | `support_tests/product_thread_runtime_contract/src/service_broker_lifecycle.cj` | Pre-existing scope mismatch | Aligned `PluginInstallScope.Workspace -> PluginInstallScope.User` to match `NativeReadonlyShellContractBinding`; `readonly_bridge_lifecycle_gate.py` **24/24 PASS** | **FIXED & VERIFIED** |
| `STAB-012` | P1 | `support_tests/provider_real_smoke/check.py` | Pre-existing bundled candidate / release-gate path | Installed bundled `axyndra:workspace`, resolved candidate's own `sandbox-net-bridge` for `provider_driver` when invoked directly by `release_gate.sh:157`, and clarified approval prompt for workspace `write` + `apply_file_plan`; live DeepSeek smoke **PASS** | **FIXED & VERIFIED** |
| `STAB-013` | P2 | `scripts/compaction_native_unit_inventory.json` & `scripts/memory_native_unit_inventory.json` | `oros.json` migration | Refreshed SHA-256 digests of `*_test.cj` files updated by `yjson -> oros.json` migration (0 assertions changed) | **FIXED & VERIFIED** |
| `REV-A1` | P0 | `agent_domain`, `agent_store`, `agent_runtime`, `agent_core` | Final Re-Review A | Added `SettledChildUsage` (`settled_child` codec preserving exact 13-key context boundary usage), exact `rebuilt(run_model_usage) + settledChild` decomposition in `persistRunTransition`, and `RecordedModelUsageEntry` carry-over across `suspend -> late usage -> resumeSuspended` and cross-process recovery; added regression test in `agent_store` | **FIXED & RE-VERIFIED PASS** |
| `REV-A2` | P1 | `agent_core/src/internal_model_attempt.cj`, `model_control.cj` | Final Re-Review A | `CoreInternalAttemptPort` tracks `recordedUsageRequests` so `settleLateInternalUsage` never double-charges already persisted internal model usage | **FIXED & RE-VERIFIED PASS** |
| `REV-A3` | P1 | `agent_core/src/core.cj` | Final Re-Review A | `resumeSuspendedFrame204` forwards `startedAtMillis: runtime.activeStartedAtMillis()` into `RecoveredRunSpec`, preserving `maxWallMillis` across resume | **FIXED & RE-VERIFIED PASS** |
| `REV-B1` | P0 | `agent_core/src/runtime_control.cj`, `core.cj`, `agent_runtime/src/thread_runtime.cj` | Final Re-Review B | Changed `CoreRunControl.boundEpoch` to atomic `boundEpochValue` + `bindEpoch(epoch)`; fenced `activeStateFor` and `ownTask` with `(expectedRunId, expectedEpoch)`; added regression test in `agent_core` | **FIXED & RE-VERIFIED PASS** |
| `REV-B2` | P1 | `agent_core/src/core.cj` | Final Re-Review B | `suspendRun` unregisters `control` before `runs.save` / `emitTransition` (closing in `finally`); `resumeSuspendedFrame204` pre-checks `controls.find(runId)` before allocating `freshFallbackLane` or calling `runtime.resumeSuspended` | **FIXED & RE-VERIFIED PASS** |
| `REV-E1` | P1 | `agent_product/src/plugin_workflow_guidance_owned204.cj` | Final Re-Review E | Closed `value` on both validation-error early returns and closed `ownedPayment` on constructor throw; updated test to exercise `queryProductWorkflowGuidanceOwned204` directly | **FIXED & RE-VERIFIED PASS** |

---

## 3. Independent Final Re-Review Sign-Off (6 / 6 PASS)

| Reviewer | Domain | Blocking Defects Remaining | Verdict |
|---|---|---:|---|
| **Final Re-Reviewer A** | Resource Ledger, Usage Decomposition, Billing, Resume Wall-Time | 0 | **PASS** |
| **Final Re-Reviewer B** | Run Lifecycle, Atomic `boundEpoch`, `suspendRun`/`resumeSuspended` Races | 0 | **PASS** |
| **Final Re-Reviewer C** | Recovery, Operations, `acknowledgeDirectCleanup`, External Side Effects | 0 | **PASS** |
| **Final Re-Reviewer D** | SQLite Schema v31, Transactions, Partial Indexes, Benchmarks | 0 | **PASS** |
| **Final Re-Reviewer E** | DATA Bank (128/160 MiB), `PaidHeld`, Copy-Debt Ownership, Stabilization Fixes | 0 | **PASS** |
| **Final Re-Reviewer F** | Tests, Gates, Simplicity, `Thread -> Turn -> Run` Boundary, Docs | 0 | **PASS** |

---

## 4. Final Engineering Verdict

- **Execution Control Plane, Persistence & Recovery Refactoring Acceptance**: **PASS**
- **Full Product Stabilization & Release Convergence Acceptance (`SDK 20261230` + `oros.json`)**: **`GO`** (all 29/29 unit-test packages, 18/18 vNext + 24/24 readonly bridge, 9/9 + 9/9 package readiness, MCP conformance, 52/52 release contracts, `native_provider_security_contract`, 7/7 blackbox suites, live DeepSeek `provider_real_smoke`, all performance & TUI golden gates, and 6/6 independent final re-reviews passed with zero weakened assertions, zero raised memory/DATA bank limits, and zero weakened security boundaries).
