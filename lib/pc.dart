import 'dart:io';

import 'package:flutter/services.dart';

/// One open window. Aero reads its name only, never what is inside it.
class AppWindow {
  const AppWindow({
    required this.title,
    required this.exe,
    this.hung = false,
    this.front = false,
  });
  final String title;
  final String exe;
  final bool hung;
  final bool front;

  static const _names = {
    'chrome': 'Chrome',
    'msedge': 'Edge',
    'code': 'VS Code',
    'explorer': 'File Explorer',
    'applicationframehost': 'Windows app',
    'winword': 'Word',
    'excel': 'Excel',
    'powerpnt': 'PowerPoint',
    'afterfx': 'After Effects',
    'ms-teams': 'Teams',
    'drivesync': 'DriveSync',
  };

  /// A name people recognise: "chrome.exe" -> "Chrome".
  String get app {
    final base = exe.replaceAll(RegExp(r'\.exe$', caseSensitive: false), '');
    if (base.isEmpty) return title;
    return _names[base.toLowerCase()] ??
        base[0].toUpperCase() + base.substring(1);
  }
}

/// What the PC looks like right now.
class PcSnapshot {
  const PcSnapshot({
    this.windows = const [],
    this.mic = const [],
    this.idleSeconds = 0,
    this.battery = -1,
    this.charging = true,
    this.memory = 0,
    this.freeGb = 0,
    this.totalGb = 0,
  });
  final List<AppWindow> windows;

  /// Programs using the microphone.
  final List<String> mic;
  final int idleSeconds;
  final int battery; // -1: no battery
  final bool charging;
  final int memory;
  final double freeGb;
  final double totalGb;

  AppWindow? get front => windows.where((w) => w.front).firstOrNull;

  /// Open apps without repeats.
  List<String> get apps => {for (final w in windows) w.app}.toList();
}

/// What Aero needs from Windows (see windows/runner/aero_native.cpp).
class Pc {
  static const _ch = MethodChannel('aero/pc');

  static Future<PcSnapshot?> snapshot() async {
    if (!Platform.isWindows) return null;
    try {
      final m = await _ch.invokeMapMethod<String, Object?>('snapshot');
      if (m == null) return null;
      return PcSnapshot(
        windows: [
          for (final w in (m['windows'] as List).cast<Map<Object?, Object?>>())
            AppWindow(
              title: '${w['title']}',
              exe: '${w['exe']}',
              hung: w['hung'] == true,
              front: w['front'] == true,
            ),
        ],
        mic: [for (final x in m['mic'] as List) '$x'],
        idleSeconds: (m['idle'] as num).toInt(),
        battery: (m['battery'] as num).toInt(),
        charging: m['charging'] == true,
        memory: (m['memory'] as num).toInt(),
        freeGb: (m['freeGb'] as num).toDouble(),
        totalGb: (m['totalGb'] as num).toDouble(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Starts recording PC sound and microphone into one new WAV file.
  static Future<bool> record(String path) async {
    if (!Platform.isWindows) return false;
    try {
      return await _ch.invokeMethod<bool>('record', path) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, Object?>> recordStatus() async =>
      await _ch.invokeMapMethod<String, Object?>('recordStatus') ?? const {};

  static Future<Map<String, Object?>> stopRecording() async =>
      await _ch.invokeMapMethod<String, Object?>('stop') ?? const {};
}
