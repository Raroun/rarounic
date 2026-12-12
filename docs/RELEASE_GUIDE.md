# Rarounic — Release-Leitfaden (Google Play, Apple App Store & macOS)

## 1. Versionierung vor jedem Release
In `pubspec.yaml` die Version hochzählen (`MAJOR.MINOR.PATCH+BUILD_NUMBER`):
```yaml
version: 1.0.0+1  # Beim nächsten Release z. B. 1.0.1+2
```
Sowohl Google Play (`versionCode`) als auch Apple App Store Connect (`CFBundleVersion`) verlangen bei jedem Upload eine höhere Build-Nummer nach dem `+`.

---

## 2. Google Play Store (Android `.aab`)

### A. Upload-Keystore einmalig erstellen (lokal, niemals committen!)
```bash
keytool -genkey -v -keystore upload-keystore.jks \
  -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```
> **Wichtig:** `upload-keystore.jks` sicher (z. B. im Passwortmanager) aufbewahren!

### B. Für lokale Builds (`android/key.properties` – wird von `.gitignore` ignoriert)
```properties
storePassword=<dein-keystore-passwort>
keyPassword=<dein-key-passwort>
keyAlias=upload
storeFile=upload-keystore.jks
```
Danach bauen:
```bash
flutter build appbundle --release
# Ausgabe: build/app/outputs/bundle/release/app-release.aab
```

### C. Automatisch über GitHub Actions (empfohlen)
In deinem GitHub-Repo unter **Settings → Secrets and variables → Actions** folgende 4 Secrets anlegen:
- `ANDROID_KEYSTORE_BASE64` (Inhalt von `upload-keystore.jks` Base64-kodiert)
- `ANDROID_KEYSTORE_PASSWORD`
- `ANDROID_KEY_ALIAS` (z. B. `upload`)
- `ANDROID_KEY_PASSWORD`

Danach baut [build.yml](../.github/workflows/build.yml) automatisch ein signiertes **`rarounic-android-playstore-aab`** (`.aab`) und **`rarounic-android-apk`** (`.apk`)!

### D. Play Console Checkliste
- Einmaliges Entwicklerkonto (25 $) + Identitätsprüfung.
- Bei neuem *privatem* Konto: Geschlossener Test mit mind. **12 Testern über 14 Tage** vor dem öffentlichen Release.
- Datenschutzerklärung-URL angeben (Rarounic trackt nichts und sendet Daten ausschließlich an die vom Nutzer gewählte Friendica-/XMPP-Instanz).
- In der Inhaltsbewertung angeben, dass nutzergenerierte Inhalte (Fediverse) angezeigt werden und Nutzer Konten blockieren/stummschalten können.
- AGPL-3.0: Link zum öffentlichen Quellcode bereitstellen, sobald die App an Dritte verteilt wird.

---

## 3. Apple iOS App Store & TestFlight

### Voraussetzungen
- **Apple Developer Program** (99 $/Jahr) + ein Mac (oder Cloud-Mac / Codemagic / GitHub macOS Runner mit Zertifikat-Secrets).
- Bundle-ID ist bereits konfiguriert: `space.opensocial.rarounic`.
- Pflichtangaben (`NSPhotoLibraryUsageDescription`, `NSPhotoLibraryAddUsageDescription`, `NSCameraUsageDescription`, `ITSAppUsesNonExemptEncryption = false`, OAuth-URL-Schema `rarounic://`) sind in `ios/Runner/Info.plist` bereits hinterlegt.

### Upload (auf einem Mac mit Xcode)
```bash
flutter build ipa --release
```
Alternativ `ios/Runner.xcworkspace` in Xcode öffnen → Signing-Team wählen → **Product → Archive → Distribute App → App Store Connect (TestFlight / App Store)**.

---

## 4. macOS (Apple Silicon & Intel)

- Das macOS-Target (`macos/`), alle App-Icons (`AppIcon.appiconset`), Sandbox-Entitlements (`network.client`, `network.server`, `files.user-selected.read-write`), `WKWebView` für die Friendica-Server-Einstellungen und `Cmd`-Tastenkürzel (`Cmd+N`, `Cmd+K`, `Cmd+M`, `Cmd+D`, `Cmd+,`) sind vollständig eingerichtet.
- **Automatischer Build:** GitHub Actions baut unter `build_macos` automatisch `Rarounic-macOS.zip` (`Rarounic.app`).
- **Verteilung außerhalb des Mac App Store:** Mit einer Apple *Developer ID Application* signieren und über `xcrun notarytool` notarisieren, damit macOS Gatekeeper die App ohne Warnung öffnet.
- **Mac App Store:** `macos/Runner.xcworkspace` in Xcode öffnen → Signing-Team wählen → **Product → Archive → Distribute App**.
