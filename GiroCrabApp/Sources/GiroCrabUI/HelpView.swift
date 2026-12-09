import SwiftUI

/// Eine Hilfe-Seite. Texte liegen zweisprachig im Code (Deutsch/Englisch),
/// damit die Suche den ganzen Inhalt durchsuchen kann; Markdown im Fließtext.
struct HelpTopic: Identifiable, Equatable {
    let id: String
    let icon: String
    let title: [String: String]
    let body: [String: String]
    /// Zusätzliche Suchbegriffe (beide Sprachen).
    let keywords: [String]

    func title(_ lang: String) -> String { title[lang] ?? title["de"] ?? id }
    func body(_ lang: String) -> String { body[lang] ?? body["de"] ?? "" }

    /// Alle Suchbegriffe müssen vorkommen (Groß-/Kleinschreibung und Diakritika egal).
    func matches(_ query: String, language: String) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if terms.isEmpty { return true }
        let haystack = ([title(language), body(language)] + keywords)
            .joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return terms.allSatisfy {
            haystack.contains($0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
        }
    }
}

enum HelpLinks {
    static let website = URL(string: "https://girocrab.de")!
    static let issues = URL(string: "https://github.com/GiroCrab/GiroCrab/issues")!
    static let discussions = URL(string: "https://github.com/GiroCrab/GiroCrab/discussions")!
}

enum HelpCatalog {
    static func filter(_ topics: [HelpTopic], query: String, language: String) -> [HelpTopic] {
        topics.filter { $0.matches(query, language: language) }
    }

    /// Tastaturkürzel (macOS), geprüft gegen die Menüs in `RootView`.
    static let shortcuts: [(keys: String, de: String, en: String)] = [
        ("⌘R", "Alle Konten abrufen", "Sync all accounts"),
        ("⌘F", "Suchen", "Search"),
        ("⌘K", "Befehlspalette", "Command palette"),
        ("⌘,", "Einstellungen", "Settings"),
        ("⌘?", "GiroCrab-Hilfe", "GiroCrab Help"),
        ("⌃⌘L", "Tresor sperren", "Lock vault"),
        ("⌘N", "Neue Überweisung", "New transfer"),
        ("⌥⌘N", "Neue Buchung (Offline-Konto)", "New booking (offline account)"),
        ("⇧⌘N", "Neue Kontogruppe", "New account group"),
        ("⌥⌘K", "Regeln", "Rules"),
        ("C", "Kategorie wählen (in der Buchungsliste)", "Quick category (in the booking list)"),
        ("R", "Regel aus Buchung erstellen (in der Buchungsliste)", "Create rule from booking (in the booking list)"),
        ("⌃⌘C / ⌃⌘R", "Kategorisieren / Regel erstellen (Menü Buchung)", "Categorize / create rule (Booking menu)"),
        ("⇧⌘U", "Als geprüft markieren", "Mark as reviewed"),
        ("⌘Y", "Beleg in Quick Look", "Show receipt in Quick Look"),
        ("⌃⌘↓ / ⌃⌘↑", "Nächste / vorherige Buchung", "Next / previous booking"),
        ("⌘1 … ⌘9", "Buchungsbereich wechseln", "Switch booking scope"),
        ("⌘P", "Drucken", "Print"),
    ]

