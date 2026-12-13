<p align="center">
  <img src="assets/icon/rarounic_logo.png" alt="Rarounic Logo" width="116">
</p>

<h1 align="center">Rarounic</h1>

<p align="center">
  Ein freier, unabhängiger Client für <b>Friendica</b> — für Windows, macOS, Linux, Android und iOS.<br>
  Ohne Werbung, ohne Tracking, unter der <b>AGPL-3.0</b>.
</p>

---

## Über das Projekt

**Friendica** ist eine wunderbare Plattform im Fediverse: unabhängig, vielseitig und voller durchdachter Ideen — von feinen Zugriffsrechten über Kreise, Foren und Fotoalben bis hin zur Verbindung mit Mastodon, Bluesky, Diaspora und RSS-Feeds.

**Rarounic** möchte dieses Erlebnis im Alltag noch ein Stück angenehmer machen. Die App wurde von Grund auf speziell für Friendica gebaut (nicht als angepasster Mastodon-Client) und passt sich jeweils an das Gerät an, auf dem du gerade liest und schreibst — entspannt am großen Bildschirm oder unterwegs auf dem Smartphone.

---

## Am Desktop (Windows, macOS & Linux)

Auf dem Rechner nutzt Rarounic den Platz, den ein großer Bildschirm bietet:

- **Multi-Deck (Mehrspalten-Ansicht):** Zeige mehrere Streams gleichzeitig nebeneinander an — zum Beispiel *Netzwerk*, *Lokale Community*, einzelne *Kreise*, *Foren* oder *#Hashtags*. Jeder Stream lässt sich mit einem Klick als Spalte anheften.
- **Thread direkt neben der Timeline:** Öffne Unterhaltungen in einer eigenen Spalte rechts, ohne deine Timeline zu verlassen.
- **Schreiben mit Split-Vorschau:** Im Beitrags- und Profil-Editor tippst du links BBCode oder Markdown und siehst rechts live die fertige Darstellung.
- **Bilder direkt einfügen:** Füge Screenshots oder Bilder einfach per `Strg+V` (bzw. `Cmd+V`) aus der Zwischenablage oder per Drag & Drop in Beiträge, Kommentare, private Nachrichten, dein Profil oder direkt in ein Fotoalbum ein.
- **Tastaturkürzel für den Alltag:** Schnellstart & Suche (`Strg+K`), neuer Beitrag (`Strg+N`), XMPP-Chat ein-/ausblenden (`Strg+M`), Deck-Modus (`Strg+D`) und Einstellungen (`Strg+,`).
- **Angedockter XMPP-Chat:** Blende deinen Chat direkt neben den Streams ein und aus.
- **Großzügige Eingabemasken:** Dialoge für Events, private Nachrichten, Alt-Texte (mit Zoom-Vorschau neben dem Textfeld) und Kreise nutzen die Fensterbreite sinnvoll aus.
- **Portable Windows-Version:** Eine einzelne `.exe` ohne Installation für den USB-Stick. Alle Daten bleiben im Ordner `RarounicData` daneben und lassen sich mit einem Master-Kennwort schützen, falls der Stick einmal verloren geht.

---

## Unterwegs (Android & iOS)

Auf dem Smartphone ist die Oberfläche bewusst schlank, aufgeräumt und gut mit einer Hand bedienbar:

- **Vollbild-Editoren:** Neue Beiträge und das eigene Profil öffnen als übersichtliche Vollbild-Ansicht, die auch bei geöffneter Bildschirmtastatur genügend Platz zum Schreiben lässt.
- **Bequeme Mehrfachauswahl ohne Platzverlust:** In der Kreis- und Fotoverwaltung markierst du mehrere Einträge einfach durch Antippen (bei Fotos per langem Druck oder über das Auswahl-Symbol). Die Aktionen erscheinen in einer schmalen Leiste am unteren Rand, sodass die Liste darüber frei scrollbar bleibt.
- **Menü nach Wunsch sortieren:** Die Reihenfolge von Menügruppen und Einträgen lässt sich direkt im Seitenmenü über Pfeile (`↑`/`↓`) oder Ziehen anpassen.
- **Unkomplizierte Anmeldung:** Der OAuth2-Login führt Schritt für Schritt durch die Browser-Anmeldung — mit großem Code-Feld und direktem Einfügen-Symbol aus der Zwischenablage.
- **Kompakte Ansichten:** Einzeilige Tabs, gestapelte Kontaktanfragen und ein ausklappbarer XMPP-Chat sorgen dafür, dass auf kleinen Displays nichts gequetscht wirkt.

---

## Was auf allen Geräten hilft

Einige Dinge machen den Alltag mit Friendica überall spürbar ruhiger:

