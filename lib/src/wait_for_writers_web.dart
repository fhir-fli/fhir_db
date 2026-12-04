import 'package:sqlite3/common.dart';

/// Not available in a browser. On a device two connections can hold one
/// file and the second must wait for the first; the wait sleeps the thread
/// (`dart:io` `sleep`), which a browser cannot. A web store has one
/// connection, in drift's worker, so nothing there waits on another.
void waitForWriters(
  CommonDatabase db, {
  Duration timeout = const Duration(seconds: 10),
  Duration poll = const Duration(milliseconds: 5),
}) =>
    throw UnsupportedError(
      'fhir_db: waitForWriters sleeps the thread (dart:io) and is not '
      'available in a web build; a web store has one connection.',
    );
