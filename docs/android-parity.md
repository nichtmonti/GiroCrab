# Android-Parität

Stand der Android-App (`GiroCrabAndroid/`, `de.girocrab.app`) gegenüber dem Rust-Kern
(`girocrab-core/`) — was heute läuft, was fehlt und in welcher Reihenfolge es dazukommt.

Die einzelnen Arbeitsblöcke stehen als übernehmbare Issues im Tracking-Issue **#1431**.
Die [Messwerte](#belege-nachprüfen) beziehen sich auf `main` `25c374ea` (23.12.2026, Android-`versionName` 0.1.0). Ältere Messungen stehen unter
[Herkunft](#herkunft).
Was als Nächstes ansteht, steht unten unter „Nächste Schritte" — in der Reihenfolge, in der es
voneinander abhängt.

**Stand 25.12.2026 (Ergänzung, Zählungen oben weiterhin gegen `25c374ea`):** Auf `main` sind inzwischen zusätzlich 4.1 Dokumente (#3669/#3670/#3808), 4.4 Zahlungsarten (#3742/#3748), 4.5 Rest (#3738), 4.8 Rest (#3741/#3747), die Tresor-Verwaltung über `vault_manager` (#3743/#1472), der Demo→Setup-Einstieg (#3719) und die Banking-Richtlinie (#3821) gemergt. Für die verbleibenden Punkte liegen offene PRs vor: 4.7a Depot (#3688), „Neues Offline-Konto“ (#3676) und 3.3 Keyset-Cursor-Paging (#3878, Kern + Android). Der Aufteilen-Dialog und die drei nicht transfer-aware Kernaggregate (`tag_totals`, `list_categories_filtered_amount`, `list_category_budget_progress`) sind in #3148/#1431 dokumentiert; WorkManager/#3032 bleibt eine bewusste Sicherheitsentscheidung.

Seit dem 20.12.2026 sind die Blöcke 4.2 (Konten pflegen, #3584/#3585/#3586), 4.3 (Konto-Gruppen,
#3599), 4.5a/4.5b (Buchungstext, Wiederkehrend, manuelle Buchungen, #3597/#3498/#3600),
4.6a (Reihenfolge von Tags/Kategorien/Gruppen, #3598), 3.4 (Tag-Summen #3469,
kategorie-/taggefilterte Kernabfrage #3573, Budgetfortschritt und KPI-Shares #3556/#3563,
Kategorie-Vorschläge #3595) sowie 4.8a (Händler-Historie in Buchungsdetails, #3668) und
der CSV-/XML-/CAMT-/MT940-Import historischer Buchungen (#3671) auf `main` gemergt.
Auf `25c374ea` ruft Android **109** Kernmethoden über die Reflection-Schicht auf (plus die
typisierten Transfer-/Sync-Sessions); die Apple-App nutzt **208** verschiedene `vault.*`-Methoden.
Der Kern hat **148** `#[uniffi::export]`-Attribute; die instrumentierten Tests zählen **381**
Fälle; 51 iOS-Views/Screens stehen 7 Android-Screens gegenüber.
Für die noch offenen Blöcke liegen offene PRs vor — 4.1 Dokumente (#3602/#3603/#3604/#3669/#3670),
4.7 Depot (#3605/#3688), 4.4 Zahlungsarten (#3742/#3748), 4.5 Rest (#3738), 4.8 Rest (#3741/#3747)
und #1472 (#3743). Sie sind **nicht** im `main`-Stand eingerechnet.

## Kurzfassung

Seit dem Sammel-MR #1688 hängt die App am Kern. Sie öffnet einen echten Tresor — ausschließlich
lesend — und zeigt acht Compose-Oberflächen (sieben Screens plus Buchungsdetail) mit Daten aus
`girocrab-core`.

- **Native Schicht.** `GiroCrabAndroid/scripts/build-rust-android.sh` übersetzt den Kern mit
  `cargo-ndk` für `arm64-v8a`, `armeabi-v7a` und `x86_64` und erzeugt die Kotlin-Bindings (UniFFI
  über JNA). `jniLibs` und `generated` werden gebaut, nicht eingecheckt. Die CI ruft dasselbe
  Skript auf und prüft, dass die gebaute APK `.so`-Dateien für alle drei ABIs enthält.
- **Tresor.** Die App kann lokal einen Tresor anlegen (`generate_master_key`, Wrapping-Cipher über
  den biometrischen Prompt, `Vault.open` mit Starterkategorien, #3465/#3673) **und** eine
  passwortgeschützte **Desktop-Sicherung** einspielen (SAF-Auswahl), erzeugt dabei einen eigenen
  32-Byte-Schlüssel, umhüllt ihn AES-GCM im `AndroidKeyStore` und entsperrt über
  `BiometricPrompt` mit `CryptoObject`. Der Pflicht-Dialog für die Schlüsselkopie (#3465) sichert
  den Weg nach Keystore-Invalidierung; der Export zurück zum Desktop bleibt offen (#1472).
- **Datenabbildung.** `VaultSnapshotMapper` übersetzt Gruppen, Konten, Buchungen, Kategorien, Tags,
  Holdings und Sachwerte in die App-Modelle. Buchungen liest `BookingsPaging.readAll` in Seiten à 1.000
  ab Offset 0, bis die `totalCount` des Kerns gedeckt ist — mit Deckel bei 100 Seiten (100.000
  Buchungen); darüber zeigt die Liste sichtbar „erste X von Y".
- **Schreibpfade (#1430, Stufe 2).** Bearbeitungen im `Own`-Zustand gehen über den Kern: Kategorie,
  Notiz, Geprüft-Häkchen, Tags einer Buchung sowie Tag-, Kategorie- und Gruppenverwaltung,
  Stammdaten und Salden der Konten (#3584–#3586/#3599), manuelle Buchungen (#3600), Splits,
  Einstellungen und Regeln. Danach liest die App den Snapshot neu — sie zeigt nie
  einen Wert, den der Tresor nicht hat; ein abgelehnter Schreibzugriff erscheint als Meldung, und
  die Notiz geht beim Verlassen des Feldes an den Kern (wie im Apple-Client), nicht pro Tastendruck.
  Die Demo-Sicherung (`core.demoSnapshot()`) bleibt der einzige Pfad ohne Kern-Handle.
- **Überweisungen.** Seit #1430 (Teil 4) laufen sie über die Kern-Zustandsmaschine, nicht mehr über
  den Speicherabzug: `begin_transfer` prüft Betrag, IBAN, BIC, Name, Verwendungszwecklänge und
  Ausführungsdatum selbst, danach führt die App `start`/`submit_code`/`poll`/`confirm_payee` aus und
  lädt nach dem Ende neu. `start`, `poll`, `submit_code`, `confirm_payee` und `cancel` sind in den
  Bindings `suspend` und deshalb **nicht** über die Reflection-Schicht erreichbar; `NativeVault`
  gibt die typisierte `TransferSession` als `TransferRun` (eigene Typen in `security/TransferFlow.kt`)
  zurück, und ein schlanker Adapter bildet jeden `TransferStep` ab. Die App kennt damit alle
  Ausgänge: Code/photoTAN/Redirect, Push-Freigabe mit Polling, Namensprüfung (Verification of Payee),
  abgelehnte Echtzeitüberweisung (nichts gesendet, Entwurf bleibt) und „Status unklar" (nicht erneut
  senden, Ende-zu-Ende-Kennung zeigen). Der Demo-Tresor hat keinen Kern und bucht weiter lokal — die
  Zeile danach sagt das auch.
- **Offen.** Von Stufe 3 bleiben die WorkManager-Entscheidung und die Sonder-Konnektoren im Detail
  (der Keystore-Schlüssel verlangt eine 0-Sekunden-Authentifizierung, ein OS-Hintergrundjob könnte ihn nicht ohne #3032 entsperren;
  der Stillabgleich läuft in-process nach dem iOS-Zeitplan). Dazu die Lückenblöcke 4.1 (Dokumente),
  4.4 (Vorlagen/Sammel-/Lastschrift/Dauerauftrag), 4.7 (Depot in die Tiefe), der Rest von 4.8
  (Merge, Sprachwahl, Ankündigungen, Merchants-Domain/Logo), #1472 (Tresor-Verwaltung über
  `vault_manager` und Export zurück zum Desktop), 3.3 Cursor-Paging und das Lesen des
  Snapshots außerhalb des Main-Threads. Offene PRs zu 4.1/4.7/4.4/4.5-Rest/4.8-Rest/#1472
  (siehe Prolog) zählen erst nach Merge in den Paritätsstand.
- **Alpha.** Debug-APK als CI-Artefakt; die Release-APK baut derselbe Job nur als
  R8-Smoke-Test und lädt sie nicht hoch. Instrumentierte Tests im Job `android-instrumented`. Das Alpha-Label und der Alpha-Hinweis im README bleiben, bis Android Feature-Parität mit iOS hat (Lückenblöcke 4.1–4.8, Tracking-Issue #1431).
## Ist-Stand im Einzelnen

**Native Schicht.** Das Build-Skript baut standardmäßig drei ABIs im Release-Profil; `--debug`,
`--abi`, `--bindings-only` und `--check` decken den Entwicklungsalltag ab. Die Kotlin-Bindings
entstehen aus einem Debug-Build des Hosts, nicht aus der Android-Bibliothek: `profile.release` setzt
`strip = "symbols"`, damit findet `uniffi-bindgen` keine Metadaten in der `.so`. Die Metadaten sind
quellabgeleitet, die Bindings gehören also zur Release-Bibliothek. Gradle liest `src/main/jniLibs`
und `src/main/generated` (`app/build.gradle.kts:38-40`), die ABIs stehen in `abiFilters` (`:17`), JNA
kommt als `aar` (`:63`).

**Schlüssel und Entsperren.** `VaultKeyStore` umhüllt die 32 Byte mit einem AES-GCM-Schlüssel aus
dem `AndroidKeyStore` (`setUserAuthenticationRequired(true)`,
`setInvalidatedByBiometricEnrollment(true)`). `VaultUnlocker` liefert ein `UnlockResult`
(`NoVaultOnDevice`, `KeyInvalidated`, `VaultMissing`, `Unavailable`, `Refused`, `SoftReleased`),
genau einmal je Anfrage; der Prompt ist strikt biometrisch. `VaultMissing` und `KeyInvalidated`
führen zum Import statt in eine Sackgasse. Der Sperrbildschirm fragt also nicht mehr nur Biometrie ab,
sondern schaltet über das `CryptoObject` einen lesbaren Schlüssel frei. Seit #3465 erzwingt der
Pflicht-Dialog die Schlüsselkopie (Base64, sensitiver Clip mit 60-s-Löschung); nach Keystore-Verlust
stellt `VaultUnlocker.importKey` den Schlüssel wieder her. Die 60-s-Löschung des sensitiven Clips
greift nur ab Android 9 (API 28, `clearPrimaryClip`) und nur, wenn der Clip beim Ablauf noch
lesbar ist — ein Hintergrund-Lesefehler lässt ihn stehen. Bei vorhandener lokaler Tresordatei
startet die App direkt auf dem Biometrie-Gate (#3673).

**Tresor anlegen und Import.** Der lokale Anlege-Weg `VaultUnlocker.setup` erzeugt Schlüssel und
Tresor (`generate_master_key`, Wrapping-Cipher, `Vault.open` mit Starterkategorien, #3465/#3593);
`VaultUnlocker.unlock` legt nie selbst an: auf einem frischen Gerät meldet es bei
`NotSetUp` `NoVaultOnDevice` (Setup-Weg), bei `Ready` mit fehlender oder Null-Byte-Tresordatei
`VaultMissing` (Sicherungsweg). Der lokale Anlege-Weg überschreibt keinen bestehenden, nicht leeren
Tresor und keinen vorhandenen Geräteschlüssel (`KeyInvalidated`). Eine passwortgeschützte
**Desktop-Sicherung** lässt sich zusätzlich über SAF einspielen: mit eigener Cachekopie je Auswahl,
Rollback bei Abbruch und dem umhüllten Schlüssel als letztem Schreibzugriff. Die No-Overwrite-Regel
gilt für den lokalen Anlege-Weg; der Backup-Import ersetzt eine vorhandene Tresordatei nur, wenn der
Geräteschlüssel ungültig ist oder kein Schlüssel zur Datei passt (`VaultImporter.kt:95-101`, `:226`),
und löscht die vorherige Datei nach erfolgreichem Wiederherstellen. Mit der gesicherten
Schlüsselkopie lässt sich die bestehende Datei über `importKey` wiederherstellen.
Ein Null-Byte-Tresor zählt als fehlend (der Kern würde sonst eine leere Datenbank anlegen). Historische Buchungen
lassen sich seit #3671 aus CSV/XML/CAMT/MT940-Dateien importieren. Offen bleibt die
Tresor-Verwaltung über `vault_manager` (`list_vaults`, `create_vault`, `delete_vault`) und der
Exportweg zurück zum Desktop (#1472).

**Hintergrundwechsel.** `AppUiState.backgroundLocked` sperrt das Fenster, nicht den Tresor:
`VaultUnlocker.releaseSoftLock()` prüft den Schlüssel ohne zweites `open`, `VaultState` bleibt `Own`.

**Tresor-Handle.** Seit #1880 bleibt der geöffnete `OwnVault` für die entsperrte Sitzung im
`AppViewModel` — wie `ownVault` im Apple-Client. `lock()` und das Ende des ViewModels schließen ihn,
der Hintergrundwechsel nicht; eine zweite Übernahme (Import nach dem Entsperren) schließt den
vorherigen Handle. Damit sind `applyRules`, `saveRule`, `previewRule` und seitenweises
`listTransactions` am Kern erreichbar — und seit Teil 3 auch `save_rule`, `apply_rule`,
`preview_rule` und `delete_rule` in den Typen des Kerns (`CoreRule`). Seit Teil 3 (#1880) benutzt
auch der Regel-Editor diese Aufrufe: Speichern ist `save_rule` + `apply_rule` + Reload, Löschen
`delete_rule` + Reload, die Vorschau ist `preview_rule` (höchstens 200 Treffer) — einen Matcher in
Kotlin gibt es nicht mehr. Weil der Handle offen bleibt, läuft vor dem Datei-Export ein
`Vault::checkpoint()`: ohne ihn fehlten der Kopie die Frames, die noch im WAL stehen. Der
Schlüssel bleibt damit so lange im Speicher wie die Sitzung — `Zeroizing` wischt beim Schließen,
`mlock` gibt es nicht.

**Datenabbildung.** `VaultSnapshot` hat zwölf Listen; gefüllt werden heute sieben: Gruppen,
Konten, Buchungen, Kategorien, Tags, Holdings und Sachwerte. Die restlichen vier (Regeln,
Daueraufträge, Mandate, Kredite) gehören zu 3.2b; Ankündigungen stammen nicht aus dem Tresor,
sondern aus der signierten `policy/announcements.json` und werden im Own-Snapshot noch nicht
geladen. `bookingsTotal` kommt aus `page.totalCount`, die Seite ist bewusst auf 1.000 begrenzt
und ohne `wholeDays`, damit der Kern sie nicht über die Grenze hinaus verlängert. Holdings
übernehmen die Währung ihres Kontos als Kurslabel, die Kostenbasis ergibt sich aus Wert minus
Gewinn, gerundet wird auf Cent; Sachwerte tragen ihr Konto, damit das Vermögen sie nicht doppelt
zählt. `includeInTotal`, Notizen, Tags, `documentCount` und `isTransfer` werden übernommen.
Kategorisierung, Regelanwendung, Saldenhistorie und Suche bleiben im Kern — der Mapper
entscheidet nichts über Geld. Die Empfängervorschläge des Überweisungsformulars liefert seit
#2536 der Kern (`known_recipients`), sortiert und ohne die Einträge, die er ausblenden soll.

**Schreibpfade.** Buchungsfelder (Kategorie, Notiz, Geprüft-Häkchen, Tags), Tag-/Kategorie- und
Gruppenverwaltung, Regeln, Splits, Einstellungen, manuelle Buchungen und Überweisungen gehen über
den Kern und werden nach jedem Schreibzugriff neu gelesen; ein Fehlschlag erscheint als Meldung
(Snackbar, im Detailblatt als Banner über dem Inhalt). Einstellungen liegen im Tresor
(`set_setting`/`list_settings`) und werden beim Öffnen gelesen; Geheimnisse trägt die Liste nicht,
`get_setting` gibt sie einzeln her. Die Demo-Sicherung (`core.demoSnapshot()`) bleibt der einzige
Pfad ohne Kern-Handle. Manual bookings auf Offline-Konten laufen seit #3600 über
`saveManualBooking`/`deleteManualBooking`; Kredite und Sachwerte mutieren weiterhin nur den
Snapshot im Speicher — der nächste Schreibzugriff auf den Kern ersetzt solche Änderungen.
## Stufenplan

Vier Stufen statt „Android wie macOS" als ein Ziel. Jede Stufe ist für sich benutzbar.

**Stufe 1 — native Schicht und Lesepfad.** *Erledigt bis auf 3.2b und 3.3 (3.4 abgeschlossen).*
Build-Skript, NDK/UniFFI in der CI, CI-Gate gegen APKs ohne `.so`, Keystore-umhüllter
Tresorschlüssel, `openOwnVault()` über die Bindings, Mapper auf `VaultSnapshot`, Import der
Desktop-Sicherung und Anlegen eines lokalen Tresors (#3465/#3673).

**Stufe 2 — Schreibpfade.** *Abgeschlossen.* Splits (#2656), Einstellungen (#2657),
Empfängervorschläge (#2536) und die Rollenauswahl der Kategorien (#931) sind auf `main`;
Buchungsfelder, Tag-/Kategorieverwaltung, Regeln (#2309) und Überweisungen (#2311) gehen über
die Kern-API und werden nach jedem Schreibzugriff neu gelesen. Nach dem Screen-Abgleich #3444
sind wirkungslose Bedienelemente entfernt oder verdrahtet; die Kategorie-Wahl auf
Splitbuchungen läuft seit #3471 über `replace_split_with_category` mit Nachfrage. Alpha-Label
und Alpha-Hinweis im README bleiben bis zur Feature-Parität mit iOS.

**Stufe 3 — Konten.** *Abgeschlossen bis auf die WorkManager-Entscheidung und die Sonder-Konnektoren im Detail.* 3.1 (Zugänge lesen,
anlegen, löschen, #2659), `begin_sync` samt TAN-Pfaden (#2660), `begin_quiet_sync`,
`begin_account_sync`, `add_enable_banking_connection` und „Zugang ändern"
(`update_bank_connection`, `set_connection_pin`, `connection_status`) sind angebunden; ein
aus dem Desktop importierter Tresor kann auf Android echte Zahlen abrufen, auch je Konto. Der
automatische Stillabgleich folgt dem iOS-Zeitplan in-process (60 s nach dem Entsperren, danach
alle 15 min, ein fälliger Zugang pro Tick, 24 h SCA-Rückstellung). WorkManager bleibt eine
offene Entscheidung: der Keystore-Schlüssel verlangt eine 0-Sekunden-Authentifizierung
(`AUTH_BIOMETRIC_STRONG`), ein OS-Hintergrundjob könnte ihn nicht entsperren, ohne #3032
aufzugeben. Für die Sonder-Konnektoren fehlen noch `list_enable_banking_aspsps`,
`list_enable_banking_logins`, `check_enable_banking_application`, comdirect Postbox und
Zugangswechsel, Trade-Republic-Historie-Reset, Advanzia, BHW-Dokumente und PayPal.

**Stufe 4 — Rest.** Import/Export, Dokumente, Depot, und die Pflegefunktionen, die iOS rund um die
Listen hat. Unten unter „Funktionelle Lücken gegen iOS" als Blöcke 4.1 bis 4.8 aufgeschlüsselt:
4.2, 4.3, 4.6, weitgehend 4.5 und Teile von 4.8 sind auf `main` umgesetzt; 4.1, 4.7, der Rest von
4.8 sowie die Restpunkte von 4.4 und 4.5 stehen aus (offene PRs im Prolog, nicht im `main`-Stand
eingerechnet).

Nicht vorgesehen: lokale Schnittstelle (Unix-Socket) und MCP-Adapter. Beides ist heute eine
macOS-Funktion (`docs/local-api.md`: „Nur auf dem Mac") und der MCP-Adapter hängt an genau diesem
Socket; für Android ist beides nicht geplant. Technisch ginge ein `LocalServerSocket`, aber ein
zweiter, abweichender Zugang neben dem Desktop wäre eine eigene Schnittstelle mit eigenem
Berechtigungsmodell — das ist eine Produktentscheidung, keine Grenze der Plattform.
## Entschieden

Die drei offenen Fragen aus dem ersten Entwurf sind beantwortet (Antwort des Maintainers im
geschlossenen PR #1375):

1. **Ablage.** Kein Top-Level-`openspec/`-Baum im Repo. Der Plan steht als diese Seite unter
   `docs/`, die Arbeitsblöcke als Issues (siehe `CONTRIBUTING.md` › „Größere Vorhaben &
   Vorab-Spezifikation").
2. **Release-Zug.** Android bleibt in Stufe 1–2 ein eigenes Alpha-APK-Artefakt; macOS hängt am
   Sparkle-Appcast, iOS an App Store/TestFlight. Das Alpha-Label fällt erst mit der
   Feature-Parität zu iOS (#1431), nicht schon mit Abschluss von Stufe 2.
3. **Stufe 1 nur lesend.** Ja — erst Build-Pipeline, Keystore und Lesepfad stabil, dann Schreibpfade.

## Funktionelle Lücken gegen iOS

Kernaufrufe auf `25c374ea` (23.12.2026): Apple 208 verschiedene
`vault.*`-Methoden, Android 109 über die Reflection-Schicht plus die typisierten
Transfer-/Sync-Sessions. Die Blöcke 4.2, 4.3, 4.5, 4.6, 3.4 und Teile von 4.8 sind seit dem
20.12. gemergt; unten sind die **verbleibenden** Lücken aufgeführt, gemessen am `main`-Stand
(„YES" heißt: in Android vorhanden):

| Block | Stand 23.12.2026 |
|---|---|
| 4.1 Dokumente | offen auf `main` — kein `getDocumentBytes`, kein Anhang, keine Ablage; offene PRs #3602/#3603/#3604/#3669/#3670 (nicht eingerechnet) |
| 4.2 Konten pflegen | umgesetzt (#3584/#3585/#3586) — Stammdaten, Notiz, Farbe, Art, Archiv, IBAN, Salden, Offline-Korrektur |
| 4.3 Konto-Gruppen | umgesetzt (#3599) — anlegen, umbenennen, Eltern/Farbe, zuordnen, umsorten, zusammenführen |
| 4.4 Zahlungsarten | teilweise — Ziele wie iOS getrennt (#3459), Lastschrift ohne Schein-XML (#3458), geplante Zahlungen/Daueraufträge lesbar; Vorlagen/Sammel/Dauerauftrag-anlegen fehlen (offene PRs #3742/#3748) |
| 4.5 Buchungspflege | weitgehend — Buchungstext (#3597), Wiederkehrend ignorieren/zurücksetzen (#3498), manuelle Buchungen (#3600), „alle als gelesen", Kategorie-Vorschläge (#3595); als wiederkehrend markieren fehlt (offener PR #3738) |
| 4.6 Tags/Kategorien | umgesetzt — Reihenfolge (#3598), Umbenennen/Zusammenführen, Farben, Kategorie-Budgets |
| 4.7 Depot in die Tiefe | offen auf `main`; offene PRs #3605/#3688 (nicht eingerechnet) |
| 4.8 Sonstiges | teilweise — Händler-Historie (#3668), Sync-Log, Tag-Summen (#3469), Budget/KPI, CSV-/XML-/CAMT-/MT940-Import (#3671); Dokument-Export, Merge, Sprachwahl, Domain/Logo, Ankündigungen offen (offene PRs #3741/#3747) |
| 3.3 Cursor-Paging | offen — Kern hat keinen Cursor |
| 3.4 Analyse-Summen | umgesetzt — alle Punkte einschließlich Tag-Summen (#3469) und kategorie-/taggefilterter Kern-Query für die Teilbetragsanzeige (#3573) |

Jeder Block ist ein eigener PR mit CI-Beleg; die Reihenfolge ist Nutzen je Aufwand.

**4.1 Dokumente (Stufe 4, der größte verbleibende Lücken-Block auf `main`).** iOS zeigt und
verwaltet Dokumente (`DocumentsView`): Listen, `getDocumentBytes`, Anhang an Buchungen
(`attachDocumentToBooking`, `listDocumentsForBooking`), als gesehen markieren, zu Konten
sortieren, Abruf-Einstellungen, Refund-Verknüpfungen, Export und Import. Android kennt auf `main`
Dokumente nur als `documentCount`-Feld im Mapper. Die offenen PRs **#3602, #3603, #3604,
#3669 und #3670** bauen Liste, Vorschau, Anhang/Zuordnung, Export und Import; sie sind erst nach
Merge Teil des Paritätsstands.

**4.2 Konten pflegen — umgesetzt.** #3584 (Stammdaten), #3585 (Notiz, Farbe, Art, Archiv) und
#3586 (Startsaldo, Offline-Korrektur) verdrahten `renameAccount`, `setAccount*` und
`correctOfflineBalance` über den Kern; `createOfflineAccount` war bereits da. Die App entscheidet
kein Geld selbst, die Felder gehen direkt in den Tresor.

**4.3 Konto-Gruppen — umgesetzt.** #3599 ergänzt `createUserGroupIn`, `updateUserGroup`,
`setUserGroupParent`, `setUserGroupColor`, `moveAccountToGroup`, `reorderAccountsInGroup`,
`mergeUserGroups` und `reorderUserGroups` zu der bereits vorhandenen Gruppenliste.

**4.4 Zahlarten jenseits der Einzelüberweisung (offen).** Überweisungsvorlagen
(`save_transfer_template`), Sammelüberweisung (`beginBatchTransfer`), Lastschrift
(`beginDirectDebit`), Dauerauftrag anlegen (`beginStandingOrder`) — alle vier stehen im Kern,
die TAN-Pfade der Überweisungs-Session kann die App wiederverwenden (#2660 hat die Schiene gelegt).
Lesbar sind geplante Zahlungen, Mandate und Daueraufträge bereits (`listPlannedPayments`,
`listMandates`, `listStandingOrders`).

**4.5 Buchungspflege in die Tiefe — weitgehend umgesetzt.** #3597 liefert `updateTransactionText`
und „alle als gelesen" (`setCheckedForIds`), #3498 `ignoreRecurring`/`resetRecurring`,
#3600 `saveManualBooking`/`deleteManualBooking` für Offline-Konten, #3595
`suggestCategories` in Liste und Detail; `setCheckedForFilter` und `updateTransactionNote` sind
angebunden. Offen bleibt `mark_booking_recurring` (eine Buchung aktiv als wiederkehrend markieren).

**4.6 Tags/Kategorien in die Tiefe — umgesetzt.** #3598 verdrahtet `reorderTags`,
`reorderCategories` und `reorderUserGroups` per Pfeil-Tasten; `renameTag`, `mergeTagInto`,
`setTagColor` und `setCategoryBudget` laufen über den Kern.

**4.7 Depot in die Tiefe (offen auf `main`).** Kursaktualisierung (`refreshAssetPrices`,
`assetUnitValueOn`), Klassifikationen übersteuern (`setAssetClassOverride`,
`setInstrumentOverride`), Security-Transactions (`listSecurityTransactions`), Depot-Historien
(`depotValueHistory`, `depotValuePositions`, `assetItemHistory`, `categoryHistoryByUnit`),
Sparpläne (`depotSavingsPlans`), Sachwerte und Krypto-Positionen pflegen
(`createTangibleAccount`, `deleteCryptoPosition`, `createOfflineLoan`). Die offenen PRs
#3605 und #3688 liefern Depot-Detailansicht, Bewertungshistorie, Sparpläne und verkaufte
Positionen; sie zählen erst nach Merge in den Paritätsstand.

**4.8 Sonstiges — teilweise.** Umgesetzt: Händler-Historie in Buchungsdetails (#3668,
`merchantHistory`, `merchantRecognition`, `setMerchantRecognitionEnabled`,
`setBuiltinMerchantEnabled`), Sync-Log (`logSync`, `listSyncLog`, `clearSyncLog`), Tag-Summen
(#3469, `tagTotals`), Budgetfortschritt und KPI-Shares (#3556/#3563) sowie der Import
historischer Buchungen aus CSV/XML/CAMT/MT940 (#3671). Offen: Dokument-Export (PRs #3604/#3670),
Merge-Funktionen (`mergeOtherVault`, `mergePeerSnapshot`), Sprach-Auswahl
(`LanguagePromptView`), `setMerchantDomain`/`fetchLogo`, Ankündigungen aus der signierten
`policy/announcements.json`, Kommandopalette und Hilfe/Bugreport — die letzten drei sind
Oberflächen ohne Kern-Bedarf, iOS-only kann für sie eine bewusste Entscheidung sein.

Dazu zwei technische Lücken ohne eigenes Feature: **3.3 Cursor-Paging** (`list_transactions(filter)
-> BookingPage` statt Seiten à 1.000 mit Deckel) und **Snapshot-Lesen außerhalb des Main-Threads**.

**3.4 Analysesummen über den Kern (#3148).** *Kernanbindung abgeschlossen auf `main` (`25c374ea`):*
`cashflowByPeriod`, `listCategoriesFilteredAmount`, `setCategoryBudget`,
`replaceSplitWithCategory`, `selectionFlow`, `listCategoryBudgetProgress` (tresorweit wie iOS,
kein Kern-Change), `bookingKpiShares` (Lesebrücke, ID-Loader und Mehrfachauswahl-UI),
`tagTotals` (#3469) und die kategorie-/taggefilterte Kernabfrage für das Split-Badge (#3573)
sind angebunden. Der `shown_cents`-Wert kommt aus dem Kern (#3463), die Kategorie-Wahl auf
Splitbuchungen aus `replace_split_with_category` mit Nachfrage (#3471). Die Mehrfachauswahl
läuft über Long-Press mit `SelectionSummaryBar` (Summen je Währung, bewusster
`amountCents`-Vertrag, kein Print/Export). Der Demo-Modus behält seine eigene Rechnung (kein
`Vault`-Handle).
- **Budget-Scope — entschieden wie iOS:** Die Apple-Budgetkarte ignoriert Konten- und
  Zeitraumfilter bewusst (`PlanningUI.swift:26-30`: „the category view's filters … are not the
  budget's"). `list_category_budget_progress` kennt keinen Konto-Scope und summiert den ganzen
  Tresor. Android folgt der Referenz: die Budgetkarte zeigt die tresorweiten Kernwerte und
  einen kurzen Hinweis „Budgets gelten für alle Konten"; ein Kern-Change ist dafür nicht nötig.
  Die Demo-Auswertung rechnet weiter lokal, weil sie kein `Vault`-Handle hat.
- **`booking_kpi_shares`:** Der Kern liefert die Anteile einer Buchungsauswahl je Währung und
  nach Kategorierolle. Android hat dafür die `OwnVault`-Methode `bookingKpiShares`, den
  App-Typ `CoreKpiShare`/`SelectionKpi` und den ID-Loader `loadSelectionKpi` mit
  Generations-/Tresor-Guard. Die Auswahl-UI ist mit Long-Press und Bottom-Leiste umgesetzt;
  Filter-/Such-/Scope-/Moduswechsel leeren die Auswahl.

### Buchungsliste im eigenen Tresor (#3148)

Bei der Codeprüfung auf `54cb1311` blieben neben der angebundenen Auswertungsseite
drei lokale Rechnungen in `BookingStreamScreen.kt` sichtbar.

| Anzeige | Berechnung | Prüffall |
|---|---|---|
| Monatskopf (`groupByMonth`) | Positive und negative Beträge der sichtbaren Zeilen getrennt summiert | Eine Umbuchung von 50 € zwischen zwei sichtbaren Konten erhöht beide Seiten um je 50 € im Betrag. |
| Top-Kategorien (`AnalyticsPanel`) | Negative Gesamtbeträge nach `categoryId` der Buchung gruppiert | Eine Buchung über −100 € mit Teilen von −70 € und −30 € landet mit dem Gesamtbetrag in einer Gruppe. |
| Einnahmen und Ausgaben im selben Panel | Normalerweise `selectionFlow`. Nach einem Fehler liefert `AppViewModel` den Wert `null` und beendet die Ladeanzeige. Das Panel zeigt dann „Einnahmen und Ausgaben sind nicht verfügbar.“ Nur die Demo summiert nach Vorzeichen. | Kernabfrage fehlschlagen lassen. Der Hinweis auf Kernsummen verschwindet. Es erscheinen keine Ersatzsummen. Nach erfolgreichem Abruf erscheinen wieder Kernsummen. |

Für den Vergleich denselben Zeitraum und dieselben Konten ohne weitere Filter wählen.
Die Kernsummen berücksichtigen keine Chip- und Dokumentfilter. Der Monatskopf
beschreibt die sichtbaren Zeilen. Zu entscheiden bleibt, ob er reine Zu- und Abflüsse
oder die fachlichen Einnahmen und Ausgaben zeigen soll. Für die Top-Kategorien
zusätzlich die Ansicht mit aktivem Kategoriefilter prüfen. Während einer laufenden Anfrage
das Konto wechseln. Ein verspätetes Ergebnis für das vorige Konto darf die neue Anzeige
nicht überschreiben.

Die Betragsprüfung im `SplitEditor` (`BookingDetailSheet.kt`) betrifft das Bearbeiten
einer Aufteilung und ist unabhängig von den Summen der Auswertungsseite.

## Entscheidungen (Stand 19.12.2026)

**Tresor auf Android anlegen: pre-1.0.** Der Auftraggeber hat #1472 ausdrücklich **vor 1.0**
eingeordnet, nicht post-1.0. Der Block steht deshalb in „Nächste Schritte" vor den Blöcken ab 4;
das `post-1.0`-Label am Issue ist entfernt. Offen bleiben das Anlegen über `vault_manager` und der
Exportweg zurück zum Desktop — die Schlüsselkopie selbst ist mit #3465 gemergt.

**Biometrie als einziger Faktor: auf Android mit Pflicht-Dialog gelöst.** Android hat von Anfang an
einen nicht wegklickbaren Dialog mit dem Hinweis, den Tresor-Schlüssel zu sichern (#3465, gemergt:
Base64-Kopie, sensiter Clip mit 60-s-Löschung, Import über `VaultUnlocker.importKey` nach
Keystore-Invalidierung). Bewusst **kein** Geräte-PIN-Fallback. #3032 bleibt für den Apple-Teil
(Gerätecode als Rückfall, Schlüsselkopie nur optional) zunächst offen.

**Wiederherstellung für einen auf dem Gerät angelegten Tresor.** Zwei getrennte Wege: Die beim
Einrichten erzeugte Schlüsselkopie (#3465) wird über `VaultUnlocker.importKey` als Base64-Schlüssel
eingegeben und öffnet die **bestehende** Tresordatei am selben Pfad neu (kein Dateiersatz), nachdem
der ungültige Geräteschlüssel ersetzt wurde. Der **Backup-Import** über `VaultImporter.import`
nimmt dagegen Sicherungsdatei und Passwort (keine Schlüsseleingabe), verschiebt eine vorhandene
Tresordatei nach `.replaced` und spielt die Sicherung ein. Der **Exportweg zurück zum Desktop**
bleibt offen (#1472).

**Keystore-Invalidierung.** Zwei getrennte Auslöser: `setInvalidatedByBiometricEnrollment(true)`
verwirft den Schlüssel bei **neuer Biometrie** (weiterer Finger, neues Gesicht).
`setUserAuthenticationRequired(true)` bindet ihn an die Gerätesperre: ein **normaler PIN-/Muster-Wechsel
mit der alten PIN** überträgt die User-SID und lässt den Schlüssel nutzbar; unbrauchbar wird er, wenn
die Sperre **ohne die alte PIN** gesetzt oder entfernt wird — Werksreset, Entfernen der
Bildschirmsperre, administratives *untrusted enroll* (AOSP, *Authentication* › Enrollment). Beides ist
gewollt, kostet den Nutzer aber den Schlüssel und damit einen erneuten Import der Desktop-Sicherung.

## Design-Entscheidungen

**Bindings: UniFFI + JNA, kein handgeschriebenes JNI.** Ein handgeschriebener JNI-Rand bräuchte eine
Signatur pro exportierter Funktion (**135 `#[uniffi::export]`-Blöcke** in `00f7c3c9`, rund 400 Signaturen), die
bei jeder Kern-Änderung mitdriftet. Also `uniffi-bindgen generate --language kotlin` als Build-Schritt.
Verworfen: JNI von Hand, Kotlin-Multiplatform-Ersatz für den Kern (verdoppelt die Geschäftslogik).

**Ein Build-Skript, ein Name.** `app/build.gradle.kts:39` nennt `src/main/jniLibs`, das Skript füllt
genau diesen Pfad; die CI ruft dasselbe Skript auf, damit lokaler und CI-Build nicht auseinanderlaufen.

**Schlüssel: Keystore-umhüllt, Biometrie über `CryptoObject`.** Der 32-Byte-Tresorschlüssel wird mit
einem AES-GCM-Schlüssel aus dem `AndroidKeyStore` umhüllt, der umhüllte Wert liegt in `filesDir`.
Entsperrt wird über `BiometricPrompt` mit `CryptoObject` — ohne Krypto-Freigabe gibt es keinen lesbaren
Schlüssel. Verworfen: `EncryptedSharedPreferences` (abgekündigt, kein Auth-Binding), Klartext in
`filesDir`, Schlüsselableitung aus einem Nutzerpasswort (zweites Geheimnis neben der Gerätesperre).

**Snapshot für die Ansicht, Kern für die Logik.** `VaultSnapshot` bleibt das einzige Format der
Oberfläche; Kategorisierung, Regelanwendung, Saldenhistorie und Suche bleiben im Kern. Sonst entsteht
eine zweite Wahrheit, die zwischen Desktop und Android auseinanderläuft.

## Risiken

- **R8 und JNA.** `buildTypes.release` hat `isMinifyEnabled = true`. UniFFI-Bindings und
  `com.sun.jna` müssen in `proguard-rules.pro` gehalten werden, sonst bricht nur der Release-Build —
  und erst zur Laufzeit beim ersten `Vault`-Aufruf. Deshalb baut die CI zusätzlich die Release-APK als
  Smoke-Test.
- **APK-Größe.** Drei ABIs plus vendortes OpenSSL plus JNA ergeben eine Debug-APK von **88 MB**
  (Artefakt 47,8 MB gepackt). Für die Alpha akzeptabel, für eine Play-Auslieferung ein App Bundle mit
  Splits.
- **Threading.** Öffnen und Abfragen laufen im Kern über eine tokio-Runtime. Das Lesen des Snapshots
  läuft noch im Main-Thread — der eigene Schritt, der die Main-Zustellung mitbauen muss.
- **Keystore-Invalidierung.** Siehe „Entscheidungen": Der Schlüssel geht bei neuer Biometrie und
  bei einer ohne alte PIN geänderten Sperre verloren; der Weg zurück ist der Import der Sicherung.

## Aufgaben

Die 23 Aufgaben standen mit Belegkriterium in vier übernehmbaren Blöcken; Stand heute:

- **Stufe 1a — native Schicht** (5 Aufgaben): erledigt. → Issue #1427
- **Stufe 1b — Tresor und Schlüssel** (6 Aufgaben): erledigt. → Issue #1428
- **Stufe 1c — Datenabbildung** (5 Aufgaben): erledigt bis auf 3.2b und 3.3 (3.4 ist mit #3469
  und #3573 abgeschlossen). → Issue #1429
- **Stufe 2 — Schreibpfade** (4 Aufgaben): umgesetzt — Buchungsfelder, Tag-/Kategorieverwaltung,
  Regeln und Überweisungen laufen über den Kern, Splits (#2656), Einstellungen (#2657),
  Empfängervorschläge (#2536) und Rollenauswahl (#931) sind auf `main`. → Issue #1430
- **Abschluss Stufe 1/2:**
  - [x] `SECURITY.md` nennt Android mit Schlüsselablage (Keystore) und Import.
  - [ ] Alpha-Hinweis im README entfernen — **erst bei Feature-Parität mit iOS** (alle
        Lückenblöcke 4.1–4.8 aus #1431 sind umgesetzt), nicht schon nach Stufe 2.
  - [x] Diese Seite auf den Stand vom 23.12.2026 ziehen: 4.2/4.3/4.5/4.6/4.8a, 3.4 und der
        CSV-/XML-/CAMT-/MT940-Import gemergt; offene PRs gesondert ausgewiesen; Messwerte gegen
        `25c374ea` neu erhoben.

## Nächste Schritte

In dieser Reihenfolge; jeder Schritt ist ein eigener PR mit CI-Beleg. Der Tracking-Issue #1431
trägt das Label `post-1.0` — die Blöcke ab 4 warten nach dem Feature-Freeze, die kleinen Schritte
vor ihnen sind Bugfix-Größe und können, wenn Maintainer sie vornutzen wollen, früher dran.

1. [x] ~~#2657 abschließen~~ — gemergt; Stufe 2 ist damit abgeschlossen.
2. [x] **Hintergrund-Abruf (Stufe 3).** Der automatische Stillabgleich läuft in-process nach dem
   iOS-Zeitplan (60 s nach dem Entsperren, danach alle 15 min, höchstens ein fälliger Zugang pro
   Tick, 24 h SCA-Rückstellung, Einstellung `sync.schedule.<id>` je Zugang, Akku-Hinweis ohne
   neue Berechtigung). WorkManager bleibt eine offene Entscheidung: der Keystore-Schlüssel
   verlangt eine 0-Sekunden-Authentifizierung, ein OS-Hintergrundjob könnte ihn nicht entsperren,
   ohne die Sicherheitsentscheidung aus #3032 aufzugeben.
3. [x] **Zugang ändern (Stufe 3).** `update_bank_connection`, `set_connection_pin` und
   `connection_status` sind in `NativeVault.kt` und `AppViewModel.kt` („Zugang bearbeiten")
   angebunden; PIN-Änderung entfernt die gespeicherte PIN nur bei ausdrücklichem Entfernen,
   eine leere Eingabe lässt sie unverändert.
4. **Tresor auf Android anlegen (#1472, pre-1.0).** Der lokale Tresor mit Pflicht-Dialog für die
   Schlüsselkopie (#3465) und der Kaltstart auf dem Biometrie-Gate (#3673) stehen; offen bleiben
   die Tresor-Verwaltung über die FFI (`list_vaults`, `create_vault`, `delete_vault`), mehrere
   Tresore je Gerät und der **Exportweg zurück zum Desktop**. Der Demo-→Setup-Einstieg auf einem
   frischen Gerät wird in #3719 korrigiert.
5. **Dokumente (4.1) und Depot in die Tiefe (4.7).** Auf `main` fehlen beide Blöcke noch; die
   offenen PRs **#3602, #3603, #3604, #3669, #3670** (Dokumente) und **#3605, #3688** (Depot)
   liefern Dokumentenliste, Anhänge, Vorschau, Export und Depot-Details. Sie zählen erst nach
   Merge in den Paritätsstand.
6. **Zahlungsarten (4.4).** Vorlagen (`save_transfer_template`), Sammelüberweisung
   (`begin_batch_transfer`), Lastschrift (`begin_direct_debit`) und Dauerauftrag anlegen
   (`begin_standing_order`); die TAN-Schiene aus #2660 wird wiederverwendet. Offene PRs:
   #3742 (Vorlagen/Dauerauftrag), #3748 (Sammel/Lastschrift).
7. **Rest von 4.5 und 4.8.** Als wiederkehrend markieren (`mark_booking_recurring`, offener PR
   #3738); Merchants-Domain/-Logo (#3741), Merge, Sprach-Auswahl, Ankündigungen aus
   `policy/announcements.json` (#3747) und Dokument-Export (PRs unter 4.1). Kommandopalette und
   Hilfe/Bugreport sind Oberflächen ohne Kern-Bedarf; iOS-only kann für sie eine bewusste
   Entscheidung sein.
8. **Cursor-Paging (3.3) — PR #3878 offen.** Der Kern liefert mit `BookingCursor` und
   `BookingFilter::cursor` eine Keyset-Position in der Reihenfolge `booking_date DESC, id DESC`
   und in `BookingPage::next_cursor` die Position der letzten Zeile; Cursor zusammen mit
   `offset > 0` wird abgewiesen. `BookingsPaging.readAll` folgt dem Cursor bis `null`, leerer
   oder wiederholter Seite; der `MAX_PAGES`-Deckel (100.000 Buchungen) entfällt damit.
   Der Speicherbedarf bleibt bewusst begrenzt zu betrachten: `snapshot()` hält weiterhin alle
   gelesenen Zeilen für den Mapper bereit (siehe Schritt 9), die Datenbankabfrage selbst ist
   aber nicht mehr `OFFSET`-basiert.
9. **Snapshot-Lesen aus dem Hintergrund (technische Lücke).** `snapshot()` läuft noch im
   Main-Thread; der eigene Schritt muss die Zustellung mitbauen (Dispatcher-Wechsel, kein
   Feature).
10. **Tresor-Verwaltung über `vault_manager` (#1472, pre-1.0).** `list_vaults`, `create_vault`,
    `delete_vault` und der Exportweg zurück zum Desktop; offener PR #3743 (mit Core-Serde-Derives
    für `VaultInfo`).
11. **Danach:** Alpha-APK signiert ausliefern (#2349), damit Obtainium aktualisieren kann.
    Unabhängig von der Parität; kann jederzeit vorgezogen werden.

## Belege nachprüfen

Im Projektstamm ausführen. Die Methodenzahlen erfassen unterschiedliche Namen
in direkten `vault.*(`-Aufrufen und in Aufrufen der Reflection-Helfer mit einem Namen
als erstem Argument. Die typisierten Sitzungsaufrufe zählen nicht mit.

```sh
rev=25c374ea
# 148 Exportattribute, ohne die Erwähnung im Kommentar in ffi.rs
git grep -hE '^[[:space:]]*#\[uniffi::export\]' "$rev" -- girocrab-core/src | wc -l

# 208 verschiedene Swift-Aufrufe
git grep -hoE '\bvault\.[a-zA-Z]+\(' "$rev" -- GiroCrabApp/Sources | LC_ALL=C sort -u | wc -l

# 109 Android-Methoden, auch wenn der Name erst in der nächsten Zeile steht
python3 - "$rev" <<'EOF'
import re, subprocess, sys
path = "GiroCrabAndroid/app/src/main/java/de/girocrab/app/security/NativeVault.kt"
s = subprocess.check_output(["git", "show", f"{sys.argv[1]}:{path}"]).decode("utf-8")
names = re.findall(r'\bcall(?:With|NoArgs)?\(\s*"([A-Za-z0-9_]+)"', s)
print(len(set(names)))
EOF

# 381 instrumentierte Tests
git grep -hE '^[[:space:]]*@Test\b' "$rev" -- GiroCrabAndroid/app/src/androidTest | wc -l

# 51 iOS-Views/Screens
git grep -hoE '(struct|class) [A-Za-z]+(View|Screen)' "$rev" -- GiroCrabApp/Sources | LC_ALL=C sort -u | wc -l

# 7 Android-Screens
git grep -hoE 'fun [A-Za-z]+Screen\(' "$rev" -- GiroCrabAndroid/app/src/main/java | LC_ALL=C sort -u | wc -l
```

Diese Build-Prüfungen beziehen sich auf den lokalen Arbeitsstand.

```sh
# Native Schicht: Skript vorhanden, CI baut drei ABIs und prüft sie in der APK
ls GiroCrabAndroid/scripts/build-rust-android.sh
GiroCrabAndroid/scripts/build-rust-android.sh --check      # ohne NDK: erwarteter Fehlschlag
unzip -l GiroCrabAndroid/app/build/outputs/apk/debug/app-debug.apk | grep -c 'lib/.*/libgirocrab_core.so'   # 3

# CI-Gate gegen APKs ohne native Bibliothek
grep -n 'test "\$count" -eq 3' .github/workflows/android.yml
```

## Herkunft

Der Plan entstand als OpenSpec-Baum in PR #1375 (geschlossen, weil reine Planungsbäume nicht ins Repo
gehören) und liegt hier in der von den Maintainern gewünschten Form: Prosa unter `docs/`, Arbeitsblöcke
als Issues. Erstellt mit Unterstützung eines KI-Agenten (Hermes, Nous Research) auf Basis der Antwort
des Maintainers; der Ist-Stand wurde aus dem Code gelesen, nicht aus dem Changelog. Diesen Stand hat
nach dem Merge von #1688 derselbe Agent aus dem gemergten Code nachgezogen.

Stand 5.12.2026: Zahlen gegen `9aef2917` neu erhoben (133 Export-Blöcke, 184 `vault.*`-Methoden in
Swift, 32 Kernmethoden auf Android, 171 instrumentierte `@Test`-Methoden), „Nächste Schritte" ergänzt.
Die Zahlen stammen aus Werkzeugausgaben, nicht aus dem Changelog.

Nachtrag 6.12.2026: die Schritte 1 und 2 aus „Nächste Schritte" sind als #2656 und #2657 gebaut
(182 Tests und 40 Kernmethoden nach beiden Merges, gemessen auf den Zweigen); Stufe 2 ist damit
vollständig umgesetzt, offen ist nur noch der Merge.

Nachtrag 7.12.2026: #2536, #2656, #2659 und #2660 sind gemergt (dr-prinz, 6.12.); dieser Stand
beschreibt `main` (`00f7c3c9`). Nachgezählt: 187 `vault.*`-Methoden in Swift (vorher 184),
41 Kernmethoden auf Android (vorher 32), 44 iOS-Views gegen 7
Android-Screens. Sync-Reste und Konnektor-Sonderwege sind in Stufe 3 als vier Punkte
aufgeschlüsselt, der Stufenplan trägt die Lücken des Rests als „Funktionelle Lücken gegen iOS"
(Blöcke 4.1 bis 4.8). Herausgearbeitet durch den Funktionsvergleich iOS↔Android gegen den
gesamten `GiroCrabApp/Sources`-Baum; die Zahlen stammen aus Werkzeugausgaben gegen den
gemergten Code.

Nachtrag 22.12.2026: Zahlen gegen `97b46819` (`main`) mit den Kommandos unter „Belege nachprüfen"
neu erhoben (146 `#[uniffi::export]`, 207 `vault.*`-Methoden in Swift, 109 Kernmethoden auf Android,
381 instrumentierte `@Test`-Methoden, 50 iOS-Views/Screens gegen 7 Android-Screens). Die
Blöcke 4.2, 4.3, 4.5, 4.6, 4.8a, 3.4 und der CSV-/XML-/CAMT-/MT940-Import sind danach auf `main`
gemergt; die Tabellen „Funktionelle Lücken gegen iOS", der Stufenplan und „Nächste Schritte" sind
 entsprechend nachgezogen. Die damals offenen PRs #3669, #3670 und #3688 sind nicht in den
`main`-Zahlen enthalten. Erhoben und formuliert durch Hermes Agent (Nous Research) aus dem
gemergten Code; die Merge-Entscheidung liegt beim Maintainer.

Nachtrag 23.12.2026: Zahlen gegen `25c374ea` (`main`) mit denselben Kommandos neu erhoben
(148 `#[uniffi::export]`, 208 `vault.*`-Methoden in Swift, 109 Kernmethoden auf Android,
381 instrumentierte `@Test`-Methoden, 51 iOS-Views/Screens gegen 7 Android-Screens). Seit
`97b46819` sind keine Android-Paritätsblöcke gemergt; die Veränderungen kommen aus
Kern-, macOS- und Doku-Commits (#3296, #3654/#3699, #3712, #3714–#3717, #3720, #3739).
Prolog, Lückentabelle, Detailabschnitte, „Aufgaben“, „Nächste Schritte“ und „Belege nachprüfen“
sind auf diesen Stand nachgezogen; die jetzt offenen Android-PRs (#3602–#3605, #3669/#3670,
#3688, #3738, #3741–#3743, #3747/#3748) bleiben ausdrücklich außerhalb des `main`-Stands.
