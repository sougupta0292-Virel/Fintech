# Publish Virel on Google Play — Internal Testing track

A step-by-step recipe. Follow these in order. Estimated hands-on time: **60–90 minutes** for the first release. Every subsequent release is ~5 minutes (bump version → tag → GitHub Action builds AAB → upload).

---

## 0. Pre-flight blockers to decide first

- **SMS permissions**: your `AndroidManifest.xml` has `READ_SMS` + `RECEIVE_SMS`. Google restricts these — for a Play release you'll have to file a **Permissions Declaration** in Play Console and may get rejected. **Recommendation**: remove them for v1 (delete the two `<uses-permission>` lines + strip any code paths that use `flutter_sms_inbox`, or wrap them in a runtime check that's disabled). Add them back after v1 is live if you truly need SMS.
- **Gmail restricted scope**: `gmail.readonly` is a Google **restricted scope**. Internal testing (≤ 100 testers you whitelist) is fine without verification. For a public / production release, Google requires a **CASA security assessment** (several weeks + fee). Plan accordingly.

---

## 1. Create an upload keystore (one-time)

On any machine with the JDK installed (JDK 17 works):

```bash
keytool -genkey -v -keystore upload-keystore.jks \
        -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

Answer the prompts. Choose strong passwords and **save them** in your password manager — losing this keystore locks you out of updating the app on Play forever (unless you enrol in Play App Signing, see §2).

Move the file to `android/app/upload-keystore.jks` in the repo.

**⚠ Do NOT commit the keystore file to git.** Add these to `.gitignore`:

```
android/app/upload-keystore.jks
android/key.properties
```

---

## 2. Wire the keystore into gradle

Copy these two files from this bundle into your repo:

- `android/app/build.gradle.kts`  →  replace your existing file (`/app/fintech_fix/play_release/android/app/build.gradle.kts`)
- `android/key.properties.template`  →  copy to `android/key.properties` and fill in the passwords/alias

The new `build.gradle.kts`:
- Reads signing config from `android/key.properties` if it exists
- Falls back to the debug keystore if `key.properties` is missing (so `flutter run` still works)
- Enables `minifyEnabled` + `shrinkResources` for smaller release AAB

**Enrol in Play App Signing** during your first upload — Play will keep the real app-signing key on their servers; you only ever manage the upload key. This means losing your upload key is recoverable via Play support.

---

## 3. Add release SHA-1 to Google Cloud Console

Get the SHA-1 of your upload keystore:

```bash
keytool -list -v -keystore upload-keystore.jks -alias upload
```

Copy the `SHA1:` line.

Then go to **Google Cloud Console → APIs & Services → Credentials → OAuth 2.0 Client IDs**:
- If you have an existing **Android** type client for `com.virel.app`, click it and add this SHA-1 as an additional fingerprint.
- If not, create a new **Android** OAuth client with package `com.virel.app` and this SHA-1.

**Also**, once you enrol in Play App Signing, Play generates a **separate app-signing SHA-1** (Play Console → Setup → App signing → App signing key certificate). **Add THAT SHA-1 too**, or Gmail sign-in will silently fail for users who install from the Play Store even though it works when you sideload the AAB.

---

## 4. Update pubspec version for each release

Bump `version: 1.2.1+4` in `pubspec.yaml`. The number after `+` is the `versionCode` — Play requires this to strictly increase on every upload. `1.2.1+5`, `1.3.0+6`, etc.

---

## 5. Build the AAB — pick one path

### Path A (fastest, if you have Flutter installed locally)

```bash
flutter clean
flutter pub get
flutter build appbundle --release
# output: build/app/outputs/bundle/release/app-release.aab
```

### Path B (GitHub Actions — no local Flutter needed)

1. Copy `/app/fintech_fix/play_release/.github/workflows/android-release.yml` into your repo at `.github/workflows/android-release.yml`.
2. Base64-encode your keystore file:
   ```bash
   base64 -w0 upload-keystore.jks > upload-keystore.b64
   ```
3. In GitHub → your repo → **Settings → Secrets and variables → Actions → New repository secret**, add:
   - `UPLOAD_KEYSTORE_BASE64` — contents of `upload-keystore.b64`
   - `KEYSTORE_PASSWORD` — your keystore password
   - `KEY_ALIAS` — `upload`
   - `KEY_PASSWORD` — your key password
4. Go to **Actions** → **Build Android AAB (Release)** → **Run workflow**. In ~10 minutes it produces a downloadable `virel-release-aab` artifact.

---

## 6. Play Console — create the app + Internal Testing release

1. **Play Console → Create app**
   - App name: Virel
   - Default language: English (India) or English (United States)
   - App or game: **App**
   - Free or paid: **Free**
   - Declarations: check the required boxes
2. **Dashboard → set up your app** — Play forces you through a checklist. The mandatory items are:
   - **App access**: since login is required, choose "All or some functionality is restricted" and provide **test Gmail credentials** or a walkthrough video for Google reviewers.
   - **Ads**: No (assuming).
   - **Content rating**: fill in the IARC questionnaire. Fintech typically comes out "Everyone".
   - **Target audience and content**: pick your audience (13+ recommended).
   - **News app**: No.
   - **COVID-19 tracing**: No.
   - **Data safety** ← **critical because of Gmail scope**. Declare:
     - Data collected: **Email address, User content (emails/attachments read from Gmail), Financial info (parsed statements)**.
     - Purpose: "App functionality" (parsing bill statements).
     - Encrypted in transit: **Yes**.
     - Users can request deletion: **Yes** (link to a delete flow or an email address).
     - Not sold to third parties.
   - **Government app**: No.
   - **Financial features**: this app manages financial info — flag it as such, but Play doesn't require additional verification for read-only bill parsing.
   - **Privacy policy URL** ← **mandatory** for Gmail scope apps. Host a page at e.g. `https://virel.app/privacy` (or a GitHub Pages URL) that covers what data you read, why, how it's stored, retention, deletion.
