/// Writes [message] to the browser console: a web build has no standard
/// error stream.
// ignore: avoid_print
void reportError(String message) => print(message);
