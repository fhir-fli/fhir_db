import 'package:drift/drift.dart';

/// Table for current versions of FHIR resources.
class Resources extends Table {
  /// FHIR resource type name (e.g. 'Patient')
  TextColumn get resourceType => text()();

  /// Resource logical id
  TextColumn get id => text()();

  /// Full JSON-encoded FHIR resource
  TextColumn get resource => text()();

  /// When this version was last updated
  IntColumn get lastUpdated => integer()();

  /// When this version was saved, in microseconds since 1970 UTC: the same
  /// instant as `meta.lastUpdated`, kept whole. `last_updated` holds only
  /// the millisecond, and a store's clock gives versions one microsecond
  /// apart (FhirDb.versionStamps), so up to 1000 versions of one record can
  /// share a millisecond. History is ordered by this column inside a
  /// millisecond. Ordering by version id there put version 9 above version
  /// 10, because version ids are text. R4B http.html §3.1.0.12, read
  /// 2026-12-28: history is "sorted with oldest versions last". Schema 16;
  /// 0 only before the schema-16 step fills it.
  IntColumn get stamp => integer().withDefault(const Constant(0))();

  /// `meta.versionId` of the current version, as a column (schema 14), so
  /// history can be answered from this table and `resources_history`
  /// together: the current version lives here only, history holds the
  /// superseded versions and the tombstones. Every current version used to
  /// be stored twice (fhirant REVIEW-2026-09-06 §4.5: 1.07 GB of a 6.21 GB
  /// store was the second copy).
  TextColumn get versionId => text().withDefault(const Constant('1'))();

  @override
  Set<Column> get primaryKey => {resourceType, id};
}

/// Table for historical versions of FHIR resources.
class ResourcesHistory extends Table {
  /// FHIR resource type name (e.g. 'Patient')
  TextColumn get resourceType => text()();

  /// Resource logical id
  TextColumn get id => text()();

  /// Version identifier (e.g. '1', '2', or timestamp-based)
  TextColumn get versionId => text()();

  /// Full JSON-encoded FHIR resource
  TextColumn get resource => text()();

  /// When this version was last updated
  IntColumn get lastUpdated => integer()();

  /// When this version was saved, in microseconds since 1970 UTC: the same
  /// instant as `meta.lastUpdated`, kept whole. `last_updated` holds only
  /// the millisecond, and a store's clock gives versions one microsecond
  /// apart (FhirDb.versionStamps), so up to 1000 versions of one record can
  /// share a millisecond. History is ordered by this column inside a
  /// millisecond. Ordering by version id there put version 9 above version
  /// 10, because version ids are text. R4B http.html §3.1.0.12, read
  /// 2026-12-28: history is "sorted with oldest versions last". Schema 16;
  /// 0 only before the schema-16 step fills it.
  IntColumn get stamp => integer().withDefault(const Constant(0))();

  /// True for the tombstone a delete writes; false for a version of the
  /// resource. Its own column (schema 13): a tombstone used to be told
  /// apart by a `meta.tag` in the JSON, which is a client-writable field, so
  /// a live resource stored carrying that tag read as deleted
  /// (fhirant REVIEW-2026-09-08 row 36).
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {resourceType, id, versionId};
}
