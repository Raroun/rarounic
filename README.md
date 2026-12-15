<p align="center">
  <img src="assets/icon/rarounic_logo.png" alt="Rarounic Logo" width="116">
</p>

<h1 align="center">Rarounic</h1>

<p align="center">
  Ein freier, unabhängiger Client für <b>Friendica</b> — für Windows, macOS, Linux, Android und iOS.<br>
  Ohne Werbung, ohne Tracking, unter der <b>AGPL-3.0</b>.<br>
  <a href="#deutsch"><b>Deutsch</b></a> · <a href="#english"><b>English</b></a>
</p>

---

<a id="deutsch"></a>

## Über das Projekt

**Friendica** ist eine wunderbare Plattform im Fediverse: unabhängig, vielseitig und voller durchdachter Ideen — von feinen Zugriffsrechten über Kreise, Foren und Fotoalben bis hin zur Verbindung mit Mastodon, Bluesky, Diaspora und RSS-Feeds.

**Rarounic** möchte dieses Erlebnis im Alltag noch ein Stück angenehmer machen. Die App wurde von Grund auf speziell für Friendica gebaut (nicht als angepasster Mastodon-Client) und passt sich jeweils an das Gerät an, auf dem du gerade liest und schreibst — entspannt am großen Bildschirm oder unterwegs auf dem Smartphone.

> [!NOTE]
> **Beta-Status:** Rarounic befindet sich derzeit in der **Beta-Phase**. Empfohlen und aktiv getestet sind **Windows** (insbesondere die **Portable-Version**), **Linux**, **macOS** und **Android**. Der Build für **iOS** ist noch nicht vollständig auf echten Geräten getestet.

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
- **Deutsch & Englisch:** Die App erkennt beim Start automatisch die Sprache deines Betriebssystems (Deutsch oder Englisch) und lässt sich in den Einstellungen jederzeit direkt umschalten.

---

## Gebaut für Friendica

Rarounic greift die eigenen Stärken von Friendica direkt auf, statt sie hinter einer vereinfachten Oberfläche zu verstecken:

- Beitragstitel bleiben sauber von Inhaltswarnungen (CW) getrennt.
- Native Timeline-Sortierung (z. B. nach neuesten Kommentaren), Dislikes, Zitate und geplante Beiträge.
- Granulare 4-Wege-Zugriffsrechte (Kreise und Kontakte erlauben oder ausschließen).
- Getrennte Bereiche für Kreise, Gruppen/Foren, Kanäle, Kalender & Events sowie Filter nach Protokoll und Kontenart.
- Direkter Zugriff auf die Friendica-Servereinstellungen aus der App heraus.

Getestet mit **Friendica 2026.08-rc**. **Mastodon-Konten** werden als Zweitkonto ebenfalls unterstützt — Rarounic erkennt den Servertyp automatisch und blendet Friendica-spezifische Module (Fotoalben, Kalender, 4-Wege-ACL, Dislikes) bei Mastodon-Konten sauber aus.

---

## Datenschutz & Sicherheit

- **Nur deine Server:** Rarounic kommuniziert ausschließlich mit deiner Friendica-Instanz (und optional deinem XMPP-Server). Es gibt keine Telemetrie, keine Werbung und keine Drittanbieter-Dienste.
- **Verschlüsselte Zugangsdaten:** Login-Tokens, XMPP-Zugangsdaten und OMEMO-Schlüssel werden auf allen Systemen über den jeweiligen System-Tresor (Windows DPAPI, Android KeyStore, iOS/macOS Keychain, Linux Secret Service) bzw. im Windows-Portable-Modus über dein Master-Kennwort (AES-256-GCM) geschützt.

---

## Erste Schritte

