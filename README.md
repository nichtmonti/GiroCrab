# GiroCrab · Arbeitslog von nichtmonti

[Eintrag ergänzen](https://github.com/nichtmonti/GiroCrab/edit/worklog/README.md) · [Offene PRs](https://github.com/GiroCrab/GiroCrab/pulls?q=is%3Apr+is%3Aopen+author%3Anichtmonti) · [Mir zugewiesen](https://github.com/GiroCrab/GiroCrab/issues?q=is%3Aissue+is%3Aopen+assignee%3Anichtmonti) · [Gemergte PRs](https://github.com/GiroCrab/GiroCrab/pulls?q=is%3Apr+is%3Amerged+author%3Anichtmonti)

Stand 30.12.2026 · Öffentlich · Separater Branch `worklog`

## Jetzt

Schwerpunkt sind Core, Linux-App, lokale Schnittstelle, CI und Doku. macOS kommt gelegentlich dazu. Android und Windows stehen unter [Nachrangig](#nachrangig-android-und-windows).

1. #3965, #3984, #4063, #4139, #4152, #4204, #4340, #4387, #4395, #4417 und #4418 sind bereit zum Review und warten auf Maintainer.
2. #3966 und #3983 sind gemergt. Jetzt den Aufteilen-Dialog für Windows und Apple auf main nachziehen und beides anbinden: Das Speichern der Tags nutzt noch kein Dialog. Apple setzt auf den PR von jacboy zur Rückfrage beim Entfernen einzelner Teile auf. Die Kategorievorschläge außerhalb des Hauptthreads laden: Ohne Kategorie an der Buchung dauerte der Aufruf in einem Demo-Tresor mit 208.000 Buchungen 0,7 bis 1,2 s.
3. #4049: Nach #4152 fragt Linux nach, bevor einzelne Teile mit Notizen, Tags oder Verknüpfungen entfernt werden. Apple übernimmt jacboy.
4. #4272 ist gemergt. Der nächste Schritt unter Schreibwege im Core ist fertig, der PR dazu ist vorerst zurückgestellt.

| PR | Stand | Nächster Schritt |
|---|---|---|
| [#3984](https://github.com/GiroCrab/GiroCrab/pull/3984) · Tag-Summen | Bereit zum Review · [#2346](https://github.com/GiroCrab/GiroCrab/issues/2346) | CI grün, auf dem Mac geprüft, Screenshots ergänzt. Merge abwarten. Händler und Dashboard getrennt behandeln. |
| [#4063](https://github.com/GiroCrab/GiroCrab/pull/4063) · Hinweis bei falscher Uhr | Bereit zum Review · [#1840](https://github.com/GiroCrab/GiroCrab/issues/1840) | CI grün, Screenshots ergänzt. Merge abwarten. Android zeigt den Hinweis nicht. |
| [#4139](https://github.com/GiroCrab/GiroCrab/pull/4139) · Kategorie vor Stichwort | Bereit zum Review · [#3667](https://github.com/GiroCrab/GiroCrab/issues/3667) | Zwei Fragen zur automatischen Einkommen-Rolle entscheidet das Review. Reihenfolge der Schema-Schritte: [#3974](https://github.com/GiroCrab/GiroCrab/issues/3974). |
| [#4152](https://github.com/GiroCrab/GiroCrab/pull/4152) · Aufteilen unter Linux | Bereit zum Review · [#4049](https://github.com/GiroCrab/GiroCrab/issues/4049) | CI grün. Merge abwarten. |
| [#4204](https://github.com/GiroCrab/GiroCrab/pull/4204) · Eingezogenes Mandat bleibt gesperrt | Bereit zum Review | Hat jetzt Schema-Schritt 84. CI grün. Merge abwarten. Kommt ein anderer Schritt zuerst, die Nummer anpassen ([#3974](https://github.com/GiroCrab/GiroCrab/issues/3974)). |
| [#4340](https://github.com/GiroCrab/GiroCrab/pull/4340) · Konto verschwindet bei doppeltem Zugang nicht mehr | Bereit zum Review | CI grün, Hinweise aus dem Review umgesetzt. Merge abwarten. |
| [#4387](https://github.com/GiroCrab/GiroCrab/pull/4387) · Gebuchte Kartenvormerkung überschreibt nichts Neueres | Bereit zum Review | CI grün, keine Hinweise aus dem automatischen Review. Merge abwarten. |
| [#4395](https://github.com/GiroCrab/GiroCrab/pull/4395) · Demo-Läufe unter Linux lassen den echten Tresor in Ruhe | Bereit zum Review · [#4371](https://github.com/GiroCrab/GiroCrab/issues/4371) | CI und Review abwarten. |
| [#4417](https://github.com/GiroCrab/GiroCrab/pull/4417) · Gelöschte Kategorie lässt sich nicht mehr vergeben | Bereit zum Review | CI und Review abwarten. |
| [#4418](https://github.com/GiroCrab/GiroCrab/pull/4418) · Core-Tests prüfen nach jedem Schreibzugriff 18 Regeln für den Tresor | Bereit zum Review | CI und Review abwarten. |

- [ ] [#3667](https://github.com/GiroCrab/GiroCrab/issues/3667) **Investment-Rolle, vor 1.0** — Rolle für Bestandskategorien und Vorrang der Kategorie stehen in [#4139](https://github.com/GiroCrab/GiroCrab/pull/4139). Reihenfolge mit [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) abstimmen.
- [ ] [#4049](https://github.com/GiroCrab/GiroCrab/issues/4049) **Schutz vor Datenverlust, vor 1.0** — Aufteilungen: Core und lokale Schnittstelle sind mit [#4106](https://github.com/GiroCrab/GiroCrab/pull/4106) gemergt, Linux ist [#4152](https://github.com/GiroCrab/GiroCrab/pull/4152). Für Apple ist [#4226](https://github.com/GiroCrab/GiroCrab/pull/4226) von jacboy gemergt, das Ersetzen durch eine Kategorie ist [#4227](https://github.com/GiroCrab/GiroCrab/pull/4227). Offen sind die Rückfrage vor dem Entfernen einzelner Teile, unter Linux nach #4152, sowie Windows und Android.
- [ ] [#1840](https://github.com/GiroCrab/GiroCrab/issues/1840) **Stempel beim Abgleich** — [#4062](https://github.com/GiroCrab/GiroCrab/pull/4062) und [#4171](https://github.com/GiroCrab/GiroCrab/pull/4171) sind gemergt, ein Lint meldet neue Abweichungen. Offen ist der Hinweis bei falscher Uhr ([#4063](https://github.com/GiroCrab/GiroCrab/pull/4063)).
- [ ] **Schreibwege im Core** — [#4272](https://github.com/GiroCrab/GiroCrab/pull/4272) ist gemergt und behebt Fehler beim Zusammenführen von Buchungen. Als Nächstes schreibt nur noch eine Stelle im Core die Kategorie, abgesichert durch einen Lint. Der Umbau liegt lokal bereit. Notiz und Häkchen folgen nach demselben Muster, danach eine gemeinsame Übergabe der Eingaben, wenn eine Buchung eine andere ersetzt. Von den Korrekturen vorab sind noch [#4340](https://github.com/GiroCrab/GiroCrab/pull/4340) und [#4387](https://github.com/GiroCrab/GiroCrab/pull/4387) offen.
- [ ] [#3510](https://github.com/GiroCrab/GiroCrab/issues/3510) **Umbuchungen** — Die automatische Zuordnung und die Migration bestehender Tresore sind offen. Bestehende Tresore anhand von [#3895](https://github.com/GiroCrab/GiroCrab/pull/3895) prüfen. Reihenfolge eigener Regeln und manuell umkategorisierte Gegenbuchungen klären.
- [ ] [#3974](https://github.com/GiroCrab/GiroCrab/issues/3974) **Abgleich mit drei Geräten** — [#4202](https://github.com/GiroCrab/GiroCrab/pull/4202) und [#4203](https://github.com/GiroCrab/GiroCrab/pull/4203) von jacboy sind gemergt, Schema-Schritt 83 ist damit vergeben. Danach sind #4224, #4204, #4139 und #3873 vorgesehen. #4224 ist noch ein Entwurf, deshalb trägt #4204 jetzt die 84.
- [ ] [#2171](https://github.com/GiroCrab/GiroCrab/issues/2171) **App-Protokoll** — Alle vier Schritte gemergt. SQLite-Pfade und wartende Einträge sind im Review geklärt. Zwei spätere Hinweise bleiben offen. [Sperre bei Dateizugriff](https://github.com/GiroCrab/GiroCrab/pull/3840#discussion_r5059899446) und [fehlgeschlagene Löschung](https://github.com/GiroCrab/GiroCrab/pull/3840#discussion_r5059899448) prüfen.

### Arbeitsstände im Fork

Ausgangspunkt ist [312a5f61](https://github.com/GiroCrab/GiroCrab/commit/312a5f617828fa86d3cc0e446f651086376cd7ab). Die Tabelle dokumentiert frühere Entwürfe. Maßgeblich sind die aktuellen PRs unter [Jetzt](#jetzt) und [Nachrangig](#nachrangig-android-und-windows).

| Zweig | Issue | Stand |
|---|---|---|
| [`fix/android-flow-fallback`](https://github.com/nichtmonti/GiroCrab/tree/fix/android-flow-fallback) | [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) | Bei fehlender Kernsumme Hinweis statt Ersatzsumme. Ersetzt durch [#4274](https://github.com/GiroCrab/GiroCrab/pull/4274) von tilllt. |
| [`fix/category-name-privacy`](https://github.com/nichtmonti/GiroCrab/tree/fix/category-name-privacy) | [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) | 47 direkte Einstufungen in 26 Dateien ersetzt. Datenschutz-Lint bestanden. Weitere Ansichten bleiben offen. |
| [`fix/windows-confirm-tags`](https://github.com/nichtmonti/GiroCrab/tree/fix/windows-confirm-tags) | [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Bei abgelehnter Änderung bleiben die gespeicherten Tags sichtbar. |
| [`feat/split-draft-tags`](https://github.com/nichtmonti/GiroCrab/tree/feat/split-draft-tags) | [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Der Core-Teil ist [#3966](https://github.com/GiroCrab/GiroCrab/pull/3966). Die Anbindung in den Dialogen von Apple und Windows liegt nur hier. Abnahme auf den Zielplattformen offen. |
| [`feat/split-category-suggestions`](https://github.com/nichtmonti/GiroCrab/tree/feat/split-category-suggestions) | [#3151](https://github.com/GiroCrab/GiroCrab/issues/3151) | Vorschlag für den ersten Teil und zuletzt verwendete Kategorien im Core. Aufruf aus den Apps offen. |
| [`feat/category-role-upgrade`](https://github.com/nichtmonti/GiroCrab/tree/feat/category-role-upgrade) | [#3667](https://github.com/GiroCrab/GiroCrab/issues/3667) | Abgleich der automatischen Investment-Rolle und Prüffall für die Startregeln aus #3510. Keine Änderung an bestehenden Tresoren. |
| [`feat/tag-other-currencies`](https://github.com/nichtmonti/GiroCrab/tree/feat/tag-other-currencies) | [#2346](https://github.com/GiroCrab/GiroCrab/issues/2346) | Core und Apple-Tagfilter zeigen Fremdwährungen getrennt. Händler und Dashboard bleiben offen. |

### Prüfstand vom 26.12.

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
| [#3965](https://github.com/GiroCrab/GiroCrab/pull/3965) · Windows-Taganzeige | Bereit zum Review · [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) | Unter Linux mit Demo-Daten geprüft, nicht auf einem Windows-Rechner. Merge abwarten. |

- [ ] [#3148](https://github.com/GiroCrab/GiroCrab/issues/3148) **Android** — [Rückmeldung](https://github.com/GiroCrab/GiroCrab/issues/3148#issuecomment-8072124735) liegt vor. Monatskopf und Top-Kategorien sind mit [#4102](https://github.com/GiroCrab/GiroCrab/pull/4102) auf main. Die fehlende Kernsumme behandelt [#4274](https://github.com/GiroCrab/GiroCrab/pull/4274) von tilllt, #3968 ist deshalb geschlossen. Der Hinweis auf die fehlende Zeile in `docs/android-parity.md` steht dort als Kommentar. Dialogprüfung mit [#1431](https://github.com/GiroCrab/GiroCrab/issues/1431) abstimmen.
- [ ] [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) **Windows** — Tag-Auswahl im Aufteilen-Dialog testen. Die Tag-Zeile im Inspektor hat neben den drei Knöpfen keinen Platz und ist nicht zu sehen.
- [ ] [#2773](https://github.com/GiroCrab/GiroCrab/issues/2773) **Android** — Bearbeitung je Teil im Android-Plan mit tilllt abstimmen. Keine eigene Android-Implementierung eingeplant.

## Wiedervorlage

ADR 0005 ([#1871](https://github.com/GiroCrab/GiroCrab/pull/1871)) und ADR 0006 ([#1966](https://github.com/GiroCrab/GiroCrab/pull/1966)) sind gemergt und stehen im Index auf „Proposed“. Offen ist, welchen Rang das Anwenden von Regeln hat (ADR 0005). Die ADR-Entwürfe [#3302](https://github.com/GiroCrab/GiroCrab/pull/3302), [#3303](https://github.com/GiroCrab/GiroCrab/pull/3303) und [#3702](https://github.com/GiroCrab/GiroCrab/pull/3702) (ADR 0013) sind auf main nachgezogen und warten auf eine Entscheidung. Sie ändern alle den ADR-Index: Nach jedem Merge die übrigen nachziehen.

| Wenn … | Dann … |
|---|---|
| Rückmeldung zu [#931](https://github.com/GiroCrab/GiroCrab/issues/931) vorliegt | Offene Zuordnungsfragen mit [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) abgleichen. |
| Ein ADR entschieden ist | Abgleich [#1871](https://github.com/GiroCrab/GiroCrab/pull/1871) → [#1870](https://github.com/GiroCrab/GiroCrab/issues/1870) und [#1840](https://github.com/GiroCrab/GiroCrab/issues/1840), Beträge [#1966](https://github.com/GiroCrab/GiroCrab/pull/1966) → [#1965](https://github.com/GiroCrab/GiroCrab/issues/1965), Bestätigung [#3702](https://github.com/GiroCrab/GiroCrab/pull/3702) → [#2648](https://github.com/GiroCrab/GiroCrab/issues/2648) und [#3756](https://github.com/GiroCrab/GiroCrab/issues/3756) aktualisieren. |
| Die Entwürfe [#3302](https://github.com/GiroCrab/GiroCrab/pull/3302) und [#3303](https://github.com/GiroCrab/GiroCrab/pull/3303) entschieden sind | Konsequenzen für Auswertungen und Darlehen in [#931](https://github.com/GiroCrab/GiroCrab/issues/931) festhalten. |
| Maintainer [#4360](https://github.com/GiroCrab/GiroCrab/pull/4360) und [#4361](https://github.com/GiroCrab/GiroCrab/pull/4361) freigeben | Die beiden ersetzen #4146 und #4244. `dependabot-cargo.yml` hat die Dateien ergänzt, die Prüfungen warten auf „Approve and run“. |

## Weitere Schritte

- [ ] Linux — Weitere Eingabefelder nach dem Muster von [#4093](https://github.com/GiroCrab/GiroCrab/pull/4093) nach und nach umstellen.
- [ ] [#2346](https://github.com/GiroCrab/GiroCrab/issues/2346) — Weitere Währungen im Tagfilter auf Apple prüfen. Übrige Plattformen abgleichen.
- [ ] [#3735](https://github.com/GiroCrab/GiroCrab/issues/3735) — [#3730](https://github.com/GiroCrab/GiroCrab/issues/3730) und [#3731](https://github.com/GiroCrab/GiroCrab/issues/3731) nur vor dem Release Candidate mit vollständigen Umstiegstests. [#3732](https://github.com/GiroCrab/GiroCrab/issues/3732), [#3733](https://github.com/GiroCrab/GiroCrab/issues/3733) und [#3734](https://github.com/GiroCrab/GiroCrab/issues/3734) nach 1.0.

- [ ] [#3740](https://github.com/GiroCrab/GiroCrab/issues/3740) — übrige Browserimporte nach AirPlus. Zuständigkeit für Teil 2 klären.
- [ ] [#3760](https://github.com/GiroCrab/GiroCrab/issues/3760) — Linux ist mit [#3970](https://github.com/GiroCrab/GiroCrab/pull/3970) umgestellt. Dort noch die Ansichten im Privatmodus und mit Bildschirmleser prüfen. Apple ist mit [#3969](https://github.com/GiroCrab/GiroCrab/pull/3969) umgestellt. Verbleibende direkte Einstufungen abbauen.
- [ ] [#1875](https://github.com/GiroCrab/GiroCrab/issues/1875) — CI-Abdeckung und ADR-Index prüfen, Zuständigkeit für Schritte 2 und 3 klären.
- [ ] [#3151](https://github.com/GiroCrab/GiroCrab/issues/3151) — Kategorievorschläge für Splitbuchungen. Nach [#3983](https://github.com/GiroCrab/GiroCrab/pull/3983) die Vorschläge in den Dialogen anbinden.
- [ ] [#4273](https://github.com/GiroCrab/GiroCrab/issues/4273) — Abrufweg für alle Banken umstellen, nicht nur für comdirect. Rückmeldung abwarten, Hilfe bei Core und Linux angeboten.
- [ ] [#2646](https://github.com/GiroCrab/GiroCrab/issues/2646) — Release-Werkzeuge und reproduzierbare Builds mit [#2867](https://github.com/GiroCrab/GiroCrab/issues/2867) abgleichen.

## Erledigt

### 30.12.2026

- [x] [#4272](https://github.com/GiroCrab/GiroCrab/pull/4272) — Von Hand gesetzte oder entfernte Kategorie, Notiz und Häkchen bleiben beim Zusammenführen von Buchungen erhalten.

### 29.12.2026

- [x] [#4357](https://github.com/GiroCrab/GiroCrab/pull/4357) — Die Restschuld eines Darlehens stimmt auch nach dem Löschen einer Rate.
- [x] [#4350](https://github.com/GiroCrab/GiroCrab/pull/4350) — Das Häkchen einer Vormerkung bleibt, wenn die Bank sie bucht.
- [x] [#4349](https://github.com/GiroCrab/GiroCrab/pull/4349) — Unverändert gespeicherte Eingaben überschreiben keine Änderung von einem anderen Gerät.
- [x] [#4346](https://github.com/GiroCrab/GiroCrab/pull/4346) — Eine zweite gleich hohe Überweisung verschwindet nicht mehr mit der ersten.
- [x] [#4342](https://github.com/GiroCrab/GiroCrab/pull/4342) — Eine korrigierte Zinsgutschrift behält nach dem Abgleich ihren Betrag.
- [x] [#4332](https://github.com/GiroCrab/GiroCrab/pull/4332) — Name und Inhaber eines Kontos bleiben bei Abruf und Abgleich erhalten.
- [x] [#4323](https://github.com/GiroCrab/GiroCrab/pull/4323) — Löschen einer manuellen Buchung entfernt auch ihre Zuordnung zum Darlehen.
- [x] [#3982](https://github.com/GiroCrab/GiroCrab/pull/3982) — Test zu Umbuchungen verlangt nicht mehr, dass Einkauf und Erstattung zuerst als Umbuchung zählen.
- [x] [#4174](https://github.com/GiroCrab/GiroCrab/pull/4174) von jacboy gemergt — Bank-Tester können den Fähigkeiten-Bericht ihrer Bank mitschicken, wie in [#3954](https://github.com/GiroCrab/GiroCrab/pull/3954) vorgeschlagen.
- [x] [#4281](https://github.com/GiroCrab/GiroCrab/pull/4281) — Dependabot-PRs für Cargo laufen nur noch einmal durch die CI.
- [x] [#4093](https://github.com/GiroCrab/GiroCrab/pull/4093) — Mehrzeilige Eingabefelder unter Linux haben einen Rahmen und passen sich der Schriftgröße an.
- [x] [#4171](https://github.com/GiroCrab/GiroCrab/pull/4171) — Auch Regeln, Kategorien, Mandate und Sachwerte überstehen den Abgleich, wenn die Uhr eines anderen Geräts vorgeht.
- [x] [#3968](https://github.com/GiroCrab/GiroCrab/pull/3968) geschlossen, ersetzt durch [#4274](https://github.com/GiroCrab/GiroCrab/pull/4274) von tilllt.

### 28.12.2026

- [x] [#4153](https://github.com/GiroCrab/GiroCrab/pull/4153) — Dependabot-PRs für Cargo ergänzen `cargo-sources.json` und Lizenzhinweise selbst und starten die CI.
- [x] [#1871](https://github.com/GiroCrab/GiroCrab/pull/1871) — ADR 0005, Regeln für den Abgleich von Geräte-Tresoren.
- [x] [#1966](https://github.com/GiroCrab/GiroCrab/pull/1966) — ADR 0006, Betragseingabe und exakte Beträge.
- [x] [#3969](https://github.com/GiroCrab/GiroCrab/pull/3969) — Datenschutzstufe für Kategorie-, Gruppen- und Wertpapiernamen auf Apple aus dem Core.
- [x] [#3900](https://github.com/GiroCrab/GiroCrab/pull/3900) — macOS-Tests prüfen den gezeichneten Inhalt statt gerenderter Bilder.
- [x] [#3967](https://github.com/GiroCrab/GiroCrab/pull/3967) — Test für die automatische Investment-Rolle auf zwei Geräten.

### 27.12.2026

- [x] [#4062](https://github.com/GiroCrab/GiroCrab/pull/4062) — Änderungen gehen beim Abgleich nicht mehr verloren, wenn die Uhr eines anderen Geräts vorgeht.
- [x] [#4106](https://github.com/GiroCrab/GiroCrab/pull/4106) — Programme an der lokalen Schnittstelle überschreiben keine inzwischen geänderte Aufteilung mehr.
- [x] [#4068](https://github.com/GiroCrab/GiroCrab/pull/4068) — Neue Tests der Linux-Oberfläche laufen automatisch in der CI.
- [x] [#3970](https://github.com/GiroCrab/GiroCrab/pull/3970) — Datenschutzstufe für Kategorie-, Gruppen- und Wertpapiernamen unter Linux aus dem Core.
- [x] [#4025](https://github.com/GiroCrab/GiroCrab/pull/4025) — Vier Tests der Linux-App laufen jetzt in der CI.
- [x] [#4026](https://github.com/GiroCrab/GiroCrab/issues/4026) — Fehler in der macOS-Buchungsliste gemeldet, der `swift` auf main rot machte. Behoben von fzwo in [#4034](https://github.com/GiroCrab/GiroCrab/pull/4034), Review dazu geschrieben.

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