    static let topics: [HelpTopic] = [
        HelpTopic(
            id: "start", icon: "flag.checkered",
            title: ["de": "Erste Schritte & Datenimport", "en": "Getting started & data import"],
            body: [
                "de": """
                Beim ersten Start legt GiroCrab einen **lokalen, verschlüsselten Tresor** an. Danach gibt es zwei Wege, Buchungen zu laden: Bank direkt verbinden (siehe „Banken verbinden“) oder bestehende Daten importieren.

                **Datenimport:** *Ablage › Vorhandene Daten importieren …* liest eine Datenbankdatei (Konten, Buchungen, Kategorien) oder eine Exportdatei (CSV, XML, camt.053, MT940). Der Import kann gefahrlos wiederholt werden, bereits vorhandene Buchungen werden nicht doppelt angelegt.

                **Startsaldo & Kalibrieren:** Konten ohne Banksaldo (z. B. CSV-Import oder Kreditkarten-Portale) kennen nur die importierten Umsätze. Damit der Kontostand stimmt, trägst du bei „Startsaldo & Kalibrieren“ den echten Saldo zu einem Stichtag ein. GiroCrab rechnet den Anfangssaldo daraus zurück und hält den Verlauf danach konsistent.

                **Dock & Menüleiste (Mac):** Unter *Einstellungen › Allgemein › Dock & Menüleiste* hält *Dock-Symbol nach Fensterschließen behalten* GiroCrab im Dock. Mit *Konten in der Menüleiste anzeigen* bleibt das Menüleistensymbol auch nach dem Schließen sichtbar. Per Rechtsklick auf das Symbol kannst du die App beenden. Ohne beide Optionen beendet das Schließen des Fensters die App.
                """,
                "en": """
                On first launch GiroCrab creates a **local, encrypted vault**. You then have two ways to load bookings: connect a bank directly (see "Connecting banks") or import existing data.

                **Data import:** *File › Import existing data …* reads a database file (accounts, bookings, categories) or an export file (CSV, XML, camt.053, MT940). Importing is safe to repeat; bookings that already exist are not duplicated.

                **Opening balance & calibrate:** Accounts without a bank balance (e.g. CSV imports or card portals) only know the imported transactions. To get the right balance, enter the real balance for a date under "Opening balance & calibrate". GiroCrab derives the starting balance from it and keeps the history consistent afterwards.

                **Dock & menu bar (Mac):** Under *Settings › General › Dock & Menu Bar*, *Keep Dock icon after closing the window* keeps GiroCrab in the Dock. *Show accounts in the menu bar* keeps the menu bar icon visible after the window closes. Right-click that icon to quit. With both options off, closing the window quits the app.
                """],
            keywords: ["dock", "menüleiste", "menu bar", "fenster schließen", "close window", "import", "csv", "import", "startsaldo", "opening balance", "kalibrieren", "calibrate"]),
        HelpTopic(
            id: "fints", icon: "building.columns",
            title: ["de": "Banken verbinden: FinTS / HBCI", "en": "Connecting banks: FinTS / HBCI"],
            body: [
                "de": """
                FinTS fragt deine Bank direkt ab, ohne Zwischenserver. Gehe auf *Ablage › Bank hinzufügen …* und wähle FinTS.

                - **Registrierung:** GiroCrab nutzt standardmäßig seine **eingebaute FinTS-Registrierung**. Wenn du lieber eine eigene Produkt-ID der Deutschen Kreditwirtschaft verwendest, trage sie unter *Einstellungen › Banken › FinTS-Registrierung* ein.
                - **Anmeldung:** Viele Banken verlangen die **Anmelde-/Legitimations-ID** (VR-NetKey, Benutzerkennung) statt der Kontonummer. Wenn die Anmeldung scheitert, probiere diese Kennung.
                - **PIN:** Die Online-Banking-PIN ist oft nur 5-stellig. Sie wird im Schlüsselbund bzw. im verschlüsselten Tresor gespeichert, nicht im Klartext.
                - **TAN:** Das TAN-Verfahren (pushTAN, chipTAN, …) wählst du beim Hinzufügen; der TAN-Dialog erscheint beim Abruf.
                """,
                "en": """
                FinTS queries your bank directly, without an intermediary server. Go to *File › Add bank …* and choose FinTS.

                - **Registration:** GiroCrab uses its **built-in FinTS registration** by default. If you prefer your own product ID from the German banking industry (DK), enter it under *Settings › Banks › FinTS registration*.
                - **Login:** Many banks require the **login / legitimation ID** (VR-NetKey, user ID) instead of the account number. If sign-in fails, try that ID.
                - **PIN:** The online-banking PIN is often only 5 digits. It is stored in the keychain / encrypted vault, never in plain text.
                - **TAN:** You pick the TAN method (pushTAN, chipTAN, …) when adding the bank; the TAN dialog appears during sync.
                """],
            keywords: ["hbci", "fints", "pin", "tan", "produkt-id", "registrierung", "registration", "anmeldename", "login"]),
        HelpTopic(
            id: "enable-banking", icon: "network",
            title: ["de": "Banken verbinden: Enable Banking (PSD2 – C24, N26 …)", "en": "Connecting banks: Enable Banking (PSD2 – C24, N26 …)"],
            body: [
                "de": """
                Für Banken ohne FinTS (z. B. C24, N26) nutzt GiroCrab PSD2 über **Enable Banking**. Du brauchst dafür eine kostenlose, **persönliche App** bei Enable Banking:

                1. Auf **enablebanking.com** registrieren und im Control Panel eine neue Anwendung anlegen (Umgebung „Production“, Zugriff auf eigene Konten).
                2. Als **Privacy-Policy-URL** und **Terms-of-Service-URL** jeweils `https://girocrab.de` eintragen.
                3. Beim Erstellen wird ein privater Schlüssel als **.pem-Datei** erzeugt. Diese Datei in GiroCrab unter *Bank hinzufügen › Enable Banking* hochladen, dazu die Application-ID eintragen.
                4. Bank auswählen und im Browser freigeben. Danach die Konten in GiroCrab verknüpfen.
                5. **C24:** Beim Freigeben wird die Telefonnummer im internationalen Format verlangt, z. B. `+491701234567`.

                Die Freigabe ist zeitlich befristet (meist 90 Tage); GiroCrab erinnert dich an die Erneuerung.
                """,
                "en": """
                For banks without FinTS (e.g. C24, N26) GiroCrab uses PSD2 via **Enable Banking**. You need a free **personal app** at Enable Banking:

                1. Sign up at **enablebanking.com** and create a new application in the control panel (environment "Production", access to your own accounts).
                2. Enter `https://girocrab.de` as both the **Privacy policy URL** and **Terms of service URL**.
                3. Creating the app generates a private key as a **.pem file**. Upload it in GiroCrab under *Add bank › Enable Banking* and enter the application ID.
                4. Choose your bank and approve access in the browser. Then link the accounts in GiroCrab.
                5. **C24:** The approval asks for your phone number in international format, e.g. `+491701234567`.

                Consent is time-limited (usually 90 days); GiroCrab reminds you to renew it.
                """],
            keywords: ["psd2", "c24", "n26", "enable banking", "pem", "privacy", "tos", "telefon", "phone", "open banking"]),
        HelpTopic(
            id: "other-banks", icon: "creditcard",
            title: ["de": "comdirect, Trade Republic, Scalable Capital, Amex", "en": "comdirect, Trade Republic, Scalable Capital, Amex"],
            body: [
                "de": """
                - **comdirect:** Zugang über die comdirect-Schnittstelle; Zugangsdaten und die Freigabe per photoTAN/Push in der App bestätigen.
                - **Trade Republic:** Anmeldung mit Telefonnummer und PIN, danach ein Bestätigungscode. Es werden Depot und Verrechnungskonto abgefragt.
                - **Scalable Capital:** Zuerst im Browser auf scalable.capital (nicht in der Scalable-App) unter Profil → Sicherheit → „Agentic Investing“ den Zugriff einschalten (sonst meldet die Seite „Aktivierung abgelehnt“). Dann Anmeldung im Browserfenster von GiroCrab; Depot und Umsätze werden danach übernommen.
                - **Amex / Amazon Visa:** Über das Portal-Fenster anmelden oder Umsätze als CSV/PDF importieren.

                Alle Zugangsdaten bleiben lokal im verschlüsselten Tresor.
                """,
                "en": """
                - **comdirect:** Access via the comdirect interface; confirm credentials and the photoTAN/push approval in the app.
                - **Trade Republic:** Sign in with phone number and PIN, then a confirmation code. Portfolio and settlement account are fetched.
                - **Scalable Capital:** First switch on access in the browser on scalable.capital (not in the Scalable app) under Profile → Security → “Agentic Investing” (otherwise the page reports “Activation denied”). Then sign in in GiroCrab's browser window; portfolio and transactions are imported afterwards.
                - **Amex / Amazon Visa:** Sign in via the portal window or import transactions as CSV/PDF.

                All credentials stay local in the encrypted vault.
                """],
            keywords: ["comdirect", "trade republic", "scalable", "amex", "american express", "amazon", "visa", "depot", "paypal"]),
        HelpTopic(
            id: "categories", icon: "tag",
            title: ["de": "Kategorien, Regeln & Suche", "en": "Categories, rules & search"],
            body: [
                "de": """
                **Kategorien** sind hierarchisch (Hauptkategorie › Unterkategorie). Neue legst du über *Ablage › Neue Hauptkategorie …* oder direkt im Kategorie-Dialog an. In der Buchungsliste öffnet **C** die schnelle Kategorieauswahl.

                **Rolle in Auswertungen:** Per Rechtsklick auf eine Kategorie › *Rolle in Auswertungen* legst du fest, wie ihre Buchungen in Summen und Diagrammen zählen. Unterkategorien übernehmen die Wahl der Kategorie darüber, solange sie keine eigene bekommen.

                - *Konsum* – zählt als Ausgabe (Standard); Geld, das hereinkommt, ist eine Erstattung und senkt die Ausgaben
                - *Einkommen* – zählt als Einnahme; Geld, das hinausgeht, senkt die Einnahmen
                - *Gehalt* – wie Einkommen, und Geld, das hereinkommt, zählt als Gehalt (außer bei Buchungen mit „Gehalt / Rente: Nein“)
                - *Investment* – Sparen und Anlegen
                - *Darlehen* – Zahlungen für Kredite und Darlehen
                - *Neutral* – weder Einnahme noch Ausgabe, z. B. weitergereichtes Geld oder Kautionen

                Buchungen ohne Kategorie zählen nach der Richtung des Geldes: was hereinkommt als Einnahme, was hinausgeht als Ausgabe. Ausgenommen ist, was GiroCrab anders erkennt, etwa als *Umbuchung* zwischen eigenen Konten, als *Investment* oder als *Perk*.

                **Regeln** (*Konten › Regeln …*, ⌥⌘K) ordnen Buchungen automatisch zu. Ein Ausdruck kombiniert Felder und Beträge:

                - `name:REWE` – Name des Gegenübers
                - `purpose:"Bahn AG"` – Verwendungszweck
                - `remote_account:DE89…` – IBAN/Konto des Gegenübers
                - `amount>100` oder `amount<0` – Betragsvergleich (auch `>=`, `<=`, `=`, `!=`)
                - Verknüpfen mit `AND`, `OR`, `NOT` und Klammern; `*` und `?` als Platzhalter, `/Regex/` für reguläre Ausdrücke

                Beispiel: `name:REWE OR purpose:"Bahn AG"`. Mit **R** in der Liste erzeugst du eine Regel direkt aus einer Buchung.

                **Vorschläge aus der Historie:** Hat eine Buchung keine Kategorie, schlägt ihre Kategorie-Karte die Kategorie vor, die andere Buchungen beim selben Händler haben. Hat die Buchung eine IBAN, zählen zuerst die Buchungen an dieselbe IBAN; eine IBAN allein entscheidet nie. Hat der Händler noch gar keine Historie, zählen Buchungen mit ähnlichem Text (Empfänger, Verwendungszweck, Buchungstext); dafür braucht es mindestens zwei ähnliche Buchungen. Grundlage sind Kategorien, die du selbst gewählt oder per Import übernommen hast, sowie geprüfte Regel-Buchungen (sie zählen weniger). Ein Vorschlag braucht mindestens zwei passende Buchungen; berechnet wird alles auf dem Gerät. *Übernehmen* setzt die Kategorie, *Als Regel …* macht daraus eine Regel. In der Buchungsliste steht der Vorschlag blass neben „Ohne Kategorie“; im Zeilenmenü unter *Kategorie* lässt er sich direkt übernehmen. Solange du einen Vorschlag nicht übernimmst, zählt er in keiner Summe und keinem Budget.

                **Splitbuchungen:** Eine Buchung lässt sich auf mehrere Kategorien aufteilen (z. B. Supermarkt-Einkauf in Lebensmittel und Haushalt): per Rechtsklick › *Umsatz aufteilen* oder in der Kategorie-Karte. Die erste Zeile behält automatisch den Rest. In die anderen Zeilen kommt ein Betrag (`43,71`) oder ein Anteil (`50 %`, `33,3 %`). Die Schaltflächen *7 %*, *19 %* und *50 %* tragen einen Anteil mit einem Klick ein; im Kontextmenü öffnen dieselben Anteile den Dialog schon ausgefüllt. Ein negativer Teil bucht die anderen gegen, etwa bei einer Erstattung.

                **Interne Umbuchungen** zwischen eigenen Konten werden erkannt und zählen nicht als Einnahme oder Ausgabe.

                **Suche:** ⌘F fokussiert das Suchfeld; es versteht dieselben Ausdrücke wie die Regeln.
                """,
                "en": """
                **Categories** are hierarchical (main category › subcategory). Create new ones via *File › New main category …* or right in the category dialog. In the booking list, **C** opens the quick category picker.

                **Role in analytics:** Right-click a category › *Role in analytics* to choose how its bookings count in totals and charts. Subcategories follow the category above them unless they get a choice of their own.

                - *Spending* – counts as an expense (default); money coming in is a refund and lowers the expenses
                - *Income* – counts as income; money going out lowers the income
                - *Salary* – like income, and money coming in counts as salary (except bookings set to "Salary / Pension: No")
                - *Investment* – saving and investing
                - *Loan* – payments on loans
                - *Neutral* – neither income nor expense, e.g. money passed on or deposits

                Bookings without a category count by the direction of the money: money in as income, money out as an expense. Except what GiroCrab recognises otherwise, such as an *internal transfer* between your own accounts, an *investment* or a *perk*.

                **Rules** (*Accounts › Rules …*, ⌥⌘K) assign bookings automatically. An expression combines fields and amounts:

                - `name:REWE` – counterparty name
                - `purpose:"Bahn AG"` – payment reference
                - `remote_account:DE89…` – counterparty IBAN/account
                - `amount>100` or `amount<0` – amount comparison (also `>=`, `<=`, `=`, `!=`)
                - Combine with `AND`, `OR`, `NOT` and parentheses; `*` and `?` as wildcards, `/regex/` for regular expressions

                Example: `name:REWE OR purpose:"Bahn AG"`. Press **R** in the list to create a rule straight from a booking.

                **Suggestions from history:** When a booking has no category, its category card suggests the category that other bookings at the same merchant have. If the booking has an IBAN, bookings to the same IBAN count first; an IBAN alone never decides. If the merchant has no history at all, bookings with similar text (payee, purpose, booking text) count; that needs at least two similar bookings. They are based on categories you picked yourself or brought in by an import, and on checked rule bookings (which count less). A suggestion needs at least two matching bookings; everything is computed on the device. *Apply* sets the category, *Create Rule…* turns it into a rule. In the booking list the suggestion appears dimmed next to “Uncategorised”; the row menu's *Category* submenu applies it directly. Until you apply a suggestion, it counts in no sum and no budget.

                **Split bookings:** A booking can be divided across several categories (e.g. a supermarket trip into groceries and household): right-click › *Split booking* or use the category card. The first row keeps the rest automatically. The other rows take an amount (`43.71`) or a share (`50%`, `33.3%`). The *7%*, *19%* and *50%* buttons enter a share in one click; in the context menu the same shares open the dialog already filled in. A negative part offsets the others, e.g. for a refund.

                **Internal transfers** between your own accounts are detected and do not count as income or expense.

                **Search:** ⌘F focuses the search field; it understands the same expressions as rules.
                """],
            keywords: ["regel", "rule", "kategorie", "category", "vorschlag", "suggestion", "historie", "history", "split", "aufteilen", "anteil", "share", "prozent", "percent", "umbuchung", "transfer", "rolle", "role", "auswertung", "analytics", "neutral", "investment", "darlehen", "loan", "suche", "search", "name:", "purpose:", "iban", "amount", "betrag", "regex"]),
        HelpTopic(
            id: "vault", icon: "lock.shield",
            title: ["de": "Tresor, Datenschutz & Abgleich", "en": "Vault, privacy & sync"],
            body: [
                "de": """
                **100 % lokal:** Alle Daten liegen in einer verschlüsselten SQLite/SQLCipher-Datenbank auf deinem Gerät. GiroCrab hat keinen eigenen Server und sendet nichts an Dritte; Abfragen gehen nur direkt an deine Bank bzw. den gewählten Dienst.

                **Tresor sperren:** *Tresor sperren* im Menü (⌃⌘L) oder die Schaltfläche in der Symbolleiste. Beim Entsperren wird dein Schlüssel verlangt (Touch ID/Face ID oder Passwort). Auf iPhone/iPad sperrt die App automatisch beim Wechsel in den Hintergrund. Am Mac kann GiroCrab unter *Einstellungen › Sicherheit* zusätzlich sperren, wenn das Hauptfenster im Dock abgelegt oder die App ausgeblendet wird, und nach einigen Minuten ohne Eingabe (nur mit Touch ID).

                **Abgleich:** Unter *Einstellungen › Sicherheit › Abgleich zwischen Geräten* legt GiroCrab verschlüsselte Snapshots in einem Ordner ab – in iCloud Drive oder in einem Ordner deiner Wahl, etwa in einem Syncthing-Ordner, im Nextcloud-Bereich oder hinter einem WebDAV-Mount. Mac, iPhone und iPad führen die Snapshots zusammen (Merge), ohne dass Klartext im Ordner liegt. Auf allen Geräten muss derselbe Tresorschlüssel hinterlegt sein: Ist der Schalter für den iCloud-Schlüsselbund an, kommt er von selbst mit; sonst überträgst du ihn einmalig von Hand (gleicher Apple Account, geteilte Zwischenablage).
                """,
                "en": """
                **100% local:** All data lives in an encrypted SQLite/SQLCipher database on your device. GiroCrab has no server of its own and sends nothing to third parties; requests go only to your bank or the service you chose.

                **Locking the vault:** *Lock vault* in the menu (⌃⌘L) or the toolbar button. Unlocking asks for your key (Touch ID/Face ID or password). On iPhone/iPad the app locks automatically when it goes to the background. On the Mac, *Settings › Security* can also lock it when the main window is minimized to the Dock or the app is hidden, and after a few minutes without input (Touch ID only).

                **Sync:** Under *Settings › Security › Sync between devices* GiroCrab stores encrypted snapshots in a folder – in iCloud Drive or in a folder of your choice, e.g. inside a Syncthing folder, in Nextcloud or behind a WebDAV mount. Mac, iPhone and iPad merge the snapshots without any plain text in the folder. All devices need the same vault key: with the iCloud keychain switch on it comes along by itself; otherwise you transfer it by hand once (same Apple Account, shared clipboard).
                """],
            keywords: ["sqlcipher", "verschlüsselung", "encryption", "icloud", "sync", "sperren", "lock", "datenschutz", "privacy", "touch id", "face id"]),
    ]
}

