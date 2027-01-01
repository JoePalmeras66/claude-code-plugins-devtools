# ISSUE-233 – UI/UX-Qualitätsprüfung als Skill `ui-ux-quality` in die Software Factory integrieren

## Metadaten
```yaml
status: in_review
issue_type: implementation
phase: software-factory ui/ux quality
priority: P2
delivery_scope: post_mvp
risk_level: medium
risk_factors: [false_pass, subjective_blocking, e2e_state_invalidation]
requirement_ids: []
depends_on: []
verification_type: [unit, integration, regression, e2e]
```

## Ziel

Ein projektübergreifender Skill `/software-factory:ui-ux-quality` bewertet die Oberfläche von Web- und React-Native-Apps schon während der Entwicklung nach anerkannten Usability-Standards. Nachweisbare Regelverstöße verhindern den Merge, subjektive Einschätzungen nicht.

## Kontext

Pfade relativ zu `plugins/software-factory/`, Stand `origin/develop` (Version 0.2.0):

- Es gibt vier Skills: `issue-creator`, `implement-issue`, `e2e-acceptance-tests` und `atomic-commits-pr-merge-sync`. Keiner bewertet die Oberfläche systematisch nach Usability-Standards.
- `skills/e2e-acceptance-tests/SKILL.md` lässt bereits jeden Screenshot einzeln beurteilen (abgeschnittener oder überlappender Text, Fehlermeldungen, leere Bereiche). Die Bilder liegen unter `e2e-runs/<run>/screenshots/`, die Urteile in `e2e-runs/<run>/run.json`. Der neue Skill verwendet beides weiter.
- Projektspezifisches liegt im Anwendungsrepository (`e2e/acceptance.json`, `e2e/SCENARIO.md`), der allgemeine Ablauf im Plugin. Diese Trennung gilt auch hier. `config()` in `skills/e2e-acceptance-tests/scripts/lib.mjs` reicht zusätzliche Schlüssel aus `e2e/acceptance.json` unverändert durch.
- `state()` in `lib.mjs` bildet den Hash des Produktstands und lässt `e2e-runs/` und `e2e-tests/` aus. Ergebnisse an einem anderen Ort würden den Produktstand ändern und E2E-Abnahmen entwerten.
- `scripts/hook.mjs` wertet jede `e2e-runs/*/result.json` als E2E-Ergebnis. Das UX-Ergebnis braucht deshalb einen anderen Dateinamen.
- `report` in `scripts/run.mjs` löscht `e2e-tests/<run>/` und legt es neu an. Dort abgelegte UX-Ergebnisse gingen verloren.
- Browser-Use und Maestro sind in der Zielanwendung (`v2b-mvp`) vorhanden. Neu sind axe-core (Accessibility im Web) und Lighthouse CI (Performance im Web). Storybook und Appium werden nicht benötigt.

Quelle der Anforderung: https://chatgpt.com/share/6b37a52b-0b34-83eb-af6e-69d140123507

## Scope

- Neuer Skill `skills/ui-ux-quality/` mit `SKILL.md` und den Referenzen `usability-heuristics.md`, `accessibility.md`, `visual-design.md`, `mobile-ux.md` und `web-ux.md` unter `references/`. Die Referenzen werden nur bei Bedarf geladen.
- Inhalt der Referenzen: die zehn Nielsen-Heuristiken, WCAG 2.2 AA, Apple Human Interface Guidelines, Material Design 3, visuelle Hierarchie, Typografie und Abstände, Responsive Design, Touch-Ergonomie, Konsistenz der Design-Tokens, kognitive Belastung und Interaktionsaufwand.
- Skript `skills/ui-ux-quality/scripts/ux.mjs`, das Projektbefehle ausführt, Befunde aufnimmt und das Urteil berechnet. Es nutzt `lib.mjs` der E2E-Abnahme und bringt keine npm-Abhängigkeit mit.
- Optionaler Block `ux` in `e2e/acceptance.json`: `platforms` (`web`, `mobile`), `rules` (Pfad zu den UX-Regeln des Projekts, z. B. `e2e/UX.md`) und `commands` (`accessibility`, `performance`, `design`). axe-core und Lighthouse CI laufen als Befehle des Projekts.
- Einrichtungsanleitung für diesen Block mit je einem Beispiel für axe-core, Lighthouse CI und die Prüfung der Design-Tokens.
- Quality Gate mit fester Zuordnung:

  | Kategorie | Auswirkung |
  |---|---|
  | Nachgewiesener Accessibility-Verstoß | blockierend |
  | Nicht bedienbares Element | blockierend |
  | Verletzung einer definierten Designregel | blockierend |
  | Überschrittene Performance-Grenze | blockierend |
  | Heuristische UX-Schwäche | Review erforderlich |
  | Ästhetische Verbesserungsmöglichkeit | Empfehlung |

- Anbindung der bestehenden Skills:
  - `issue-creator` verlangt bei Änderungen an der Oberfläche messbare UX-Akzeptanzkriterien.
  - `implement-issue` beachtet Designsystem und UX-Regeln des Projekts und führt die `ux`-Befehle in der Verifikation aus.
  - `atomic-commits-pr-merge-sync` merged nur mit gültigem UX-Ergebnis, wenn das Projekt den Block `ux` hat.
- `README.md`, Beschreibung und Version in `.claude-plugin/plugin.json` sowie der Eintrag in `.claude-plugin/marketplace.json` (Repository-Wurzel) werden aktualisiert.

## Nicht im Scope

