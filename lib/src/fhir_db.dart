import 'dart:async';

import 'package:drift/drift.dart';
import 'package:fhir_db/src/cipher_from_key.dart';
import 'package:fhir_db/src/created_on_first_use.dart';
import 'package:fhir_db/src/fhir_dao.dart';
import 'package:fhir_db/src/fhir_model.dart';
import 'package:fhir_db/src/search/contained_index.dart';
import 'package:fhir_db/src/search/custom_search_parameters.dart';
import 'package:fhir_db/src/search/search_indexer.dart';
import 'package:fhir_db/src/search/search_parameter_indexing.dart';
import 'package:fhir_db/src/search/search_parameter_types.dart';
import 'package:fhir_db/src/tables/tables.dart';
import 'package:fhir_node/fhir_node.dart';

part 'fhir_db.g.dart';

/// Standalone FHIR database using Drift/SQLite.
///
/// Includes tables for FHIR resources, history, search parameter indexing,
/// sync tracking, canonical resource caching, and general storage.
@DriftDatabase(
  tables: [
    Resources,
    ResourcesHistory,
    StringSearchParameters,
    TokenSearchParameters,
    ReferenceSearchParameters,
    DateSearchParameters,
    NumberSearchParameters,
    QuantitySearchParameters,
    UriSearchParameters,
    CompositeSearchParameters,
    SpecialSearchParameters,
    SyncResources,
    CanonicalResources,
    GeneralStorage,
  ],
)
class FhirDb<R extends FhirNode, T extends Object> extends _$FhirDb {
  /// Creates an instance of the database with the given [QueryExecutor].
  ///
  /// The caller is responsible for creating the appropriate executor:
  /// - Native: `NativeDatabase(File(path), setup: ...)`
  /// - Tests: `NativeDatabase.memory()`
  /// - Web: `WasmDatabase` or `WebDatabase`
  FhirDb(super.e, {required this.model});

  /// The FHIR version's model: how a resource is parsed, written and
  /// stamped, and the version's generated search and compartment data.
  final FhirModel<R, T> model;

  /// The row builders over [model].
  late final SearchIndexer indexer = SearchIndexer(model);

