import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_db/fhir_db.dart';
import 'package:test/test.dart';

import 'support/json_node.dart';

/// The store's first-use setup (its small tables and the uploaded search
/// parameters) is done while the database opens, before any caller's
/// statement runs.
///
/// Measured 2026-12-05 on fhir_db 0.16.4 (fhirant
/// tool/server_hang_2026-12-05): done on first use instead, a save outside
/// any transaction started the setup, a transaction opened before the
/// setup's last statement and awaited the same setup, and that statement
/// waited for the transaction. Neither finished. On a phone, a search and
/// a transaction Bundle sent together just after Start froze the server
/// 8 of 8 times.
void main() {
  JsonNode patient(String id) => jsonResource({
        'resourceType': 'Patient',
        'id': id,
        'name': [
          {'family': 'Okello'},
        ],
      });

  Future<String> finishes(Future<void> f) => f
      .then((_) => 'finished')
      .timeout(const Duration(seconds: 10), onTimeout: () => 'waited 10 s');

  for (final onDisk in [false, true]) {
    group(onDisk ? 'file' : 'memory', () {
      late Directory dir;
      late FhirDb<JsonNode, String> db;

      setUp(() async {
        dir = await Directory.systemTemp.createTemp('fhir_db_open_');
        db = FhirDb(
          onDisk
              ? NativeDatabase(File('${dir.path}/store.db'))
              : NativeDatabase.memory(),
          model: JsonModel(),
        );
        // Opens the database; no save or search yet.
        await db.customSelect('SELECT 1').get();
      });

      tearDown(() async {
        await db.searchParameterIndexing.idle;
        await db.close();
        await dir.delete(recursive: true);
      });

      test('a save and a transaction sent together both finish', () async {
        final outside = db.fhirDao.saveResource(patient('outside'));
        final inside =
            db.transaction(() => db.fhirDao.saveResource(patient('inside')));
        expect(await finishes(inside), 'finished');
        expect(await finishes(outside), 'finished');
      });

      test('the setup tables exist once the database is open', () async {
        final rows = await db
            .customSelect("SELECT name FROM sqlite_master WHERE type = 'table'")
            .get();
        expect(
          rows.map((r) => r.read<String>('name')),
          containsAll([
            'store_clock',
            'search_parameter_generation',
            SearchParameterIndexing.queueTable,
            SearchParameterIndexing.leaseTable,
          ]),
        );
      });
    });
  }
}
