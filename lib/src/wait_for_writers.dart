// `waitForWriters`: on a device from `wait_for_writers_io.dart`, in a
// browser from `wait_for_writers_web.dart`.
export 'package:fhir_db/src/wait_for_writers_io.dart'
    if (dart.library.js_interop) 'package:fhir_db/src/wait_for_writers_web.dart';
