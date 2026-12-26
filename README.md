# GiroCrab · Arbeitslog von nichtmonti

[Eintrag ergänzen](https://github.com/nichtmonti/GiroCrab/edit/worklog/README.md) · [Offene PRs](https://github.com/GiroCrab/GiroCrab/pulls?q=is%3Apr+is%3Aopen+author%3Anichtmonti) · [Mir zugewiesen](https://github.com/GiroCrab/GiroCrab/issues?q=is%3Aissue+is%3Aopen+assignee%3Anichtmonti) · [Gemergte PRs](https://github.com/GiroCrab/GiroCrab/pulls?q=is%3Apr+is%3Amerged+author%3Anichtmonti)

Stand 26.12.2026 · Öffentlich · Separater Branch `worklog`

## Jetzt

| PR | Stand | Nächster Schritt |
|---|---|---|
| [#3904](https://github.com/GiroCrab/GiroCrab/pull/3904) · Abgleich der Tags je Teil | Offen · [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Zwei Geräte ändern unterschiedliche Teile. Nach dem Merge prüfen, dass entfernte Tags nicht zurückkehren. |
| [#3900](https://github.com/GiroCrab/GiroCrab/pull/3900) · macOS-Tests | Offen | Schwärzung und Layout ohne Bildvergleiche prüfen. |

- [ ] [#3667](https://github.com/GiroCrab/GiroCrab/issues/3667) **Vor 1.0 geplant, unbesetzt** — Investment-Rolle für eindeutige Bestandskategorien übernehmen und Abgleich mit zwei Geräten testen. Danach Kategorie vor Kontoart, Text und Händlerart auswerten. Reihenfolge mit [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) abstimmen.
- [ ] [#3510](https://github.com/GiroCrab/GiroCrab/issues/3510) **Umbuchungen** — Bestehende Tresore anhand von [#3895](https://github.com/GiroCrab/GiroCrab/pull/3895) prüfen. Reihenfolge eigener Regeln und manuell umkategorisierte Gegenbuchungen klären.
- [ ] [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) **Android** — [Rückmeldung](https://github.com/GiroCrab/GiroCrab/issues/3148#issuecomment-8072124735) liegt vor. Bei fehlender Kernsumme keine Ersatzrechnung im eigenen Tresor. Monatskopf und Top-Kategorien getrennt prüfen. Dialogprüfung mit [#1431](https://github.com/GiroCrab/GiroCrab/issues/1431) abstimmen.
- [ ] [#2171](https://github.com/GiroCrab/GiroCrab/issues/2171) **App-Protokoll** — Alle vier Schritte gemergt. Vor Abschluss die Review-Antworten zu SQLite-Pfaden und ausstehenden Schreibvorgängen prüfen.

### Tags je Teil

[Anfrage #2773](https://github.com/GiroCrab/GiroCrab/issues/2773) · [Eigene Zusage](https://github.com/GiroCrab/GiroCrab/issues/2773#issuecomment-7696000689) · Codeprüfung auf `a0497398`

- [x] Core: Übernahme bestehender Tags, Abgleich, Summen, Filter und gemeinsame Anzeige. Beim Aufheben bleiben die Tags erhalten. Apple und Linux unterstützen die Bearbeitung je Teil in der Detailansicht.
- [x] [#3892](https://github.com/GiroCrab/GiroCrab/pull/3892) ermöglicht explizite Tags je Teil in `set_splits`.
- [ ] Für die nächste Mac-Sitzung (SwiftUI): Tags direkt im Aufteilen-Dialog bearbeiten. Änderungen im Entwurf halten, beim Abbrechen verwerfen und mit der Aufteilung gemeinsam speichern. Für neue Teile gibt es vor dem Speichern noch keine UUID.
- **Kategorievorgabe beibehalten** — Apple und Linux übernehmen die Kategorie für den Restbetrag. Weitere Teile bleiben bewusst leer ([#3151](https://github.com/GiroCrab/GiroCrab/issues/3151)). Die abweichende Idee aus #2773 ist kein Fehler. Bereits gesetzte Tags werden weiter vererbt, damit die Tag-Summen stabil bleiben.
- [ ] Windows: Tags je Teil bearbeiten. Die bisherige Aktion für ganze Buchungen ändert die Zeile vor der Antwort des Core. Prüfen, ob nach Ablehnung eine falsche Anzeige bleibt. [#3147](https://github.com/GiroCrab/GiroCrab/issues/3147) deckt diesen Editor nicht ab.
- [ ] Android: Bearbeitung je Teil im Android-Plan mit tilllt abstimmen. Keine eigene Android-Implementierung eingeplant.

**Abnahme** — 100 € mit Kategorie und „Urlaub“ in 70 € und 30 € aufteilen. Bei 30 € den Tag entfernen. Nach erneutem Öffnen zeigt die Buchung „Urlaub“ einmal, Filter und Summe zählen 70 €. Abbrechen verändert nichts. Vor Abschluss offene Plattformarbeit ausdrücklich abgrenzen und verlinken.

## Wiedervorlage

| Wenn … | Dann … |
|---|---|
| Rückmeldung zu [#931](https://github.com/GiroCrab/GiroCrab/issues/931) vorliegt | Offene Zuordnungsfragen mit [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) abgleichen. |
| Ein ADR entschieden ist | Abgleich [#1871](https://github.com/GiroCrab/GiroCrab/pull/1871) → [#1870](https://github.com/GiroCrab/GiroCrab/issues/1870) und [#1840](https://github.com/GiroCrab/GiroCrab/issues/1840), Beträge [#1966](https://github.com/GiroCrab/GiroCrab/pull/1966) → [#1965](https://github.com/GiroCrab/GiroCrab/issues/1965), Bestätigung [#3702](https://github.com/GiroCrab/GiroCrab/pull/3702) → [#2648](https://github.com/GiroCrab/GiroCrab/issues/2648) und [#3756](https://github.com/GiroCrab/GiroCrab/issues/3756) aktualisieren. |
| Die Entwürfe [#3302](https://github.com/GiroCrab/GiroCrab/pull/3302) und [#3303](https://github.com/GiroCrab/GiroCrab/pull/3303) entschieden sind | Konsequenzen für Auswertungen und Darlehen in [#931](https://github.com/GiroCrab/GiroCrab/issues/931) festhalten. |

## Später · mögliche Aufgaben

- [ ] [#2346](https://github.com/GiroCrab/GiroCrab/issues/2346) — Weitere Währungen bei Tag-Summen anzeigen. Zuständigkeit offen.
- [ ] [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) — [#3730](https://github.com/GiroCrab/GiroCrab/issues/3730) und [#3731](https://github.com/GiroCrab/GiroCrab/issues/3731) nur vor dem Release Candidate mit vollständigen Umstiegstests. [#3732](https://github.com/GiroCrab/GiroCrab/issues/3732), [#3733](https://github.com/GiroCrab/GiroCrab/issues/3733) und [#3734](https://github.com/GiroCrab/GiroCrab/issues/3734) nach 1.0.

- [ ] [#3740](https://github.com/GiroCrab/GiroCrab/issues/3740) — übrige Browserimporte nach AirPlus. Zuständigkeit für Teil 2 klären.
- [ ] [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) — Apple- und Linux-Ansichten auf die Einstufung des Core umstellen und verbleibende direkte Einstufungen abbauen.
- [ ] [#1875](https://github.com/GiroCrab/GiroCrab/issues/1875) — CI-Abdeckung und ADR-Index prüfen, Zuständigkeit für Schritte 2 und 3 klären.
- [ ] [#3151](https://github.com/GiroCrab/GiroCrab/issues/3151) — Kategorievorschläge für Splitbuchungen. Zuerst Core für ersten Teil und zuletzt verwendete Kategorien, danach die Oberflächen.
- [ ] [#2646](https://github.com/GiroCrab/GiroCrab/issues/2646) — Release-Werkzeuge und reproduzierbare Builds mit [#2867](https://github.com/GiroCrab/GiroCrab/issues/2867) abgleichen.

## Erledigt

### 26.12.2026

- [x] [#1662](https://github.com/GiroCrab/GiroCrab/issues/1662) geschlossen. Die Folgeaufgaben stehen in [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773), [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) und [#3151](https://github.com/GiroCrab/GiroCrab/issues/3151). Export und Druck auf iPhone/iPad sowie Windows und Linux sind ungeprüft. Neue Fehler separat melden.
- [x] [#2819](https://github.com/GiroCrab/GiroCrab/issues/2819) nach Bestätigung durch den Melder geschlossen.
- [x] [#3891](https://github.com/GiroCrab/GiroCrab/pull/3891) Android-Werkzeuge, [#3892](https://github.com/GiroCrab/GiroCrab/pull/3892) API für Split-Tags, [#3893](https://github.com/GiroCrab/GiroCrab/pull/3893) AirPlus-Protokoll, [#3894](https://github.com/GiroCrab/GiroCrab/pull/3894) Datenschutz-Lint, [#3895](https://github.com/GiroCrab/GiroCrab/pull/3895) Prüffälle für Umbuchungen und [#3896](https://github.com/GiroCrab/GiroCrab/pull/3896) Android-Summen übernommen.
- [x] [#3840](https://github.com/GiroCrab/GiroCrab/pull/3840) App-Protokoll und [#3928](https://github.com/GiroCrab/GiroCrab/pull/3928) Ergänzung zu ADR 0014 übernommen.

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
