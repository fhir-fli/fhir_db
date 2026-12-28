import 'package:drift/native.dart';
import 'package:fhir_db/fhir_db.dart';
import 'package:test/test.dart';

import 'support/json_node.dart';

/// History lists versions newest first, even when several versions of one
/// record fall in the same millisecond, as the versions one transaction
/// writes do: the store clock hands out stamps a microsecond apart
/// ([FhirDb.versionStamps]) but `last_updated` holds milliseconds.
/// Source: https://hl7.org/fhir/R4B/http.html §3.1.0.12, read 2026-12-28:
/// history entries are "sorted with oldest versions last".
void main() {
  late FhirDb<JsonNode, String> db;
  late FhirDao<JsonNode, String> dao;

  setUp(() {
    db = FhirDb(NativeDatabase.memory(), model: JsonModel());
    dao = db.fhirDao;
  });
  tearDown(() => db.close());

  JsonNode patient(int n) => JsonNode.resource({
        'resourceType': 'Patient',
        'id': 'a',
        'name': [
          {'family': 'Version $n'},
        ],
      });

  Future<void> clockAtMillisecondStart() => db.customStatement(
        'UPDATE store_clock SET last_stamp = '
        '${DateTime.utc(2099).microsecondsSinceEpoch}',
      );

  test('twelve versions in one millisecond list newest first', () async {
    await dao.saveResource(patient(1));
    // The next stamps fall a microsecond apart just after a millisecond
    // starts, so versions 2 to 12 share it.
    await clockAtMillisecondStart();
    for (var n = 2; n <= 12; n++) {
      await dao.saveResource(patient(n));
    }
    final history = await dao.getHistory('Patient', 'a');
    expect(
      history.map((e) => e.resource!.metaVersionId),
      [for (var n = 12; n >= 1; n--) '$n'],
    );
    final now = await dao.getHistory('Patient', 'a', at: DateTime.utc(2100));
    expect(now.single.resource!.metaVersionId, '12');
  });

  List<String?> versions(List<HistoryEntry<JsonNode>> history) => [
        for (final e in history)
          if (e.deleted)
            'deleted ${e.versionId}'
          else
            e.resource!.metaVersionId,
      ];

  test('one batch writing twelve versions lists them newest first', () async {
    await clockAtMillisecondStart();
    await dao.saveResources([for (var n = 1; n <= 12; n++) patient(n)]);
    expect(
      versions(await dao.getHistory('Patient', 'a')),
      [for (var n = 12; n >= 1; n--) '$n'],
    );
  });

  test('a delete in the same millisecond lists first', () async {
    await clockAtMillisecondStart();
    for (var n = 1; n <= 11; n++) {
      await dao.saveResource(patient(n));
    }
    await dao.deleteResource('Patient', 'a');
    expect(
      versions(await dao.getHistory('Patient', 'a')),
      ['deleted 12', for (var n = 11; n >= 1; n--) '$n'],
    );
  });

  test('the schema-16 step fills the stamp from meta.lastUpdated', () async {
    await clockAtMillisecondStart();
    for (var n = 1; n <= 12; n++) {
      await dao.saveResource(patient(n));
    }
    // As a store written before schema 16 holds it.
    await db.customStatement('UPDATE resources SET stamp = 0');
    await db.customStatement('UPDATE resources_history SET stamp = 0');
    await db.addVersionStampColumn();
    expect(
      versions(await dao.getHistory('Patient', 'a')),
      [for (var n = 12; n >= 1; n--) '$n'],
    );
    final zero = await db
        .customSelect(
          'SELECT (SELECT count(*) FROM resources WHERE stamp = 0) + '
          '(SELECT count(*) FROM resources_history WHERE stamp = 0) AS c',
        )
        .getSingle();
    expect(zero.read<int>('c'), 0);
  });
}
