# GiroCrab · Arbeitslog von nichtmonti

[Eintrag ergänzen](https://github.com/nichtmonti/GiroCrab/edit/worklog/README.md) · [Offene PRs](https://github.com/GiroCrab/GiroCrab/pulls?q=is%3Apr+is%3Aopen+author%3Anichtmonti) · [Mir zugewiesen](https://github.com/GiroCrab/GiroCrab/issues?q=is%3Aissue+is%3Aopen+assignee%3Anichtmonti) · [Gemergte PRs](https://github.com/GiroCrab/GiroCrab/pulls?q=is%3Apr+is%3Amerged+author%3Anichtmonti)

Stand 26.12.2026 · Öffentlich · Separater Branch `worklog`

## Jetzt

Schwerpunkt sind Core, Linux-App, lokale Schnittstelle, CI und Doku. macOS kommt gelegentlich dazu. Android und Windows stehen unter [Nachrangig](#nachrangig-android-und-windows).

1. #3966 und #3969 sind auf main nachgezogen, die Konflikte sind gelöst. Vor der Freigabe die CI auf dem neuen Stand prüfen.
2. Für die neun Entwürfe #3965–#3970 und #3982–#3984 fehlt ein bestätigtes CodeRabbit-Review auf dem aktuellen Commit. Bei #3966 bezieht sich das Review auf `ae77d0d`, der aktuelle Stand ist `4a0e227`.
3. Bei #3900, #3966, #3968 und #3970 stehen abgebrochene Checks neben erfolgreichen Läufen. Vor einem Neustart prüfen, ob derselbe Job für denselben Commit bereits erfolgreich war.

| PR | Stand | Nächster Schritt |
|---|---|---|
| [#3966](https://github.com/GiroCrab/GiroCrab/pull/3966) · Split-Tags im Core | Entwurf · [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Auf main nachgezogen, Core-Tests danach bestanden. Linux-Tests in der CI prüfen. Der Linux-Dialog lädt seine Daten jetzt über `split_editor_state`. Das Speichern der Tags ist noch an keinen Dialog angebunden. |
| [#3969](https://github.com/GiroCrab/GiroCrab/pull/3969) · Datenschutz auf Apple | Entwurf · [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) | Auf main nachgezogen. Den Job `swift` in der CI prüfen, lokal ist Swift nicht gebaut. Danach die Schwärzung auf dem Mac ansehen. |
| [#3967](https://github.com/GiroCrab/GiroCrab/pull/3967) · Investment-Rolle | Entwurf · [#3667](https://github.com/GiroCrab/GiroCrab/issues/3667) | Abgleichtest. Migration und Vorrang der Kategorie bleiben offen. |
| [#3970](https://github.com/GiroCrab/GiroCrab/pull/3970) · Datenschutz unter Linux | Entwurf · [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) | Debian 13 und Qt 6.6 sind auf `0f473d0` grün. Kategorievorschlag im Privatmodus sowohl sichtbar als auch mit Bildschirmleser prüfen. |
| [#3982](https://github.com/GiroCrab/GiroCrab/pull/3982) · Umbuchungen | Entwurf · [#3510](https://github.com/GiroCrab/GiroCrab/issues/3510) | Der Test verlangt die fehlerhafte Zwischenzuordnung als Umbuchung nicht mehr. Die automatische Zuordnung und die Migration bestehender Tresore bleiben offen. |
| [#3983](https://github.com/GiroCrab/GiroCrab/pull/3983) · Kategorievorschläge | Entwurf · [#3151](https://github.com/GiroCrab/GiroCrab/issues/3151) | Beim Anbinden der Dialoge die Reihenfolge Kategorie → Regel → Verlauf prüfen. Weitere Teile bleiben leer. Bis zu fünf zuletzt verwendete Kategorien anbieten, denselben Händler zuerst. |
| [#3984](https://github.com/GiroCrab/GiroCrab/pull/3984) · Tag-Summen | Entwurf · [#2346](https://github.com/GiroCrab/GiroCrab/issues/2346) | Swift-CI grün. Auf dem Mac reine USD-Tags, gemischte Währungen und Summen von null prüfen. Vorher- und Nachher-Screenshots ergänzen. Händler und Dashboard getrennt behandeln. |
| [#3900](https://github.com/GiroCrab/GiroCrab/pull/3900) · macOS-Tests | Entwurf | Schwärzung und Layout ohne Bildvergleiche prüfen. |

- [ ] [#3667](https://github.com/GiroCrab/GiroCrab/issues/3667) **Vor 1.0 geplant, unbesetzt** — Investment-Rolle für eindeutige Bestandskategorien übernehmen und Abgleich mit zwei Geräten testen. Danach Kategorie vor Kontoart, Text und Händlerart auswerten. Reihenfolge mit [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) abstimmen.
- [ ] [#3510](https://github.com/GiroCrab/GiroCrab/issues/3510) **Umbuchungen** — Bestehende Tresore anhand von [#3895](https://github.com/GiroCrab/GiroCrab/pull/3895) prüfen. Reihenfolge eigener Regeln und manuell umkategorisierte Gegenbuchungen klären.
- [ ] [#3974](https://github.com/GiroCrab/GiroCrab/issues/3974) **Abgleich mit drei Geräten** — Eine Tag-Änderung an einem Teil kann je nach Reihenfolge verloren gehen. Folge von [#3904](https://github.com/GiroCrab/GiroCrab/pull/3904), braucht einen eigenen Schema-Schritt. Offen ist, wie lange Angaben zu entfernten Teilen aufbewahrt werden. Dabei auch prüfen, dass entfernte Tags nicht zurückkehren.
- [ ] [#2171](https://github.com/GiroCrab/GiroCrab/issues/2171) **App-Protokoll** — Alle vier Schritte gemergt. SQLite-Pfade und wartende Einträge sind im Review geklärt. Zwei spätere Hinweise bleiben offen. [Sperre bei Dateizugriff](https://github.com/GiroCrab/GiroCrab/pull/3840#discussion_r5059899446) und [fehlgeschlagene Löschung](https://github.com/GiroCrab/GiroCrab/pull/3840#discussion_r5059899448) prüfen.

### Arbeitsstände im Fork

Ausgangspunkt ist [312a5f61](https://github.com/GiroCrab/GiroCrab/commit/312a5f617828fa86d3cc0e446f651086376cd7ab). Die Tabelle dokumentiert frühere Entwürfe. Maßgeblich sind die aktuellen PRs unter [Jetzt](#jetzt) und [Nachrangig](#nachrangig-android-und-windows).

| Zweig | Issue | Stand |
|---|---|---|
| [`fix/android-flow-fallback`](https://github.com/nichtmonti/GiroCrab/tree/fix/android-flow-fallback) | [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) | Bei fehlender Kernsumme Hinweis statt Ersatzsumme. Die Android-CI zu #3968 ist auf `21fddb0` grün. |
| [`fix/category-name-privacy`](https://github.com/nichtmonti/GiroCrab/tree/fix/category-name-privacy) | [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) | 47 direkte Einstufungen in 26 Dateien ersetzt. Datenschutz-Lint bestanden. Weitere Ansichten bleiben offen. |
| [`fix/windows-confirm-tags`](https://github.com/nichtmonti/GiroCrab/tree/fix/windows-confirm-tags) | [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Bei abgelehnter Änderung bleiben die gespeicherten Tags sichtbar. |
| [`feat/split-draft-tags`](https://github.com/nichtmonti/GiroCrab/tree/feat/split-draft-tags) | [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Der Core-Teil ist [#3966](https://github.com/GiroCrab/GiroCrab/pull/3966). Die Anbindung in den Dialogen von Apple und Windows liegt nur hier. Abnahme auf den Zielplattformen offen. |
| [`feat/split-category-suggestions`](https://github.com/nichtmonti/GiroCrab/tree/feat/split-category-suggestions) | [#3151](https://github.com/GiroCrab/GiroCrab/issues/3151) | Vorschlag für den ersten Teil und zuletzt verwendete Kategorien im Core. Aufruf aus den Apps offen. |
| [`feat/category-role-upgrade`](https://github.com/nichtmonti/GiroCrab/tree/feat/category-role-upgrade) | [#3667](https://github.com/GiroCrab/GiroCrab/issues/3667) | Abgleich der automatischen Investment-Rolle und Prüffall für die Startregeln aus #3510. Keine Änderung an bestehenden Tresoren. |
| [`feat/tag-other-currencies`](https://github.com/nichtmonti/GiroCrab/tree/feat/tag-other-currencies) | [#2346](https://github.com/GiroCrab/GiroCrab/issues/2346) | Core und Apple-Tagfilter zeigen Fremdwährungen getrennt. Händler und Dashboard bleiben offen. |

### Prüfstand vom 26.12.

- [#3970](https://github.com/GiroCrab/GiroCrab/pull/3970) — Der lokale Linux-Test `dispatch::tests::privacy_level_by_name` bestand auf `15b875e`. Die spätere Änderung für Bildschirmleser braucht eine eigene Sicht- und Bedienprüfung.
- [#3982](https://github.com/GiroCrab/GiroCrab/pull/3982), [#3983](https://github.com/GiroCrab/GiroCrab/pull/3983) und [#3984](https://github.com/GiroCrab/GiroCrab/pull/3984) — Laut PR-Beschreibungen bestanden im gemeinsamen Linux-Lauf 4.344 Core-Tests und elf weitere Tests für Währungen und Schema. 15 Tests wurden ignoriert. Clippy mit `serde` blieb ohne Befund.

**Frühere Arbeitsstände im Fork**

- Core auf Linux, gemeinsame Prüfung der vier `feat/`-Zweige aus der Tabelle: 4.344 Tests bestanden, 15 ignoriert. Für die lokalen Testserver war ein Lauf außerhalb der Sandbox erforderlich.
- Windows-Client auf Linux: 553 Tests für `feat/split-draft-tags` und drei Tag-Tests für `fix/windows-confirm-tags` bestanden. Bedienung und Darstellung auf Windows noch prüfen.
- Lokale Tests auf Android und Apple standen bei diesem Lauf aus. Es wurde kein bestehender Tresor migriert.
- Vor der Migration zu #3510 den Fall „Shop, Bankeinzug“ klären. Der Test mit allen Startregeln bestätigt, dass Einkauf und Erstattung beide neutral werden. Der Saldo allein zeigt den Fehler nicht.
- #3667 prüft den Abgleich bei gleicher und geänderter Position der Kategorie. Die Umstellung der Klassifikation und die einmalige Übernahme der Rolle stehen aus. Die Schemaversion von #3904 ist inzwischen auf main.

### Tags je Teil

[Anfrage #2773](https://github.com/GiroCrab/GiroCrab/issues/2773) · [Eigene Zusage](https://github.com/GiroCrab/GiroCrab/issues/2773#issuecomment-7696000689) · Codeprüfung auf `312a5f61`

- [x] Core: Übernahme bestehender Tags, Abgleich, Summen, Filter und gemeinsame Anzeige. Beim Aufheben bleiben die Tags erhalten. Apple und Linux unterstützen die Bearbeitung je Teil in der Detailansicht.
- [x] [#3892](https://github.com/GiroCrab/GiroCrab/pull/3892) ermöglicht explizite Tags je Teil in `set_splits`.
- [ ] Apple: Entwurf im Aufteilen-Dialog mit neuen und vorhandenen Teilen testen. Speichern und Abbrechen auf Mac, iPhone und iPad prüfen.
- **Kategorievorgabe beibehalten** — Apple und Linux übernehmen die Kategorie für den Restbetrag. Weitere Teile bleiben bewusst leer ([#3151](https://github.com/GiroCrab/GiroCrab/issues/3151)). Die abweichende Idee aus #2773 ist kein Fehler. Bereits gesetzte Tags werden weiter vererbt, damit die Tag-Summen stabil bleiben.

**Abnahme** — 100 € mit Kategorie und „Urlaub“ in 70 € und 30 € aufteilen. Bei 30 € den Tag entfernen. Nach erneutem Öffnen zeigt die Buchung „Urlaub“ einmal, Filter und Summe zählen 70 €. Abbrechen verändert nichts. Vor Abschluss offene Plattformarbeit ausdrücklich abgrenzen und verlinken.

## Nachrangig: Android und Windows

Nur bei konkretem Anlass weiterführen.

| PR | Stand | Nächster Schritt |
|---|---|---|
| [#3965](https://github.com/GiroCrab/GiroCrab/pull/3965) · Windows-Taganzeige | Entwurf · [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Abgelehnte Änderung im Inspektor prüfen. |
| [#3968](https://github.com/GiroCrab/GiroCrab/pull/3968) · Android-Summen | Entwurf · [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) | Fehlerfall prüfen. Monatskopf und Top-Kategorien separat behandeln. |

- [ ] [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) **Android** — [Rückmeldung](https://github.com/GiroCrab/GiroCrab/issues/3148#issuecomment-8072124735) liegt vor. Bei fehlender Kernsumme keine Ersatzrechnung im eigenen Tresor. Monatskopf und Top-Kategorien getrennt prüfen. Dialogprüfung mit [#1431](https://github.com/GiroCrab/GiroCrab/issues/1431) abstimmen.
- [ ] [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) **Windows** — Tag-Auswahl im Aufteilen-Dialog testen. Bei einer aufgeteilten Buchung einen Tag für die ganze Buchung ändern. Nach Ablehnung müssen Zeile und Inspektor unverändert bleiben.
- [ ] [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) **Android** — Bearbeitung je Teil im Android-Plan mit tilllt abstimmen. Keine eigene Android-Implementierung eingeplant.

## Wiedervorlage

Die ADR-Entwürfe [#1871](https://github.com/GiroCrab/GiroCrab/pull/1871), [#1966](https://github.com/GiroCrab/GiroCrab/pull/1966), [#3302](https://github.com/GiroCrab/GiroCrab/pull/3302) und [#3303](https://github.com/GiroCrab/GiroCrab/pull/3303) haben Konflikte mit main. Vor einer Entscheidung nachziehen. [#3702](https://github.com/GiroCrab/GiroCrab/pull/3702) zu ADR 0013 ist ebenfalls ein Entwurf und derzeit konfliktfrei.

| Wenn … | Dann … |
|---|---|
| Rückmeldung zu [#931](https://github.com/GiroCrab/GiroCrab/issues/931) vorliegt | Offene Zuordnungsfragen mit [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) abgleichen. |
| Ein ADR entschieden ist | Abgleich [#1871](https://github.com/GiroCrab/GiroCrab/pull/1871) → [#1870](https://github.com/GiroCrab/GiroCrab/issues/1870) und [#1840](https://github.com/GiroCrab/GiroCrab/issues/1840), Beträge [#1966](https://github.com/GiroCrab/GiroCrab/pull/1966) → [#1965](https://github.com/GiroCrab/GiroCrab/issues/1965), Bestätigung [#3702](https://github.com/GiroCrab/GiroCrab/pull/3702) → [#2648](https://github.com/GiroCrab/GiroCrab/issues/2648) und [#3756](https://github.com/GiroCrab/GiroCrab/issues/3756) aktualisieren. |
| Die Entwürfe [#3302](https://github.com/GiroCrab/GiroCrab/pull/3302) und [#3303](https://github.com/GiroCrab/GiroCrab/pull/3303) entschieden sind | Konsequenzen für Auswertungen und Darlehen in [#931](https://github.com/GiroCrab/GiroCrab/issues/931) festhalten. |

## Weitere Schritte

- [ ] [#2346](https://github.com/GiroCrab/GiroCrab/issues/2346) — Weitere Währungen im Tagfilter auf Apple prüfen. Übrige Plattformen abgleichen.
- [ ] [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) — [#3730](https://github.com/GiroCrab/GiroCrab/issues/3730) und [#3731](https://github.com/GiroCrab/GiroCrab/issues/3731) nur vor dem Release Candidate mit vollständigen Umstiegstests. [#3732](https://github.com/GiroCrab/GiroCrab/issues/3732), [#3733](https://github.com/GiroCrab/GiroCrab/issues/3733) und [#3734](https://github.com/GiroCrab/GiroCrab/issues/3734) nach 1.0.

- [ ] [#3740](https://github.com/GiroCrab/GiroCrab/issues/3740) — übrige Browserimporte nach AirPlus. Zuständigkeit für Teil 2 klären.
- [ ] [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) — Apple- und Linux-Ansichten auf die Einstufung des Core umstellen und verbleibende direkte Einstufungen abbauen.
- [ ] [#1875](https://github.com/GiroCrab/GiroCrab/issues/1875) — CI-Abdeckung und ADR-Index prüfen, Zuständigkeit für Schritte 2 und 3 klären.
- [ ] [#3151](https://github.com/GiroCrab/GiroCrab/issues/3151) — Kategorievorschläge für Splitbuchungen. Nach [#3983](https://github.com/GiroCrab/GiroCrab/pull/3983) die Vorschläge in den Dialogen anbinden.
- [ ] [#2646](https://github.com/GiroCrab/GiroCrab/issues/2646) — Release-Werkzeuge und reproduzierbare Builds mit [#2867](https://github.com/GiroCrab/GiroCrab/issues/2867) abgleichen.

## Erledigt

### 26.12.2026

- [x] [#3904](https://github.com/GiroCrab/GiroCrab/pull/3904) — Unabhängige Tag-Änderungen an verschiedenen Teilen beim Geräteabgleich erhalten.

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
