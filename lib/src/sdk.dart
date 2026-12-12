part of 'sanitizer.dart';

String? _cachedSdkPath;

/// Locates the Dart SDK for the analyzer, or null when none is found. A set
/// `DART_SDK` decides alone: null when it names no SDK, never a silent
/// fallback to another one. Unset, inside a JIT run the executable lives in
/// the SDK; an AOT-compiled binary does not, so fall back to the `dart` on
/// PATH (`which`, or `where` on Windows; following the Flutter shim, whose SDK
/// sits under `bin/cache/dart-sdk`). `package:cli_util`'s `sdkPath` cannot
/// replace this: it prefers `DART_ROOT` over `DART_SDK`, falls past an invalid
/// `DART_SDK` to the executable, PATH and `FLUTTER_ROOT` without a word, and
/// so breaks the "`DART_SDK` decides alone" contract (exit 69).
String? sdkPath() {
  if (_cachedSdkPath != null) return _cachedSdkPath;

  final env = Platform.environment['DART_SDK'];
  if (env != null) return _isDartSdk(env) ? _cachedSdkPath = env : null;

  final exeSdk = p.dirname(p.dirname(Platform.resolvedExecutable));
  if (_isDartSdk(exeSdk)) return _cachedSdkPath = exeSdk;

  for (final which in _dartPathsOnPath()) {
    final String resolved;
    try {
      resolved = File(which).resolveSymbolicLinksSync();
    } on FileSystemException {
      continue;
    }
    final bin = p.dirname(resolved);
    for (final candidate in [
      p.join(bin, 'cache', 'dart-sdk'),
      p.dirname(bin),
    ]) {
      if (_isDartSdk(candidate)) return _cachedSdkPath = candidate;
    }
  }
  return null;
}

/// The `dart` executable of the SDK at [sdkDir].
String dartExecutablePath(String sdkDir) =>
    p.join(sdkDir, 'bin', Platform.isWindows ? 'dart.exe' : 'dart');

/// Whether [dir] is a Dart SDK: it holds `version` and `lib/_internal`.
bool _isDartSdk(String dir) =>
    File(p.join(dir, 'version')).existsSync() &&
    Directory(p.join(dir, 'lib', '_internal')).existsSync();

/// `where` lists every match, with CRLF line endings; POSIX tries `which -a`
/// first and falls back to `which` when `-a` is unsupported.
List<String> _dartPathsOnPath() {
  ProcessResult lookup;
  try {
    if (Platform.isWindows) {
      lookup = Process.runSync('where', ['dart']);
    } else {
      lookup = Process.runSync('which', ['-a', 'dart']);
      if (lookup.exitCode != 0) {
        lookup = Process.runSync('which', ['dart']);
      }
    }
  } on ProcessException {
    return const [];
  }
  if (lookup.exitCode != 0) return const [];
  return [
    for (final line in LineSplitter.split(lookup.stdout.toString()))
      if (line.trim() case final path when path.isNotEmpty) path,
  ];
}
