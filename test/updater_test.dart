import 'package:aero/updater.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('update script quotes paths and can go back to the old version', () {
    final s = Updater.updateScript(
      pid: 7,
      zip: r'C:\t\u.zip',
      appDir: r"C:\O'Neil $x\Aero",
      exe: r'C:\a\aero.exe',
      temp: r'C:\t',
    );
    expect(s, contains(r"$app = 'C:\O''Neil $x\Aero'"));
    expect(s, contains('Wait-Process -Id 7'));
    expect(s, contains('HasExited'));
    expect(s, contains(r'$old'));
  });
}