- **Kein Springen beim Lesen:** Wenn sich eine Timeline im Hintergrund aktualisiert, bleibt deine aktuelle Leseposition stehen. Neue Beiträge melden sich oben als dezenter Hinweis (*„↑ N neue Beiträge“*), und du entscheidest selbst, wann du nach oben gehst.
- **Live-Aktualisierung über alle Ansichten:** Ein Like, Dislike, Lesezeichen oder Kommentar im Thread wird sofort auch in der Timeline (und am Desktop in allen offenen Deck-Spalten) sichtbar.
- **Kreise in einem Rutsch pflegen:** Markiere mehrere Kontakte gleichzeitig, um sie einem Kreis hinzuzufügen, zu entfernen, zu kopieren oder in einen anderen Kreis zu verschieben. Ein eigener Filter zeigt dir alle gefolgten Kontakte, die noch in keinem Kreis sind.
- **Foto-Verwaltung mit Überblick:** Lege Alben auch leer an, sieh auf einen Blick, in welchen Beiträgen ein Foto verwendet wird (oder welche Bilder ungenutzt sind), durchsuche Fotos nach Dateiname, Beschreibung und verknüpften Beitragstexten und bearbeite mehrere Fotos gemeinsam.
- **Integrierter XMPP-Chat mit OMEMO:** Führe Einzel- und Gruppenchats (MUC) direkt in der App — inklusive Server-Verlauf (MAM) und Ende-zu-Ende-Verschlüsselung nach OMEMO (kompatibel mit Clients wie *Conversations*).
- **Private Nachrichten verwalten:** Gruppiert nach Konversation oder Kontakt, mit Suche, Bild-Upload und der Möglichkeit, einzelne Nachrichten oder ganze Konversationen zu löschen.
- **Sichtbarkeit immer im Blick:** Im Beitrags-Editor bleibt die Berechtigungsleiste fest am unteren Rand sichtbar. Häufig genutzte Kreis-Kombinationen lassen sich lokal als Vorlage speichern, angefangene Texte als Offline-Entwurf.
- **Offline-Cache, lokale Suche & eigene Filter:** Bereits geladene Beiträge bleiben lokal zwischengespeichert und lassen sich auch ohne Verbindung durchsuchen. Eigene Filterregeln (nach Stichwort, Regex, Autor oder Netzwerk) ergänzen deine Friendica-Einstellungen.
- **Dein eigener Arbeitsbereich:** Dark Mode (und helles Design), wählbare Akzentfarben, Multi-Account-Wechsel sowie ein gemerkter Zustand — beim nächsten Start sind deine Menü-Reihenfolge, dein Design und dein letzter Bereich (am Desktop auch deine Deck-Spalten und der Chat-Zustand) wieder genau so da.

---

## Gebaut für Friendica

Rarounic greift die eigenen Stärken von Friendica direkt auf, statt sie hinter einer vereinfachten Oberfläche zu verstecken:

- Beitragstitel bleiben sauber von Inhaltswarnungen (CW) getrennt.
- Native Timeline-Sortierung (z. B. nach neuesten Kommentaren), Dislikes, Zitate und geplante Beiträge.
- Granulare 4-Wege-Zugriffsrechte (Kreise und Kontakte erlauben oder ausschließen).
- Getrennte Bereiche für Kreise, Gruppen/Foren, Kanäle, Kalender & Events sowie Filter nach Protokoll und Kontenart.
- Direkter Zugriff auf die Friendica-Servereinstellungen aus der App heraus.

Getestet mit **Friendica 2026.08-rc**.

---

## Datenschutz & Sicherheit

- **Nur deine Server:** Rarounic kommuniziert ausschließlich mit deiner Friendica-Instanz (und optional deinem XMPP-Server). Es gibt keine Telemetrie, keine Werbung und keine Drittanbieter-Dienste.
- **Verschlüsselte Zugangsdaten:** Login-Tokens, XMPP-Zugangsdaten und OMEMO-Schlüssel werden auf allen Systemen über den jeweiligen System-Tresor (Windows DPAPI, Android KeyStore, iOS/macOS Keychain, Linux Secret Service) bzw. im Windows-Portable-Modus über dein Master-Kennwort (AES-256-GCM) geschützt.

---

## Erste Schritte

1. Starte Rarounic und gib die Adresse deiner Friendica-Instanz ein (z. B. `friendica.example.org`).
2. Melde dich über **OAuth2** an — das funktioniert auch mit E-Mail-Login und Zwei-Faktor-Authentifizierung.
3. Deine Streams, Kreise, Foren und Fotoalben werden automatisch geladen.

---

## Selber bauen & Mitmachen

Rarounic ist mit [Flutter](https://flutter.dev) geschrieben. Rückmeldungen, Ideen und Pull Requests sind jederzeit herzlich willkommen.

```bash
flutter pub get
flutter analyze
flutter test

# Beispiel: Windows-Desktop starten oder bauen
flutter run -d windows
flutter build windows --release
```

Für die portable Windows-Version liegt das Build-Skript unter `tool/build_portable_windows.ps1`. Multi-Plattform-Builds für Windows, macOS, Linux, Android und iOS laufen über `.github/workflows/build.yml`.

---

## Lizenz

Rarounic ist freie Software unter der **GNU Affero General Public License v3.0 oder neuer** — siehe [LICENSE](LICENSE).
