import 'dart:io';

import 'package:flutter/services.dart';

/// What Aero needs from Android itself (see MainActivity.kt).
class Phone {
  static const _ch = MethodChannel('aero/phone');

  /// Calls [onAssist] when the phone's assistant gesture opens Aero while it
  /// is already running.
  static void listen(void Function() onAssist) {
    if (!Platform.isAndroid) return;
    _ch.setMethodCallHandler((c) async {
      if (c.method == 'assist') onAssist();
    });
  }

  static Future<bool> _bool(String method, [Object? arg]) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _ch.invokeMethod<bool>(method, arg) ?? false;
    } on PlatformException {
      return false;
    }
  }

  /// True once if this launch came from the assistant gesture.
  static Future<bool> launchedByAssist() => _bool('launchedByAssist');
  static Future<bool> isDefaultAssistant() => _bool('isDefaultAssistant');
  static Future<bool> openAssistantSettings() => _bool('openAssistantSettings');
  static Future<bool> openUrl(String url) => _bool('openUrl', url);

  /// Opens an installed app by the name shown under its icon.
  static Future<bool> openApp(String name) => _bool('openApp', name);
}