1. Lade die passende Datei unter [Releases](https://github.com/Raroun/rarounic/releases) herunter.
   > **Android-Hinweis:** Unklar, welche APK du brauchst? Nimm einfach **`Rarounic-Android.apk`** (Universal-Paket, läuft auf jedem Android-Gerät) — oder **`Rarounic-Android-arm64-v8a.apk`** (kleinerer Download für fast alle modernen Smartphones und Tablets).
2. Starte Rarounic und gib die Adresse deiner Friendica-Instanz ein (z. B. `friendica.example.org`).
3. Melde dich über **OAuth2** an — das funktioniert auch mit E-Mail-Login und Zwei-Faktor-Authentifizierung.
4. Deine Streams, Kreise, Foren und Fotoalben werden automatisch geladen.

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

---

<a id="english"></a>

## About the Project

**Friendica** is a wonderful platform in the Fediverse: independent, versatile, and full of thoughtful ideas — from fine-grained access control, circles, forums, and photo albums to connecting with Mastodon, Bluesky, Diaspora, and RSS feeds.

**Rarounic** aims to make that everyday experience even more pleasant. Built from the ground up specifically for Friendica (not as an adapted Mastodon client), it adapts naturally to whatever device you are reading and writing on — relaxed on a large desktop screen or on the go on your phone.

> [!NOTE]
> **Beta Status:** Rarounic is currently in **beta**. Recommended and actively tested platforms are **Windows** (especially the **Portable edition**), **Linux**, **macOS**, and **Android**. The **iOS** build has not yet been fully tested on real devices.

---

## On Desktop (Windows, macOS & Linux)

On your computer, Rarounic makes good use of the space a larger screen provides:

- **Multi-Deck (Multi-Column View):** View several streams side by side at the same time — for example *Network*, *Local Community*, individual *Circles*, *Forums*, or *#Hashtags*. Any stream can be pinned as a column with a single click.
- **Threads right next to your timeline:** Open conversations in a dedicated pane on the right without losing your place in the timeline.
- **Writing with live split preview:** In the post and profile editors, write BBCode or Markdown on the left and see the rendered result live on the right.
- **Quickly insert images:** Paste screenshots or images directly from your clipboard with `Ctrl+V` (or `Cmd+V`), or drag and drop files into posts, comments, direct messages, your profile, or straight into a photo album.
- **Everyday keyboard shortcuts:** Quick launch & search (`Ctrl+K`), new post (`Ctrl+N`), toggle XMPP chat (`Ctrl+M`), Deck mode (`Ctrl+D`), and settings (`Ctrl+,`).
- **Docked XMPP chat:** Show or hide your chat panel right beside your streams.
- **Spacious input dialogs:** Dialogs for events, direct messages, alt text (with a zoom preview next to the text field), and circles make full use of the window width.
- **Portable Windows edition:** A single `.exe` requiring no installation, ideal for a USB drive. All data stays in a `RarounicData` folder next to it and can be protected with a master password in case the drive is ever lost.

---

## On Mobile (Android & iOS)

On smartphones, the interface is intentionally lean, tidy, and comfortable to use with one hand:

- **Full-screen editors:** New posts and your own profile open in clean full-screen views that leave plenty of room for writing even when the on-screen keyboard is open.
- **Comfortable multi-selection without losing screen space:** In Circles and Photos, select multiple items with a tap (long-press or the selection button in Photos). Actions appear in a slim bar at the bottom so the list above stays easy to scroll.
- **Reorder the menu your way:** Adjust the order of menu groups and items right inside the sidebar using arrows (`↑`/`↓`) or dragging.
- **Compact layouts:** Single-row tabs, stacked follow requests, and a slide-up XMPP chat keep everything uncluttered on smaller displays.

---

## Helpful Across All Devices

A few thoughtful details make daily life on Friendica noticeably calmer everywhere:

- **No jumping while reading:** When a timeline refreshes in the background, your current reading position stays put. New posts appear as a subtle pill at the top (*"↑ N new posts"*), and you decide when to jump up.
- **Live sync across views:** Likes, dislikes, bookmarks, or comments made inside a thread immediately reflect in your timeline (and across all open Deck columns on desktop).
- **Manage circles in one go:** Select multiple contacts at once to add, remove, copy, or move them between circles. A dedicated filter shows all followed contacts who aren't in any circle yet.
- **Photo management with clarity:** Create empty albums too, see at a glance which posts use a photo (or which images are unused), search photos by filename, description, and linked post text, and edit or move multiple photos together.
- **Built-in XMPP chat with OMEMO:** Have one-on-one and group chats (MUC) right inside the app — including server-side history (MAM) and OMEMO end-to-end encryption (compatible with clients like *Conversations*).
- **Manage direct messages:** Grouped by conversation or contact, with search, image uploads, and the ability to delete single messages or entire conversations.
- **Visibility always in view:** In the post composer, the permissions bar stays pinned at the bottom. Frequently used circle combinations can be saved locally as presets, and unfinished posts as offline drafts.
- **Offline cache, local search & custom filters:** Previously loaded posts remain cached locally and can be searched offline. Custom filter rules (by keyword, regex, author, or network) complement your Friendica settings.
- **Your own workspace:** Dark mode (and light mode), selectable accent colors, multi-account switching, and remembered state — next time you open the app, your menu order, theme, and last view (plus Deck columns and chat state on desktop) are right where you left them.
- **English & German:** Rarounic automatically detects your operating system language on startup (German or English) and lets you switch languages anytime in Settings.

---

## Built for Friendica

Rarounic embraces Friendica's native strengths instead of hiding them behind a simplified interface:

- Post titles stay cleanly separated from content warnings (CW).
- Native timeline sorting (e.g. by latest comments), dislikes, quote posts, and scheduled posts.
- Granular 4-way access control (allow or deny circles and individual contacts).
- Dedicated sections for circles, groups/forums, channels, calendar & events, plus filters by protocol and account type.
- Direct access to your Friendica server settings right from inside the app.

Tested with **Friendica 2026.08-rc**. **Mastodon accounts** are also supported as secondary accounts — Rarounic detects the server type automatically and cleanly hides Friendica-specific modules (photo albums, calendar, 4-way ACL, dislikes) on Mastodon accounts.

---

## Privacy & Security

- **Only your servers:** Rarounic talks exclusively to your Friendica instance (and optionally your XMPP server). There is no telemetry, no ads, and no third-party services.
- **Encrypted credentials:** Login tokens, XMPP credentials, and OMEMO keys are protected via each platform's secure credential store (Windows DPAPI, Android KeyStore, iOS/macOS Keychain, Linux Secret Service) or via your master password (AES-256-GCM) in Windows Portable mode.

---

## Getting Started

1. Download the build for your platform from [Releases](https://github.com/Raroun/rarounic/releases).
   > **Android note:** Not sure which APK to pick? Just use **`Rarounic-Android.apk`** (universal package, works on every Android device) — or **`Rarounic-Android-arm64-v8a.apk`** (smaller download for almost all modern phones and tablets).
2. Launch Rarounic and enter your Friendica instance address (e.g. `friendica.example.org`).
3. Sign in via **OAuth2** — this also works with email login and two-factor authentication.
4. Your streams, circles, forums, and photo albums are loaded automatically.

---

## Building & Contributing

Rarounic is written with [Flutter](https://flutter.dev). Feedback, ideas, and pull requests are always warmly welcome.

```bash
flutter pub get
flutter analyze
flutter test

# Example: run or build for Windows desktop
flutter run -d windows
flutter build windows --release
```

The build script for the portable Windows edition is located at `tool/build_portable_windows.ps1`. Multi-platform builds for Windows, macOS, Linux, Android, and iOS run via `.github/workflows/build.yml`.

---

## License

Rarounic is free software licensed under the **GNU Affero General Public License v3.0 or later** — see [LICENSE](LICENSE).