  /// Changes the key the store file is encrypted under to [newHexKey], a
  /// raw 32-byte key as 64 hex digits, the form [cipherSetup] opens with
  /// (`deriveDbKey` makes one from a password and the store's salt).
  ///
  /// SQLite3 Multiple Ciphers, SQL Pragmas (read whole 2026-10-06):
  /// "PRAGMA rekey" changes "the encryption key of an existing encrypted
  /// database"; "Rekeying is now supported in WAL mode for already
  /// encrypted databases". The connection must already be open under the
  /// current key. An empty key would strip the encryption ("To remove the
  /// encryption from a database the PRAGMA rekey statement is executed
  /// with an empty passphrase"), so it is refused here; removing the
  /// encryption is not something this store does.
  ///
  /// The Hive store had `updatePw`; the Drift rewrite of 2026-02-25 had no
  /// replacement until 2026-10-06.
  Future<void> rekey(String newHexKey) async {
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(newHexKey)) {
      throw ArgumentError.value(
        newHexKey,
        'newHexKey',
        'must be 64 hex digits (a raw 32-byte key)',
      );
    }
    await customStatement("PRAGMA rekey = \"x'$newHexKey'\";");
  }

  /// [rekey] with a key derived from [newPassword] and the salt beside the
  /// store at [dbPath], the way `deriveDbKey` derives the opening key.
  Future<void> rekeyWithPassword({
    required String newPassword,
    required String dbPath,
  }) async {
    final hexKey = await deriveDbKey(password: newPassword, dbPath: dbPath);
    if (hexKey == null) {
      throw ArgumentError.value(
        newPassword,
        'newPassword',
        'must not be empty',
      );
    }
    await rekey(hexKey);
  }

  Future<CustomSearchParameters?>? _customSearchParameters;
  CustomSearchParameters? _customLoaded;

  /// The uploaded search parameters of this store, read from its stored
  /// `SearchParameter` resources the first time they are needed, or null
  /// when the model has no FHIRPath engine ([FhirModel.createFhirPathEngine]).
  /// The DAO awaits this at every entry that saves, deletes or searches, so
  /// the synchronous lookups inside a search read a loaded registry.
  ///
  /// Read again whenever the store's [searchParameterGeneration] has moved
  /// since the last read: another connection to the same file (another
  /// isolate or process) saved, changed or deleted a `SearchParameter`.
  /// Measured 2026-11-24 with two connections to one file, before this
  /// check: the second searched by a code the first had uploaded as if the
  /// code were absent (every patient, not the female one), and its own
  /// saves wrote no rows under the code, until it was reopened.
  Future<CustomSearchParameters?> get customSearchParameters async {
    final generation = await searchParameterGeneration();
    final loaded = _customSearchParameters;
    if (loaded != null && generation == _loadedGeneration) return loaded;
    if (loaded == null) {
      // At first use, take up a re-index another connection queued and did
      // not finish: its process ended with it.
      searchParameterIndexing.resume();
    }
    _loadedGeneration = generation;
    return _customSearchParameters = _loadCustomSearchParameters();
  }

  /// The [searchParameterGeneration] the registry was read at.
  int? _loadedGeneration;

  /// The registry once loaded, for the synchronous lookups; null before the
  /// first [customSearchParameters] completes or when there is no engine.
  CustomSearchParameters? get customSearchParametersIfLoaded => _customLoaded;

  /// Reads the registry again: after a `SearchParameter` is saved or
  /// deleted. With [reindexOnSearchParameterChange], each code whose
  /// definitions differ from the registry before is queued for
  /// [reindexSearchParameter] in the background ([searchParameterIndexing]).
  ///
  /// Only the connection that made the change queues it: another one that
  /// finds the change through [searchParameterGeneration] reads the
  /// registry again. Whichever connection holds the store's re-indexing
  /// lease runs the queue.
  Future<CustomSearchParameters?> reloadCustomSearchParameters() async {
    final before = _customLoaded;
    _loadedGeneration = await searchParameterGeneration();
    final after =
        await (_customSearchParameters = _loadCustomSearchParameters());
    if (reindexOnSearchParameterChange && before != null && after != null) {
      for (final code in changedSearchParameterCodes(before, after)) {
        await searchParameterIndexing.schedule(code);
      }
    }
    return after;
  }

  /// Whether a change to the uploaded search parameters re-indexes the
  /// codes it changed by itself, in the background, as
  /// [reloadCustomSearchParameters] says. On by default, as HAPI FHIR's
  /// `JpaStorageSettings` is ("Should resources be marked as needing
  /// reindexing when a SearchParameter resource is added or changed. This
  /// should generally be true (which is the default)", hapi-fhir master,
  /// read 2026-11-23); off, the owner calls [reindexSearchParameter] or
  /// [rebuildSearchIndex] itself, and this connection neither queues codes
  /// nor runs the queue. Until a code's re-index ends, a search by it
  /// answers from the rows it had: none for resources stored before the
  /// definition, the old definition's for a changed one.
  bool reindexOnSearchParameterChange = true;

  /// The background re-indexing [reindexOnSearchParameterChange] starts,
  /// kept in the store so every connection to the file reads the same
  /// record ([SearchParameterIndexing.status]) and a run cut off with its
  /// process is taken up again.
  late final SearchParameterIndexing searchParameterIndexing =
      SearchParameterIndexing(
    this,
    (code, stillHeld) => _reindexSearchParameter(code, stillHeld: stillHeld),
    () => reindexOnSearchParameterChange,
  );

  /// Stops this connection's background re-index before its next write and
  /// gives up its lease, so another connection takes the queue up at once,
  /// then closes.
  @override
  Future<void> close() async {
    await searchParameterIndexing.stop();
    await super.close();
  }

  Future<CustomSearchParameters?> _loadCustomSearchParameters() async {
    final engine = model.createFhirPathEngine(
      IndexHostServices((type, id) {
        try {
          return model.fromJsonText('{"resourceType":"$type","id":"$id"}');
        } on Object catch (e) {
          // A type whose constructor requires more than an id (Group needs
          // type and actual) cannot be stubbed from a reference string. The
          // engine turns a host Exception into an empty resolve(); the
          // model's null-check Error would have been a crash. Found
          // 2026-09-23 when the engine stopped swallowing Errors.
          throw FormatException('cannot stub $type/$id for resolve(): $e');
        }
      }),
    );
    if (engine == null) {
      return _customLoaded = null;
    }
    final registry = CustomSearchParameters(
      await engine,
      indexer: indexer,
      knownTypes: model.resourceTypeNames,
      builtIn: model.searchParameters,
    );
    final rows = await (select(resources)
          ..where((r) => r.resourceType.equals('SearchParameter')))
        .get();
    for (final row in rows) {
      try {
        registry.add(model.fromJsonText(row.resource));
      } on Object catch (e) {
        // Stored before validation existed, or under a model that had no
        // engine: kept in the store, indexed by nothing, and named here so
        // a server can say so.
        registry.rejected.add((row.id, '$e'));
      }
    }
    return _customLoaded = registry;
  }

  /// A count the store keeps of changes to its stored `SearchParameter`
  /// resources: triggers on `resources` add one for every row of that type
  /// inserted, updated or deleted, by any connection to the file, so each
  /// connection can tell its registry is out of date
  /// ([customSearchParameters]). The table and its triggers are created on
  /// first use, as `store_clock` is ([startStoreClock]), so a subclass with
  /// its own [migration] needs no step for them.
  Future<int> searchParameterGeneration() => _generation.use(_readGeneration);

  Future<int> _readGeneration() async {
    final row = await customSelect(
      'SELECT n FROM $_generationTable WHERE id = 0',
    ).getSingle();
    return row.read<int>('n');
  }

  late final _generation = CreatedOnFirstUse(_createGeneration);

  static const _generationTable = 'search_parameter_generation';

  Future<void> _createGeneration() async {
    await customStatement(
      'CREATE TABLE IF NOT EXISTS $_generationTable '
      '(id INTEGER PRIMARY KEY CHECK (id = 0), n INTEGER NOT NULL)',
    );
    await customStatement(
      'INSERT OR IGNORE INTO $_generationTable (id, n) VALUES (0, 0)',
    );
    for (final (event, row) in [
      ('INSERT', 'new'),
      ('UPDATE', 'new'),
      ('DELETE', 'old'),
    ]) {
      await customStatement(
        'CREATE TRIGGER IF NOT EXISTS ${_generationTable}_'
        '${event.toLowerCase()} AFTER $event ON resources '
        "WHEN $row.resource_type = 'SearchParameter' "
        'BEGIN UPDATE $_generationTable SET n = n + 1 WHERE id = 0; END',
      );
    }
  }

  /// The data-access object over this database.
  late final FhirDao<R, T> fhirDao = FhirDao<R, T>(this);

  /// The time to stamp on a version this store saves, as `meta.lastUpdated`:
  /// this machine's clock, or, when that reads no later than the last stamp
  /// this store gave, one microsecond after it. A store's stamps therefore
  /// only go forward, even when the clock is set back.
  ///
  /// Why: a history read with `_since` (R4B http.html §3.1.0.12, read
  /// 2026-11-19: "Only include resource versions that were created at or
  /// after the given instant in time") is how another system follows this
  /// store's changes, and a version stamped before one already read is
  /// never returned to it. The spec says nothing about clocks; Google's
  /// Android FHIR SDK keeps the same kind of time cursor
  /// (ResourceParamsBasedDownloadWorkManager, android-fhir 28a5034) and
  /// CouchDB's change feed avoids times by counting
  /// (docs.couchdb.org, `_changes`, `since`). This keeps the time and gives
  /// it the count's one property that matters here: it never goes back.
  ///
  /// The last stamp is kept in `store_clock`, created on first use (so a
  /// subclass with its own [migration] needs no step for it) and started at
  /// the latest `last_updated` already stored. Call it inside the
  /// transaction that saves the version.
  Future<DateTime> versionStamp() async => (await versionStamps(1)).single;

  /// [count] stamps as [versionStamp] gives one, one microsecond apart, in
  /// one statement: a batch save takes one, not one per resource (measured
  /// 2026-11-19, fhirant's fifty-create transaction: 18 statements before
  /// the clock, 68 with a statement per resource).
  Future<List<DateTime>> versionStamps(int count) async {
    if (count < 1) return const [];
    final last = await _storeClock.use(() async {
      final now = DateTime.now().toUtc().microsecondsSinceEpoch;
      final row = await customWriteReturning(
        'INSERT INTO store_clock (id, last_stamp) VALUES (0, ?) '
        'ON CONFLICT (id) DO UPDATE SET '
        'last_stamp = max(last_stamp + ?, excluded.last_stamp) '
        'RETURNING last_stamp',
        variables: [
          Variable.withInt(now + count - 1),
          Variable.withInt(count),
        ],
      );
      return row.single.read<int>('last_stamp');
    });
    return [
      for (var i = count - 1; i >= 0; i--)
        DateTime.fromMicrosecondsSinceEpoch(last - i, isUtc: true),
    ];
  }

  /// Creates and starts the clock if the store has none yet. A save that
  /// keeps a fetched resource's own time (`preserveMeta`) calls it before
  /// writing, so the clock starts from what this store stamped, not from a
  /// peer's time: a preserved 2099 row as a fresh store's first write made
  /// every later local save 2099 (measured 2026-11-20).
  Future<void> startStoreClock() => _storeClock.use(() async {});

  late final _storeClock = CreatedOnFirstUse(_createStoreClock);

  Future<void> _createStoreClock() async {
    await customStatement(
      'CREATE TABLE IF NOT EXISTS store_clock '
      '(id INTEGER PRIMARY KEY CHECK (id = 0), '
      'last_stamp INTEGER NOT NULL)',
    );
    // last_updated is in milliseconds; the clock in microseconds.
    await customStatement(
      'INSERT OR IGNORE INTO store_clock (id, last_stamp) SELECT 0, '
      'max(coalesce((SELECT max(last_updated) FROM resources), 0), '
      'coalesce((SELECT max(last_updated) FROM resources_history), 0)) '
      '* 1000',
    );
  }

  @override
  int get schemaVersion => 16;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          await createValueIndexes();
        },
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            // Make referenceValue nullable for identifier-only references
            await customStatement(
              'CREATE TABLE reference_search_parameters_new ( '
              'resource_type TEXT NOT NULL, '
              'id TEXT NOT NULL, '
              'last_updated INTEGER NOT NULL, '
              'search_path TEXT NOT NULL, '
              "search_name TEXT NOT NULL DEFAULT '', "
              'param_index INTEGER NOT NULL, '
              'reference_value TEXT, '
              'reference_resource_type TEXT, '
              'reference_id_part TEXT, '
              'reference_version TEXT, '
              'reference_base_url TEXT, '
              'identifier_system TEXT, '
              'identifier_value TEXT, '
              'PRIMARY KEY (resource_type, id, search_path, param_index) '
              ')',
            );
            await customStatement(
              'INSERT INTO reference_search_parameters_new '
              'SELECT * FROM reference_search_parameters',
            );
            await customStatement(
              'DROP TABLE reference_search_parameters',
            );
            await customStatement(
              'ALTER TABLE reference_search_parameters_new '
              'RENAME TO reference_search_parameters',
            );
          }
          if (from < 3) {
            // Add versionId column to resources_history and rebuild with new
            // primary key {resourceType, id, versionId} to prevent overwrites
            // when two saves happen within the same wall-clock second.
            await customStatement(
              'CREATE TABLE resources_history_new ( '
              'resource_type TEXT NOT NULL, '
              'id TEXT NOT NULL, '
              'version_id TEXT NOT NULL, '
              'resource TEXT NOT NULL, '
              'last_updated INTEGER NOT NULL, '
              'PRIMARY KEY (resource_type, id, version_id) '
              ')',
            );
            // Migrate existing data — extract versionId from JSON, fall back
            // to lastUpdated cast to TEXT so every row has a unique key.
            await customStatement(
              'INSERT OR IGNORE INTO resources_history_new '
              '(resource_type, id, version_id, resource, last_updated) '
              'SELECT resource_type, id, '
              'COALESCE('
              r"json_extract(resource, '$.meta.versionId'), "
              'CAST(last_updated AS TEXT) '
              '), '
              'resource, last_updated '
              'FROM resources_history',
            );
            await customStatement('DROP TABLE resources_history');
            await customStatement(
              'ALTER TABLE resources_history_new '
              'RENAME TO resources_history',
            );
          }
          if (from < 4) {
            // Convert lastUpdated from seconds to milliseconds in all tables.
            const tables = [
              'resources',
              'resources_history',
              'string_search_parameters',
              'token_search_parameters',
              'reference_search_parameters',
              'date_search_parameters',
              'number_search_parameters',
              'quantity_search_parameters',
              'uri_search_parameters',
              'composite_search_parameters',
              'special_search_parameters',
              'sync_resources',
            ];
            for (final table in tables) {
              await customStatement(
                'UPDATE $table SET last_updated = last_updated * 1000',
              );
            }
          }
          if (from < 5) {
            // searchName joins the primary key of every index table.
            //
            // One FHIR path can back more than one search parameter —
            // Observation.code serves both `code` and `combo-code`, and the
            // polymorphic value parameters (`value-quantity`,
            // `value-concept`) share a path with each other. With searchName
            // outside the key the second row collided with the first on
            // insert, so only one of them could ever be indexed.
            //
            // Rows are preserved. Parameters that could not be indexed before
            // appear for resources saved after this upgrade; existing
            // resources need re-saving to pick them up, the same way a FHIR
            // server reindexes after a SearchParameter is added.
            final indexTables = <TableInfo<Table, dynamic>>[
              stringSearchParameters,
              tokenSearchParameters,
              referenceSearchParameters,
              dateSearchParameters,
              numberSearchParameters,
              quantitySearchParameters,
              uriSearchParameters,
              compositeSearchParameters,
              specialSearchParameters,
            ];
            for (final table in indexTables) {
              await m.alterTable(
                TableMigration(
                  table,
                  // exact_value arrived with schema 6 and is not in a database
                  // older than 5. Without declaring it new, drift copies the
                  // rows with a SELECT naming every CURRENT column, and the
                  // upgrade fails on "no such column: exact_value" — which
                  // means a real version-4 database would not open at all.
                  newColumns: [
                    if (identical(table, stringSearchParameters))
                      stringSearchParameters.exactValue,
                  ],
                ),
              );
            }
          }
          // Exactly 5, not `< 6`. Anything older went through the rebuild
          // above, which recreates each index table from the CURRENT
          // definition and so already has this column; adding it again is a
          // duplicate-column error.
          if (from == 5) {
            // `:exact` needs the value as written, and the only column there
            // was holds it normalized, so casing and accents are gone before
            // a query can ask about them.
            await customStatement(
              'ALTER TABLE string_search_parameters '
              "ADD COLUMN exact_value TEXT NOT NULL DEFAULT ''",
            );
          }
          if (from < 7) {
            // Everything the 0.12.0 → 0.13.0 release changed about the index,
            // in one step, because the index is DERIVED data: every value in
            // it comes from a resource still sitting in `resources`, so there
            // is nothing to preserve and the only correct move is to throw it
            // away and re-extract it. What changed since schema 6:
            //
            //   - string rows carry the value as written (exact_value) and a
            //     new accent folding (schema 6 itself, on a rebuild path that
            //     used to be separate);
            //   - every date row is a range, and Period/Timing values are
            //     indexed at all (Encounter.date had NO rows);
            //   - the Resource.meta parameters are indexed (_tag, _profile,
            //     _security, _source had NO rows);
            //   - CodeableConcept.text is a display, not a code;
            //   - value indexes on every index table.
            //
            // Measured 2026-09-04: rebuilding the date index alone was 126s
            // and the meta rows 124s on 928,935 resources; the whole index is
            // one parse of every resource, see the CHANGELOG for the number.
            // Re-extracted below, once, by the schema-10 step.
          }
          if (from < 8) {
            // The partial indexes on `id` for contained rows
            // (createValueIndexes). Without them the contained-row half of
            // every save's delete scanned every index table; see
            // _deleteSearchParams. After the schema-7 step: on a database
            // below 7 the columns some of these indexes cover do not exist
            // until the rebuild has run. Created below, by the schema-10
            // rebuild, on the tables in their current shape.
          }
          if (from < 9) {
            // The string index rows of Address and ContactPoint values moved
            // onto the whole-value convention (param_index a multiple of
            // 100, see StringSearchParameters.paramIndex) that `_sort` now
            // uses to leave the per-word rows of a name out of the order.
            // Rows written before this step sit on the old numbers and a
            // sort would skip them, so the index is re-extracted from the
            // stored resources, as schema 7 did: derived data, nothing to
            // keep. Measured 2026-09-04 (fhirant_db's schema-14 step): 467s
            // for the 5 GB MIMIC load, paged. Re-extracted below, once, by
            // the schema-10 step.
          }
          if (from < 10) {
            // The index tables lose search_path and their five-column key,
            // the single-column value indexes give way to covering
            // composites, and resources gains (resource_type,
            // last_updated): REVIEW-2026-09-06 §4, measured in its §4.5. The
            // tables are dropped and re-extracted in the new shape (derived
            // data); the old indexes on them go with them, and are dropped
            // by name too in case a table was not rebuilt. This one rebuild
            // serves the 7, 9 and 10 steps: a database below 7 is
            // re-extracted once, not three times.
            await dropLegacyValueIndexes();
            await rebuildSearchIndex(includeUploaded: false);
          }
          if (from < 11) {
            await storeOpenBoundsAsInfinity();
          }
          if (from < 12) {
            await storeOpenDateBoundsAsSentinels();
          }
          if (from < 13) {
            await addHistoryDeletedColumn();
          }
          if (from < 14) {
            await moveCurrentVersionsOutOfHistory();
          }
          if (from < 15) {
            // Schema 15 adds no column: the token index gains one
            // `<param>:of-type` row per Identifier.type.coding, which only
            // a re-extraction writes for resources already stored. Derived
            // data is rebuilt, never left stale.
            await rebuildSearchIndex(includeUploaded: false);
          }
          if (from < 16) {
            await addVersionStampColumn();
          }
        },
        beforeOpen: prepareStore,
      );

  /// Schema 13: `resources_history.deleted`, the tombstone flag as its own
  /// column, back-filled from the tombstone JSON every delete wrote until
  /// now (`meta.tag` v3-ObservationValue|DELETED, read exactly with json1
  /// rather than by substring). Public for the same reason as
  /// [createValueIndexes]: a subclass with its own [migration] calls it from
  /// there. Guarded, so a database created at this schema and stamped back
  /// (the upgrade tests do that) is not altered twice.
  Future<void> addHistoryDeletedColumn() async {
    final columns =
        await customSelect('PRAGMA table_info(resources_history)').get();
    if (!columns.any((c) => c.read<String>('name') == 'deleted')) {
      await customStatement(
        'ALTER TABLE resources_history ADD COLUMN deleted INTEGER NOT NULL '
        'DEFAULT 0',
      );
    }
    await customStatement(
      'UPDATE resources_history SET deleted = 1 WHERE deleted = 0 '
      "AND resource LIKE '%DELETED%' AND EXISTS ( "
      r"SELECT 1 FROM json_each(resources_history.resource, '$.meta.tag') t "
      r"WHERE json_extract(t.value, '$.code') = 'DELETED' "
      r"AND json_extract(t.value, '$.system') = "
      "'http://terminology.hl7.org/CodeSystem/v3-ObservationValue')",
    );
  }

  /// Schema 16: `stamp`, each version's save time in microseconds, on
  /// `resources` and `resources_history`, filled from the `meta.lastUpdated`
  /// each version carries (written to the microsecond by [versionStamps]).
  /// History is ordered by it within a millisecond; see `Resources.stamp`.
  /// A version with no readable `meta.lastUpdated` gets its millisecond.
  /// Public, as [addHistoryDeletedColumn], for a subclass with its own
  /// [migration]; guarded, so it is safe to run twice.
  Future<void> addVersionStampColumn() async {
    for (final table in const ['resources', 'resources_history']) {
      final columns = await customSelect('PRAGMA table_info($table)').get();
      if (!columns.any((c) => c.read<String>('name') == 'stamp')) {
        await customStatement(
          'ALTER TABLE $table ADD COLUMN stamp INTEGER NOT NULL DEFAULT 0',
        );
      }
      const page = 1000;
      var after = -1;
      while (true) {
        final rows = await customSelect(
          'SELECT rowid, last_updated, '
          r"json_extract(resource, '$.meta.lastUpdated') AS written "
          'FROM $table WHERE rowid > ? ORDER BY rowid LIMIT $page',
          variables: [Variable.withInt(after)],
        ).get();
        if (rows.isEmpty) break;
        after = rows.last.read<int>('rowid');
        for (final row in rows) {
          final written = row.readNullable<String>('written');
          final parsed = written == null ? null : DateTime.tryParse(written);
          final millis = row.read<int>('last_updated');
          // Keep the microseconds only when they name the stored
          // millisecond; otherwise the stored millisecond wins.
          final stamp =
              parsed != null && parsed.millisecondsSinceEpoch == millis
                  ? parsed.microsecondsSinceEpoch
                  : millis * 1000;
          await customStatement(
            'UPDATE $table SET stamp = ? WHERE rowid = ?',
            [stamp, row.read<int>('rowid')],
          );
        }
      }
    }
  }

  /// Schema 14: the current version of a resource is stored once, in
  /// `resources`; `resources_history` holds superseded versions and
  /// tombstones. `resources.version_id` is added and filled from the JSON,
  /// and every history row that duplicates a current version is deleted.
  /// The layout used to hold a full copy of every current version in
  /// history: measured 2026-09-06 on 928,935 resources, 1.07 GB of a
  /// 6.21 GB file (fhirant REVIEW-2026-09-06 §4.5). The freed pages are
  /// reused by SQLite; `VACUUM` shrinks the file and is the caller's to run
  /// outside a transaction. Public and guarded, as [addHistoryDeletedColumn].
  Future<void> moveCurrentVersionsOutOfHistory() async {
    final columns = await customSelect('PRAGMA table_info(resources)').get();
    if (!columns.any((c) => c.read<String>('name') == 'version_id')) {
      await customStatement(
        "ALTER TABLE resources ADD COLUMN version_id TEXT NOT NULL DEFAULT '1'",
      );
    }
    await customStatement(
      'UPDATE resources SET version_id = '
      r"COALESCE(json_extract(resource, '$.meta.versionId'), '1')",
    );
    await customStatement(
      'DELETE FROM resources_history WHERE deleted = 0 AND EXISTS ( '
      'SELECT 1 FROM resources r '
      'WHERE r.resource_type = resources_history.resource_type '
      'AND r.id = resources_history.id '
      'AND r.version_id = resources_history.version_id)',
    );
  }

  /// Gives the query planner statistics that match the data, on every open.
  ///
  /// Measured 2026-09-03 on 928,935 resources: the database had never been
  /// ANALYZEd, so with no `sqlite_stat1` the planner chose the primary key for
  /// `SELECT DISTINCT id ... WHERE reference_id_part = ?`, whose leading
  /// column `resource_type` matched 2.9 million rows, and a 0.01s query took
  /// 10.35s. The first fix ran ANALYZE on create, on upgrade, or when the
  /// statistics table was missing. That was not enough: measured 2026-09-06,
  /// a database created empty and then loaded with the same 928,935 resources
  /// had a `sqlite_stat1` table with rows only for three empty indexes,
  /// because ANALYZE on empty tables writes nothing, and it was never run
  /// again; `status=final AND code` took 58s where the analysed database
  /// answered it in 0.23s. ANALYZE afterwards took 5.9s and fixed every
  /// number.
  ///
  /// So statistics are refreshed the way SQLite documents (lang_analyze.html,
  /// "Automatically Running ANALYZE"): "if the application keeps a single
  /// database connection open for a long time, then it should run "PRAGMA
  /// optimize=0x10002" when the connection is first opened and run "PRAGMA
  /// optimize;" periodically thereafter". `PRAGMA optimize` "will
  /// occasionally do so either for tables that have never before been
  /// analyzed, or for tables that have grown significantly since they were
  /// last analyzed" (pragma.html: "One or more indexes on the table lack
  /// entries in the sqlite_stat1 table" or "The number of rows in the table
  /// has increased or decreased by 10-fold since the last time ANALYZE was
  /// run on the table", SQLite 3.46.0 and later). The 0x10000 bit "causes all
  /// tables to be examined, even tables that have not been queried during the
  /// current connection". [optimizePlannerStatistics] is the periodic call,
  /// also run after every bulk save.
  ///
  /// `PRAGMA analysis_limit` bounds what ANALYZE reads per index. Quoted
  /// verbatim from sqlite.org/pragma.html, read whole 2026-09-08: "The
  /// results of analysis are not as good when only part of each index is
  /// examined, but the results are usually good enough. Setting N to 100 or
  /// 1000 allows the ANALYZE command to run quickly, even on enormous
  /// database files." and "If the limit is zero, then the analysis limit is
  /// disabled and the ANALYZE command will examine all rows of each index."
  /// (Two sentences this comment used to attribute to that page are not on
  /// it.) Measured 2026-09-08 on the 929k MIMIC copy, 1000 was not good
  /// enough here: the token table's system index and value index came out
  /// alike (`1001 501 501` for both), so `code=http://loinc.org|8867-4` was
  /// planned through the SYSTEM index (every LOINC-coded row) and its count
  /// took 37 ms; at 10,000 the value index reads as 10 rows per value
  /// against 1,429 per system, the planner takes it, and the count is 7 ms.
  /// ANALYZE of the whole copy: 35 ms at 1,000, 65 ms at 10,000, 8.4 s
  /// unlimited. So the periodic refresh runs at 10,000, and the one-off
  /// refreshes after an upgrade or a rebuild ([analyzeFully]) run unlimited,
  /// since each follows work that took far longer. The upgrade's ANALYZE
  /// used to run under the 1,000 limit too, so it was never the full one
  /// its comment promised.
  ///
  /// Run from [prepareStore], the store's `beforeOpen`.
  Future<void> ensurePlannerStatistics(OpeningDetails details) async {
    await customStatement('PRAGMA analysis_limit=$analysisLimit');
    if (details.hadUpgrade) {
      await analyzeFully();
      return;
    }
    await optimizePlannerStatistics(allTables: true);
  }

  /// What the store does while the database opens, before any caller's
  /// statement runs: [ensurePlannerStatistics], then the setup it would
  /// otherwise do at first use: `store_clock` ([startStoreClock]), the
  /// [searchParameterGeneration] table, the re-index queue
  /// ([SearchParameterIndexing.createTables]), and the uploaded search
  /// parameters ([customSearchParameters], which also takes up a re-index
  /// left unfinished).
  ///
  /// Done at first use, a save outside any transaction started the setup,
  /// a transaction opened before the setup's last statement and awaited
  /// the same setup, and that statement waited for the transaction:
  /// neither finished, and every later statement queued behind them
  /// (fhirant tool/server_hang_2026-12-05: a search and a transaction
  /// Bundle sent together just after Start froze its server 8 of 8 times;
  /// `test/setup_at_open_test.dart`). drift runs `beforeOpen` before any
  /// other statement on the connection is answered. The first-use paths
  /// stay, for a store opened by a subclass that does not call this.
  ///
  /// Each step runs here directly and never awaits a first-use setup a
  /// caller has already started: that caller's first statement is what
  /// opened the database, and it waits for this to finish (a save as a
  /// fresh store's first statement waited forever when this awaited
  /// [customSearchParameters], measured 2026-12-05).
  ///
  /// Public because a subclass that overrides [migration] — fhirant does —
  /// replaces this `beforeOpen` and has to call it from its own.
  Future<void> prepareStore(OpeningDetails details) async {
    await ensurePlannerStatistics(details);
    await _storeClock.createNow();
    await _generation.createNow();
    await searchParameterIndexing.createTables();
    final generation = await _readGeneration();
    final registry = await _loadCustomSearchParameters();
    _loadedGeneration = generation;
    _customSearchParameters = Future.value(registry);
    // A re-index another connection queued and did not finish: its process
    // ended with it. The run is detached and waits for the open to end.
    searchParameterIndexing.resume();
  }

  /// Rows ANALYZE reads per index on the periodic refresh; see
  /// [ensurePlannerStatistics] for the measurement behind the number.
  static const int analysisLimit = 10000;

  /// A complete ANALYZE, every row of every index, leaving the connection's
  /// limit at [analysisLimit] afterwards. For the moments that rewrite whole
  /// tables (an upgrade, a rebuild, a restore): 8.4 s on the 929k MIMIC
  /// copy, against the 1,000 s the rebuild before it takes.
  Future<void> analyzeFully() async {
    await customStatement('PRAGMA analysis_limit=0');
    try {
      await customStatement('ANALYZE');
    } finally {
      await customStatement('PRAGMA analysis_limit=$analysisLimit');
    }
  }

  /// Refreshes planner statistics for the tables that need it, and no others.
  ///
  /// `PRAGMA optimize`, which runs ANALYZE only where statistics are missing
  /// or the table has grown or shrunk 10-fold (see [ensurePlannerStatistics]
  /// for the documentation this follows). With [allTables] every table is
  /// examined, not only those the planner has consulted on this connection:
  /// the form for an open, or right after a bulk load on a connection that
  /// has not searched yet. Cheap when nothing needs doing, so a server can
  /// call it on a timer and before it closes.
  Future<void> optimizePlannerStatistics({bool allTables = false}) async {
    await customStatement(
      allTables ? 'PRAGMA optimize=0x10002' : 'PRAGMA optimize',
    );
  }

  /// Re-extracts every search index row from the stored resources, beside
  /// the live index, and swaps the result in.
  ///
  /// The index is derived data, so this is always safe and is the one
  /// migration step for anything below schema 7. Public because a subclass
  /// that overrides [migration] — fhirant does — has to call it from its own
  /// upgrade at the version where it takes this package's schema 7. Also the
  /// right call after a change to the generated extractor.
  ///
  /// The nine tables are built again as `<table>_rebuild` while searches
  /// keep answering from the tables in place; then one transaction drops
  /// the old tables, renames the new ones in, creates the value indexes
  /// under their own names (an index cannot be renamed, and the migration
  /// steps drop indexes by name), re-extracts every resource saved since
  /// the rebuild began (its rows went to the old tables) and drops the rows
  /// of every resource deleted since. Searches wait for that transaction;
  /// they never read between its steps. It used to drop the tables first
  /// and refill them in place,
  /// none of it in one transaction: a search that ran meanwhile read a
  /// half-built index (fhirant REVIEW-2026-09-17 Q2: 14 different answers
  /// to one query during one rebuild, from an SQL error to the truth), and
  /// a save meanwhile failed on the missing table.
  ///
  /// Paged through the resources table by keyset rather than read whole
  /// (5 GB of JSON on the MIMIC load); inserted in batches, with an
  /// event-loop turn between pages so a server whose store runs on its own
  /// isolate keeps serving. A resource that will not parse is skipped, so
  /// one bad row cannot keep a database shut; an insert that fails is a bug
  /// here and is not swallowed.
  Future<void> rebuildSearchIndex({bool includeUploaded = true}) async {
    // The uploaded SearchParameters come from a query on `resources`, which
    // cannot run while the database is still opening: a migration that
    // rebuilds passes false (the query would wait for the migration and
    // the migration for the query; measured as a 2-minute hang of the
    // schema-13 upgrade test, 2026-09-14). Their rows return on the next
    // rebuild, which is what `\$reindex` runs.
    final custom = includeUploaded ? await customSearchParameters : null;
    // Every resource written while the rebuild runs, by any connection:
    // its rows went to the tables about to be dropped, or its page was read
    // before the write. Kept by triggers rather than read off
    // `last_updated`, which a save with `preserveMeta` sets to another
    // server's time: such a save made while the rebuild ran had no rows
    // afterwards (measured 2026-11-22, a Patient copied in as male during
    // a rebuild of 6,000 was not found by `gender=male`; saved without
    // `preserveMeta` it was). Deletions need no record: `resources` no
    // longer holds them, and the sweep below drops their rows.
    for (final statement in _rebuildChangedSetup) {
      await customStatement(statement);
    }
    const suffix = '_rebuild';
    final m = createMigrator();
    for (final table in _searchTables) {
      await customStatement(
        'DROP TABLE IF EXISTS ${table.actualTableName}$suffix',
      );
      // The CURRENT schema under the twin's name, as Drift's own
      // TableMigration builds its copy: a rebuild is also the migration
      // step that reshapes these tables, so the old table's statement
      // would be the old shape.
      await m.createTable(table.createAlias('${table.actualTableName}$suffix'));
    }
    // Keyset over the primary key: each page starts where the last ended,
    // so the walk is linear. `LIMIT/OFFSET` had SQLite skip every earlier
    // row again for each page, a quadratic walk (fhirant REVIEW-2026-09-06
    // §4.6/§6.1; the paging alone measured on the 929k copy in
    // fhirant `rebuild_paging.tsv`).
    const page = 500;
    var lastType = '';
    var lastId = '';
    while (true) {
      final stored = await customSelect(
        'SELECT resource_type, id, resource FROM resources '
        'WHERE (resource_type, id) > (?, ?) '
        'ORDER BY resource_type, id LIMIT $page',
        variables: [
          Variable.withString(lastType),
          Variable.withString(lastId),
        ],
        readsFrom: {resources},
      ).get();
      if (stored.isEmpty) {
        break;
      }
      lastType = stored.last.read<String>('resource_type');
      lastId = stored.last.read<String>('id');
      final lists = SearchParameterLists();
      for (final row in stored) {
        await _appendExtracted(row.data['resource']! as String, custom, lists);
      }
      await _insertLists(lists, suffix: suffix);
      // A real event-loop turn: a server whose store runs on its own
      // isolate (the CLI) could not answer one request during the rebuild
      // otherwise, the awaits above all completing as microtasks.
      await Future<void>.delayed(Duration.zero);
    }
    await transaction(() async {
      for (final table in searchTableNames) {
        await customStatement('DROP TABLE $table');
        await customStatement(
          'ALTER TABLE $table$suffix RENAME TO $table',
        );
      }
      await createValueIndexes();
      // Written since the rebuild began: their rows went to the tables
      // just dropped, or the page that held them was read before the
      // write. Deleted since: their rows may be in the new tables, and the
      // sweep after this removes them.
      final changed = await customSelect(
        'SELECT resource_type, id, resource FROM resources '
        'WHERE (resource_type, id) IN '
        '(SELECT resource_type, id FROM $_rebuildChanged)',
        readsFrom: {resources},
      ).get();
      if (changed.isNotEmpty) {
        final lists = SearchParameterLists();
        for (final row in changed) {
          final type = row.read<String>('resource_type');
          final id = row.read<String>('id');
          for (final table in searchTableNames) {
            await customStatement(
              'DELETE FROM $table WHERE resource_type = ? AND id = ?',
              [type, id],
            );
            await customStatement(
              "DELETE FROM $table WHERE resource_type LIKE '#%' "
              'AND id >= ? AND id < ?',
              ['$type/$id#', '$type/$id\$'],
            );
          }
          await _appendExtracted(
            row.data['resource']! as String,
            custom,
            lists,
          );
        }
        await _insertLists(lists);
      }
      for (final table in searchTableNames) {
        await customStatement(
          "DELETE FROM $table WHERE resource_type NOT LIKE '#%' "
          'AND NOT EXISTS (SELECT 1 FROM resources r '
          'WHERE r.resource_type = $table.resource_type '
          'AND r.id = $table.id)',
        );
        await customStatement(
          "DELETE FROM $table WHERE resource_type LIKE '#%' "
          'AND NOT EXISTS (SELECT 1 FROM resources r '
          "WHERE r.resource_type || '/' || r.id = "
          "substr($table.id, 1, instr($table.id, '#') - 1))",
        );
      }
      for (final statement in _rebuildChangedTeardown) {
        await customStatement(statement);
      }
    });
    await analyzeFully();
  }

  /// The table [rebuildSearchIndex] lists the resources written while it
  /// runs in. A rebuild that died leaves it and its triggers; the next one
  /// starts them again empty.
  static const _rebuildChanged = 'search_rebuild_changed';

  static const List<String> _rebuildChangedTeardown = [
    'DROP TRIGGER IF EXISTS ${_rebuildChanged}_insert',
    'DROP TRIGGER IF EXISTS ${_rebuildChanged}_update',
    'DROP TABLE IF EXISTS $_rebuildChanged',
  ];

  static const _rebuildChangedTable = 'CREATE TABLE $_rebuildChanged '
      '(resource_type TEXT NOT NULL, id TEXT NOT NULL)';

  static const _rebuildChangedOnInsert =
      'CREATE TRIGGER ${_rebuildChanged}_insert AFTER INSERT ON resources '
      'BEGIN INSERT INTO $_rebuildChanged VALUES '
      '(new.resource_type, new.id); END';

  static const _rebuildChangedOnUpdate =
      'CREATE TRIGGER ${_rebuildChanged}_update AFTER UPDATE ON resources '
      'BEGIN INSERT INTO $_rebuildChanged VALUES '
      '(new.resource_type, new.id); END';

  static const List<String> _rebuildChangedSetup = [
    ..._rebuildChangedTeardown,
    _rebuildChangedTable,
    _rebuildChangedOnInsert,
    _rebuildChangedOnUpdate,
  ];

  /// The first word of the names [reindexSearchParameter] writes rows
  /// under while it builds. No search names one: a FHIR code is "A string
  /// which has at least one character and no leading or trailing
  /// whitespace" (R4B `StructureDefinition-code.json`, description,
  /// hl7.fhir.r4b.core#4.3.0, read 2026-11-22).
  static const _pending = ' pending ';

  /// The name of the one row [reindexSearchParameter] writes per resource
  /// it has read, in the uri table. A save or delete of that resource
  /// removes every row the resource has (`FhirDao` deletes by type and
  /// id), this one with them, so a resource without it at the end was
  /// saved, created or deleted while the build ran. That decides what to
  /// read again, rather than `last_updated`, which a save with
  /// `preserveMeta` sets to another server's time.
  static const _readMark = ' read ';

  /// Indexes the uploaded search parameter [code] alone: the search rows
  /// of that code are made again from the stored resources of the types
  /// it applies to, and nothing else in the index is touched. Returns the
  /// number of resources read.
  ///
  /// For a `SearchParameter` saved, changed or deleted after resources of
  /// its base types were stored: a save indexes by the parameters
  /// registered when it ran, so what was stored before has none of the new
  /// parameter's rows, or the old definition's. A full
  /// [rebuildSearchIndex] does the same by re-reading every resource for
  /// every parameter. Each code is its own job: a definition whose code
  /// changed from `a` to `b` needs `a` (to remove its rows) and `b`.
  /// When no active uploaded definition has [code] any more, its rows are
  /// removed and nothing is read. A code the specification defines on a
  /// type is never touched on that type: an upload cannot redefine it
  /// (`CustomSearchParameters.parse`).
  ///
  /// The rows are built beside the live ones under a name no search uses;
  /// then one transaction removes the old rows, renames the new ones in,
  /// and reads again every resource saved, created or deleted meanwhile.
  /// A search by [code] meanwhile answers from the old rows; it never
  /// reads a part-built set. Paged, with a turn of the event loop between
  /// pages, as [rebuildSearchIndex] is. If the definitions change while
  /// the build runs, it starts again on the new ones.
  ///
  /// Rows left under the building names by a process that died are
  /// removed when [code] is next re-indexed, and by any full rebuild; no
  /// search reads them.
  ///
  /// Holds the store's re-indexing lease while it runs
  /// ([SearchParameterIndexing.exclusive]): it waits for a background run
  /// to end, and none starts until it has.
  Future<int> reindexSearchParameter(String code) =>
      searchParameterIndexing.exclusive(
        (stillHeld) => _reindexSearchParameter(code, stillHeld: stillHeld),
      );

  /// [reindexSearchParameter], calling [stillHeld] before each write when
  /// a background run holds the store's lease
  /// ([SearchParameterIndexing]): it throws when the run must stop.
  Future<int> _reindexSearchParameter(
    String code, {
    Future<void> Function()? stillHeld,
  }) async {
    while (true) {
      final read = await _reindexOne(code, stillHeld);
      if (read != null) return read;
    }
  }

  /// One attempt; null when the definitions changed before the swap.
  Future<int?> _reindexOne(
    String code,
    Future<void> Function()? stillHeld,
  ) async {
    // Read before the registry: a change between the two makes the swap
    // below build again, never keep rows of a registry already replaced.
    final generation = await searchParameterGeneration();
    final custom = await customSearchParameters;
    final names = [code, '$code:of-type'];
    final pendingNames = [for (final n in names) '$_pending$n'];
    // The types whose rows under [code] can only be an upload's.
    final uploadTypes = [
      for (final t in model.resourceTypeNames)
        if (model.searchParameters.lookup(t, code) == null) t,
    ]..sort();
    final parameters = [
      for (final p in custom?.all ?? const <CustomSearchParameter>[])
        if (p.code == code) p,
    ];
    final readTypes = [
      for (final t in uploadTypes)
        if (parameters.any((p) => p.appliesTo(t))) t,
    ];

    String inList(List<String> values) =>
        '(${List.filled(values.length, '?').join(', ')})';
    List<Variable<Object>> vars(List<String> values) =>
        [for (final v in values) Variable<Object>(v)];

    Future<void> deleteRows(List<String> types, List<String> rowNames) async {
      if (types.isEmpty) return;
      for (final table in searchTableNames) {
        await customStatement(
          'DELETE FROM $table WHERE resource_type IN ${inList(types)} '
          'AND search_name IN ${inList(rowNames)}',
          [...types, ...rowNames],
        );
      }
    }

    Future<void> appendFor(
      String json,
      SearchParameterLists lists,
      String prefix,
    ) async {
      final R resource;
      try {
        resource = model.fromJsonText(json);
      } on Object catch (_) {
        // As the rebuild: a row the model cannot read adds nothing.
        return;
      }
      await custom!.appendRows(
        resource,
        lists,
        onlyCode: code,
        namePrefix: prefix,
      );
    }

    // Whatever an earlier build of this code left behind.
    await stillHeld?.call();
    await deleteRows(readTypes, [...pendingNames, _readMark]);

    var count = 0;
    if (readTypes.isNotEmpty) {
      const page = 500;
      var lastType = '';
      var lastId = '';
      while (true) {
        final stored = await customSelect(
          'SELECT resource_type, id, resource FROM resources '
          'WHERE resource_type IN ${inList(readTypes)} '
          'AND (resource_type, id) > (?, ?) '
          'ORDER BY resource_type, id LIMIT $page',
          variables: [
            ...vars(readTypes),
            ...vars([lastType, lastId]),
          ],
          readsFrom: {resources},
        ).get();
        if (stored.isEmpty) break;
        lastType = stored.last.read<String>('resource_type');
        lastId = stored.last.read<String>('id');
        final lists = SearchParameterLists();
        for (final row in stored) {
          await appendFor(row.read<String>('resource'), lists, _pending);
          lists.uriParams.add(
            UriSearchParametersCompanion.insert(
              resourceType: row.read<String>('resource_type'),
              id: row.read<String>('id'),
              lastUpdated: 0,
              searchName: const Value(_readMark),
              paramIndex: 0,
              // The id again, so the check before the swap finds the mark
              // by a seek on the value index (see there).
              uriValue: row.read<String>('id'),
            ),
          );
        }
        count += stored.length;
        await stillHeld?.call();
        await _insertLists(lists);
        await Future<void>.delayed(Duration.zero);
      }
    }

    return transaction(() async {
      // A write first, so the transaction holds the store's write lock
      // before it reads the count below: another connection cannot change
      // a definition between that read and the swap.
      if (stillHeld != null) {
        await stillHeld();
      } else {
        await customStatement(
          'UPDATE $_generationTable SET n = n WHERE id = 0',
        );
      }
      if (!identical(_customLoaded, custom) ||
          await searchParameterGeneration() != generation) {
        // A definition was saved or deleted while this built, through this
        // connection or another: build again on what is registered now.
        await deleteRows(readTypes, [...pendingNames, _readMark]);
        return null;
      }
      await deleteRows(uploadTypes, names);
      if (readTypes.isEmpty) return count;
      for (final table in searchTableNames) {
        await customStatement(
          'UPDATE $table SET search_name = '
          'substr(search_name, ${_pending.length + 1}) '
          'WHERE resource_type IN ${inList(readTypes)} '
          'AND search_name IN ${inList(pendingNames)}',
          [...readTypes, ...pendingNames],
        );
      }
      // Saved or created while this built: no mark. Deleted meanwhile:
      // the delete took the resource's rows, its mark among them.
      // The mark is looked up by type, name and value, the leading columns
      // of the uri table's value index, so each lookup is one seek. With
      // only type and name to go on, SQLite chose that index anyway and
      // read every mark for every resource: 11.1 s for 20,000 patients,
      // all of it inside this transaction, holding the store's write lock
      // (measured 2026-11-25, fhir_r4_db
      // tool/probe_writer_during_reindex.dart; another connection's save
      // waited out its 10 s busy timeout and failed).
      final changed = await customSelect(
        'SELECT r.resource FROM resources r '
        'WHERE r.resource_type IN ${inList(readTypes)} '
        'AND NOT EXISTS (SELECT 1 FROM uri_search_parameters u '
        'WHERE u.resource_type = r.resource_type AND u.id = r.id '
        'AND u.search_name = ? AND u.uri_value = r.id)',
        variables: [...vars(readTypes), const Variable<Object>(_readMark)],
        readsFrom: {resources, uriSearchParameters},
      ).get();
      final lists = SearchParameterLists();
      for (final row in changed) {
        await appendFor(row.read<String>('resource'), lists, '');
      }
      await _insertLists(lists);
      await deleteRows(readTypes, [_readMark]);
      return count;
    });
  }

  /// Parses [json] and appends the rows the index holds for it, with those
  /// of what it contains and of the uploaded parameters, to [lists]. A
  /// resource that will not parse adds nothing.
  Future<void> _appendExtracted(
    String json,
    CustomSearchParameters? custom,
    SearchParameterLists lists,
  ) async {
    R resource;
    try {
      resource = model.fromJsonText(json);
    } on Object catch (_) {
      // Whatever the model's parser throws for a row it cannot read.
      return;
    }
    // The same extractor `FhirDao.saveResource` indexes with: the
    // resource's own rows AND the `#Type` rows of what it contains. The
    // rebuild used `updateSearchParameters` alone, so every schema
    // upgrade that rebuilt dropped the contained rows and a chained
    // search into a contained resource answered nothing until the
    // container was re-saved (fhirant REVIEW-2026-09-08 row 34).
    final extracted = extractWithContained(model, resource);
    await custom?.appendRows(resource, extracted);
    lists
      ..stringParams.addAll(extracted.stringParams)
      ..tokenParams.addAll(extracted.tokenParams)
      ..referenceParams.addAll(extracted.referenceParams)
      ..dateParams.addAll(extracted.dateParams)
      ..numberParams.addAll(extracted.numberParams)
      ..quantityParams.addAll(extracted.quantityParams)
      ..uriParams.addAll(extracted.uriParams)
      ..compositeParams.addAll(extracted.compositeParams)
      ..specialParams.addAll(extracted.specialParams);
  }

  /// The nine search index tables, in the order of [searchTableNames].
  List<TableInfo<Table, dynamic>> get _searchTables => [
        stringSearchParameters,
        tokenSearchParameters,
        referenceSearchParameters,
        dateSearchParameters,
        numberSearchParameters,
        quantitySearchParameters,
        uriSearchParameters,
        compositeSearchParameters,
        specialSearchParameters,
      ];

  /// Inserts [lists] into the nine tables, or into their `<table><suffix>`
  /// twins: the companions know their columns, the SQL names the table.
  Future<void> _insertLists(
    SearchParameterLists lists, {
    String suffix = '',
  }) async {
    final perTable = <(TableInfo<Table, dynamic>, List<Insertable<dynamic>>)>[
      (stringSearchParameters, lists.stringParams),
      (tokenSearchParameters, lists.tokenParams),
      (referenceSearchParameters, lists.referenceParams),
      (dateSearchParameters, lists.dateParams),
      (numberSearchParameters, lists.numberParams),
      (quantitySearchParameters, lists.quantityParams),
      (uriSearchParameters, lists.uriParams),
      (compositeSearchParameters, lists.compositeParams),
      (specialSearchParameters, lists.specialParams),
    ];
    if (suffix.isEmpty) {
      await batch((b) {
        for (final (table, rows) in perTable) {
          b.insertAll(table, rows);
        }
      });
      return;
    }
    for (final (table, rows) in perTable) {
      await _insertRaw('${table.actualTableName}$suffix', rows);
    }
  }

  /// Multi-row inserts of [rows] into [table], grouped by the columns each
  /// row sets, within SQLite's variable limit.
  Future<void> _insertRaw(String table, List<Insertable<dynamic>> rows) async {
    final byColumns = <String, List<List<Object?>>>{};
    final columnsOf = <String, List<String>>{};
    for (final row in rows) {
      final columns = row.toColumns(true);
      final names = columns.keys.toList()..sort();
      final key = names.join(',');
      columnsOf[key] = names;
      byColumns.putIfAbsent(key, () => []).add([
        for (final name in names) _valueOf(columns[name]!),
      ]);
    }
    for (final entry in byColumns.entries) {
      final names = columnsOf[entry.key]!;
      // SQLITE_MAX_VARIABLE_NUMBER is 32766 in the bundled build.
      final perStatement = 30000 ~/ names.length;
      final tuple = '(${List.filled(names.length, '?').join(', ')})';
      for (var i = 0; i < entry.value.length; i += perStatement) {
        final chunk = entry.value.sublist(
          i,
          i + perStatement > entry.value.length
              ? entry.value.length
              : i + perStatement,
        );
        // Through Drift's variables, so a DateTime is stored the way the
        // column mapping stores it, as a batch insert would.
        await customInsert(
          'INSERT INTO $table (${names.join(', ')}) VALUES '
          '${List.filled(chunk.length, tuple).join(', ')}',
          variables: [
            for (final values in chunk)
              for (final value in values) Variable<Object>(value),
          ],
        );
      }
    }
  }

  /// The Dart value a companion's column expression carries.
  static Object? _valueOf(Expression<Object> expression) {
    if (expression is Variable<Object>) return expression.value;
    if (expression is Constant<Object>) return expression.value;
    throw StateError('unexpected column expression $expression');
  }

  /// The indexes every search table is read and written through.
  ///
  /// Each index table is a rowid table with no declared key. Per table:
  ///
  /// - an OWNER index `(resource_type, id)`, what a re-index deletes by and
  ///   what an `EXISTS … WHERE id = ?` probe seeks on;
  /// - COVERING composites `(resource_type, search_name, <value…>, id)`, one
  ///   per value column a search filters or sorts on. A single-parameter
  ///   search answers from the index alone, a sort can walk it in order,
  ///   and `DISTINCT id` needs no temporary B-tree. Measured 2026-09-06 on
  ///   929k MIMIC resources (REVIEW-2026-09-06 §4.5): a token page 100 ms →
  ///   6 ms, `_lastUpdated` and the type page 6.4 s → 0 ms, the sort walk
  ///   for `status=final&_sort=-date` 12.9 s → 0 ms;
  /// - the partial index on `id` for contained rows (`#`-typed), the range a
  ///   container's re-save deletes by.
  ///
  /// `resources` and `resources_history` each get `(resource_type,
  /// last_updated)`: the type page, `_lastUpdated`, `_since` and export
  /// sorted or filtered every row of the type without it.
  ///
  /// `IF NOT EXISTS` keeps create and upgrade in step. Public for the same
  /// reason as [prepareStore]: a subclass with its own
  /// [migration] must call it from there.
  Future<void> createValueIndexes() async {
    Future<void> create(String name, String table, String definition) =>
        customStatement(
          'CREATE INDEX IF NOT EXISTS $name ON $table$definition',
        );

    const covers = [
      ('string_search_parameters', 'value', 'string_value'),
      ('string_search_parameters', 'exact', 'exact_value'),
      ('token_search_parameters', 'value', 'token_value'),
      ('token_search_parameters', 'system', 'token_system'),
      (
        'reference_search_parameters',
        'target',
        'reference_resource_type, reference_id_part'
      ),
      ('reference_search_parameters', 'value', 'reference_value'),
      ('reference_search_parameters', 'identifier', 'identifier_value'),
      ('date_search_parameters', 'low', 'date_value'),
      ('date_search_parameters', 'high', 'date_value_end'),
      ('number_search_parameters', 'low', 'number_low'),
      ('number_search_parameters', 'high', 'number_high'),
      ('quantity_search_parameters', 'low', 'quantity_low'),
      ('quantity_search_parameters', 'high', 'quantity_high'),
      ('uri_search_parameters', 'value', 'uri_value'),
      ('composite_search_parameters', 'values', 'c1_value, c2_value'),
      ('special_search_parameters', 'value', 'special_value'),
    ];
    for (final (table, tag, columns) in covers) {
      await create(
        'idx_${table}_${tag}_cover',
        table,
        '(resource_type, search_name, $columns, id)',
      );
    }
    for (final table in searchTableNames) {
      await create(
        'idx_${table}_owner',
        table,
        '(resource_type, id)',
      );
      // Contained resources' rows are filed under `#Type` with an id of
      // `<container type>/<container id>#<contained id>` (search §3.1.1.5.5,
      // contained_index.dart). Deleting them when the container is re-saved
      // is a range on id among the `#`-typed rows; the owner index leads
      // with resource_type and cannot serve that. The WHERE here is the
      // WHERE the delete uses, which is what lets SQLite apply a partial
      // index. Empty, and free, on a database with no contained resources.
      await create(
        'idx_${table}_contained',
        table,
        "(id) WHERE resource_type LIKE '#%'",
      );
    }
    await create(
      'idx_resources_type_updated',
      'resources',
      '(resource_type, last_updated)',
    );
    await create(
      'idx_resources_history_type_updated',
      'resources_history',
      '(resource_type, last_updated)',
    );
  }

  /// The nine search index tables, by SQL name.
  static const searchTableNames = [
    'string_search_parameters',
    'token_search_parameters',
    'reference_search_parameters',
    'date_search_parameters',
    'number_search_parameters',
    'quantity_search_parameters',
    'uri_search_parameters',
    'composite_search_parameters',
    'special_search_parameters',
  ];

  /// Schema 11: an open bound in the number and quantity index tables (a
  /// Range with no `low` or no `high`) becomes -infinity / +infinity
  /// instead of NULL, so a number or quantity prefix is one range on the
  /// bound's covering index rather than an OR the planner can only scan
  /// (fhirant REVIEW-2026-09-06 §6.1). New rows are written that way; this
  /// converts what is stored. `1e999` is how SQLite spells infinity in SQL.
  Future<void> storeOpenBoundsAsInfinity() async {
    for (final (table, low, high) in const [
      ('number_search_parameters', 'number_low', 'number_high'),
      ('quantity_search_parameters', 'quantity_low', 'quantity_high'),
    ]) {
      await customStatement(
        'UPDATE $table SET $low = -1e999 WHERE $low IS NULL',
      );
      await customStatement(
        'UPDATE $table SET $high = 1e999 WHERE $high IS NULL',
      );
    }
  }

  /// Schema 12: an open bound in the date index table (a Period with no
  /// start or no end) becomes `beforeAnyDate` / `afterAnyDate` instead of
  /// NULL, and the composite table's date slots the same in seconds, its
  /// number and quantity slots ±infinity, so a date prefix is one range on
  /// the bound's covering index (fhirant REVIEW-2026-09-06 §6.1: with
  /// complete statistics `count date=ge2150` went through the owner index,
  /// 1,269 ms against 321 ms). The seconds are the two sentinels'
  /// `millisecondsSinceEpoch ~/ 1000`: 0001-01-01T00:00Z and
  /// 9999-12-31T00:00Z.
  Future<void> storeOpenDateBoundsAsSentinels() async {
    const start = -62135596800;
    const end = 253402214400;
    await customStatement(
      'UPDATE date_search_parameters SET date_value = $start '
      'WHERE date_value IS NULL',
    );
    await customStatement(
      'UPDATE date_search_parameters SET date_value_end = $end '
      'WHERE date_value_end IS NULL',
    );
    for (final n in const [1, 2, 3]) {
      await customStatement(
        'UPDATE composite_search_parameters SET c${n}_low = CASE c${n}_type '
        "WHEN 'date' THEN $start ELSE -1e999 END "
        'WHERE c${n}_low IS NULL AND c${n}_type IS NOT NULL',
      );
      await customStatement(
        'UPDATE composite_search_parameters SET c${n}_high = CASE c${n}_type '
        "WHEN 'date' THEN $end ELSE 1e999 END "
        'WHERE c${n}_high IS NULL AND c${n}_type IS NOT NULL',
      );
    }
  }

  /// Drops the single-column value indexes of schemas 7-9, which the
  /// covering composites of [createValueIndexes] replace. Public for a
  /// subclass's own migration, as [createValueIndexes] is.
  Future<void> dropLegacyValueIndexes() async {
    for (final name in const [
      'idx_string_value',
      'idx_token_value',
      'idx_token_system',
      'idx_ref_type',
      'idx_ref_id',
      'idx_ref_identifier_sys',
      'idx_ref_identifier_val',
      'idx_uri_value',
      'idx_date_value',
      'idx_date_value_end',
      'idx_number_low',
      'idx_number_high',
      'idx_quantity_low',
      'idx_quantity_high',
      'idx_special_value',
    ]) {
      await customStatement('DROP INDEX IF EXISTS $name');
    }
  }
}
