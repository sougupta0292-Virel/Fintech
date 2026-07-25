# SMS strip — apply these to unblock Play Store release

All edits are in `/app/fintech_fix/repo_edits/`. Combined patch: `/app/fintech_fix/repo_edits/sms_strip.patch`

## Files to overwrite in your repo

| Copy this file… | …over your… |
|---|---|
| `repo_edits/lib/services/sms_service.dart` | `lib/services/sms_service.dart` |
| `repo_edits/pubspec.yaml` | `pubspec.yaml` |
| `repo_edits/android/app/src/main/AndroidManifest.xml` | `android/app/src/main/AndroidManifest.xml` |
| `repo_edits/android/app/src/main/kotlin/com/virel/app/MainActivity.kt` | `android/app/src/main/kotlin/com/virel/app/MainActivity.kt` |

## Files to DELETE from your repo

```bash
rm android/app/src/main/kotlin/com/virel/app/SmsReceiver.kt
rm android/app/src/main/kotlin/com/virel/app/SmsBufferHelper.kt
```

Both are dead code once `MainActivity` no longer registers the SMS_CHANNEL and the manifest no longer declares the SmsReceiver.

## Summary of changes

1. **`sms_service.dart`** — removed `import 'package:flutter_sms_inbox/flutter_sms_inbox.dart';` and the unused `permission_handler` import. All classes (`ParsedSmsTransaction`, `SmsEntry`, `LoyaltySmsResult`, `SmsService`) are defined locally, and every method already returned empty/no-op data, so no other code changes are required. All 50+ call sites across `dashboard_screen.dart`, `investment_screen.dart`, `spend_screen.dart`, `connect_gmail_screen.dart`, `import_sms_screen.dart` will keep compiling.
2. **`pubspec.yaml`** — removed `flutter_sms_inbox: ^1.0.4`. This is critical: even with SMS permissions gone from the manifest, keeping this dependency would let the plugin's own manifest merge SMS permissions back in.
3. **`AndroidManifest.xml`** — removed `READ_SMS`, `RECEIVE_SMS` uses-permission lines and the `<receiver android:name=".SmsReceiver">` block.
4. **`MainActivity.kt`** — dropped the `com.virel.app/sms` MethodChannel (no Dart callers exist for it).
5. **`SmsReceiver.kt` + `SmsBufferHelper.kt`** — delete (no runtime callers left).

## Verify after applying

```bash
# From repo root
flutter clean
flutter pub get
# Confirm no SMS-related permissions get re-injected via plugins:
flutter build appbundle --release
cd build/app/outputs/bundle/release
unzip -o app-release.aab -d aab_out
strings aab_out/base/manifest/AndroidManifest.xml | grep -i "SMS"
# Expected: NO output. If any SMS strings appear, another plugin is pulling
# them in — search pubspec.yaml for it.
```

## Also — you still have these to do (from the previous message)

1. Apply the earlier `gmail_service.dart` patch (`/app/fintech_fix/lib/services/gmail_service.dart` or `gmail_service_fixes.patch`).
2. Set up the release keystore + wire `key.properties` (`/app/fintech_fix/play_release/`).
3. Push to GitHub → run the Actions workflow → download the `.aab`.
4. Play Console → Internal testing → Upload → Add testers → Share the opt-in URL.
5. Google Cloud Console → OAuth consent screen → **Test users** — add the same tester emails, otherwise they'll get "access blocked".
