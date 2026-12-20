import 'package:drift/native.dart';
import 'package:fhir_db/fhir_db.dart';
import 'package:test/test.dart';

import 'support/json_node.dart';

/// The store through the FhirModel seam alone: a JSON-backed FhirNode and
/// a hand-written extractor, no FHIR version linked. What a binding's
/// suite proves in depth (446 tests in fhir_r4_db) is proved here in
/// outline: the seam carries create, update, delete, history, search of
/// every parameter type, compartments and ValueSet expansion.
void main() {
  late FhirDb<JsonNode, String> db;
  late FhirDao<JsonNode, String> dao;

  setUp(() {
    db = FhirDb(NativeDatabase.memory(), model: JsonModel());
    dao = db.fhirDao;
  });
  tearDown(() => db.close());

  JsonNode patient(String id, {String family = 'Smith', String? gender}) =>
      jsonResource({
        'resourceType': 'Patient',
        'id': id,
        'name': [
          {
            'family': family,
            'given': ['Ann'],
          },
        ],
        if (gender != null) 'gender': gender,
        'birthDate': '1980-05-02',
        'identifier': [
          {'system': 'urn:mrn', 'value': 'mrn-$id'},
        ],
      });

  JsonNode observation(String id, String patient, {double value = 120}) =>
      jsonResource({
        'resourceType': 'Observation',
        'id': id,
        'status': 'final',
        'code': {
          'coding': [
            {'system': 'http://loinc.org', 'code': '8480-6'},
          ],
        },
        'subject': {'reference': 'Patient/$patient'},
        'effectiveDateTime': '2024-03-01T10:00:00Z',
        'valueQuantity': {
          'value': value,
          'code': 'mm[Hg]',
          'system': 'http://unitsofmeasure.org',
        },
      });

  Future<List<String>> ids(
    String type,
    Map<String, List<String>> params,
  ) async =>
      (await dao.search(resourceType: type, searchParameters: params))
          .map((r) => r.resourceId!)
          .toList()
        ..sort();

  test('create stamps meta and assigns an id when there is none', () async {
    final saved = await dao.saveResource(
      jsonResource({
        'resourceType': 'Patient',
        'name': [
          {'family': 'X'},
        ],
      }),
    );
    expect(saved.resourceId, isNotNull);
    expect(saved.metaVersionId, '1');
    expect(saved.metaLastUpdated, isNotNull);
    final read = await dao.getResource('Patient', saved.resourceId!);
    expect(read!.json['name'], [
      {'family': 'X'},
    ]);
  });

  group('server-owned tags', () {
    // fhirant REVIEW-2026-09-17 S3: fhirant leaves resources carrying its
    // `spec` tag out of `$backup` and system `$export`, and a client could
    // write that tag: a server decision keyed on a field a client writes.
    const owned = {'system': 'urn:server', 'code': 'owned'};
    const other = {'system': 't', 'code': 'other'};
    JsonNode tagged(String id, List<Map<String, String>> tags) => jsonResource({
          ...patient(id).json,
          'meta': {'tag': tags},
        });
    const ownedQuery = {
      '_tag': ['urn:server|owned'],
    };
    List<dynamic>? tagsOf(JsonNode n) =>
        (n.json['meta'] as Map)['tag'] as List?;

    setUp(() => dao.serverOwnedTags = {'urn:server|owned'});

    test('a save cannot add one, and keeps the tags beside it', () async {
      final saved = await dao.saveResource(tagged('p1', [owned, other]));
      expect(tagsOf(saved), [other]);
      final only = await dao.saveResource(tagged('p2', [owned]));
      expect(tagsOf(only), isNull);
      expect(await ids('Patient', ownedQuery), isEmpty);
    });

    test('a batch save cannot add one', () async {
      await dao.saveResources([
        tagged('p1', [owned, other]),
      ]);
      expect(tagsOf((await dao.getResource('Patient', 'p1'))!), [other]);
    });

    test('the server writes one, singly and in a batch', () async {
      final one = await dao.saveResource(tagged('p1', [owned]), asServer: true);
      expect(tagsOf(one), [owned]);
      await dao.saveResources(
        [
          tagged('p2', [owned]),
        ],
        asServer: true,
      );
      expect(await ids('Patient', ownedQuery), ['p1', 'p2']);
    });

    test(
        'a save over a resource that carries one does not keep it: what a '
        "client changed is no longer the server's copy", () async {
      await dao.saveResource(tagged('p1', [owned, other]), asServer: true);
      final v2 = await dao.saveResource(patient('p1', family: 'Jones'));
      expect(tagsOf(v2), [other]);
      await dao.saveResources([patient('p1', family: 'Brown')]);
      expect(tagsOf((await dao.getResource('Patient', 'p1'))!), [other]);
    });

    test("with none declared, every tag is a client's to write", () async {
      dao.serverOwnedTags = {};
      final saved = await dao.saveResource(tagged('p1', [owned]));
      expect(tagsOf(saved), [owned]);
    });
  });

  test('update counts the version, merges tags, moves the old row to history',
      () async {
    await dao.saveResource(
      jsonResource({
        ...patient('p1').json,
        'meta': {
          'tag': [
            {'system': 't', 'code': 'kept'},
          ],
        },
      }),
    );
    final v2 = await dao.saveResource(
      jsonResource({
        ...patient('p1', family: 'Jones').json,
        'meta': {
          'tag': [
            {'system': 't', 'code': 'new'},
          ],
        },
      }),
    );
    expect(v2.metaVersionId, '2');
    expect(
      (v2.json['meta'] as Map)['tag'],
      [
        {'system': 't', 'code': 'kept'},
        {'system': 't', 'code': 'new'},
      ],
    );
    final history = await dao.getHistory('Patient', 'p1');
    expect(history.map((h) => h.versionId), ['2', '1']);
    expect(history.last.resource!.json['name'], [
      {
        'family': 'Smith',
        'given': ['Ann'],
      }
    ]);
    expect(await dao.countHistory('Patient', 'p1'), 2);
    final v1 = await dao.getVersion('Patient', 'p1', '1');
    expect(v1!.resource!.metaVersionId, '1');
  });

  test('ifMatchVersion guards an update and a delete', () async {
    await dao.saveResource(patient('p2'));
    expect(
      () => dao.saveResource(patient('p2'), ifMatchVersion: '9'),
      throwsA(isA<VersionConflict>()),
    );
    expect(
      () => dao.deleteResource('Patient', 'p2', ifMatchVersion: '9'),
      throwsA(isA<VersionConflict>()),
    );
    expect(
      await dao.deleteResource('Patient', 'p2', ifMatchVersion: '1'),
      isTrue,
    );
    final history = await dao.getHistory('Patient', 'p2');
    expect(history.first.deleted, isTrue);
    expect(history.map((h) => h.versionId), ['2', '1']);
    expect(await dao.getResource('Patient', 'p2'), isNull);
  });

  // Meta.versionId's definition, verbatim (read 2026-12-12 in
  // hl7.fhir.r4b.core#4.3.0 package/StructureDefinition-Meta.json): "This
  // value changes when the resource is created, updated, or deleted."
  // A save after a delete has no current row to count from;
  // it counted from 0, wrote version 1 again, and the next update
  // overwrote the first version 1 in history.
  // A store that copies other stores' records keeps facts about each
  // delete (who made it, when it was made where it was first made) in the
  // tombstone's meta, as it does in any other version's meta.
  test('a delete keeps the meta it is given, and history reads it back',
      () async {
    await dao.saveResource(patient('t1'));
    final ext = [
      {'url': 'urn:example:saved-at', 'valueInstant': '2026-12-19T10:05:00Z'},
    ];
    expect(
      await dao.deleteResource(
        'Patient',
        't1',
        tombstoneMeta: {
          'extension': ext,
          'source': 'urn:example:phone',
          // Set by the store, whatever is given.
          'versionId': '99',
          'lastUpdated': '2000-01-01T00:00:00Z',
        },
      ),
      isTrue,
    );
    final tomb = (await dao.getHistory('Patient', 't1')).first;
    expect(tomb.deleted, isTrue);
    expect(tomb.versionId, '2');
    expect(tomb.meta!['extension'], ext);
    expect(tomb.meta!['source'], 'urn:example:phone');
    expect(tomb.meta!['versionId'], '2');
    expect(tomb.meta!['lastUpdated'], isNot('2000-01-01T00:00:00Z'));
    expect(
      [for (final t in tomb.meta!['tag'] as List) (t as Map)['code']],
      ['DELETED'],
    );
  });

  test('a version that is not a delete has no tombstone meta', () async {
    await dao.saveResource(patient('t2'));
    expect((await dao.getHistory('Patient', 't2')).single.meta, isNull);
  });

  group('a resource made again after a delete', () {
    test('saveResource counts on from its history', () async {
      await dao.saveResource(patient('d1', gender: 'male'));
      await dao.deleteResource('Patient', 'd1');
      final again = await dao.saveResource(patient('d1', gender: 'female'));
      expect(again.metaVersionId, '3');
      await dao.saveResource(patient('d1', gender: 'other'));
      final history = await dao.getHistory('Patient', 'd1');
      expect(history.map((h) => h.versionId), ['4', '3', '2', '1']);
      expect(history.map((h) => h.deleted), [false, false, true, false]);
      final first = await dao.getVersion('Patient', 'd1', '1');
      expect(first!.resource!.json['gender'], 'male');
    });

    test('saveResourceList counts on from its history', () async {
      await dao.saveResourceList([patient('d2', gender: 'male')]);
      await dao.deleteResource('Patient', 'd2');
      final again = await dao.saveResourceList([
        patient('d2', gender: 'female'),
        patient('d2', gender: 'other'),
        patient('d3'),
      ]);
      expect(again.map((r) => r.metaVersionId), ['3', '4', '1']);
      final history = await dao.getHistory('Patient', 'd2');
      expect(history.map((h) => h.versionId), ['4', '3', '2', '1']);
      final first = await dao.getVersion('Patient', 'd2', '1');
      expect(first!.resource!.json['gender'], 'male');
    });

    test('a second delete takes the next version too', () async {
      await dao.saveResource(patient('d4'));
      await dao.deleteResource('Patient', 'd4');
      await dao.saveResource(patient('d4'));
      await dao.deleteResource('Patient', 'd4');
      final history = await dao.getHistory('Patient', 'd4');
      expect(history.map((h) => h.versionId), ['4', '3', '2', '1']);
      expect(history.map((h) => h.deleted), [true, false, true, false]);
    });
  });

  // A copy kept with preserveMeta carries the other server's version,
  // which may not be a number or may be lower than this store's history.
  // The next version counted from it alone reused one in history and
  // overwrote that row.
  group('the next version counts past history', () {
    JsonNode copy(String id, String version) => jsonResource({
          ...patient(id, gender: 'unknown').json,
          'meta': {
            'versionId': version,
            'lastUpdated': '2026-12-01T00:00:00Z',
          },
        });

    Future<List<String>> versions(String id) async => [
          for (final h in await dao.getHistory('Patient', id)) h.versionId,
        ]..sort();

    test('after a copy whose version is not a number', () async {
      await dao.saveResource(patient('c1', gender: 'male'));
      await dao.saveResource(patient('c1', gender: 'female'));
      await dao.saveResource(copy('c1', 'abc'), preserveMeta: true);
      await dao.saveResource(patient('c1', gender: 'other'));
      await dao.saveResource(patient('c1', gender: 'other'));
      expect(await versions('c1'), ['1', '2', '3', '4', 'abc']);
      final first = await dao.getVersion('Patient', 'c1', '1');
      expect(first!.resource!.json['gender'], 'male');
    });

    test('after a delete and a copy', () async {
      await dao.saveResource(patient('c2', gender: 'male'));
      await dao.deleteResource('Patient', 'c2');
      await dao.saveResource(copy('c2', 'r9'), preserveMeta: true);
      await dao.saveResource(patient('c2', gender: 'other'));
      await dao.saveResource(patient('c2', gender: 'other'));
      expect(await versions('c2'), ['1', '2', '3', '4', 'r9']);
      final first = await dao.getVersion('Patient', 'c2', '1');
      expect(first!.resource!.json['gender'], 'male');
    });

    test('after a copy whose version is lower than its history', () async {
      await dao.saveResource(patient('c6', gender: 'male'));
      await dao.saveResource(patient('c6', gender: 'female'));
      await dao.saveResource(patient('c6', gender: 'other'));
      await dao.saveResource(copy('c6', '2'), preserveMeta: true);
      final next = await dao.saveResource(patient('c6'));
      expect(next.metaVersionId, '4');
      final third = await dao.getVersion('Patient', 'c6', '3');
      expect(third!.resource!.json['gender'], 'other');
    });

    test('a history version with digits and letters is not counted', () async {
      await dao.saveResource(patient('c3'));
      await dao.saveResource(copy('c3', '20261201T0000'), preserveMeta: true);
      await dao.saveResource(patient('c3'));
      final last = await dao.saveResource(patient('c3'));
      expect(last.metaVersionId, '3');
    });

    test('a delete after a copy takes the next number, not the clock',
        () async {
      await dao.saveResource(patient('c4'));
      await dao.saveResource(copy('c4', 'abc'), preserveMeta: true);
      await dao.deleteResource('Patient', 'c4');
      expect(await versions('c4'), ['1', '2', 'abc']);
      expect((await dao.getHistory('Patient', 'c4')).first.deleted, isTrue);
    });

    test('saveResourceList, a copy and a counted version in one batch',
        () async {
      for (final g in ['male', 'female', 'other']) {
        await dao.saveResource(patient('c7', gender: g));
      }
      final saved = await dao.saveResourceList(
        [copy('c7', 'abc'), patient('c7')],
        preserveMeta: true,
      );
      expect(saved.map((r) => r.metaVersionId), ['abc', '4']);
      await dao.saveResource(patient('c7'));
      expect(await versions('c7'), ['1', '2', '3', '4', '5', 'abc']);
      final third = await dao.getVersion('Patient', 'c7', '3');
      expect(third!.resource!.json['gender'], 'other');
    });

    test('past a version longer than 64-bit integers, and leading zeros',
        () async {
      await dao.saveResource(
        copy('c8', '99999999999999999999'),
        preserveMeta: true,
      );
      await dao.saveResource(patient('c8'));
      final last = await dao.saveResource(patient('c8'));
      expect(last.metaVersionId, '100000000000000000001');
      await dao.saveResource(copy('c9', '0099'), preserveMeta: true);
      await dao.saveResource(patient('c9'));
      expect((await dao.saveResource(patient('c9'))).metaVersionId, '101');
    });

    JsonNode unversioned(String id) => jsonResource({
          ...patient(id, gender: 'unknown').json,
          'meta': {'lastUpdated': '2026-12-01T00:00:00Z'},
        });

    test('a copy with no version is given the next one', () async {
      for (final g in ['male', 'female', 'other']) {
        await dao.saveResource(patient('u1', gender: g));
      }
      final kept =
          await dao.saveResource(unversioned('u1'), preserveMeta: true);
      expect(kept.metaVersionId, '4');
      expect(kept.metaLastUpdated, DateTime.utc(2026, 12));
      await dao.saveResource(patient('u1'));
      await dao.saveResource(patient('u1'));
      expect(await versions('u1'), ['1', '2', '3', '4', '5', '6']);
      final first = await dao.getVersion('Patient', 'u1', '1');
      expect(first!.resource!.json['gender'], 'male');
      final copied = await dao.getVersion('Patient', 'u1', '4');
      expect(copied!.resource!.json['gender'], 'unknown');
    });

    test('saveResourceList, a copy with no version then edits', () async {
      final saved = await dao.saveResourceList(
        [unversioned('u2'), patient('u2'), patient('u2')],
        preserveMeta: true,
      );
      expect(saved.map((r) => r.metaVersionId), ['1', '2', '3']);
      expect(await versions('u2'), ['1', '2', '3']);
      final copied = await dao.getVersion('Patient', 'u2', '1');
      expect(copied!.resource!.json['gender'], 'unknown');
    });

    test('leading zeros are dropped before versions are compared', () async {
      await dao.saveResource(copy('z1', '0099'), preserveMeta: true);
      await dao.saveResource(patient('z1'));
      await dao.saveResource(patient('z1'));
      await dao.saveResource(copy('z1', 'abc'), preserveMeta: true);
      final last = await dao.saveResource(patient('z1'));
      expect(last.metaVersionId, '102');
    });

    test('under versionIdAsTime every version is distinct', () async {
      dao.versionIdAsTime = true;
      await dao.saveResource(patient('t1', gender: 'male'));
      await dao.deleteResource('Patient', 't1');
      await dao.saveResource(patient('t1', gender: 'female'));
      final kept =
          await dao.saveResource(unversioned('t1'), preserveMeta: true);
      expect(kept.metaVersionId, contains('T'));
      await dao.saveResource(patient('t1'));
      final all = await versions('t1');
      expect(all, hasLength(5));
      expect(all.toSet(), hasLength(5));
    });

    test('saveResourceList, after a copy', () async {
      await dao.saveResourceList([
        patient('c5', gender: 'male'),
        patient('c5', gender: 'female'),
      ]);
      await dao.saveResource(copy('c5', 'abc'), preserveMeta: true);
      final saved = await dao.saveResourceList([
        patient('c5', gender: 'other'),
        patient('c5', gender: 'other'),
      ]);
      expect(saved.map((r) => r.metaVersionId), ['3', '4']);
      expect(await versions('c5'), ['1', '2', '3', '4', 'abc']);
    });
  });

  test(
      'search: token, string (words and :exact), date, reference, '
      'quantity, uri, _id, _lastUpdated', () async {
    await dao.saveResource(
      patient('a', family: 'Carreno Quinones', gender: 'female'),
    );
    await dao.saveResource(patient('b', family: 'Muñoz', gender: 'male'));
    await dao.saveResource(observation('o1', 'a'));
    await dao.saveResource(observation('o2', 'b', value: 80));
    await dao.saveResource(
      jsonResource(
        {'resourceType': 'ValueSet', 'id': 'vs', 'url': 'http://x/vs'},
      ),
    );

    expect(
      await ids('Patient', {
        'gender': ['female'],
      }),
      ['a'],
    );
    expect(
      await ids('Patient', {
        'family': ['quinones'],
      }),
      ['a'],
    );
    expect(
      await ids('Patient', {
        'family': ['munoz'],
      }),
      ['b'],
    );
    expect(
      await ids('Patient', {
        'family:exact': ['Muñoz'],
      }),
      ['b'],
    );
    expect(
      await ids('Patient', {
        'family:exact': ['munoz'],
      }),
      isEmpty,
    );
    expect(
      await ids('Patient', {
        'name': ['ann'],
      }),
      ['a', 'b'],
    );
    expect(
      await ids('Patient', {
        'identifier': ['urn:mrn|mrn-a'],
      }),
      ['a'],
    );
    expect(
      await ids('Patient', {
        'birthdate': ['1980'],
      }),
      ['a', 'b'],
    );
    expect(
      await ids('Patient', {
        'birthdate': ['lt1980-05-02'],
      }),
      isEmpty,
    );
    expect(
      await ids('Patient', {
        '_id': ['b'],
      }),
      ['b'],
    );
    expect(
      await ids('Observation', {
        'subject': ['Patient/a'],
      }),
      ['o1'],
    );
    expect(
      await ids('Observation', {
        'patient': ['a'],
      }),
      ['o1'],
    );
    expect(
      await ids('Observation', {
        'code': ['http://loinc.org|8480-6'],
      }),
      ['o1', 'o2'],
    );
    expect(
      await ids('Observation', {
        'date': ['2024-03'],
      }),
      ['o1', 'o2'],
    );
    expect(
      await ids('Observation', {
        'value-quantity': ['gt100'],
      }),
      ['o1'],
    );
    expect(
      await ids('Observation', {
        'value-quantity': ['le80|http://unitsofmeasure.org|mm[Hg]'],
      }),
      ['o2'],
    );
    expect(
      await ids('ValueSet', {
        'url': ['http://x/vs'],
      }),
      ['vs'],
    );
    expect(
      await ids('Observation', {
        '_lastUpdated': ['gt2000'],
      }),
      ['o1', 'o2'],
    );
    expect(
      await dao.searchCount(
        resourceType: 'Patient',
        searchParameters: {
          'gender': ['male'],
        },
      ),
      1,
    );
  });

  test('chained and _has searches, and the compartment', () async {
    await dao.saveResource(patient('a', family: 'Alpha'));
    await dao.saveResource(patient('b', family: 'Beta'));
    await dao.saveResource(observation('o1', 'a'));
    await dao.saveResource(observation('o2', 'b'));
    expect(
      await ids('Observation', {
        'subject.family': ['alpha'],
      }),
      ['o1'],
    );
    expect(
      await ids('Observation', {
        'subject:Patient.family': ['beta'],
      }),
      ['o2'],
    );
    expect(
      (await dao.search(
        resourceType: 'Observation',
        compartment: const CompartmentScope('Patient', 'a'),
      ))
          .map((r) => r.resourceId),
      ['o1'],
    );
    final members =
        await dao.compartmentMembers(const CompartmentScope('Patient', 'a'));
    expect(members, {
      'Patient': {'a'},
      'Observation': {'o1'},
    });
    expect(
      await dao.compartmentTypeMembers('Patient', 'Observation'),
      {'o1', 'o2'},
    );
    expect(await dao.subjectOfCare('Observation', 'o2'), 'b');
  });

  test('a batch save, a bulk count, and the resource types held', () async {
    expect(
      await dao
          .saveResources([patient('a'), patient('b'), observation('o', 'a')]),
      isTrue,
    );
    expect(await dao.getResourceCount('Patient'), 2);
    expect(await dao.countResourcesOfType('Observation'), 1);
    expect(
      await dao.getResourceTypes(),
      unorderedEquals(['Patient', 'Observation']),
    );
    expect(await dao.exists('Patient', 'a'), isTrue);
  });

  test(':in expands a stored ValueSet by compose.include and exclude',
      () async {
    await dao.saveResource(
      jsonResource({
        'resourceType': 'ValueSet',
        'id': 'vs',
        'url': 'http://x/vs',
        'compose': {
          'include': [
            {
              'system': 'http://loinc.org',
              'concept': [
                {'code': '8480-6'},
                {'code': '8462-4'},
              ],
            },
          ],
          'exclude': [
            {
              'system': 'http://loinc.org',
              'concept': [
                {'code': '8462-4'},
              ],
            },
          ],
        },
      }),
    );
    await dao.saveResource(patient('a'));
    await dao.saveResource(observation('o1', 'a'));
    expect(
      await ids('Observation', {
        'code:in': ['http://x/vs'],
      }),
      ['o1'],
    );
    expect(
      await ids('Observation', {
        'code:not-in': ['http://x/vs'],
      }),
      isEmpty,
    );
  });

  test('a contained resource is indexed under #Type and found by chain',
      () async {
    await dao.saveResource(
      jsonResource({
        'resourceType': 'Observation',
        'id': 'oc',
        'status': 'final',
        'code': {
          'coding': [
            {'system': 'http://loinc.org', 'code': '8480-6'},
          ],
        },
        'contained': [
          {
            'resourceType': 'Patient',
            'id': 'inner',
            'name': [
              {'family': 'Contained'},
            ],
          },
        ],
        'subject': {'reference': '#inner'},
      }),
    );
    final rows = await db
        .customSelect(
          'SELECT resource_type, id FROM string_search_parameters '
          "WHERE resource_type = '#Patient'",
        )
        .get();
    expect(rows, isNotEmpty);
    expect(
      rows.map((r) => r.read<String>('id')).toSet(),
      {'Observation/oc#inner'},
    );
    expect(
      await ids('Observation', {
        'subject.family': ['contained'],
      }),
      ['oc'],
    );
  });

  test('the schema is at version 15 and the index rebuild runs', () async {
    await dao.saveResource(patient('a'));
    await db.rebuildSearchIndex();
    expect(
      await ids('Patient', {
        'family': ['smith'],
      }),
      ['a'],
    );
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), 15);
  });
}