- Änderungen an `v2b-mvp`, auch nicht an den dort vermuteten Mängeln (Kontrast von Platzhaltertext, Fokusmarkierung und Feldrahmen, Tastaturbedienung in `PasswordField.tsx`).
- Branchenspezifische UX-Regeln, etwa für die Nutzung auf Baustellen. Sie gehören in die UX-Regeln des jeweiligen Projekts.
- Neue oder geänderte Stop-Hooks und eine zweite E2E-Testarchitektur.
- Storybook, Appium, RUXAILAB, Studien mit echten Nutzern und pixelgenaue visuelle Regressionstests.
- Das Plugin `issue-workflow`.

## Akzeptanzkriterien

- [ ] `skills/ui-ux-quality/SKILL.md` hat ein Frontmatter mit `name: ui-ux-quality` und `description`, und jede der fünf Referenzdateien existiert und ist aus `SKILL.md` verlinkt.
- [ ] `usability-heuristics.md` enthält alle zehn Nielsen-Heuristiken mit je mindestens einer am Screenshot oder in der Bedienung prüfbaren Frage.
- [ ] Ein `ux`-Befehl des Projekts mit Exit-Code ungleich 0 führt zum Urteil `rejected`, und der Bericht nennt Kategorie, Befehl und Exit-Code.
- [ ] Fehlt ein für die Plattform nötiger Befehl (Web: `accessibility`, `performance`, `design`; Mobile: `accessibility`, `design`) oder wurde er nicht ausgeführt, lautet das Urteil `rejected` mit dem Namen des Befehls.
- [ ] Ein Befund „nicht bedienbares Element“ wird nur mit Beleg (vorhandener Screenshot oder ausgeführter Befehl) angenommen und führt zu `rejected`.
- [ ] Befunde der Kategorien „heuristisch“ und „ästhetisch“ ändern das Urteil nicht. Der Bericht führt sie getrennt als „Review erforderlich“ und „Empfehlung“.
- [ ] Jeder Befund enthält Kategorie, Beobachtung, Verbesserungsvorschlag und eine Dateireferenz. Fehlt eine dieser Angaben, lehnt das Skript ihn mit Exit-Code 2 ab.
- [ ] Die heuristische Bewertung verwendet die Screenshots eines vorhandenen E2E-Laufs und startet keinen eigenen Stack. Ohne Screenshots oder ohne Bewertung aller zehn Heuristiken lautet das Urteil `rejected` mit diesem Grund.
- [ ] Ohne Änderung an der Oberfläche endet die Prüfung mit dem Urteil `not_required` und einer verpflichtenden Begründung.
- [ ] `report` endet nur bei `passed` und `not_required` mit Exit-Code 0 und schreibt das Ergebnis mit Commit und Produktstand unter `e2e-runs/`.
- [ ] Das UX-Ergebnis lässt den Wert von `state()` unverändert, und die Hooks `trigger`, `cleanup` und `tickoff` werten es nicht als E2E-Ergebnis.
- [ ] Ändert sich das Produkt nach der UX-Prüfung, gilt das Ergebnis nicht mehr als Freigabe.
- [ ] Ohne Block `ux` nennt das Skript die fehlende Einrichtung und endet mit Exit-Code 2. Die vier bestehenden Skills verhalten sich in einem solchen Projekt wie zuvor.
- [ ] `issue-creator` verlangt bei Oberflächenänderungen mindestens ein messbares UX-Akzeptanzkriterium und bei Änderungen ohne Oberfläche keines.
- [ ] `implement-issue` nennt das Lesen der UX-Regeln vor der Implementierung und das Ausführen der `ux`-Befehle in der Verifikation.
- [ ] `atomic-commits-pr-merge-sync` bricht vor dem Merge ab, wenn in einem Projekt mit Block `ux` das Ergebnis fehlt, veraltet oder `rejected` ist. Punkte mit „Review erforderlich“ stehen im PR-Text unter „Open“ und blockieren nicht.
- [ ] `hooks/hooks.json` ist unverändert, und das Plugin enthält keine neue npm-Abhängigkeit.
- [ ] Die Version in `.claude-plugin/plugin.json` ist semantisch größer als 0.2.0, und `README.md` führt den neuen Skill und den Testbefehl auf.

## Tests / Verifikation

- [ ] Neue Datei `plugins/software-factory/tests/ux.test.mjs` prüft in temporären Git-Projekten wie `e2e.test.mjs` die Urteile `passed`, `rejected` und `not_required` einschließlich Exit-Code.
- [ ] Negativtests: fehlgeschlagener Befehl, fehlender Befehl, nicht ausgeführter Befehl, unvollständiger Befund, fehlender Beleg, fehlende Screenshots, unvollständige Heuristiken, fehlender Block `ux`.
- [ ] Ein Test belegt, dass heuristische und ästhetische Befunde allein das Urteil `passed` nicht ändern.
- [ ] Ein Test belegt, dass ein UX-Ergebnis `state()` nicht verändert, keinen Hook auslöst und nach einer Produktänderung ungültig ist.
- [ ] Ein Test prüft Frontmatter, Referenzdateien, Links und die zehn Heuristiken.
- [ ] Dokumentierter Probelauf in einem Beispielprojekt mit Web-Oberfläche: Ein absichtlich eingebauter Accessibility-Verstoß wird von axe-core gefunden und verhindert den Merge. Nach der Korrektur lautet das Urteil `passed`.
- [ ] `node --test plugins/software-factory/tests/ux.test.mjs plugins/software-factory/tests/e2e.test.mjs` endet mit Exit-Code `0`.
- [ ] Alle neuen oder geänderten Tests bestehen.
- [ ] Alle bestehenden relevanten Tests bestehen.
- [ ] `for t in plugins/issue-workflow/tests/test-*.sh; do bash "$t" || exit 1; done` endet mit Exit-Code `0`.

## Abhängigkeiten

- Keine
