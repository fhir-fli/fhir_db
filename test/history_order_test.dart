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
}
