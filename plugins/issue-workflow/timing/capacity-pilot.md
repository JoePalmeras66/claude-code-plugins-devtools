# Capacity pilot

Evidence authority: none (pilot output, not gate evidence). Mode: real. Result: PASS.

- HEAD: c7de1f3c6ac7036116486f70946de8aa643e1d70
- Fingerprint (SHA-256 over plugins/issue-workflow/scripts/factory-capacity.sh, plugins/issue-workflow/capacity-contract.md, plugins/issue-workflow/capacity-contract.json): 0483587a51a2862f80a77d252ddf142009b50977a5b3b38657869ed0d3ee2800
- Generated: 2026-12-18T21:19:41Z on MINGW64_NT-10.0-20348, 8 CPUs; metrics source: probe
- Budget: 2 build slots; per-build timeout 2700 s

## Repositories

| name | kind | source | build |
|---|---|---|---|
| voice-to-business-deployment | rust | ../voice-to-business-deployment/. | `cargo build` |
| bautagesbericht-middleware | rust | ../Bautagesbericht-Middleware/. | `cargo build` |
| v2b-lv-middleware | rust | ../v2b-lv-middleware/. | `cargo build` |
| v2b-report-authority | rust | ../v2b-report-authority/. | `cargo build` |
| identity-and-e-mail-provider-backend | rust | ../identity-and-e-mail-provider-backend/. | `cargo build` |
| v2b-project-communication-frontend | nextjs | ../v2b-project-communication/frontend | `npm ci && npx next build` |

## Scenarios

| scenario | result | maxConcurrentBuild | budget | overbooked | backpressure | notes |
|---|---|---:|---:|---|---:|---|
| overload | PASS | 1 | 2 | false | 128 | 6 builds at once; excess requests refused with backpressure and run later |
| crash | PASS | 1 | 2 | false | 1 | 1 holder(s) filled the slots; holder pid 129640 killed -9; recover reclaimed ["l-1"]; waiting build voice-to-business-deployment started |
| usage_limit | PASS | 0 | 2 | false | 1 | claude paused with 1 held lease(s); new claude lease refused (provider_paused); codex admitted: true; after resume granted provider claude |

## Builds

| scenario | repo | exit | build ms | wait ms | backpressure |
|---|---|---:|---:|---:|---:|
| overload | bautagesbericht-middleware | 0 | 221691 | 15675 | 0 |
| overload | identity-and-e-mail-provider-backend | 0 | 73571 | 859313 | 80 |
| overload | v2b-lv-middleware | 0 | 101714 | 421139 | 11 |
| overload | v2b-project-communication-frontend | 0 | 323975 | 530371 | 22 |
| overload | v2b-report-authority | 0 | 103237 | 264660 | 7 |
| overload | voice-to-business-deployment | 0 | 33135 | 373361 | 8 |
| crash | voice-to-business-deployment | 0 | 999 | 3825 | 0 |

Overbooked: false
