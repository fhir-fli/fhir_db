import 'dart:io';

/// Writes [message] to standard error.
void reportError(String message) => stderr.writeln(message);
