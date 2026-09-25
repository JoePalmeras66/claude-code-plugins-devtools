# Codex als paralleler Implementer – Ursachen, Probleme, Lösungsansätze, Plan

Stand: 2026-09-25 · Plugin `issue-workflow` 0.4.0 · Herdr 0.9.1 · codex-cli 0.147.0 → 0.157.0
Anlass: Lauf von `/issue-workflow:develop-issue next` für Issue #3 (ISSUE-001) im Projekt
`allianz-agentur/firmenkontakte`, 7 Arbeitspakete in 4 Wellen, `issue-implementer` und
`implementation-fixer` per `profiles.ini` auf `kind = codex` (`gpt-6-astra`, `--profile autonomous`).

## 1. Kurzfassung

Codex kann im Parallelmodus **keine Arbeitspakete committen**. Die `workspace-write`-Sandbox hält
`.git` schreibgeschützt, auch wenn die ganze Projektwurzel als `writable_roots` freigegeben ist. Der
Workflow verlangt aber, dass jeder Implementer sein Paket im eigenen Worktree auf dem Paket-Branch
committet (`READY_FOR_MERGE` setzt `commits > 0` und einen sauberen Worktree voraus). Welle 1 blieb
deshalb mit fertigem, aber uncommittetem Code stehen.

Übergangslösung im Lauf: `issue-implementer` zurück auf `kind = claude`, und die drei Pakete mit
`CONTINUE: yes` auf den bestehenden Worktrees fortsetzen. `implementation-fixer` bleibt auf Codex,
weil er uncommittet im Haupt-Worktree arbeitet. Danach lief der Workflow bis `VERIFICATION: PASS`
durch.

Beim selben Lauf sind vier weitere Codex- bzw. Herdr-Schwachstellen aufgefallen (Abschnitt 3.2–3.5).

## 2. Ablauf des Vorfalls

| Schritt | Beobachtung |
|---|---|
| Welle 1 gestartet (wp-state, wp-erfassung, wp-seite) | Alle drei Codex-Agenten blieben beim Start im Update-Dialog `0.147.0 -> 0.157.0` hängen (`startup_blocked`). |
| Codex auf 0.157.0 aktualisiert, Welle 1 neu gestartet | `wp-seite` meldete direkt nach dem Prompt `settled`, arbeitete laut Herdr aber noch (`agent_not_idle … is working`). |
| Collect wp-state | `IMPLEMENTATION_STATUS: BLOCKED`, `BLOCKER: Sandbox denies .git/worktrees/wp-state/index.lock; required package commit unavailable.` |
| Stand der Worktrees | wp-state 2, wp-erfassung 2, wp-seite 3 geänderte Dateien, jeweils 0 Commits über `e472293`. |
| Entscheidung | Option 1: Implementer auf Claude, Fixer bleibt Codex, Fortsetzung mit `CONTINUE: yes`. |

## 3. Ursachen und Probleme

### 3.1 Hauptursache: `.git` ist in der Codex-Sandbox immer schreibgeschützt

- **Konfiguration** (`~/.codex/autonomous.config.toml`):
  ```toml
  approval_policy = "never"
  sandbox_mode    = "workspace-write"
  [sandbox_workspace_write]
  writable_roots = ['C:\Users\Administrator\IdeaProjects\allianz-agentur\firmenkontakte']
  network_access = true
  ```
- **Wo Git schreibt:** Ein Worktree unter `.claude/worktrees/issue-3/wp-<id>/` hat nur eine
  `.git`-Datei. Index, Lock und Objekte liegen im gemeinsamen Git-Verzeichnis
  `<repo>/.git/worktrees/wp-<id>/` und `<repo>/.git/objects/`.
- **Was Codex erlaubt:** Codex schützt `.git` innerhalb jeder beschreibbaren Wurzel als
  Nur-Lesen-Unterpfad. Die Freigabe der Projektwurzel reicht deshalb nicht: `git add` bzw.
  `git commit` scheitern an `index.lock`.
- **Konflikt mit dem Workflow:** Paket-Implementer müssen committen. `herdr-result.sh collect` wertet
  „uncommitted package work“ oder „no commits“ als `INCOMPLETE`, und der Merger führt nur
  Paket-Branches zusammen, keine Arbeitsverzeichnisse.
- **Folge:** Jede Codex-Rolle, die committen muss, scheitert im Parallelmodus. Das betrifft heute
  nur `issue-implementer` im `MODE: package`. Im `MODE: single` und beim Fixer entsteht das Problem
  nicht, weil dort uncommittet im Haupt-Worktree gearbeitet wird.
