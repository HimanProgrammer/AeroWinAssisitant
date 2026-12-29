import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

/// Keeps the assistant up to date from the GitHub Releases page: downloads
/// the newest build, then a small PowerShell script waits for this app to
/// close, replaces the files in the app folder and starts it again.
class Updater {
  static const _release =
      'https://api.github.com/repos/HimanProgrammer/AeroWinAssisitant/releases/tags/latest';
  static const _kVersion = 'installedBuild';

  /// Returns the new build's id if one is available, else null.
  static Future<String?> check() async {
    if (!Platform.isWindows) return null;
    final prefs = await SharedPreferences.getInstance();
    final info = await _latest();
    if (info == null) return null;
    final installed = prefs.getString(_kVersion);
    if (installed == null) {
      // First run after a manual download: this build is the current one.
      await prefs.setString(_kVersion, info.id);
      return null;
    }
    return installed == info.id ? null : info.id;
  }

  /// Downloads and installs the newest build, then restarts the app.
  /// Returns an error message, or null when the restart has been scheduled.
  static Future<String?> install() async {
    if (!Platform.isWindows) return 'Updates install on Windows only.';
    final info = await _latest();
    if (info == null) return "I couldn't reach GitHub to download the update.";
    final temp = Directory.systemTemp.createTempSync('agent_update_');
    final zip = File('${temp.path}\\update.zip');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(Uri.parse(info.url));
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode != 200) {
        return 'Download failed (HTTP ${res.statusCode}).';
      }
      // Stops if nothing arrives for a minute; a slow download is fine.
      await res.timeout(const Duration(minutes: 1)).pipe(zip.openWrite());
      if (!await _isGenuine(zip, info.id)) {
        return 'The download was damaged, so I did not install it. '
            'Please try again.';
      }
    } catch (e) {
      return 'Download failed: $e';
    } finally {
      client.close();
    }

    final appDir = File(Platform.resolvedExecutable).parent.path;
    final exe = Platform.resolvedExecutable;
    final script = File('${temp.path}\\update.ps1');
    script.writeAsStringSync(
      updateScript(
        pid: pid,
        zip: zip.path,
        appDir: appDir,
        exe: exe,
        temp: temp.path,
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kVersion, info.id);
    await Process.start('powershell', [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-WindowStyle',
      'Hidden',
      '-File',
      script.path,
    ], mode: ProcessStartMode.detached);
    return null;
  }

  /// Swaps in the new version. If it can't be installed, or closes within
  /// 10 seconds of starting, the old version is put back and started.
  static String updateScript({
    required int pid,
    required String zip,
    required String appDir,
    required String exe,
    required String temp,
  }) {
    String q(String s) => "'${s.replaceAll("'", "''")}'";
    return '''
\$ErrorActionPreference = "Stop"
\$zip = ${q(zip)}; \$app = ${q(appDir)}; \$exe = ${q(exe)}; \$temp = ${q(temp)}
\$old = Join-Path \$temp "old"; \$new = Join-Path \$temp "new"
Wait-Process -Id $pid -ErrorAction SilentlyContinue
Start-Sleep -Seconds 1
\$changed = \$false
try {
  Expand-Archive -LiteralPath \$zip -DestinationPath \$new -Force
  # Keep a copy of only the files this update replaces.
  Get-ChildItem -LiteralPath \$new -Recurse -File | ForEach-Object {
    \$rel = \$_.FullName.Substring(\$new.Length + 1)
    \$cur = Join-Path \$app \$rel
    if (Test-Path -LiteralPath \$cur) {
      \$to = Join-Path \$old \$rel
      New-Item -ItemType Directory -Force -Path (Split-Path \$to) | Out-Null
      Copy-Item -LiteralPath \$cur -Destination \$to
    }
  }
  \$changed = \$true
  Copy-Item -Path (Join-Path \$new "*") -Destination \$app -Recurse -Force
  \$p = Start-Process -FilePath \$exe -PassThru
  Start-Sleep -Seconds 10
  if (\$p.HasExited) { throw "The new version did not stay open" }
} catch {
  if (\$changed -and (Test-Path -LiteralPath \$old)) {
    Copy-Item -Path (Join-Path \$old "*") -Destination \$app -Recurse -Force -ErrorAction Continue
  }
  Start-Process -FilePath \$exe
}
Remove-Item -LiteralPath \$temp -Recurse -Force -ErrorAction SilentlyContinue
''';
  }

  /// Compares the file with the SHA-256 that GitHub publishes for it.
  static Future<bool> _isGenuine(File zip, String id) async {
    if (!id.startsWith('sha256:')) return true; // older release: no digest
    final r = await Process.run(
      'powershell',
      [
        '-NoProfile',
        '-Command',
        r'(Get-FileHash -LiteralPath $env:AERO_ZIP -Algorithm SHA256).Hash',
      ],
      environment: {'AERO_ZIP': zip.path},
    );
    return '${r.stdout}'.trim().toLowerCase() == id.substring(7).toLowerCase();
  }

  static Future<({String id, String url})?> _latest() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.getUrl(Uri.parse(_release));
      req.headers.set('Accept', 'application/vnd.github+json');
      req.headers.set('User-Agent', 'aero');
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) return null;
      final body = jsonDecode(await utf8.decoder.bind(res).join());
      final asset = (body['assets'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((a) => '${a['name']}'.endsWith('.zip'));
      // The asset's digest changes with every build.
      final id = '${asset['digest'] ?? asset['updated_at']}';
      return (id: id, url: '${asset['browser_download_url']}');
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }
}
