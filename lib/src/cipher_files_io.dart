import 'dart:io';

import 'package:fhir_db/src/cipher_from_key.dart' show generateSalt;
import 'package:sqlite3/sqlite3.dart';

// The parts of `cipher_from_key.dart` that need a file system or a native
// SQLite connection. The web build gets `cipher_files_web.dart` instead.

/// Gets or creates a salt file for this database instance.
Future<List<int>> getOrCreateSalt(String dbPath) async {
  final saltFile = File('$dbPath/.fhir_db_salt');

  if (saltFile.existsSync()) {
    final saltBytes = await saltFile.readAsBytes();
    if (saltBytes.length == 32) {
      return saltBytes;
    }
  }

  final salt = generateSalt();
  await saltFile.parent.create(recursive: true);
  await saltFile.writeAsBytes(salt);
  return salt;
}

/// Creates a database setup callback that enables SQLCipher encryption.
///
/// Returns null if [hexKey] is null or empty (no encryption).
/// Use with: `NativeDatabase(File(path), setup: cipherSetup(hexKey))`
void Function(Database)? cipherSetup(String? hexKey) {
  if (hexKey == null || hexKey.isEmpty) {
    return null;
  }
  return (Database db) {
    db
      ..execute("PRAGMA cipher = 'sqlcipher';")
      ..execute('PRAGMA legacy = 4;')
      ..execute("PRAGMA key = \"x'$hexKey'\";");
  };
}