- **Grenze der Aussage:** Warum Codex `.git` sperrt, ist aus der Blocker-Meldung abgeleitet und nicht
  aus dem Codex-Quelltext belegt. Belegt ist nur das Verhalten.

### 3.2 Update-Dialog blockiert jeden Codex-Start

- `codex` zeigt beim Start einen interaktiven Dialog, sobald eine neuere Version verfügbar ist.
  Herdr meldet das als `startup_blocked`.
- **`approve` ist hier gefährlich:** Das Dialog-Profil sendet `y enter`, und der Cursor steht auf
  „1. Update now“. Das startet `npm install -g @openai/codex`, im Parallelmodus mehrfach
  gleichzeitig, während Codex läuft.
- **Vorschlag:** Codex hat den Konfigurationsschlüssel `check_for_update_on_startup` (in 0.147 und
  0.157 vorhanden). Er sollte für Workflow-Profile auf `false` stehen. Updates gehören in einen
  bewussten, manuellen Schritt.

### 3.3 `settled` direkt nach dem Prompt ist bei Codex nicht verlässlich

- `wp-seite` meldete `prompt → settled`, obwohl der Agent noch arbeitete. Der sofortige Collect ergab
  `MISSING` mit `herdrError.code = agent_not_idle`.
- **Risiko:** Ein Orchestrator, der `MISSING` nach `settled` als abgeschnittenen Agenten wertet
  (Skill-Schritt 4d.2), verbraucht fälschlich eine Fortsetzung und startet einen zweiten Agenten auf
  demselben Worktree.
- **Workaround im Lauf:** Ein `MISSING` mit `herdrError.agent_not_idle` nicht als Abbruch werten,
  sondern weiter warten.

### 3.4 `observe` kann blockierte Agenten nicht lesen

- `herdr-agent.sh observe` liest mit `agent read --source recent-unwrapped --lines 200`
  (`herdr-agent.sh:870`). Bei einem blockierten Agenten lehnt Herdr das ab: `agent_not_idle: cannot
  read 200 lines while … is blocked … use --source visible`.
- **Folge:** Genau in dem Fall, für den `observe` da ist (Dialog-Klärung nach Schritt 4c), kommt kein
  Dialogtext zurück. Im Lauf ging es nur mit einem manuellen `herdr.sh call agent read <name>
  --source visible`, der außerhalb des vorgesehenen Skript-Wegs liegt.

### 3.5 `collect --base HEAD` zählt im Worktree null Commits

- Der Skill schreibt vor, `--base <base-ref>` zu übergeben; für Welle 1 ist das `HEAD`.
- `herdr-result.sh:411-413` wertet die Basis aber **im Worktree** aus:
  `git -C "$path" rev-list --count "$base..HEAD"`. `HEAD` ist dort der Paket-Tip, also `HEAD..HEAD`,
  also 0 Commits und damit `INCOMPLETE`, obwohl alle Pakete committet waren.
- Ohne `--base` rechnet das Skript die Basis selbst richtig aus (`merge-base`, Zeile 407). Das
  Problem liegt allein in der symbolischen Referenz. Im Lauf half ein erneuter Collect mit dem
  `baseCommit` aus `work-packages.sh create` (`e472293…`).
- Mit Codex hat das nichts zu tun. Es verschleiert aber Codex-Fehler: Ein echtes „no commits“ ist
  von diesem Fehlalarm nicht zu unterscheiden.

## 4. Lösungsansätze für 3.1

| # | Ansatz | Parallel | Sicherheit | Aufwand | Bewertung |
|---|---|---|---|---|---|
| A | Implementer auf `kind = claude` (heutige Übergangslösung) | ja | unverändert (Auto-Modus + Gates) | keiner | funktioniert, nutzt Codex aber nicht für die Implementierung |
| B | Single-Modus (`CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS=1`) mit Codex | nein | unverändert | keiner | funktioniert, verliert aber die Parallelität |
| C | **Commit durch den Orchestrator** („Commit-Delegation“): Codex arbeitet uncommittet im Worktree, ein Workflow-Skript außerhalb der Sandbox committet nur die Owned Paths | ja | Sandbox bleibt, Commit-Umfang ist mechanisch auf Owned Paths begrenzt | mittel | **empfohlen** |
| D | `sandbox_mode = "danger-full-access"` | ja | keine Sandbox; mit `approval_policy = "never"` völlig unbeschränkt | keiner | abgelehnt |
| E | `approval_policy = "on-request"`, Codex eskaliert jeden Commit | ja | Freigabe pro Commit | keiner, aber ein Dialog je Paket | abgelehnt: der Workflow beantwortet Dialoge nie selbst, der Nutzer müsste jeden Commit freigeben |
| F | Eigenständige Klone statt Worktrees | ja | – | hoch | hilft nicht, weil auch das `.git` eines Klons geschützt wäre |

