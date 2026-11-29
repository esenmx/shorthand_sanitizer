part of 'sanitizer.dart';

/// Conventional root directories, in discovery order; the CLI's default paths.
const defaultRoots = [
  'lib',
  'bin',
  'test',
  'example',
  'tool',
  'integration_test',
  'benchmark',
];

bool _shouldSkipDirectory(String name, {required bool isPackageRoot}) =>
    name.startsWith('.') || (isPackageRoot && name == 'build');

/// Absolute and normalized, case kept: `p.canonicalize` lowercases on
/// Windows, where package-config roots keep their case.
String _canonical(String path) => p.normalize(p.absolute(path));

/// Per-run memoised symlink resolution, for deciding membership only: a path
/// through a link (macOS `/tmp` and `/var` are links) and the real one must
/// match, while reports keep the path as given.
final class _PathResolver() {
  final _cache = <String, String>{};

  String real(String path) {
    if (_cache[path] case final cached?) return cached;
    try {
      return _cache[path] = File(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return path;
    }
  }
}

/// Which package a file belongs to, and whether the analyzer was handed that
/// package's own config. One per [Sanitizer.run]; lookups are memoised.
final class _PackageGate(final _PathResolver _resolver) {
  final _roots = <String, String?>{};
  final _configs = <String, PackageConfig?>{};

  String? rootOf(String file) =>
      _rootOfDir(p.dirname(file)) ??
      _rootOfDir(p.dirname(_resolver.real(file)));

  String? _rootOfDir(String dir) {
    if (_roots.containsKey(dir)) return _roots[dir];
    final parent = p.dirname(dir);
    return _roots[dir] = switch (dir) {
      _ when File(p.join(dir, 'pubspec.yaml')).existsSync() => dir,
      _ when parent == dir => null,
      _ => _rootOfDir(parent),
    };
  }

  /// Whether [c]'s package config has an entry whose root is [root] and
  /// which holds [file]. A nested package without its own config joins the
  /// enclosing package's context, whose config attributes the file to the
  /// enclosing package — so a config merely existing proves nothing.
  Future<bool> isConfigured(AnalysisContext c, String file, String root) async {
    final packagesFile = c.contextRoot.packagesFile;
    if (packagesFile == null) return false;
    final config = await _configOf(packagesFile.path);
    final pkg =
        config?.packageOf(.file(file)) ??
        config?.packageOf(.file(_resolver.real(file)));
    return pkg != null &&
        (p.equals(_canonical(p.fromUri(pkg.root)), root) ||
            p.equals(
              _resolver.real(p.fromUri(pkg.root)),
              _resolver.real(root),
            ));
  }

