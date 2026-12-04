import 'package:sqlite3/common.dart';

// The web build's `getOrCreateSalt` and `cipherSetup`. A browser has no
// file for the salt, and the `sqlite3.wasm` drift loads is plain SQLite,
// with no cipher: `PRAGMA key` would parse and do nothing, and the store
// would be written in the clear while reported as encrypted. So both
// refuse, rather than appear to work. The native versions are in
// `cipher_files_io.dart`.

/// Not available in a browser: there is no file system for the salt file.
Future<List<int>> getOrCreateSalt(String dbPath) async =>
    throw UnsupportedError(
      'fhir_db: getOrCreateSalt writes a salt file and needs dart:io; '
      'it is not available in a web build.',
    );

/// In a browser: null for no key, as on a device; a key is refused, since
/// the web build's SQLite has no cipher to apply it with.
void Function(CommonDatabase)? cipherSetup(String? hexKey) {
  if (hexKey == null || hexKey.isEmpty) {
    return null;
  }
  throw UnsupportedError(
    'fhir_db: cipherSetup needs SQLite3 Multiple Ciphers; the web build '
    'opens plain sqlite3.wasm, which would ignore the key and write the '
    'store unencrypted.',
  );
}
