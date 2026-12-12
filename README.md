# Rarounic

Nativer, plattformübergreifender **Friendica**-Client für **Windows, macOS, Linux, iOS und Android** (Flutter / Dart, Lizenz: **AGPL-3.0-or-later**).

Im Gegensatz zu Mastodon-Clients nutzt Rarounic die nativen Friendica-API-Erweiterungen und Endpunkte direkt aus dem Friendica-Quellcode:

- **Native Friendica-Timeline-Sortierung (`friendica_order`)**: Standardmäßig `commented` (Threads mit neuen Kommentaren oben), umschaltbar auf `created`, `received`, `changed`, `edited` oder `id`, inkl. korrektem ISO-8601-Timestamp-`Link`-Header-Paging.
- **Titel ≠ Content Warning**: Nutzt `status.friendica.title` getrennt von `spoiler_text`, sodass normale Friendica-Beitragstitel nicht fälschlicherweise hinter einer Inhaltswarnung versteckt werden.
- **Vollständiges BBCode-HTML-Rendering**: Rendert `status.friendica.content` (`BBCode::EXTERNAL`) nativ als Flutter-Widgets inkl. einklappbarer Inline-`[spoiler]`, Tabellen, Codeblöcke, Zitate und Medien.
- **Getrennte Navigation für Kreise, Kanäle & Foren/Gruppen** (`/api/v1/lists` + `/api/friendica/circle_show`).
- **4-Wege-ACL-Composer mit Privacy-Presets**: Automatisches Hybrid-Routing zwischen `/api/v1/statuses` (Titel, CW, Quote-Posts, Zeitplanung) und `/api/statuses/update` (Allow/Deny für mehrere Kreise & Kontakte).
- **Native Friendica-Module**: Dislikes, Live-Föderations-Fortschritt (`delivery_data`), Thread-Baum (`context` inkl. `show_all`), Private Nachrichten mit Betreff & Suche, Kalender & Events, Fotoalben, Follow-Requests inkl. *Ignorieren*.
- **Vorteile gegenüber Friendica Web**: Offline-First SQLite-Cache, blitzschnelle lokale FTS5-Volltextsuche, persistente Offline-Entwürfe, lokale Client-Filterregeln (Keyword/Regex/Netzwerk), Multi-Account-Umschalter und adaptives Desktop-Split-Pane-Layout (Windows/Linux) + Mobile-UX (iOS/Android).

## Starten & Bauen

```bash
# Abhängigkeiten laden
flutter pub get

# Tests & Analyse
flutter analyze
flutter test

# Windows Desktop (erfordert aktivierten Windows-Entwicklermodus für Flutter-Plugins)
flutter run -d windows
flutter build windows --release

# Linux Desktop
flutter build linux --release

# Android / iOS
flutter build apk --release
flutter build ios --release --no-codesign
```

## Lizenz

GNU Affero General Public License v3.0 oder neuer — siehe [LICENSE](LICENSE).