/// Durchsuchbare Hilfe & FAQ (macOS-Fenster und iOS-/Einstellungs-Sheet).
struct HelpView: View {
    @State private var query = ""
    private let language = LanguagePreference.runningLanguage

    private var topics: [HelpTopic] {
        HelpCatalog.filter(HelpCatalog.topics, query: query, language: language)
    }
    private var showShortcuts: Bool {
        #if os(macOS)
        let hay = (HelpCatalog.shortcuts.map { "\($0.keys) \($0.de) \($0.en)" } + ["Tastaturkürzel keyboard shortcuts"]).joined(separator: " ")
        return HelpTopic(id: "k", icon: "", title: [:], body: ["de": hay], keywords: []).matches(query, language: "de")
        #else
        false
        #endif
    }

    var body: some View {
        List {
            ForEach(topics) { topic in
                Section {
                    Text(markdown(topic.body(language)))
                        .textSelection(.enabled)
                        .padding(.vertical, 4)
                } header: {
                    Label(topic.title(language), systemImage: topic.icon)
                        .appFont(.headline)
                        .textCase(nil)
                }
            }
            if showShortcuts {
                Section {
                    ForEach(HelpCatalog.shortcuts, id: \.keys) { s in
                        LabeledContent {
                            Text(verbatim: s.keys).appFont(.body, design: .monospaced)
                        } label: {
                            Text(verbatim: language == "en" ? s.en : s.de)
                        }
                    }
                } header: {
                    Label(language == "en" ? "Keyboard shortcuts (macOS)" : "Tastaturkürzel (macOS)",
                          systemImage: "keyboard")
                        .appFont(.headline).textCase(nil)
                }
            }
            if topics.isEmpty && !showShortcuts {
                ContentUnavailableView.search(text: query)
            }
            if query.isEmpty {
                Section {
                    BugReportButton()
                    Link(destination: HelpLinks.website) {
                        Label("Webseite & Dokumentation (girocrab.de)", systemImage: "globe")
                    }
                    Link(destination: HelpLinks.issues) {
                        Label("Fehler melden / Issue erstellen (GitHub)", systemImage: "ladybug")
                    }
                    Link(destination: HelpLinks.discussions) {
                        Label("Community & Diskussionen (GitHub)", systemImage: "bubble.left.and.bubble.right")
                    }
                } header: { Text("Support").appSectionHeader() }
            }
        }
        .searchable(text: $query, prompt: "In der Hilfe suchen")
        .navigationTitle("Hilfe & FAQ")
        #if os(macOS)
        .desktopFrame(minWidth: 480, minHeight: 420)
        #endif
    }

    private func markdown(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }
}

/// Sheet-Hülle mit „Fertig“ für Einstellungen (iOS und macOS).
struct HelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            HelpView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Fertig") { dismiss() }
                    }
                }
        }
        #if os(macOS)
        .desktopFrame(minWidth: 560, minHeight: 560)
        #endif
    }
}
