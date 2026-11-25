| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| AC-1 | AC-1 | command | sleep 0.3; echo 'PASS ac-1' | - | no |
| AC-2 | AC-2 | command | sleep 0.3; echo 'PASS shared-check'; echo 'ok shared-check' | - | no |
| AC-3 | AC-3 | command | sleep 0.3; echo 'PASS shared-check'; echo 'ok shared-check' | - | no |
| SEL-001 | SEL-001 | command | sleep 0.2; echo 'ok sel-001' | - | no |
| SEL-002 | SEL-002 | command | sleep 0.2; echo 'PASS sel-002' | - | no |
| ALWAYS-integrity | ALWAYS-integrity | command | sleep 0.2; echo 'PASS integrity' | - | yes |
