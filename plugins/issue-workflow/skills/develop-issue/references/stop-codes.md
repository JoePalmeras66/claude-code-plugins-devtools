# Stop reasons

For `AUTO`, the specific acceptance, replan and repair rows below take precedence over the general planner, package and merger rows; those general rows retain the `APPROVE` behavior. Likewise, the `AUTO` verify-loop rows below take precedence over the general verifier and fixer rows, which retain the `APPROVE` behavior.

| Stop | Reason |
|---|---|
| user rejects the plan (step 2) | `plan_rejected` |
| planner `BLOCKED`, `MISSING`/`MALFORMED` without continuation, invalid plan (step 2) | `plan_blocked` |
| planner continuations exhausted (step 2) | `planner_budget_exhausted` |
| `AUTO` planner reports `ACCEPTANCE_UNFULFILLABLE` (step 2) | `acceptance_unfulfillable` |
| `AUTO` capability preflight fails after selection (step 3) | `preflight_failed` |
| invalid configuration value (any step) | `invalid_configuration` |
| `AUTO` dialog not resolvable by policy resume or unknown runtime state (step 4c) | `runtime_dialog` |
| `AUTO` wait/stall budget or role runtime deadline exhausted through `role-recovery.sh` (step 4e.3) | `stalled` |
| `WORK PACKAGES: BLOCKED`, `waves` exit 3 (step 3) | `work_packages_blocked` |
| `AUTO` manifest still invalid after bounded replans (step 3) | `replan_budget_exhausted` |
| `IMPLEMENTATION_STATUS: BLOCKED`, turn or wait budget exhausted (step 4; APPROVE also uses this for second `exhausted`) | `implementation_blocked` |
| `AUTO` provider exhausted after the fallback (step 4e.5) | `provider_exhausted` |
| `AUTO` profile/gate refusal or role mismatch (section R.3, role-recovery invariant) | `runtime_invariant` |
| `MERGE_STATUS: BLOCKED` or a missing/malformed merge report (step 4b.6) | `merger_blocked` |
| `AUTO` merge still blocked or without verdict after bounded rebuilds (step 4b.6) | `merge_repair_exhausted` |
| `AUTO` verifier still without verdict after fresh retries (step 5) | `verifier_no_verdict` |
| `AUTO` fixer still blocked after fresh, fallback and replan (step 6) | `fix_blocked` |
| `AUTO` fix limit reached after bounded replans (step 6) | `fix_limit_reached` |
| `AUTO` acceptance criteria changed or PASS without every criterion (steps 5-6) | `verification_blocked` |
| dev server did not start (step 5) | `dev_server_failed` |
| `VERIFICATION: BLOCKED` (step 5) | `verification_blocked` |
| verifier produced no verdict (step 5) | `verifier_no_verdict` |
| `FIX_STATUS: BLOCKED` or a missing/malformed fix report (step 6) | `fix_blocked` |
| `max_fix_attempts` reached (step 6) | `fix_limit_reached` |
| `ci` mode: `wait-ci` exit 3 `not_configured` after `VERIFICATION: READY_FOR_CI` (Completion, AUTO) | `full_gate_missing` |
| `wait-ci` exit 5 `ci_unavailable`, or failed `ci-workflow.sh disable`, status or `local-gate` (Completion, AUTO) | `ci_unavailable` |
| CI, review or gate repair budget exhausted (Completion, `AUTO`) | `ci_recovery_exhausted` |
| a Herdr/provider runtime failure or a refused start (`gates_unenforceable`, profile codes) | `runtime_failure` |
| the user cancels a dialog or stops a wait | `user_cancelled` |

Every code in this table maps to exactly one class in `failure-taxonomy.json`; the `acceptance_unfulfillable` row is recorded only by `workflow-summary.sh unfulfillable`. The summary survives every cleanup; `herdr-context.sh cleanup` and `work-packages.sh cleanup` never delete it.
