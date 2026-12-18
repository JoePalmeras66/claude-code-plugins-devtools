# Push provider spike (#489)

Decision: **ntfy**. Delivery to a real Windows laptop: **`verified`** on 2026-12-17 with Chrome. macOS was not tried. Delivery to a real iPhone: **not tested on a real device, acceptance in #501**.

The provider API was tested with a real round trip (see [Real runs](#real-runs)). Display on a laptop was tested by an operator with the [procedure](#operator-procedure) on one Windows laptop. Everything about display on an iPhone comes from provider documentation; it is accepted separately in #501. The interface is the [push contract](push-contract.md).

## Provider comparison

From vendor documentation and general platform knowledge as of 2026-12-16. Only the ntfy API was tried; nothing here is a test result.

| Criterion | ntfy | Pushover | Direct Web Push | APNs with an own app |
|---|---|---|---|---|
| iOS, client closed | Yes, through the ntfy app; needs a central server connected to APNs | Yes, through its app | Only for a web app added to the home screen (iOS 16.4 or later) | Yes |
| Laptop, client closed | Web app with background notifications; paused when it has not been opened for more than a week | Browser client needs an open tab; newer macOS versions can receive without a browser | Yes, while the browser may run in the background | macOS only, no Windows |
| Offline cache | Yes, 12 hours by default; can be read back by the sender | Stored by the service until the device fetches it | Held by the browser vendor for the requested lifetime | Held by Apple for a limited time, not guaranteed |
| Duplicate handling | `sequence_id` replaces the earlier message; documented for Android and the web app, **not for iOS** | No replacement key found | `Topic` header replaces only messages not yet delivered | `apns-collapse-id` |
| Data seen by the provider | Topic, text, link, time | Text, link, time; optional end-to-end encryption | Endpoint and time; the text is encrypted | Device token and text, unless the app decrypts it itself |
| Cost | Free on `ntfy.sh` within its limits, or self-hosted | One-time purchase per platform after a 30-day trial | Free | Apple Developer Program, yearly fee |
| Public endpoint on our side | No | No | No listener for sending, but an HTTPS page for the subscription | No |
| Own software to build | None | None | Web app, service worker, encryption | iOS app and its distribution |

## Decision for ntfy

- It serves both an iPhone and a Windows or macOS laptop with existing clients.
- Sending is one outbound HTTPS request; nothing listens and no account or API key is needed.
- The sender can read the cache back, so the adapter can recover after an interrupted call without a blind repeat.
- A self-hosted server remains possible without a change of the contract.

Accepted drawbacks: the topic is a bearer secret, and the provider sees the text. That is why the message is a fixed text without repository, reason or code.

Open risk: a repeated message may show twice on iOS, because ntfy does not document replacement there. The adapter avoids repeats through its receipts and the cache, but delivery stays at least once. Whether two notifications are acceptable there is decided in #501; `check` covers the laptop only.

## Platform status

| Case | iPhone (`ios`) | Laptop (`windows`; `macos` was not tried) |
|---|---|---|
| `closed`: arrives with the client closed | not tested on a real device, acceptance in #501 | `verified` |
| `offline`: arrives after reconnecting | not tested on a real device, acceptance in #501 | `verified` |
| `duplicate`: a repeat shows one notification | not tested on a real device, acceptance in #501 | `verified` |
| `link`: a tap opens the client, which authenticates by itself | not tested on a real device, acceptance in #501 | `verified` |
| `expired`: an expired device gets nothing | not tested on a real device, acceptance in #501 | `verified` |
| `blocked`: a blocked device gets nothing | not tested on a real device, acceptance in #501 | `verified` |

- `verified`: the case passed in a real run listed under Real runs.
- `blocked`: no real run exists. This is the default and never counts as passed.
- `unsupported`: a real run showed that the platform cannot do it.

## Real runs

| Date (UTC) | Scope | Versions | HEAD | Result |
|---|---|---|---|---|
| 2026-12-16 | `provider`: `ntfy.sh` API, no device | curl 8.19.0, Windows Server 2022 | `8b209bd` (package branch, before squashing); push files digest `8778feb06444` | Passed: sent, read back by id, the repeat has the same sequence id |
| 2026-12-16 to 2026-12-17 | All six laptop cases on one Windows laptop, link `ssh://` to the Herdr host over Tailscale | Windows 11, Chrome 159.0.8154.59, hosted web app on `ntfy.sh` (shows no version), Windows OpenSSH client | `1daa009` with the uncommitted implementation of #489; push files digest `8778feb06444` | Passed: `check` accepted all six cases. `link` passed on the second attempt, see below |

Observation: `ntfy.sh` shows an accepted message in its cache only about 1 to 2 seconds later. An immediate read-back can miss it, so the live test waits up to 10 seconds.

Observations from the Windows laptop:

- **Chrome must keep running in the background.** In the `offline` case nothing appeared for about 13 minutes after reconnecting, because Chrome was not running. The notification arrived after Chrome was opened.
- **The notification title is the name of the subscription**, which by default is the secret topic. Set a display name for the subscription in the web app.
- **Windows needs a handler for `ssh://` links.** The first `link` attempt opened only an empty Chrome window, because the handler was not registered correctly. With a working handler, Chrome asks before it opens the external program.

## Operator procedure

You need a real Windows or macOS laptop and about 24 hours, because the shortest device lifetime is one day.

**Evidence is bound to HEAD and to the digest of `push-contract.json` and `scripts/push-*.sh`. Any later commit makes it stale**, including a commit that only edits this file. Run the procedure on the commit that is to be verified and do not commit until `check` has passed.

An iPhone is not needed here. The iPhone instructions below are optional and serve #501; `check` lists iPhone evidence but does not require it.

### 1. Prepare

1. Choose the client that the link opens. No remote client is shipped, and each alternative needs the user's approval (see [`herdr-client.md`](herdr-client.md)). Without an approved client, leave `link` open; `check` then stays `BLOCKED`.
2. On the laptop, open the ntfy web app, enable its background notifications and allow notifications. Let the browser keep running in the background, give the subscription a display name after step 3, and make sure that the system has a handler for the link.
3. From the repository root, bind the laptop with a lifetime of one day (`--platform windows` or `--platform macos`):

```bash
P=plugins/issue-workflow/scripts/push-service.sh
T=plugins/issue-workflow/tests/test-push-live.sh
export CLAUDE_ISSUE_PUSH_LIVE=1
bash "$P" device add --name "Test laptop" --platform windows --link ssh://me@my-host --days 1 --consent
# subscribe to the printed address on the device; it is shown only once and is a secret
bash "$P" device challenge --id <id>
bash "$P" device confirm --id <id> --code <number>
```

Optional, for #501: install the ntfy app on the iPhone, allow notifications and repeat the block with `--platform ios`.

### 2. Run each case

For each case, and for each device if you bound more than one, set up the state, run `send`, look at that device, then run `confirm`:

```bash
bash "$T" send --device <id> --case <case>
bash "$T" confirm --device <id> --case <case> --number <issue number shown> --count <notifications with that number>
```

| Case | Before `send` | `confirm` |
|---|---|---|
| `closed` | Close the web app window (iPhone: the ntfy app) | number and count from the device |
| `offline` | Switch off all networks of the device; reconnect after `send` | number and count from the device |
| `duplicate` | Nothing; `send` delivers the message twice with the same id | number and count from the device |
| `link` | Sign out of the client or lock it; tap the notification after `send` | also `--opened yes\|no --authenticated yes\|no` |
| `blocked` | `bash "$P" device block --id <id>`, and `device unblock` after `confirm` | `--number 0 --count 0` if nothing appeared |
| `expired` | Wait until the device has expired, one day after binding | `--number 0 --count 0` if nothing appeared |

- `send` goes through a temporary outbox and the real adapter, so **every active device gets the message**. Read the number only from the device named in the command.
- `send` does not print the issue number. A wrong number is refused and can be corrected.
- If nothing arrived, use `--number 0 --count 0`. The case is then recorded as failed.
- `--authenticated yes` means that the client asked for or used its own SSH authentication. The push must not have granted access.
- For `blocked` and `expired`, wait 10 seconds before `confirm`. It also checks that the provider cache holds no message with that id.
- Confirm within 6 hours. A new `send` discards the earlier result of the same case.

### 3. Check and record

```bash
bash "$T" check
```

It passes only when one laptop passed all six cases, and its result says that iOS is not verified. Otherwise it prints `BLOCKED <code>` and exits 1:

| Code | Meaning |
|---|---|
| `no_evidence` | Nothing has been confirmed |
| `no_laptop_device` | No evidence for a laptop |
| `case_missing`, `case_failed` | The named case was not confirmed or did not pass |
| `stale_head`, `stale_push_files` | The commit or the push files changed since the run |
| `receipt_missing`, `unexpected_receipt` | The push audit contradicts the evidence |
| `evidence_invalid`, `push_audit_unreadable`, `push_dir_invalid` | The evidence or the device store cannot be read |

Evidence is stored without topics in `.claude/worktrees/workflow/push-live/` of the main repository, which git ignores.

After `check` has passed, add one row for the laptop to Real runs (date, OS, ntfy and client versions, HEAD of the run) and set its cells in Platform status. The iPhone cells change only in #501. That commit makes the evidence stale: the rows document the named HEAD only, and a later HEAD needs a new run.

Finally revoke every test device with `bash "$P" device revoke --id <id>`. The audit that `check` reads stays.

## Provider check without devices

```bash
CLAUDE_ISSUE_PUSH_LIVE=1 bash plugins/issue-workflow/tests/test-push-live.sh provider
```

It uses a random throwaway topic and synthetic data on `ntfy.sh`. It proves the API round trip, not delivery to a device.
