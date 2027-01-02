# ISSUE-234 – Autonomer Issue-Loop der Software Factory mit Controller, Nutzungslimit-Fortsetzung und Release-Pipeline

## Metadaten
```yaml
status: in_review
issue_type: implementation
phase: software-factory autonomous loop
priority: P0
delivery_scope: post_mvp
risk_level: high
risk_factors: [data_loss_on_interrupt, duplicate_pr, false_pass, unwanted_paid_usage, endless_loop]
requirement_ids: []
depends_on: []
verification_type: [unit, integration, regression, e2e]
```

## Ziel

Das Plugin `software-factory` arbeitet alle offenen Issues eines Projekts selbstständig nacheinander ab: planen, implementieren, integrieren, lokal abnehmen, per Pull Request nach `develop` mergen, synchronisieren, nächstes Issue. Ein Mensch greift nur ein, wenn ein Issue seine Akzeptanzkriterien nicht erfüllen kann. Erreicht der Claude-Plan mitten im Loop ein 5-Stunden- oder Wochenlimit, läuft der Loop nahtlos weiter, sobald wieder Kontingent verfügbar ist.

## Kontext

Pfade relativ zu `plugins/software-factory/`, Stand `origin/develop` (Version 0.3.0):

- Es gibt fünf Skills (`issue-creator`, `implement-issue`, `e2e-acceptance-tests`, `ui-ux-quality`, `atomic-commits-pr-merge-sync`). Jeder wird von Hand für ein einzelnes Issue gestartet. Nach dem Merge startet nichts das nächste Issue.
- Kein Bestandteil des Plugins speichert den Fortschritt eines Issues. Bricht eine Sitzung ab (Nutzungslimit, Absturz, Neustart), ist unklar, was schon erledigt ist.
- `skills/e2e-acceptance-tests/scripts/run.mjs` kennt das Urteil eines Laufs, aber keine Abfrage, ob für den aktuellen Produktstand eine gültige Abnahme vorliegt. `skills/ui-ux-quality/scripts/ux.mjs status` beantwortet genau das für die UX-Prüfung.
- Vorgabe des Auftraggebers: ausschließlich das Plugin `software-factory` verwenden. GitHub CI läuft nur beim Merge von `develop` nach `master`. Alle Prüfungen eines Issues laufen lokal.
- Die Headless-Schnittstelle von Claude Code 2.1.358 wurde am installierten Client geprüft: `claude -p --output-format stream-json --verbose` liefert `system/init` (Sitzungs-ID, `apiKeySource`), `rate_limit_event` (Status, `resetsAt`, `rateLimitType`, Fenster `five_hour` und `seven_day`) und `result`; `--session-id`, `--resume` und `--json-schema` arbeiten wie dokumentiert; eine unbekannte Sitzung endet mit „No conversation found with session ID“.

Quelle der Anforderung: https://chatgpt.com/share/6b382183-03e0-83eb-876f-56f5656073ad

## Scope

- Rust-Programm `controller/` (Crate `software-factory-controller`, Binary `factory`) als deterministische Zustandsmaschine des Loops. Modelle erledigen die Arbeit einer Phase; Reihenfolge, Gates und Merge entscheidet das Programm.
- Zwei Pipelines:
  - Issue-Pipeline, vollständig lokal: `Planning → Implementing → Integrating → Verifying → (Fixing) → CreatingPr → Merging → Syncing → Done`.
  - Release-Pipeline, bewusst gestartet (`factory release`): Release-PR `develop → master`, GitHub CI, lokales Release-Gate, Merge, Sync.