### Warum C

- **Sandbox bleibt:** Codex behält `workspace-write`, schreibt also weder in `.git` noch außerhalb
  des Projekts.
- **Begrenzter Commit:** Commits gehören ohnehin mechanisch zum Workflow. `packages.ini` legt die
  Owned Paths je Paket bereits fest, sodass ein Skript exakt diese Pfade stagen kann. Änderungen
  außerhalb davon machen das Paket `BLOCKED`, statt stillschweigend mit committet zu werden.
- **Kein Umbau der übrigen Kette:** Merger, Verifier und Fixer bleiben unverändert, weil nach dem
  Delegations-Commit derselbe Zustand vorliegt wie bei einem selbst committenden Implementer.
- **Laufzeitneutral:** Die Fähigkeit wird im Profil erklärt (`commit = orchestrator`), nicht aus dem
  Agent-Kind abgeleitet. Das passt zur Regel des Plugins, dass Kind, Modell und Modus allein aus
  Herdr kommen.

## 5. Plan

> **Status:** Phase 2 (Fehlerbehebungen) und Phase 3 (Commit-Delegation) sind in Issue #51
> umgesetzt: `collect --base` löst im Hauptrepo auf, `observe` liest bei `blocked` die sichtbare
> Ansicht, `collect` meldet `WORKING` (Exit 8) und `READY_FOR_COMMIT`, der Profil-Schlüssel
> `commit = self | orchestrator` landet im Kontext-Record, und `work-packages.sh commit` committet
> nur die Owned Paths. Phase 1 bleibt Konfiguration des Maschinenbesitzers, Phase 4 die manuelle
> Abnahme.

### Phase 1 – Sofortmaßnahmen (Konfiguration, ohne Plugin-Änderung)

1. Profil `issue-implementer` bleibt vorerst `kind = claude`, Fixer bleibt Codex (Stand heute).
2. `~/.codex/autonomous.config.toml` um `check_for_update_on_startup = false` ergänzen (3.2).
3. Den Dialog `[dialog codex]` in `profiles.ini` nicht für Update-Dialoge verwenden. Die
   Dokumentation im README von `issue-workflow.profiles` bekommt einen Hinweis auf 3.2.

### Phase 2 – Fehlerbehebungen im Plugin (unabhängig von Codex)

1. **`herdr-result.sh collect`, Basis auflösen (3.5):** Eine übergebene `--base` wird vor dem Zählen
   im Haupt-Repository zu einem Commit aufgelöst (`git rev-parse --verify "$base^{commit}"` ohne
   `-C "$path"`). Gezählt wird dann gegen diesen Commit. Test: Collect mit `--base HEAD` auf einem
   Worktree mit einem Commit ergibt `commits = 1`.
2. **Skill Schritt 4b.1:** `baseCommit` aus der Ausgabe von `work-packages.sh create` merken und an
   `collect --base` übergeben, statt der symbolischen `<base-ref>`.
3. **`herdr-agent.sh observe`, blockierte Agenten (3.4):** Ist der Agent `blocked`, mit
   `--source visible` lesen, sonst wie bisher mit `recent-unwrapped`. Test: `observe` auf einem
   blockierten Agenten liefert den Dialogtext und `outcome: unresolved|blocked`, keinen Abbruch.
4. **Fehl-`settled` (3.3):** In `collect` gilt `MISSING`/`INCOMPLETE` zusammen mit
   `herdrError.code = agent_not_idle` als `WORKING` (eigener Status, Exit ≠ 3). Skill 4d bekommt die
   Regel „`WORKING` → weiterer `wait`-Durchgang, keine Fortsetzung“.

### Phase 3 – Commit-Delegation (Ansatz C)

1. **Profil-Grammatik** (`herdr-plugins/issue-workflow-profiles`): neuer optionaler Schlüssel
   `commit = self | orchestrator` (Standard `self`). `profiles.sh resolve` gibt ihn aus, `doctor`
   validiert ihn. Tests in `tests/test-profiles.sh`.
