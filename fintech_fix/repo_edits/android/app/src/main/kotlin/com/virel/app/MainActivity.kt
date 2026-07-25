package com.virel.app

import io.flutter.embedding.android.FlutterActivity

// SMS MethodChannel removed for Play Store release. SmsReceiver.kt and
// SmsBufferHelper.kt should be deleted; the app has no Dart callers for the
// old "readSmsBuffer" channel, so this cleanup is safe.
class MainActivity : FlutterActivity()
