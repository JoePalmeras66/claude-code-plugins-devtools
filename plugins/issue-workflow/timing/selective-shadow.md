<!-- selective-eval:start -->
# Selective shadow evaluation

| Measure | Before | After |
|---|---:|---:|
| Test count | 40 | 30 |
| Coverage (caught / failures) | 19/19 | 19/19 |
| Selected share of tests | 100% | 75% |
| Full-gate runs | 20 | 20 |

median: middle per-test duration in milliseconds
p95: 95th-percentile per-test duration in milliseconds

| Test class | Before median ms | Before p95 ms | After median ms | After p95 ms |
|---|---:|---:|---:|---:|
| unit | 170 | 310 | 175 | 310 |
| integration | 460 | 236302 | 460 | 236302 |
| end-to-end | 630 | 236426 | 615 | 236426 |

| Outcome | Count |
|---|---:|
| False negatives | 0 |
| Escalations | 3 |
| Mutations detected | 5 |
| Mutations undetected | 0 |
<!-- selective-eval:end -->

## Rollout

The quality criteria are zero false negatives in the critical matrix, escalation of every unknown, missing-metadata and flake case, detection of every inventory mutation, and no skipped full gate. This fixture run meets those criteria; it does not authorize deployment for a project.

Rollout: not approved

A project can opt in after its own shadow runs pass `selective-shadow.sh aggregate`. Set `CLAUDE_ISSUE_SELECTIVE_MODE=active` in that project's `.claude/settings.json`. To roll back, set the mode to `shadow` or `off`; no other change is needed.