- Phase und Ausführungsstatus eines Issues sind getrennt gespeichert (`Phase`, `Exec`). Jeder Schritt wird atomar gespeichert, bevor er zählt.
- Deterministischer Scheduler: begonnene Arbeit vor neuer, dann Priorität, dann Issue-Nummer; `depends_on` wird beachtet. Planung und Implementierung voneinander unabhängiger Issues laufen parallel, höchstens fünf gleichzeitig (`execution.max_parallel_issues`, 1 bis 5; ein höherer Wert wird abgelehnt), die Integrationsstrecke (ab `Integrating`) immer nur für ein Issue.
- Frischer Kontext je Phase: Jede Phase startet eine eigene Claude-Code-Sitzung mit Rollentext und strukturiertem Handoff; das Ergebnis kommt als JSON nach festem Schema zurück.
- Agenten unter `agents/`: `planner`, `implementer`, `merger`, `verifier`, `fixer`, `decision-resolver` und die Spezialisten `specialist-architecture`, `-backend`, `-frontend-ux`, `-testing`, `-security`, `-database`.
- Autonome Entscheidungen: Offene Fragen eines Workers gehen an den `decision-resolver`. Eskaliert wird nur, wenn keine Alternative die Akzeptanzkriterien erfüllt, eine Berechtigung, ein Zugang oder ein Gerät fehlt oder die fachliche Anforderung geändert werden müsste.
- Selbstheilung nach abgelehnter Abnahme: drei gezielte Korrekturen, danach ein unabhängiger Alternativansatz, danach eine vom `decision-resolver` angeleitete Korrektur, danach `blocked` mit verwertbarem Bericht (`BLOCKED.md`: Problem, Untersuchtes, benötigte Entscheidung).
- Ein blockiertes Issue hält nur Issues auf, die von ihm abhängen.
- Usage Governor: erkennt 5-Stunden-, Wochen- und modellbezogene Limits aus den Meldungen des Clients, übernimmt den Reset-Zeitpunkt von dort, startet ab 80 % Auslastung keine neuen Issues und ab 95 % keine neue Phase, wartet bei unbekanntem Reset mit wachsendem Abstand und meldet eine abgelaufene Anmeldung getrennt vom Limit.
- Checkpoint und Fortsetzung: Ein Limit ist eine Pause, kein Fehlversuch. Fortsetzung mit `claude --resume <Sitzung>` nach kurzer Pause; mit frischem Kontext aus Spec, Plan, Checkpoint und Git-Stand nach Wochenlimit, langer Pause oder verlorener Sitzung. Deterministische Arbeit (Gates, PR, Merge, Sync) läuft während eines Limits weiter.
- Kein Wechsel auf bezahlte Nutzung: API-Schlüssel und vergleichbare Umgebungsvariablen erreichen die Worker nicht; meldet der Client eine andere Anmeldung oder kostenpflichtige Zusatznutzung, wird er beendet und die Factory pausiert. `api_key_fallback = true` und `paid_usage_fallback = true` weist die Konfiguration zurück.
- Gates: Gemergt wird nur der abgenommene Produktstand (Fingerabdruck des Git-Baums ohne Spec- und Abnahmeordner). Bewegt sich `develop`, wird neu integriert und neu abgenommen. Akzeptanzkriterien ändert nur ein Mensch in der Issue-Datei; die Änderung eines Workers wird zurückgesetzt, seine Abnahme zählt nicht.
- Idempotenz: vorhandener Worktree, Branch, Pull Request und Merge werden erkannt und weiterverwendet.
- CLI: `factory init | start [--once] [--max-issues n] | status [--json] | blocked | answer | retry | pause | resume [--now] | stop [--graceful] | release [--no-wait] [--no-merge] | doctor [--live] | version`.
- Konfiguration `factory.toml` im Projekt (Parallelität, Gate-Befehle, Schwellen, Timeouts, Branches, Benachrichtigungsbefehl).
- Neue Skills `plan-issue`, `merge-implementation`, `release` (mit Workflow-Vorlage `release-ci.yml`) und `factory` (Einrichtung, Betrieb, Dienst-Vorlagen für systemd und Windows-Aufgabenplanung).
- `run.mjs status` der E2E-Abnahme: Exit-Code 0 nur, wenn ein Lauf den aktuellen Produktstand abgenommen hat.
- `README.md`, Beschreibung und Version in `.claude-plugin/plugin.json` sowie der Eintrag in `.claude-plugin/marketplace.json` (Repository-Wurzel) werden aktualisiert.