  Future<PackageConfig?> _configOf(String path) async {
    if (_configs.containsKey(path)) return _configs[path];
    try {
      return _configs[path] = await loadPackageConfig(File(path));
    } on Exception {
      return _configs[path] = null;
    }
  }
}

/// Why [path] cannot be analyzed as what it holds: the analyzer reads a file it
/// cannot read or decode as empty, which would pass for a clean file.
String? _decodeProblem(String path, {bool missingIsFine = false}) {
  try {
    utf8.decode(File(path).readAsBytesSync());
    return null;
  } on FileSystemException catch (e) {
    if (missingIsFine && e is PathNotFoundException) return null;
    return e.osError?.message ?? e.message;
  } on FormatException {
    return 'not valid UTF-8';
  }
}

/// Canonical paths of the files under [paths], each once, sorted. Files
/// left alone — excluded, generated — and unreadable directories are
/// recorded in [result]. When [gitRealPaths] is provided, only files in that
/// set are collected.
List<String> _collectFiles(
  List<String> paths,
  String? Function(String path) excludedBy,
  SanitizeResult result, {
  required bool skipGenerated,
  required _PathResolver resolver,
  Set<String>? gitRealPaths,
}) {
  // Keyed by real path: one file reached through a symlink and directly
  // is still one file.
  final files = <String, String>{};
  final seen = <String>{};
  void consider(String path) {
    final canon = _canonical(path);
    final resolved = resolver.real(canon);
    if (!seen.add(resolved)) return;
    if (excludedBy(canon) case final reason?) {
      if (gitRealPaths == null || gitRealPaths.contains(resolved)) {
        result.excluded.add((path: canon, reason: reason));
      }
    } else if (gitRealPaths != null && !gitRealPaths.contains(resolved)) {
      return;
    } else if (skipGenerated && _isGeneratedFile(canon)) {
      result.skippedGenerated.add(canon);
    } else {
      files.putIfAbsent(resolved, () => canon);
    }
  }

  for (final rootPath in paths) {
    if (FileSystemEntity.isFileSync(rootPath)) {
      consider(rootPath);
      continue;
    }

    final dirQueue = <Directory>[.new(rootPath)];
    while (dirQueue.isNotEmpty) {
      final dir = dirQueue.removeLast();
      final List<FileSystemEntity> entities;
      try {
        entities = dir.listSync(followLinks: false);
      } on FileSystemException catch (e) {
        result.unreadableDirectories.add((
          path: _canonical(dir.path),
          error: e.osError?.message ?? e.message,
        ));
        continue;
      }
      // A package's own build output, not a `build/` directory of sources.
      final isPackageRoot = File(p.join(dir.path, 'pubspec.yaml')).existsSync();
      for (final entity in entities) {
        final name = p.basename(entity.path);
        if (entity is Directory) {
          if (_shouldSkipDirectory(name, isPackageRoot: isPackageRoot)) {
            continue;
          }
          dirQueue.add(entity);
        } else if (entity is File && entity.path.endsWith('.dart')) {
          consider(entity.path);
        }
      }
    }
  }
  return files.values.toList()..sort();
}

ProcessResult _git(List<String> args) {
  try {
    return Process.runSync('git', args);
  } on ProcessException catch (e) {
    throw GitException('could not run git: ${e.message}');
  }
}

/// Discovers `.dart` files modified, staged, or untracked in git (or changed
/// since [since] when non-null) across the repositories containing [paths],
/// returning their `resolver.real(...)` paths.
///
/// Throws a [GitException] when a target path is not inside a git repository,
/// [since] names no revision, or a git command fails.
Set<String> _discoverGitChangedFiles({
  required List<String> paths,
  required _PathResolver resolver,
  String? since,
}) {
  final probeTargets = paths.isEmpty ? [p.current] : paths;
  final repoRoots = <String>{};
  final knownRealRoots = <String>[];

  bool isCoveredByKnownRoot(String dir) {
    final dirReal = resolver.real(dir);
    for (final rootReal in knownRealRoots) {
      if (!p.equals(dirReal, rootReal) && !p.isWithin(rootReal, dirReal)) {
        continue;
      }
      var cur = dirReal;
      var hasNestedGit = false;
      while (!p.equals(cur, rootReal)) {
        if (FileSystemEntity.typeSync(
              p.join(cur, '.git'),
              followLinks: false,
            ) !=
            .notFound) {
          hasNestedGit = true;
          break;
        }
        final parent = p.dirname(cur);
        if (parent == cur) break;
        cur = parent;
      }
      if (!hasNestedGit) return true;
    }
    return false;
  }

  for (final target in probeTargets) {
    final canon = _canonical(target);
    final dir = FileSystemEntity.isDirectorySync(canon)
        ? canon
        : p.dirname(canon);
    if (isCoveredByKnownRoot(dir)) continue;
    final top = _git(['-C', dir, 'rev-parse', '--show-toplevel']);
    if (top.exitCode != 0) {
      throw GitException('not a git repository: $target');
    }
    final root = _canonical(top.stdout.toString().trim());
    if (repoRoots.add(root)) {
      knownRealRoots.add(resolver.real(root));
    }
  }

  final realPaths = <String>{};
  for (final repoRoot in repoRoots) {
    if (since != null) {
      final verify = _git([
        '-C',
        repoRoot,
        'rev-parse',
        '--verify',
        '--end-of-options',
        '$since^{commit}',
      ]);
      if (verify.exitCode != 0) {
        throw GitException('unknown git revision "$since"');
      }
    }

    final commands = [
      if (since != null) ...[
        [
          '-C',
          repoRoot,
          'diff',
          '--name-only',
          '-z',
          '--diff-filter=ACMR',
          '--end-of-options',
          since,
          '--',
        ],
        ['-C', repoRoot, 'ls-files', '-z', '--others', '--exclude-standard'],
      ] else ...[
        [
          '-C',
          repoRoot,
          'ls-files',
          '-z',
          '--modified',
          '--others',
          '--exclude-standard',
        ],
        [
          '-C',
          repoRoot,
          'diff',
          '--name-only',
          '-z',
          '--cached',
          '--diff-filter=ACMR',
        ],
      ],
    ];

    for (final args in commands) {
      final r = _git(args);
      if (r.exitCode != 0) {
        throw GitException('git failed: ${r.stderr.toString().trim()}');
      }
      for (final rel in r.stdout.toString().split('\x00')) {
        if (rel.isEmpty || !rel.endsWith('.dart')) continue;
        final full = _canonical(p.join(repoRoot, rel));
        if (File(full).existsSync()) {
          realPaths.add(resolver.real(full));
        }
      }
    }
  }
  return realPaths;
}

/// Existing conventional roots in [base] and under any Pub workspace members
/// declared in `pubspec.yaml`.
({List<String> roots, List<String> errors}) _discoverDefaultRoots(String base) {
  final roots = [
    for (final d in defaultRoots)
      if (Directory(p.join(base, d)).existsSync()) d,
  ];
  final (:members, :errors) = _workspaceMembers(base);
  if (errors.isNotEmpty) return (roots: const [], errors: errors);
  for (final member in members) {
    for (final d in defaultRoots) {
      final candidate = p.normalize(p.join(member, d));
      if (Directory(p.join(base, candidate)).existsSync() &&
          !roots.any(
            (r) => p.equals(r, candidate) || p.isWithin(r, candidate),
          )) {
        roots.add(candidate);
      }
    }
  }
  return (roots: roots, errors: const []);
}

({List<String> members, List<String> errors}) _workspaceMembers(String base) {
  final pubspecPath = p.join(base, 'pubspec.yaml');
  final pubspec = File(pubspecPath);
  if (!pubspec.existsSync()) return (members: const [], errors: const []);
  final String text;
  try {
    text = pubspec.readAsStringSync();
  } on FileSystemException {
    return (members: const [], errors: const []);
  }
  final List<String> declared;
  try {
    declared = _declaredWorkspaceMembers(text, sourceUrl: .file(pubspecPath));
  } on YamlException catch (e) {
    return (members: const [], errors: ['$e']);
  }
  if (declared.isEmpty) return (members: const [], errors: const []);

  List<String>? candidateDirs;
  final members = <String>[];
  final errors = <String>[];
  for (final entry in declared) {
    final posixEntry = entry.replaceAll(r'\', '/');
    if (!RegExp(r'[*?\x5b{]').hasMatch(posixEntry)) {
      if (Directory(p.join(base, entry)).existsSync()) {
        members.add(p.normalize(entry));
      } else {
        errors.add('workspace member "$entry" does not exist');
      }
      continue;
    }
    final Glob glob;
    try {
      glob = Glob(posixEntry, context: p.posix);
    } on FormatException catch (e) {
      errors.add('invalid workspace member glob "$entry": ${e.message}');
      continue;
    }
    final allDirs = candidateDirs ??= _walkSubdirectories(base);
    final matched = [
      for (final rel in allDirs)
        if (glob.matches(p.posix.joinAll(p.split(rel)))) rel,
    ]..sort();
    if (matched.isEmpty) {
      errors.add('workspace member "$entry" matched no directory');
    } else {
      members.addAll(matched);
    }
  }
  return (members: members, errors: errors);
}

/// The `workspace:` entries of a pubspec, as written. An empty `workspace:`
/// declares none, as for pub.
///
/// Throws a [YamlException] when [text] is not YAML or `workspace` is not a
/// list of strings.
List<String> _declaredWorkspaceMembers(String text, {required Uri sourceUrl}) {
  final Object? doc = loadYaml(text, sourceUrl: sourceUrl);
  if (doc is! YamlMap) return const [];
  return switch (doc.nodes['workspace']) {
    null || YamlScalar(value: null) => const [],
    YamlList(:final nodes) when nodes.every((n) => n.value is String) => [
      for (final n in nodes)
        if (n.value case final String entry) entry,
    ],
    final node => throw YamlException(
      '"workspace" must be a list of strings',
      node.span,
    ),
  };
}

List<String> _walkSubdirectories(String base) {
  final result = <String>[];
  final queue = <Directory>[.new(base)];
  while (queue.isNotEmpty) {
    final dir = queue.removeLast();
    final List<FileSystemEntity> children;
    try {
      children = dir.listSync(followLinks: false);
    } on FileSystemException {
      continue;
    }
    final isPkg = File(p.join(dir.path, 'pubspec.yaml')).existsSync();
    for (final child in children) {
      if (child is! Directory) continue;
      final name = p.basename(child.path);
      if (_shouldSkipDirectory(name, isPackageRoot: isPkg)) continue;
      final rel = p.normalize(p.relative(child.path, from: base));
      result.add(rel);
      queue.add(child);
    }
  }
  return result;
}
