# Datenschutzerklärung / Privacy Policy — Rarounic

*Stand / Last updated: 2026-12-17*  
*App-ID / Package Name:* `space.opensocial.rarounic`  
*Quellcode / Source Code:* [github.com/Raroun/rarounic](https://github.com/Raroun/rarounic)

[Deutsch](#deutsch) · [English](#english)

---

<a id="deutsch"></a>

## Deutsch

### 1. Grundsatz: Keine Datenerhebung durch den Entwickler

**Rarounic** ist eine freie Open-Source-Client-App (Lizenz: AGPL-3.0-or-later) für das dezentrale Fediverse (insbesondere **Friendica** sowie optional **Mastodon** und **XMPP**).

Der Entwickler von Rarounic betreibt **keine zentralen Server**, erhebt **keine personenbezogenen Daten** und integriert **keine Werbung, keine Analyse-/Tracking-SDKs, keine Telemetrie und keine Crash-Reporting-Dienste von Drittanbietern**.

### 2. Verbindung zu von dir gewählten Servern

Rarounic stellt ausschließlich direkte Verbindungen zu den Servern her, die du selbst in der App konfigurierst:

- **Deine Friendica- (oder Mastodon-)Instanz:** Beim Anmelden (z. B. über OAuth2) und bei der Nutzung werden die von dir erstellten Inhalte und Abfragen (Beiträge, Kommentare, Direktnachrichten, Fotos/Alben, Kalender-Events, Kontakte/Kreise, Einstellungen) direkt zwischen deinem Gerät und deiner gewählten Instanz übertragen.
- **Dein XMPP-Server (optional):** Wenn du den integrierten XMPP-Chat aktivierst, verbindet sich die App direkt mit dem von dir angegebenen XMPP-Server (inkl. optionaler OMEMO-Ende-zu-Ende-Verschlüsselung, Server-Verlauf via MAM und Datei-Upload via XEP-0363).

Für die Verarbeitung deiner Daten auf diesen Servern gilt ausschließlich die Datenschutzerklärung des jeweiligen Instanz- bzw. Server-Betreibers.

### 3. Lokale Speicherung & Sicherheit auf deinem Gerät

Um Offline-Nutzung, Suche und schnellen Start zu ermöglichen, speichert Rarounic bestimmte Daten ausschließlich **lokal auf deinem Gerät**:

- **Lokale SQLite-Datenbank:** Zwischengespeicherte Timelines, Beitrags- und Konversations-Entwürfe, lokale Filterregeln, App-Einstellungen sowie (bei aktiviertem XMPP) Chat-Verläufe.
- **Geschützte Zugangsdaten & Schlüssel:** Login-Tokens, XMPP-Zugangsdaten und OMEMO-Schlüssel werden im sicheren System-Tresor deines Betriebssystems gespeichert (Android KeyStore, iOS/macOS Keychain, Windows DPAPI, Linux Secret Service) bzw. im Windows-Portable-Modus auf Wunsch mit deinem Master-Kennwort (AES-256-GCM) verschlüsselt.

### 4. Fotos & EXIF-/GPS-Schutz

Wenn du Fotos zum Hochladen auswählst, entfernt Rarounic standardmäßig verlustfrei alle **GPS-Standortdaten** (oder auf Wunsch sämtliche EXIF-Metadaten) bereits lokal auf deinem Gerät, bevor das Bild an deinen Server übertragen wird. Die App greift nur dann auf Dateien oder Fotos zu, wenn du diese aktiv über den System-Auswahldialog auswählst.

### 5. Berechtigungen

- **Internet / Netzwerkzugriff:** Ausschließlich für die direkte Kommunikation mit deiner gewählten Friendica-/Mastodon-Instanz sowie optional deinem XMPP-Server.
- **Dateien / Medien:** Zugriff erfolgt bedarfsbezogen über den System-Dateiwähler, wenn du Bilder/Dateien hochlädst oder exportierst (z. B. `.ics`-Kalenderdateien oder Fotos).

### 6. Datenlöschung

- **Lokale Daten:** Du kannst ein Konto jederzeit in Rarounic abmelden/entfernen (wodurch zugehörige lokale Tokens und zwischengespeicherte Daten gelöscht werden) oder die App deinstallieren, um sämtliche lokal gespeicherten Daten vollständig von deinem Gerät zu entfernen.
- **Serverseitige Daten:** Da der Entwickler keinen Zugriff auf deine Server hat, erfolgt die Löschung deines Kontos oder deiner Beiträge direkt über deine Friendica-, Mastodon- bzw. XMPP-Instanz.

### 7. Jugendschutz / Kinder

Rarounic richtet sich nicht an Kinder unter 13 Jahren (bzw. unter dem jeweils geltenden gesetzlichen Mindestalter für digitale Dienste).

### 8. Kontakt

Bei Fragen zum Datenschutz oder zur App erreichst du das Projekt über den öffentlichen Issue-Tracker auf GitHub:  
https://github.com/Raroun/rarounic/issues

---

<a id="english"></a>

## English

### 1. Core Principle: No Data Collection by the Developer

**Rarounic** is a free, open-source client application (licensed under AGPL-3.0-or-later) for the decentralized Fediverse (primarily **Friendica**, with optional support for **Mastodon** and **XMPP**).

The developer of Rarounic operates **no central backend servers**, collects **no personal data**, and includes **no advertising, no analytics or tracking SDKs, no telemetry, and no third-party crash reporting services**.

### 2. Connections to User-Chosen Servers

Rarounic communicates exclusively and directly with the servers that you explicitly configure in the app:

- **Your Friendica (or Mastodon) instance:** When signing in (e.g., via OAuth2) and using the app, your requests and user-generated content (posts, replies, direct messages, photos/albums, calendar events, contacts/circles, settings) are transmitted directly between your device and the instance you chose.
- **Your XMPP server (optional):** If you enable the built-in XMPP chat, the app connects directly to the XMPP server you specify (including optional OMEMO end-to-end encryption, MAM message history, and XEP-0363 file uploads).

Data processed by those servers is governed solely by the privacy policy of the respective server operator.

### 3. Local On-Device Storage & Security

To provide offline caching, fast startup, and drafts, Rarounic stores certain data strictly **locally on your device**:

- **Local SQLite database:** Cached timelines, post and per-conversation drafts, local filter rules, app preferences, and (when XMPP is enabled) local chat history.
- **Protected credentials & keys:** Login tokens, XMPP credentials, and OMEMO encryption keys are protected using your operating system's secure credential store (Android KeyStore, iOS/macOS Keychain, Windows DPAPI, Linux Secret Service), or encrypted with AES-256-GCM using your optional master password in Windows Portable mode.

### 4. Photos & EXIF/GPS Stripping

By default, Rarounic losslessly strips **GPS location coordinates** (or optionally all EXIF metadata) locally on your device before uploading any photo to your server. The app only accesses files or images that you explicitly select via the operating system's file/photo picker.

### 5. Permissions

- **Internet / Network access:** Used solely to communicate directly with your chosen Friendica/Mastodon instance and optional XMPP server.
- **Files / Media:** Accessed on demand via the system picker only when you explicitly choose to upload images/files or save exported files (such as `.ics` calendar exports or downloaded photos).

### 6. Data Deletion

- **Local data:** You can sign out / remove an account inside Rarounic at any time (deleting locally stored tokens and cached data for that account) or uninstall the app to permanently remove all local app data from your device.
- **Server-side data:** Because the developer does not operate or have access to your servers, deleting your account or server-side content is handled directly through your Friendica, Mastodon, or XMPP server.

### 7. Children's Privacy

Rarounic is not directed at children under the age of 13 (or the applicable age of digital consent in your jurisdiction).

### 8. Contact

If you have questions about privacy or the app, please reach out via the project's public issue tracker on GitHub:  
https://github.com/Raroun/rarounic/issues
