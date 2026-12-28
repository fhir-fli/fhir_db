import 'dart:convert';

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

  List<String> versions(List<HistoryEntry<JsonNode>> history) => [
        for (final e in history)
          if (e.deleted) 'deleted ${e.versionId}' else e.versionId,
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

  test('_at cuts at the microsecond', () async {
    await clockAtMillisecondStart();
    for (var n = 1; n <= 3; n++) {
      await dao.saveResource(patient(n));
    }
    final stamps = [
      for (final e in await dao.getHistory('Patient', 'a'))
        e.resource!.metaLastUpdated!,
    ];
    // Version 2's own microsecond: version 3, a microsecond later in the
    // same millisecond, was not yet saved.
    final at = await dao.getHistory('Patient', 'a', at: stamps[1]);
    expect(at.single.resource!.metaVersionId, '2');
  });

  test("an entry's time is its meta.lastUpdated, and _at it gives that entry",
      () async {
    await clockAtMillisecondStart();
    for (var n = 1; n <= 11; n++) {
      await dao.saveResource(patient(n));
    }
    await dao.deleteResource('Patient', 'a');
    final history = await dao.getHistory('Patient', 'a');
    expect(history, hasLength(12));
    for (final e in history) {
      final inMeta = e.deleted
          ? DateTime.parse(e.meta!['lastUpdated'] as String)
          : e.resource!.metaLastUpdated!;
      expect(e.lastUpdated, inMeta, reason: 'version ${e.versionId}');
      final at = await dao.getHistory('Patient', 'a', at: e.lastUpdated);
      expect(versions(at), versions([e]), reason: 'version ${e.versionId}');
    }
    // Twelve different times, though the column holds one millisecond.
    expect({for (final e in history) e.lastUpdated}, hasLength(12));
  });

  test('the schema-16 step adds the column to a store without it', () async {
    await db.customStatement('ALTER TABLE resources DROP COLUMN stamp');
    await db.customStatement('ALTER TABLE resources_history DROP COLUMN stamp');
    Future<void> row(
      String table,
      String version,
      int millis,
      String? lastUpdated,
    ) =>
        db.customStatement(
          'INSERT INTO $table (resource_type, id, version_id, resource, '
          'last_updated${table == 'resources' ? '' : ', deleted'}) '
          'VALUES (?, ?, ?, ?, ?${table == 'resources' ? '' : ', 0'})',
          [
            'Patient',
            'b',
            version,
            jsonEncode({
              'resourceType': 'Patient',
              'id': 'b',
              if (lastUpdated != null)
                'meta': {'versionId': version, 'lastUpdated': lastUpdated},
            }),
            millis,
          ],
        );
    final t = DateTime.utc(2030, 1, 1, 12).millisecondsSinceEpoch;
    // A version with no meta, one with a time-zone offset, one whose meta
    // names another millisecond, and the current one; then one at 0.
    await row('resources_history', '9', t, null);
    await row('resources_history', '10', t, '2030-01-01T14:00:00.000007+02:00');
    await row('resources_history', '11', t, '2031-01-01T00:00:00.000000Z');
    await row('resources', '12', t, '2030-01-01T12:00:00.000009Z');
    await row('resources_history', '1', 0, null);
    await db.addVersionStampColumn();
    final stamps = {
      for (final r in await db
          .customSelect(
            'SELECT version_id, stamp FROM resources_history UNION ALL '
            'SELECT version_id, stamp FROM resources',
          )
          .get())
        r.read<String>('version_id'): r.read<int>('stamp'),
    };
    expect(stamps, {
      '9': t * 1000,
      '10': t * 1000 + 7,
      '11': t * 1000,
      '12': t * 1000 + 9,
      '1': 0,
    });
    // 9 and 11 share a stamp: their order inside the millisecond was
    // never recorded, so nothing can recover it.
    final order = versions(await dao.getHistory('Patient', 'b'));
    expect(order.take(2), ['12', '10']);
    expect(order.skip(2).take(2).toSet(), {'9', '11'});
    expect(order.last, '1');
  });
}
