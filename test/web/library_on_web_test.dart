@TestOn('browser')
library;

import 'package:fhir_db/fhir_db.dart';
import 'package:test/test.dart';

/// The library compiles for the browser and its shared code runs there:
/// the DAO, schema and search are the same on the web as on a device, and
/// only file access and the native busy handler are left out of the web
/// build. Run with `dart test -p chrome test/web` (Chrome or any Chromium,
/// through CHROME_EXECUTABLE). Before 2026-12-04 this file did not compile
/// for the browser: the library imported `package:sqlite3/sqlite3.dart`,
/// which needs `dart:ffi`.
void main() {
  test('pbkdf2 gives the hashlib answer in the browser', () {
    // Python hashlib.pbkdf2_hmac('sha256', b'password', b'salt', 1, 32),
    // the first case of pbkdf2_test.dart.
    final key = pbkdf2(
      password: 'password',
      salt: 'salt'.codeUnits,
      iterations: 1,
      keyLength: 32,
    );
    expect(
      key.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b',
    );
  });

  test('file and native-connection helpers say they are native-only', () {
    expect(() => getOrCreateSalt('x'), throwsUnsupportedError);
  });
}
