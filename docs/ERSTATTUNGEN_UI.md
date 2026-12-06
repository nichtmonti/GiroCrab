# Erstattungen zuordnen

Gemeinsames Verhalten der Oberflächen unter macOS, Linux und Windows.

Die Kernregeln und ihre Begründung stehen in
[ADR 0004](adr/0004-refund-links.md).

## Einstieg und Aufbau

Die Oberflächen kommen in eigenen Pull Requests (macOS, Linux, Windows); bis zu deren
Merge beschreibt dieser Abschnitt den geplanten Stand. Unter macOS und Linux öffnet das
Kontextmenü einer Buchung „Erstattung zuordnen …“, unter Windows „Erstattung …“ im
Inspector. Das funktioniert
für Eingänge, Ausgaben und aufgeteilte Buchungen mit einer Gesamtsumme von null.
Die Buchungsliste kennzeichnet zugeordnete Erstattungen mit einem Rückpfeil.
Bei einer teilweisen Zuordnung steht der zugeordnete Betrag daneben; bei
Splitbuchungen wird der zugeordnete Betrag ebenfalls angezeigt.

Das Blatt zeigt die eigene Buchung, bei Splitbuchungen eine Teileauswahl,
die verknüpften Buchungen in Zuteilungsreihenfolge, bis zu drei Vorschläge
und eine durchsuchbare Liste weiterer Buchungen. Vorschläge nennen den Grund:
gleicher Betrag, gleicher Händler oder gleiche Referenz. Bereits zugeordnete
Gegenstellen werden nicht erneut angeboten. Ausgeschöpfte Zeilen sind nicht
auswählbar. Eine leere Suche wird ausdrücklich angezeigt.

## Teile und Richtung

Die Auswahl trägt Kategorie, Notiz und Betrag. Ihre Identität ist die stabile
UUID des Teils, nie seine Position. Ein Teil mit einem Betrag ungleich
null ist vorausgewählt. Ein positiver Teil zahlt zurück, ein negativer Teil
wird zurückgezahlt. Das gilt auch für gemischte Splitbuchungen. Ganze Buchungen
können nur dann Endpunkte sein, wenn sie nicht aufgeteilt sind.

Wird ein verknüpfter Teil entfernt, bleibt seine Identität nur bei einem
eindeutigen Ersatz mit gleichem Betrag und Vorzeichen in derselben Bearbeitung
erhalten. Andernfalls entfällt die Zuordnung. Ein später neu angelegter Teil
mit gleichem Betrag übernimmt sie nicht.

## Verknüpfung und Rückgängig

Die Detailansicht zeigt auf allen drei Plattformen alle aktiven Verknüpfungen
der ausgewählten Buchung in beiden Richtungen: Gegenpartei, Datum, Konto,
gegebenenfalls Teilbezeichnung und zugeordneten Betrag in der Buchungswährung.
Eine Zeile öffnet die Gegenbuchung. Unter macOS und Linux entfernt das Kreuz
die einzelne Verknüpfung mit der bestehenden Rückgängig-Funktion.
Unter Windows öffnet die Zeile ebenfalls die Gegenbuchung; „Aufheben“ entfernt
die Verknüpfung und „Aufheben rückgängig“ stellt sie wieder her, solange das
Zuordnungsfenster geöffnet ist.
Die Schaltfläche zum Bearbeiten der Zuordnung bleibt erhalten.

Die Zuordnung verändert weder Bankbuchungen noch Splits, Kategorien, Kontostände
oder Auswertungen: Sie dokumentiert nur, welche Erstattung zu welcher Buchung gehört.
Soll eine Erstattung eine Ausgabe in den Auswertungen ausgleichen, ordnet man ihr
dieselbe Kategorie zu: Geld, das in eine Kategorie mit der Rolle Konsum fließt, ist eine
Erstattung und senkt die Ausgaben, in der Kategorie wie in Einnahmen und Ausgaben
([ADR 0003](adr/0003-category-roles.md)). Oder man schaltet in den Einstellungen unter
„Auswertungen“ „Erstattungen mit der Ursprungsbuchung verrechnen“ ein. Dann zählt die Erstattung
nicht als Einnahme und die Ursprungsbuchung nur mit dem behaltenen Betrag (Summen,
Budgets, Kennzahlen, Cashflow, Dashboard, Tag-Summen), auch rückwirkend in deren
Monat. Verrechnet wird nur, wenn beide Buchungen im betrachteten Kontoumfang liegen:
Ein einzelnes Konto ergibt weiter die Summe seiner Buchungen.
Buchungen, Liste und Kontostände bleiben unverändert. Zuteilung und Kapazitäten berechnet ausschließlich der Kern.