2. **`herdr-agent.sh start`:** Den aufgelösten `commit`-Wert im Kontext-Record ablegen.
3. **Prompt-Datei (Skill 4b.2):** Zusätzliche Zeile `COMMIT: orchestrator`, wenn das Profil das
   verlangt.
4. **Rollenvertrag `roles/issue-implementer.md`:** Bei `COMMIT: orchestrator` wird im Paketmodus nicht
   committet. Die Änderungen bleiben auf die Owned Paths beschränkt, und der Report enthält eine Zeile
   `COMMIT_MESSAGE: <conventional commit>`. Der Status bleibt `READY_FOR_MERGE`.
5. **Neues Kommando `work-packages.sh commit <issue> <id> --report <path>`:**
   - Nur die Owned Paths des Pakets aus `packages.ini` stagen (`git -C <worktree> add -- <owned>`).
   - Liegen geänderte oder unversionierte Dateien außerhalb der Owned Paths vor, Exit 7 mit
     `outOfScopePaths`. Das wird als `BLOCKED` behandelt, nichts wird committet.
   - Committen mit `COMMIT_MESSAGE` aus dem Report (Fallback `feat(wp-<id>): <Paket-Titel>`) und
     den Attributionszeilen.
   - Idempotent: Hat der Branch schon einen Commit und ist sauber, Exit 0 ohne Änderung.
6. **`herdr-result.sh collect`:** Bei `commit = orchestrator` gilt „dirty, keine Commits, Report
   `READY_FOR_MERGE`“ als `READY_FOR_COMMIT` (Exit 0). Neuer Skill-Schritt 4d.1a:
   `work-packages.sh commit`, danach erneut `collect` mit dem Ergebnis `READY_FOR_MERGE`.
7. **Gate:** `run-quiet` bleibt über `gates = hooks` (Codex-Adapter `adapters/codex/hooks.json`)
   erzwungen. Der Delegations-Commit läuft im Orchestrator und braucht kein Gate.
8. **Tests:**
   - `tests/` für `work-packages.sh commit`: nur Owned Paths, Out-of-Scope-Abbruch, Idempotenz,
     Commit-Message aus dem Report.
   - Collect-Übergänge `READY_FOR_COMMIT` → `READY_FOR_MERGE`.
   - Resolver-Tests für `commit`.
9. **Doku:** `workflow-architecture.md` (Commit-Verantwortung je Profil), README der Profile
   (Beispiel mit `commit = orchestrator` für Codex), dieser Bericht als Begründung.

### Phase 4 – Abnahme

1. **Wegwerf-Repo:** 3 Pakete in 1 Welle, `issue-implementer` auf Codex mit `commit = orchestrator`
   und `gates = hooks`. Erwartet: drei Paket-Commits durch den Orchestrator, Merger `READY_FOR_…`,
   Verifier `PASS`.
2. **Negativtest:** Ein Codex-Implementer ändert eine Datei außerhalb seiner Owned Paths. Erwartet:
   `work-packages.sh commit` Exit 7, Paket `BLOCKED`, nichts committet.
3. **Hook-Test:** Ein Build-Befehl ohne `run-quiet` wird im Codex-Pane durch den `PreToolUse`-Hook
   blockiert (Nachweis, dass `gates = hooks` wirklich greift; bisher nur als Hash-Trust in
   `~/.codex/config.toml` belegt).
4. Danach `issue-implementer` in `profiles.ini` wieder auf Codex stellen.

## 6. Referenzen

- Blocker-Report des Laufs: `allianz-agentur/firmenkontakte/.claude/workflow/issue-3/reports/wp-state.md`
  (git-ignoriert, nur lokal)
- Profile: `%APPDATA%/herdr/plugins/config/issue-workflow.profiles/profiles.ini`
- Codex-Profil: `~/.codex/autonomous.config.toml`, Hook-Adapter: `~/.codex/hooks.json`
- Code-Stellen: `scripts/herdr-result.sh:401-418` (Basis und Commit-Zählung),
  `scripts/herdr-agent.sh:870` (`observe`-Lesequelle), `scripts/herdr-agent.sh:339-344`
  (Claude-Adapter, `CLAUDE_ISSUE_HERDR_PERMISSION_MODE`)
- Ergebnis des Laufs: PR https://github.com/JoePalmeras66/firmenkontakte/pull/6