## Nicht im Scope

- Das Plugin `issue-workflow`, seine Subagenten und seine Herdr-Adapter. Der Controller hängt von nichts davon ab.
- Herdr oder eine andere Agenten-Runtime. Worker laufen über den Headless-Client von Claude Code; `orchestration.runtime` nimmt nur `headless` an.
- Die CI-Workflows dieses Repositories (`.github/workflows/`). Sie bleiben unverändert.
- Eine SQLite-Datenbank. Der Zustand liegt als atomar ersetzte JSON-Datei je Issue plus Ereignisprotokoll vor; der Speicher ist in `controller/src/store.rs` gekapselt.
- Ein automatischer Release. Die Release-Pipeline startet nur auf ausdrücklichen Befehl.
- Das absichtliche Herbeiführen eines echten Nutzungslimits im Test.

## Akzeptanzkriterien

- [ ] Nach dem Merge eines Issues nach `develop` startet das nächste offene Issue ohne Eingriff; der Loop endet mit `--once` erst, wenn ohne Menschen nichts mehr zu tun ist.
- [ ] Welches Issue als nächstes läuft, bestimmt der Scheduler aus Zustand, Priorität, Nummer und `depends_on`; kein Modell wählt es aus.
- [ ] Ein 5-Stunden-Limit während der Planung pausiert das Issue in der Phase `Planning`, zählt nicht als Fehlversuch, und nach dem vom Client genannten Reset-Zeitpunkt wird dieselbe Sitzung mit `--resume` fortgesetzt.
- [ ] Eine Unterbrechung mit nicht committeten Änderungen verliert keine Datei: Die Änderungen liegen nach der Fortsetzung im Worktree und im Commit des Issues.
- [ ] Ein Wochenlimit während der Abnahme wird abgewartet; danach läuft die Abnahme in frischem Kontext mit Checkpoint weiter, und kein Korrekturversuch wird verbraucht.
- [ ] Ohne bekannten Reset-Zeitpunkt wird mit wachsendem Abstand erneut versucht; ab der Schwelle `conserve` startet kein neues Issue, ab `checkpoint` keine neue Phase.
- [ ] Während eines Limits laufen Schritte ohne Modell (Gates, Pull Request, Merge, Sync) weiter.
- [ ] Ein Absturz des Controllers während einer Pause oder während ein Worker läuft sowie ein Neustart des Rechners führen beim nächsten Start zur Fortsetzung am gespeicherten Stand, ohne eine abgeschlossene Phase zu wiederholen.
- [ ] Eine verlorene Claude-Sitzung wird erkannt und durch einen frischen Kontext mit Spec, Plan, Checkpoint und Git-Stand ersetzt.
- [ ] Nach einer Fortsetzung entsteht kein zweiter Pull Request und kein zweiter Merge, auch wenn die Antwort auf das Anlegen oder Mergen verloren ging.
- [ ] Worker erhalten keine API-Schlüssel-Variablen; meldet der Client eine API-Anmeldung oder kostenpflichtige Zusatznutzung, wird er gestoppt, das Ergebnis verworfen und die Factory pausiert. Eine Konfiguration mit aktiviertem Fallback wird abgelehnt.
- [ ] Eine abgelaufene Anmeldung wird als eigener Zustand mit eigener Meldung geführt, nicht als Nutzungslimit.
- [ ] Ein fehlgeschlagener Gate-Befehl verhindert Pull Request und Merge.
- [ ] Ändert ein Worker Akzeptanzkriterien oder hakt sie ab, wird die Issue-Datei zurückgesetzt und seine Abnahme zählt nicht. Ändert der Verifier Produktdateien, zählt seine Abnahme nicht.
- [ ] „Accepted“ zählt nur, wenn jedes Akzeptanzkriterium und jeder Test der Spec einzeln mit Beleg als erfüllt gemeldet ist.
- [ ] Die Korrekturschleife endet nach drei gezielten Korrekturen, einem Alternativansatz und einer angeleiteten Korrektur mit `blocked`; der Bericht nennt Problem, Untersuchtes und die benötigte Entscheidung.
- [ ] Ein blockiertes Issue hält unabhängige Issues nicht auf; nur abhängige warten, mit Angabe des Grundes.
- [ ] `factory answer <issue> "<Entscheidung>"` setzt ein blockiertes Issue in der Phase fort, in der es stand, und der nächste Worker erhält die Entscheidung.
- [ ] Eine offene Frage eines Workers wird vom `decision-resolver` entschieden, ohne einen Menschen zu fragen, wenn eine Alternative die Akzeptanzkriterien erfüllt; andernfalls wird eskaliert.
- [ ] Ändert ein Mensch die Akzeptanzkriterien in der Issue-Datei, wird das Issue neu geplant.
- [ ] Bewegt sich `develop` nach der Abnahme, wird das Issue vor dem Merge neu integriert und neu abgenommen; ein Merge-Konflikt geht an den `merger`.
- [ ] `factory pause`, `resume` und `stop --graceful` wirken auf den laufenden Dienst; ein zweiter Dienst für dasselbe Projekt startet nicht.
- [ ] `factory release` legt genau einen Release-PR `develop → master` an, wartet auf GitHub CI, merged nur bei grüner CI und grünem lokalen Gate und synchronisiert; für Issue-PRs wird keine CI abgefragt.
- [ ] Die Vorlage `skills/release/release-ci.yml` wird nur durch Pull Requests nach `master` ausgelöst und läuft nur für den Quell-Branch `develop`.
- [ ] `run.mjs status` endet nur dann mit Exit-Code 0, wenn ein Lauf mit Urteil `accepted` oder `not_required` für den aktuellen Produktstand vorliegt.
- [ ] Der Controller ruft weder `gh pr merge --admin` noch einen Force-Push auf und benötigt nichts aus `plugins/issue-workflow/`.
- [ ] Die Version in `.claude-plugin/plugin.json` ist semantisch größer als 0.3.0, und `README.md` führt die neuen Skills, den Loop und die Testbefehle auf.