3. **Store listing** (required to publish, but the Internal Testing track can go live with minimal listing):
   - Short description (80 chars): "Track credit card bills and rewards from Gmail — all in one place."
   - Full description (up to 4000 chars).
   - App icon (512×512), feature graphic (1024×500), phone screenshots (min 2, max 8).
4. **Release → Testing → Internal testing → Create new release**
   - App integrity: click **Continue** on Play App Signing (this enrolls you and generates the app-signing key).
   - Upload the `app-release.aab`.
   - Release name: auto-filled from versionCode.
   - Release notes: e.g. "Initial internal release. Improved Gmail scan reliability for multi-card banks."
   - **Review → Start rollout to Internal testing**.
5. **Internal testing → Testers → Create email list**
   - Add up to 100 Google account emails (yours + friends/family).
   - Copy the **opt-in URL** Play gives you and share it with your testers.
6. **Google Cloud Console → OAuth consent screen → Test users** — add the exact same Google emails as testers. Without this, they'll get an "access blocked" error on the OAuth screen even though the Play Store install works.

---

## 7. Testers install & test

1. Tester opens the opt-in URL on their Android device → **Become a tester** → tap **Download it on Google Play**.
2. Play Store shows Virel → **Install**.
3. First launch → **Sign in with Google** → grants Gmail readonly + your other scopes.
4. Trigger a fresh sync in the app.
5. Verify:
   - **Every card** from a multi-card bank (HDFC, Axis) shows up separately.
   - **Latest** statement's reward points, due date, total due are all populated.
   - No card is silently dropped.

---

## 8. Ship subsequent updates

For every future release:

1. Bump `version: 1.2.2+5` (or higher) in `pubspec.yaml`.
2. `git tag v1.2.2 && git push origin v1.2.2` — the GitHub Action auto-builds the AAB.
3. Download the AAB artifact → **Play Console → Internal testing → Create new release → Upload → Rollout**.

Or install `fastlane` locally / set up the `r0adkll/upload-google-play` action for fully automated Play uploads. I can generate that workflow too — just ask.

---

## Files in this bundle

| Path | Purpose |
|------|---------|
| `android/app/build.gradle.kts` | Drop-in replacement — adds release signing config, minify, shrink |
| `android/key.properties.template` | Template for your gitignored `key.properties` |
| `.github/workflows/android-release.yml` | GitHub Action to build a signed AAB via CI |
| `README_PLAY_PUBLISH.md` | This document |

---

## What I can't do from this environment

- **Build the AAB here** — no Flutter SDK; that's why the GitHub Action exists.
- **Test the Gmail sync** — requires your Google credentials on a real device. You do this in step 7.
- **Create the keystore for you** — passwords must be chosen by you and not seen by anyone else.
- **Complete the Play Console listing** — you have to fill screens/icons/privacy-policy URL.

---

## Common first-upload rejections (avoid these)

- **Missing privacy policy URL** — put one up before you click Rollout.
- **`READ_SMS` in manifest without permissions declaration** — either declare and justify, or remove.
- **`versionCode` not increasing** — always bump on every AAB you upload.
- **Debug-signed AAB** — you'll get "You uploaded an APK signed with the debug keystore". The new `build.gradle.kts` fixes this.
- **App-signing key SHA-1 not added to Google OAuth client** — Sign-in with Google will look like it works during dev but fail from Play Store installs.
