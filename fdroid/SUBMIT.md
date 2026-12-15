# Rarounic auf F-Droid & IzzyOnDroid veröffentlichen

Alles im Repository ist bereits für **F-Droid** und **IzzyOnDroid** vorbereitet:
- **Fastlane-Metadaten (DE & EN):** `fastlane/metadata/android/de-DE/` und `en-US/` (Titel, Kurz-/Langbeschreibung, 512×512-Icon, Changelog für `versionCode 2`).
- **F-Droid-Build-Rezept:** `fdroid/space.opensocial.rarounic.yml` (100 % FOSS, `AGPL-3.0-or-later`, App-ID `space.opensocial.rarounic`).
- **Optionales Android-Release-Signing in CI:** bereits fertig in `.github/workflows/build.yml`.

---

## 1. Einmalig: 2–4 Android-Screenshots ergänzen (empfohlen)

Lege 2 bis 4 Screenshots (PNG/JPG) aus der Android-App in beide Ordner:
- `fastlane/metadata/android/de-DE/images/phoneScreenshots/` (`1.png`, `2.png`, `3.png`, …)
- `fastlane/metadata/android/en-US/images/phoneScreenshots/` (`1.png`, `2.png`, `3.png`, …)

*(Optional: ein Banner `featureGraphic.png` in 1024×500 unter `images/`.)*

---

## 2. Einmalig: Eigenen Android-Release-Keystore anlegen (für IzzyOnDroid & eigene signierte APKs)

> **Wichtig:** Bewahre die `.jks`-Datei und Passwörter sicher auf (z. B. im Passwortmanager) und committe sie **niemals** ins Git-Repo!

```powershell
keytool -genkey -v -keystore rarounic-release.jks -keyalg RSA -keysize 4096 -validity 10000 -alias rarounic
```

Base64-String für GitHub Secrets erzeugen:
```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("rarounic-release.jks")) | Set-Clipboard
```

Dann in GitHub unter **Settings → Secrets and variables → Actions** diese 4 Secrets anlegen:
- `ANDROID_KEYSTORE_BASE64` (der kopierte Base64-String)
- `ANDROID_KEYSTORE_PASSWORD` (Keystore-Passwort)
- `ANDROID_KEY_ALIAS` (`rarounic`)
- `ANDROID_KEY_PASSWORD` (Key-Passwort)

Ab dem nächsten Tag-Release signiert GitHub Actions `Rarounic-Android.apk` und `Rarounic-Android-PlayStore.aab` automatisch mit deinem eigenen Release-Key.

---

## 3. Release-Tag (aktuell `v0.9.1`)

Das Rezept `fdroid/space.opensocial.rarounic.yml` zeigt direkt auf das SemVer-Tag **`v0.9.1`** (passend zu `version: 0.9.1+2` in `pubspec.yaml`).

Bei jedem späteren Update erhöhst du in `pubspec.yaml` einfach `versionName` + `versionCode` (z. B. `0.9.2+3` oder `1.0.0+3`), legst `changelogs/3.txt` an und pushst das passende Tag (z. B. `v0.9.2` oder `v1.0.0`).

---

## 4. Einreichen

### Option A — Schnellstart: IzzyOnDroid (meist in 1–3 Tagen live)
1. Voraussetzung: Schritt 2 (eigener Release-Keystore in GitHub Secrets) + mindestens ein GitHub-Release mit signierten Split-APKs (`Rarounic-Android-arm64-v8a.apk` ~15 MB, unter dem 30-MB-Limit).
2. Neues Issue unter https://codeberg.org/IzzyOnDroid/repodata/issues mit dem Template **App Inclusion Request** anlegen und auf `https://github.com/Raroun/rarounic` verweisen.

### Option B — Offizielles F-Droid-Repository (2–6 Wochen Review)
1. Repository https://gitlab.com/fdroid/fdroiddata auf GitLab forken.
2. Unsere fertige Datei `fdroid/space.opensocial.rarounic.yml` als `metadata/space.opensocial.rarounic.yml` in deinen Fork kopieren (und ggf. `versionName`, `versionCode`, `commit` auf deinen aktuellen Tag anpassen).
3. Merge Request auf `fdroid/fdroiddata` öffnen — die CI dort prüft den Build automatisch.