Das Kreuz unter macOS und Linux entfernt genau eine Verknüpfung. Unter macOS stellen
„Rückgängig“ im Blatt und der Widerrufen-Befehl sie wieder her, unter Linux der
Widerrufen-Befehl des Fensters (gemeinsamer UndoManager). Beide verwenden das vom
Kern gelieferte Lösch-Token. Eine neuere
Änderung kann damit nicht überschrieben werden; die ursprüngliche Position
der Verknüpfung bleibt erhalten. Widerrufen gilt nur im selben Tresor.

## Laden und Datenschutz

### macOS

Das Blatt zeigt Name und Betrag sowie Datum und Konto der eigenen Buchung.
Die kurze Anleitung ergänzt ein Hinweis, dass Bankbeträge, Kategorien und
Kontostände unverändert bleiben. Gerichtete Überschriften mit Anzahl sowie
zugeordneter und offener Summe erklären den Fortschritt des ausgewählten Teils.
Verknüpfte Zeilen zeigen den Namen der Gegenbuchung, gegebenenfalls die
Teilbezeichnung, Datum, Konto, Verwendungszweck und den vorzeichenbehafteten
Buchungsbetrag mit zugeordnetem Anteil. Ein blauer Haken entfernt die Verknüpfung;
die Rückgängig-Leiste bleibt erhalten. Offene Kapazität der Gegenstelle erscheint
nur bei einem Restbetrag als kleine Zusatzzeile.

Kandidaten verwenden dieselbe Zeilenhierarchie mit leerem Auswahlkreis und
Kontonamen aus den bereits geladenen Konten. Ihre API liefert keinen
Verwendungszweck; dafür werden keine zusätzlichen Buchungen geladen. Vorschläge
tragen eine Grund-Kapsel. Bei Suchtext heißt die untere Liste „Suchergebnisse“;
ohne Treffer erscheinen Lupe, Titel und Suchhinweis auf Deutsch oder Englisch.
Das skalierbare, größenveränderliche Blatt hat eine Mindestbreite von 540 und
Mindesthöhe von 520 Punkten, mit bevorzugter Höhe 680 (520 ohne Suchtreffer).

Der flache Erstattungsabschnitt im Inspector folgt den benachbarten Abschnitten:
gerichtete Unterüberschrift, Name und Buchungsbetrag, umbrechendes Datum/Konto,
zugeordneter Anteil, Navigationspfeil und kleines Entfernen-Kreuz. Eine kompakte
Summenzeile ersetzt den langen Erklärungstext. Die app-weiten flachen Listen und
Inspector-Flächen bleiben unverändert; Tageskarten werden nicht wieder eingeführt.

Alle neuen Kernabfragen und Schreibvorgänge laufen außerhalb des UI-Threads.
Blatt und Inspector verwenden dieselbe gebündelte Anreicherung der Gegenbuchungen:
günstige Datumsabfragen je eindeutiger Gegenstelle und eine einzige auf deren
Datumsintervall begrenzte Buchungsabfrage, keine teure Abfrage je Zeile. Ein großes
Datumsintervall kann weiterhin fremde Buchungen anreichern; ein ID-Batch-API fehlt.
Die eigene Buchung wird auf ihr Konto und ihren Buchungstag eingegrenzt gelesen.
Buchung, Teile, Verknüpfungen und Vorschläge werden nach Tresor, Buchung,
Teil-UUID und Revision geladen. Nur die verzögerte Kandidatensuche hängt zusätzlich
vom Suchtext ab. Suchänderungen laden ausschließlich Kandidaten nach; Datumsangaben
dieser Zeilen verwenden dieselbe Formatierung wie die Buchungsliste.
Beim Wechsel eines Teils sind alte Zeilen sofort nicht mehr bedienbar.
Nach Änderungen und Synchronisation werden offene Daten neu gelesen; ein
Tresorwechsel schließt das Blatt. Gelöschte Buchungen schließen es ebenfalls.

