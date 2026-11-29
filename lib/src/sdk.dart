part of 'sanitizer.dart';

String? _cachedSdkPath;

/// Locates the Dart SDK for the analyzer, or null when none is found. A set
/// `DART_SDK` decides alone: null when it names no SDK, never a silent
/// fallback to another one. Unset, inside a JIT run the executable lives in
/// the SDK; an AOT-compiled binary does not, so fall back to the `dart` on
/// PATH (`which`, or `where` on Windows; following the Flutter shim, whose SDK
/// sits under `bin/cache/dart-sdk`). `package:cli_util`'s `sdkPath` is the
/// resolvedExecutable step alone — no validity check, no AOT or shim
/// fallback — so it cannot replace this.
String? sdkPath() {
  if (_cachedSdkPath != null) return _cachedSdkPath;

  final env = Platform.environment['DART_SDK'];
  if (env != null) return _isDartSdk(env) ? _cachedSdkPath = env : null;

  final exeSdk = p.dirname(p.dirname(Platform.resolvedExecutable));
  if (_isDartSdk(exeSdk)) return _cachedSdkPath = exeSdk;

  final which = _dartOnPath();
  if (which == null) return null;
  final String resolved;
  try {
    resolved = File(which).resolveSymbolicLinksSync();
  } on FileSystemException {
    return null;
  }
  final bin = p.dirname(resolved);
  for (final candidate in [p.join(bin, 'cache', 'dart-sdk'), p.dirname(bin)]) {
    if (_isDartSdk(candidate)) return _cachedSdkPath = candidate;
  }
  return null;
}

/// Whether [dir] is a Dart SDK: it holds `version` and `lib/_internal`.
bool _isDartSdk(String dir) =>
    File(p.join(dir, 'version')).existsSync() &&
    Directory(p.join(dir, 'lib', '_internal')).existsSync();

/// `where` lists every match, with CRLF line endings.
String? _dartOnPath() {
  final ProcessResult lookup;
  try {
    lookup = Process.runSync(Platform.isWindows ? 'where' : 'which', ['dart']);
  } on ProcessException {
    return null;
  }
  if (lookup.exitCode != 0) return null;
  for (final line in LineSplitter.split(lookup.stdout.toString())) {
    if (line.trim() case final path when path.isNotEmpty) return path;
  }
  return null;
}
