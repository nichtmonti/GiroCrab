# GiroCrab · Arbeitslog von nichtmonti

[Eintrag ergänzen](https://github.com/nichtmonti/GiroCrab/edit/worklog/README.md) · [Offene PRs](https://github.com/GiroCrab/GiroCrab/pulls?q=is%3Apr+is%3Aopen+author%3Anichtmonti) · [Mir zugewiesen](https://github.com/GiroCrab/GiroCrab/issues?q=is%3Aissue+is%3Aopen+assignee%3Anichtmonti) · [Gemergte PRs](https://github.com/GiroCrab/GiroCrab/pulls?q=is%3Apr+is%3Amerged+author%3Anichtmonti)

Stand 25.12.2026 · Öffentlich · Separater Branch `worklog`

## Jetzt

| PR | Stand | Nächster Schritt |
|---|---|---|
| [#3892](https://github.com/GiroCrab/GiroCrab/pull/3892) · Tags je Teil | Offen · [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Nach Merge die API im Issue abhaken. [Offene Punkte](#tags-je-teil) vor Abschluss klären. |
| [#3891](https://github.com/GiroCrab/GiroCrab/pull/3891) · Android-Build | Offen · [#2646](https://github.com/GiroCrab/GiroCrab/issues/2646) | Installationshinweis korrigiert. Android-CI prüfen, dann Gradle-Prüfsumme und cargo-ndk im Tracker nachziehen. |
| [#3893](https://github.com/GiroCrab/GiroCrab/pull/3893) · AirPlus | Offen · [#3740](https://github.com/GiroCrab/GiroCrab/issues/3740) | Nach Merge AirPlus in der Tabelle auf Core umstellen. Übrige Browserimporte einzeln prüfen. |
| [#3894](https://github.com/GiroCrab/GiroCrab/pull/3894) · Datenschutz | Offen · [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) | Nach dem Lint die ersten Apple- und Linux-Ansichten umstellen und die Grenzwerte senken. |
| [#3895](https://github.com/GiroCrab/GiroCrab/pull/3895) · Umbuchungen | Offen · [#3510](https://github.com/GiroCrab/GiroCrab/issues/3510) | Prüffälle vor der Migration bestehender Tresore durchgehen. |
| [#3896](https://github.com/GiroCrab/GiroCrab/pull/3896) · Android-Summen | Offen · [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) | Monatskopf, Top-Kategorien und Fehlerfall getrennt klären. Mit [#1431](https://github.com/GiroCrab/GiroCrab/issues/1431) und [#1662](https://github.com/GiroCrab/GiroCrab/issues/1662) abgleichen. |

- [ ] [#2171](https://github.com/GiroCrab/GiroCrab/issues/2171) **App-Protokoll** — [#3840](https://github.com/GiroCrab/GiroCrab/pull/3840) weiterverfolgen. Zwei beantwortete Review-Punkte zu SQLite-Pfaden und ausstehenden Schreibvorgängen vor Abschluss prüfen.
- [ ] [#3510](https://github.com/GiroCrab/GiroCrab/issues/3510) **Umbuchungen** — [#3793](https://github.com/GiroCrab/GiroCrab/pull/3793) ist für neue Tresore gemergt. Schritt 1 im Tracker abhaken und vor der Migration die Reihenfolge mit [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) abgleichen.
- [ ] **Android** — Für [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) zuerst den Fehlerfall von `selectionFlow` mit einer Umbuchung nachstellen. Im eigenen Tresor soll bei einem Fehler keine irreführende Summe erscheinen.

### Tags je Teil

[Anfrage #2773](https://github.com/GiroCrab/GiroCrab/issues/2773) · [Eigene Zusage](https://github.com/GiroCrab/GiroCrab/issues/2773#issuecomment-7696000689) · Codeprüfung auf `a0497398`

- [x] Core: Übernahme bestehender Tags, Abgleich, Summen, Filter und gemeinsame Anzeige. Beim Aufheben bleiben die Tags erhalten. Apple und Linux unterstützen die Bearbeitung je Teil in der Detailansicht.
- [ ] [#3892](https://github.com/GiroCrab/GiroCrab/pull/3892) abwarten. Die lokale API liest Tags je Teil bereits. Erst der PR ermöglicht die explizite Angabe in `set_splits`.
- [ ] Für die nächste Mac-Sitzung (SwiftUI): Tags direkt im Aufteilen-Dialog bearbeiten. Änderungen im Entwurf halten, beim Abbrechen verwerfen und mit der Aufteilung gemeinsam speichern. Für neue Teile gibt es vor dem Speichern noch keine UUID.
- **Kategorievorgabe beibehalten** — Apple und Linux übernehmen die Kategorie für den Restbetrag. Weitere Teile bleiben bewusst leer ([#3151](https://github.com/GiroCrab/GiroCrab/issues/3151)). Die abweichende Idee aus #2773 ist kein Fehler. Bereits gesetzte Tags werden weiter vererbt, damit die Tag-Summen stabil bleiben.
- [ ] Windows: Tags je Teil bearbeiten. Die bisherige Aktion für ganze Buchungen ändert die Zeile vor der Antwort des Core. Prüfen, ob nach Ablehnung eine falsche Anzeige bleibt. [#3147](https://github.com/GiroCrab/GiroCrab/issues/3147) deckt diesen Editor nicht ab.
- [ ] Android: Bearbeitung je Teil im Android-Plan mit tilllt abstimmen. Keine eigene Android-Implementierung eingeplant.

**Abnahme** — 100 € mit Kategorie und „Urlaub“ in 70 € und 30 € aufteilen. Bei 30 € den Tag entfernen. Nach erneutem Öffnen zeigt die Buchung „Urlaub“ einmal, Filter und Summe zählen 70 €. Abbrechen verändert nichts. Vor Abschluss offene Plattformarbeit ausdrücklich abgrenzen und verlinken.

## Wiedervorlage

| Wenn … | Dann … |
|---|---|
| [#3840](https://github.com/GiroCrab/GiroCrab/pull/3840) gemergt ist | In [#2171](https://github.com/GiroCrab/GiroCrab/issues/2171) Punkt 4 abhaken und Abschluss prüfen. |
| Rückmeldung zu [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) vorliegt | Umbuchungen prüfen und den Stand in [#1431](https://github.com/GiroCrab/GiroCrab/issues/1431) und [#1662](https://github.com/GiroCrab/GiroCrab/issues/1662) nachziehen. |
| Die offenen Split-Fälle geklärt sind | [#1662](https://github.com/GiroCrab/GiroCrab/issues/1662) auf verbleibende Importfälle prüfen und über Abschluss entscheiden. |
| Rückmeldung zu [#931](https://github.com/GiroCrab/GiroCrab/issues/931) vorliegt | Offene Zuordnungsfragen mit [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) abgleichen. |
| Der Test bei der Berliner Sparkasse bestätigt ist | In [#2819](https://github.com/GiroCrab/GiroCrab/issues/2819) den Abschluss mit dem Melder klären. |
| Ein ADR entschieden ist | Abgleich [#1871](https://github.com/GiroCrab/GiroCrab/pull/1871) → [#1870](https://github.com/GiroCrab/GiroCrab/issues/1870) und [#1840](https://github.com/GiroCrab/GiroCrab/issues/1840), Beträge [#1966](https://github.com/GiroCrab/GiroCrab/pull/1966) → [#1965](https://github.com/GiroCrab/GiroCrab/issues/1965), Bestätigung [#3702](https://github.com/GiroCrab/GiroCrab/pull/3702) → [#2648](https://github.com/GiroCrab/GiroCrab/issues/2648) und [#3756](https://github.com/GiroCrab/GiroCrab/issues/3756) aktualisieren. |
| Die Entwürfe [#3302](https://github.com/GiroCrab/GiroCrab/pull/3302) und [#3303](https://github.com/GiroCrab/GiroCrab/pull/3303) entschieden sind | Konsequenzen für Auswertungen und Darlehen in [#931](https://github.com/GiroCrab/GiroCrab/issues/931) festhalten. |

## Später · mögliche Aufgaben

- [ ] [#3740](https://github.com/GiroCrab/GiroCrab/issues/3740) — übrige Browserimporte nach AirPlus. Zuständigkeit für Teil 2 klären.
- [ ] [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) — Apple- und Linux-Ansichten auf die Einstufung des Core umstellen und verbleibende direkte Einstufungen abbauen.
- [ ] [#1875](https://github.com/GiroCrab/GiroCrab/issues/1875) — CI-Abdeckung und ADR-Index prüfen, Zuständigkeit für Schritte 2 und 3 klären.
- [ ] [#3151](https://github.com/GiroCrab/GiroCrab/issues/3151) — Kategorievorschläge für Splitbuchungen.
- [ ] [#2646](https://github.com/GiroCrab/GiroCrab/issues/2646) — Release-Werkzeuge und reproduzierbare Builds mit [#2867](https://github.com/GiroCrab/GiroCrab/issues/2867) abgleichen.

## Erledigt

### Auf main übernommen

- [x] [#3793](https://github.com/GiroCrab/GiroCrab/pull/3793) — Startregel für Umbuchungen in neuen Tresoren.
- [x] [#3860](https://github.com/GiroCrab/GiroCrab/pull/3860), [#3863](https://github.com/GiroCrab/GiroCrab/pull/3863) und [#3864](https://github.com/GiroCrab/GiroCrab/pull/3864) — Swift-Tests parallelisiert, Zeitlimit gesetzt und Demo-Tresor für weitere Testklassen wiederverwendet.

### Bestandsaufnahme vom 25.12.2026

- [x] 24 Issues aktualisiert, [#2171](https://github.com/GiroCrab/GiroCrab/issues/2171) und [#3510](https://github.com/GiroCrab/GiroCrab/issues/3510) übernommen, [#2770](https://github.com/GiroCrab/GiroCrab/issues/2770) abgeschlossen.
- [x] Lokale Schnittstelle für Aufteilungen einschließlich MCP umgesetzt ([#3367](https://github.com/GiroCrab/GiroCrab/pull/3367)). Schreibfreigaben dokumentiert ([#3381](https://github.com/GiroCrab/GiroCrab/pull/3381)).
- [x] Tags je Teil im Core ([#3177](https://github.com/GiroCrab/GiroCrab/pull/3177), [#3328](https://github.com/GiroCrab/GiroCrab/pull/3328)), unter Linux ([#3248](https://github.com/GiroCrab/GiroCrab/pull/3248)) und auf Apple-Geräten ([#3249](https://github.com/GiroCrab/GiroCrab/pull/3249)).
- [x] App-Protokoll im Core, bei fehlgeschlagenem Abgleich und im Problembericht ([#3759](https://github.com/GiroCrab/GiroCrab/pull/3759), [#3802](https://github.com/GiroCrab/GiroCrab/pull/3802), [#3837](https://github.com/GiroCrab/GiroCrab/pull/3837)). Erste Importwege im Abrufprotokoll ([#3768](https://github.com/GiroCrab/GiroCrab/pull/3768)).
- [x] Gegenbuchungen als Regelbedingung und Korrektur für Zahlungsdienste ([#3771](https://github.com/GiroCrab/GiroCrab/pull/3771), [#3789](https://github.com/GiroCrab/GiroCrab/pull/3789)).
- [x] Tag-Namen im Core eingestuft ([#3763](https://github.com/GiroCrab/GiroCrab/pull/3763)), Swift und Rust festgelegt ([#2644](https://github.com/GiroCrab/GiroCrab/pull/2644), [#2647](https://github.com/GiroCrab/GiroCrab/pull/2647)).
- [x] Windows-Lockfile korrigiert ([#3841](https://github.com/GiroCrab/GiroCrab/pull/3841)), Duplikat-Hinweise überarbeitet ([#3842](https://github.com/GiroCrab/GiroCrab/pull/3842)).

## Notizen

Neue Zeile mit Datum, Link und nächstem Schritt ergänzen. Bei Zusagen den Auslöser oben unter **Wiedervorlage** eintragen. Nach dem Merge das zugehörige Issue aktualisieren und den Eintrag mit PR-Link nach **Erledigt** verschieben.

<!-- - JJJJ-MM-TT · Issue/PR · Notiz · Nächster Schritt -->