Das Blatt wird über die Berichtserfassung präsentiert. Namen und Notizen sind
persönlich, Kategorien sind Beschriftungen, Beträge sind Betragsdaten. Gemischte
Teilebeschriftungen decken alle drei Datenschutzstufen ab. Das Layout verwendet
skalierte Schrift und lässt Namen umbrechen, ohne Beträge zu verkleinern.

## Reproduzierbare Ansichten

### macOS

Mit der macOS-Oberfläche (eigener Pull Request) erzeugen nur im Demo-Tresor `--demo-sheet refund-split`, `refund-negative` und
`refund-linked` fiktive Buchungen und Teilverknüpfungen. Die ersten beiden
öffnen das Blatt, die dritte Variante lässt die markierte Buchungsliste offen.
`--text-size larger` und `--redact` prüfen Schriftgröße und Berichtsschutz.

### Linux

Das Kontextmenü eines Umsatzes öffnet die Erstattungszuordnung. Bei aufgeteilten
Umsätzen wählt die Teileauswahl den eigenen Buchungsteil. Positive Teile werden
ursprünglichen Buchungen zugeordnet; negative Teile erhalten Erstattungen.
Aktive Verknüpfungen stehen in Zuteilungsreihenfolge vor bis zu drei Vorschlägen
und der durchsuchbaren Buchungsliste. Zugeordnete Beträge stehen in der Umsatzzeile.

Lesen und Schreiben laufen im Hintergrund. Suchanfragen und Ergebnisse sind an
Anfragegeneration und Tresor gebunden. Ein Tresorwechsel schließt die Ansicht.
Eine Linkänderung lädt nur die Buchungsliste neu und meldet den Erstattungsansichten,
dass sie sich aktualisieren; Kategorien, Diagramme, Cockpit und Planung bleiben.
Datenschutzmasken schützen Namen, Beträge und Kategorien getrennt, auch in der
geöffneten Teileauswahl. Banktexte werden als einfacher Text angezeigt.
Aufheben und tokenbasiertes Rückgängig ändern keine Benutzersplits.

Mit der Linux-Oberfläche (eigener Pull Request) zeigen im Demo-Tresor `--demo-sheet refund`, `refund-reverse`, `refund-before`
und `refund-linked` fiktive Zuordnungen. `--privacy=all` prüft den Datenschutz.

### Windows

Die fokussierbare Schaltfläche „Erstattung …“ im Inspector öffnet die Zuordnung,
auch für Ausgaben und Splitbuchungen mit Gesamtsumme null. Die Umsatzzeile zeigt
Rückpfeil und zugeordneten Betrag. Die Teileauswahl verwendet UUIDs; Verknüpfungen
bleiben in der vom Kern gelieferten Reihenfolge. Vorschläge und Suchergebnisse
stehen in getrennten Abschnitten. Fokussierbare Schaltflächen erlauben Zuordnen,
Aufheben und tokenbasiertes Rückgängig auch per Tastatur. Escape schließt den Dialog.

Lesen und Schreiben laufen auf Hintergrundthreads. Anfragezähler und
Tresoridentität verwerfen alte Ergebnisse. Während Teilwechseln und Änderungen
sind alte Zeilen nicht bedienbar. Nach Synchronisation, Split- und Kategorieänderungen
und nach einer Linkänderung werden Buchungen, Kategorien, Analysen und Cockpit neu geladen
(der gemeinsame Ladepfad); eine Linkänderung ändert dabei keine Summen.
Beim Aktivieren des Datenschutzes verschwinden alte Dialoginhalte sofort;
neu geladene Daten verwenden den aktuellen Datenschutzstatus. Vorschlagsgründe
bleiben im Datenschutz verborgen. Ein Tresorwechsel behält den Datenschutzstatus.
Lehnt der Kern ein Rückgängig ab, bleibt es angeboten; ein späterer Versuch entscheidet.
Das Formular scrollt; „Fertig“ und „Aufheben rückgängig“ bleiben immer erreichbar.

„Werte ausblenden“ aktiviert den Datenschutz auch im geöffneten Windows-Dialog;
„Werte anzeigen“ beendet ihn wieder.

`GIROCRAB_LANGUAGE=en` wählt englische Texte der Erstattungsansicht (Standard:
Deutsch). Mit der Windows-Oberfläche (eigener Pull Request) erzeugt im Demo-Modus (`GIROCRAB_DEMO_SEED=1`)
`GIROCRAB_REFUND_DEMO=split`, `reverse` oder `linked` reproduzierbare Ansichten.
