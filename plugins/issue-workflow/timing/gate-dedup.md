# Gate deduplication timing

## Method

Domain: selection; 6 real low-cost repository test files from the inventory. Three runs per variant, identical file set. Each run builds focused tasks, decides the local gate, proves deduplication, runs tasks and the full gate, and checks evidence. The on variant applies proof before tasks and reconciles after the gate. Executed counts come from task logs and gate PASS records; assertions count `ok -` lines in each execution log. Median is the middle run; p95 is the nearest-rank third run. Wall time covers the full chain.

## Environment

OS: MINGW64_NT-10.0-20348; Bash: 5.3.9(1)-release; jq: jq-1.8.2; jobs: 2; LC_ALL: C.

## Revision

HEAD: 461e08b17bedfdf41f874bc20e6d74a180dbdb0e

| Variant | Run | Executed | Assertions | Wall ms |
|---|---:|---:|---:|---:|
| off | 1 | 12 | 204 | 352749 |
| off | 2 | 12 | 204 | 333895 |
| off | 3 | 12 | 204 | 329020 |
| on | 1 | 6 | 102 | 177627 |
| on | 2 | 6 | 102 | 178249 |
| on | 3 | 6 | 102 | 178113 |

EXECUTED_off: 12
EXECUTED_on: 6
ASSERTIONS_IDENTICAL: yes
MEDIAN_MS_off: 333895
P95_MS_off: 352749
MEDIAN_MS_on: 178113
P95_MS_on: 178249
RESULT: SAVING 46.7%

## Rollback

Set `CLAUDE_ISSUE_GATE_DEDUP=off` to restore focused-task execution followed by the full gate.