## Tests / Verifikation

- [ ] `controller/tests/acceptance.rs` prüft die Zustandsmaschine gegen echte Git-Repositories mit simuliertem Claude-Adapter und steuerbarer Testuhr und deckt die elf Pflichtfälle ab: 5-Stunden-Limit in der Planung, Unterbrechung mit nicht committeten Änderungen, Wochenlimit in der Abnahme, automatische Fortsetzung, Absturz während der Pause, Neustart während der Pause, verlorene Sitzung, kein doppelter PR, keine bezahlte Nutzung, keine Umgehung der Gates, automatischer Start des nächsten Issues.
- [ ] Ein Test startet einen Stellvertreter-Client als echten Prozess über den Headless-Adapter und belegt Abo-Anmeldung, Limit-Erkennung und Fortsetzung mit `--resume`.
- [ ] `cargo test --manifest-path plugins/software-factory/controller/Cargo.toml` endet mit Exit-Code `0`.
- [ ] `factory doctor --live` belegt am installierten Client: Headless-Sitzung über das Abo, Nutzungsmeldung mit Reset-Zeitpunkt, Fortsetzung der gespeicherten Sitzung, Erkennung einer verlorenen Sitzung.
- [ ] Ein Test in `tests/e2e.test.mjs` prüft `run.mjs status`: kein Lauf, Lauf ohne Urteil, abgenommener Lauf, Produktänderung danach.
- [ ] `node --test plugins/software-factory/tests/ux.test.mjs plugins/software-factory/tests/e2e.test.mjs` endet mit Exit-Code `0`.
- [ ] Alle neuen oder geänderten Tests bestehen.
- [ ] Alle bestehenden relevanten Tests bestehen.

## Abhängigkeiten

- Keine
