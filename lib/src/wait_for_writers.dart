// `waitForWriters`: on a device from `wait_for_writers_io.dart`, in a
// browser from `wait_for_writers_web.dart`.
export 'package:fhir_db/src/wait_for_writers_web.dart'
    if (dart.library.io) 'package:fhir_db/src/wait_for_writers_io.dart';
