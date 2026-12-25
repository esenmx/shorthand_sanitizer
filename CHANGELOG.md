# Changelog

## 0.15.1 - 2026-12-26

### Changed

- The analyzer disk cache is capped at 512 MiB (was 64 MiB). A Flutter app of
  1,600 libraries needs about 120 MB, so its second run found nothing in the
  cache and linked everything again. On Windows the file takes its full size at
  once. The old 64 MiB file is deleted once it has been unused for 30 days.
- Summaries made while trying a rewrite are no longer saved to the disk cache,
  so the run after a write links part of the rewritten code again.

## 0.15.0 - 2026-12-23

### Changed

- Raised `analyzer` dependency floor from `^14.7.0` to `^14.8.0` and migrated
  the disk cache to `SingleFileByteStore.inDirectory` (config-versioned `.bin`
  file with automatic stale-file cleanup and `storageFailure` degradation;
  legacy `cache.bin` and shard directories are cleaned up automatically).
- Members annotated `@useResult` now convert like any other: Dart 3.14's
  `dart analyze` no longer reports `unused_result` on a shorthand whose
  prefixed form has none. A `-n --set-exit-if-changed` gate can exit `1` on
  sites it accepted before; `--skip` keeps them prefixed.
- Requires `package_config` 3 (was 2.2 or 3).

## 0.14.1 - 2026-12-12

### Changed

- Requires Dart 3.14 (was 3.13).
- Raised `analyzer` dependency floor from `^14.6.0` to `^14.7.0`: 14.6.0 does
  not apply Dart 3.15's promotion-chain join, so a language 3.15 library that
  relies on it was skipped as having analysis errors (exit `65`).

## 0.14.0 - 2026-11-30

### Added

- `--dart-format` CLI flag to run the discovered SDK's `dart format` on
  modified files only (no-op on `--dry-run` or zero changes; exits `74` on
  failure).
- `--[no-]persist-cache` CLI flag and `Sanitizer(persistCache: true)` to keep
  analyzer summaries in memory without writing to disk.
- `Sanitizer.discoverRoots([String? workingDirectory])` static API sharing
  conventional root and Pub workspace discovery with the CLI.
- `--explain` now reports cache backing and hit/miss counts (`note: cache ...`)
  on stderr.

### Changed

- Analyzer disk cache migrated from loose shard files (`EvictingFileByteStore`)
  to a single 64 MiB transactional `cache.bin` (`SingleFileByteStore`) with
  CLOCK eviction, end-of-run flushing, automatic legacy shard cleanup on first
  creation, and persistence of post-write rewritten bundles.
- Raised `analyzer` dependency floor from `^14.0.0` to `^14.6.0`.
- Single-file library writes now replace atomically via one temp sibling and
  rename without staging a `.shorthand-backup` (multi-unit writes still stage
  backups for rollback).

### Fixed

- Isolated per-run speculative cache state and symlink path resolution so
  concurrent `Sanitizer.run()` calls in one isolate no longer interfere.
- Removed the 3-round convergence cap and added wave bisection in recovery so
  interacting candidates no longer drop innocent sites in the same library.
- Deduplicated `git rev-parse --show-toplevel` across paths in one repository
  while still discovering nested repositories and symlinked subtrees.
- Scanned all `dart` executables on `PATH` when locating the Dart SDK, checked
  stale file contents before opening for append in `replaceFiles`, and ensured
  the CLI spinner cancels cleanly on errors.

## 0.13.1 - 2026-11-26

### Changed

- The `shorthand-sanitizer-usage` skill is condensed for token efficiency and
  corrected: as a cascade target only a licensed rebind stays prefixed (other
  cascade targets convert), a generic typedef stays prefixed only where it would
  change the static type (`G<num> g = IntG.of(1)`), an unreadable directory is
  listed among the exit 65 causes, and an unmatched `--skip` or `--exclude`
  warning says the run already converted what it meant to protect.
- The README is shorter and opens with a demo; the CLI reference (options, exit
  codes, JSON report) and how it works (what converts, backups, cache) moved to
  guides under `doc/`.

## 0.13.0 - 2026-11-18

### Breaking

- The `dotsan` executable is renamed to `shorthand`, with no alias: update
  scripts and CI gates, then run `dart install shorthand_sanitizer`, which
  replaces the old binary. The analyzer cache moves to a `shorthand_sanitizer`
  folder, so the next run rebuilds it and the old `dotsan` cache folder can be
  deleted. The agent skill is renamed to `shorthand-sanitizer-usage` (directory
  `skills/shorthand-sanitizer-usage/`).
- Untyped `List` and `Set` literals with no outer element context and at least
  two convertible elements now hoist `<Type>` and shorten their elements
  (`[Fit.cover, Fit.contain]` → `<Fit>[.cover, .contain]`), so existing
  `dotsan -n --set-exit-if-changed` CI gates will exit 1 on newly convertible
  collections; pass `--skip=Type.member` (`Sanitizer(skips: {'Type.member'})`)
  to keep specific sites prefixed.
- BREAKING: `Sanitizer.run()` throws the new exported `GitException`, not
  `ArgumentError` or `StateError`, for an unknown `since` revision, a path
  outside any git repository, or git failing: these are environment failures. A
  malformed `since` (empty, or starting with `-`) is misuse: `Sanitizer()`
  itself now throws the `ArgumentError`. `shorthand` still exits 64 for all of
  them.
- BREAKING: `--changed` with `--since` exits 64 and
  `Sanitizer(changed: true, since: ...)` throws an `ArgumentError`. Before,
  `changed` was silently ignored, so a file differing only from `HEAD` was
  skipped. Pass one of them.
- BREAKING: A file that is not valid UTF-8 or cannot be read is now a skip,
  listed in `SanitizeResult.unreadableFiles` and JSON `unreadableFiles`, and the
  run exits 65. Its whole library is skipped too, whatever `--allow-errors`
  says, so a part like that can no longer cost its library an import it needs.
  Before, the analyzer read such a file as empty and it counted as clean, so
  existing `--set-exit-if-changed` CI gates can start failing on one.
- BREAKING: Generated-file detection reads a banner at the start of a comment
  line, not a phrase anywhere in the header. A file that only mentions it in a
  sentence, a bullet or a sentence's continuation line
  (`// This test verifies that all files generated by ...`,
  `// - generated code in lib/gen`) is now processed, so a CI gate can exit 1 on
  it. Banners it used to miss are now skipped, so their files stop converting:
  `// THIS FILE IS GENERATED`, `// Code generated using ...`,
  `// Generated from ...`, `// This is code generated via ...`,
  `// automatically generated`,
  `// Do not edit by hand. The code is generated ...`, and slang's banner behind
  an empty `///`. A handwritten `// Generated by hand` still reads as a banner.
  Pass `--include-generated` or `--exclude` to change either outcome.
- BREAKING: Writes replace files by rename, so the directory must be writable
  (exit 74 otherwise, where a writable file in a read-only directory used to be
  rewritten in place) and a rewritten file is a new file: hard links detach, and
  owner, ACLs and extended attributes are not carried over. The mode (setuid,
  setgid and sticky included), the group and the BOM are kept, and a symlink
  stays a symlink. A group you cannot set stops the write with exit 74 when the
  mode gives it access, and is given up when the mode gives it none.

### Added

- Untyped `List` and `Set` literals without an outer element context hoist their
  inferred `<Type>` (preserving `const`, `?` nullability, import prefixes, type
  aliases, and in-scope generic type arguments) when at least two elements
  convert and the collection's and its elements' static types are unchanged;
  single-element `[Fit.cover]`, sibling namespaces
  (`[Colors.red, Colors.blue]`), and widened slots (`List<Object?>`) stay
  prefixed.
- Each hoisted `<Type>` is reported under its file: `FileResult.hoistedTypes`
  and `SanitizeResult.hoistedTypeCount`, a `2: inserted <Fit>` line and a
  summary count in text, and `hoistedTypes` and `hoists` in JSON.
- `Sanitizer.isRevision`, the shape check behind `since`.

### Fixed

- A write failure no longer leaves a library half-written or a file truncated:
  every file goes to a sibling temp file first, and originals are replaced by
  rename only once all are written, with already-replaced files restored if a
  later rename fails. A process killed between renames can still leave a library
  partly replaced. A kill can leave `.<file>.<pid>.<n>.shorthand-tmp` files,
  which are never the only copy of anything, and complete
  `.<file>.<pid>.<n>.shorthand-backup` files, which can be: the README explains
  how to restore from them.
- `--allow-errors` no longer prunes an import a `part` may need: a library with
  a `part` the analyzer has no file for (not generated yet, a bad URI, not a
  part) still converts but keeps every import.
- A file edited or deleted while a run was analyzing it is no longer overwritten
  or recreated empty: the library is dropped and the run exits 74.
- `SanitizeResult.revertedCount` no longer depends on `explain`: a file whose
  only site was refused counted 0 without it and 1 with it.
- The docs no longer claim a `--skip` typo never converts silently: `--changed`
  and `--since` runs give no unmatched warnings.

## 0.12.0 - 2026-10-31

### Breaking

- `new Type.named(...)` → `.named(...)` and generic static method invocations
  whose explicit `<T>` is inferred identically (`Type.method<T>(...)` →
  `.method(...)`) now always convert, so existing
  `dotsan -n --set-exit-if-changed` CI gates will exit 1 on newly convertible
  sites; pass `--skip=Type.member` (`Sanitizer(skips: {'Type.member'})`) to keep
  specific sites prefixed.
- `Sanitizer.run()` throws an `ArgumentError` for a path that does not exist or
  is neither a directory nor a `.dart` file, instead of skipping it silently;
  `dotsan` already rejected both with exit 64.

### Added

- Library-batched engine: each library (`library` and all its in-scope `part`
  files) is resolved once and sanitized in a single batch, eliminating redundant
  per-part library resolves and cross-part line-offset drift.
- Git-incremental mode: `--changed` (`Sanitizer(changed: true)`) processes only
  files with uncommitted git changes (modified, staged, or untracked), and
  `--since=<ref>` (`Sanitizer(since: '<ref>')`) processes only files changed
  since `<ref>`.
- Default path discovery now expands Pub workspace `workspace:` members from the
  root `pubspec.yaml` when `dotsan` is run with no path arguments at a workspace
  root.
- Shorthand conversion and licensed-rebind support in `RecordLiteral` positional
  and named fields, `ConstantPattern` and `RelationalPattern` expressions,
  `WhenClause` guards, `AssertInitializer` and `AssertStatement` arguments,
  `factory` constructor bodies, closure (`FunctionExpression`) bodies,
  non-promotable setter/cascade assignments (`=`, `??=`), and `??` left-hand
  operands (`a ?? b` propagates its context type to `a` as `T?`).
- Static getter/field selector chains whose intermediate access returns the same
  interface type (`Box.a.self`) now convert at the chain root (`.a.self`).

### Changed

- The `note: skipped N generated file(s)` stderr line is now printed only when
  `--explain` (`-e`) is passed, keeping standard runs silent on stderr when all
  skipped files are routine generated outputs; a generated file explicitly named
  on the command line still warns on stderr.

### Fixed

- When a shorthand conversion orphans a single identifier in an
  `import ... show A, B;` combinator (`unused_shown_name`), the unused shown
  name is pruned (`import ... show A;`) and reported in `prunedImports` instead
  of refusing the conversion or bisecting the file's candidates.
- Speculative trial overlay states stay in memory and are no longer persisted to
  the on-disk analyzer cache (capped at 64 MiB).
- Prefix tokens separated from `.member` by an interior comment
  (`Foo /* why */ .bar`) stay prefixed so the comment is never silently deleted.
- Out-of-scope libraries encountered while checking `analyzer: exclude:` no
  longer throw from `contextFor` when they lie outside the discovered analysis
  contexts.
- Recovery grouping now groups candidates by their enclosing statement inside a
  function body rather than collapsing the entire function or class body into a
  single group.
- Upfront static pre-check now filters `@useResult` targets and unlicensed
  cross-class rebinds before any speculative analyzer resolve, and reads
  generated-file headers in 4 KiB chunks instead of loading entire files.

## 0.11.1 - 2026-10-16

### Fixed

- README: the factory-constructor example is `Border.all(width: 2)`.
  `BorderRadius.circular`, the example before, isn't a factory constructor.

### Changed

- The README opens with what the tool does, why to use it and a short example,
  and its code blocks fit pub.dev without scrolling sideways.

## 0.11.0 - 2026-10-15

### Breaking

- A run that skipped a file it should have processed exits 65, in every mode: a
  library with analysis errors, a package below language 3.10, a package with no
  package config entry, a part whose library does not exist, or a directory that
  could not be read. Before, such a run exited 0 with only a stderr warning, so
  `-n --set-exit-if-changed` passed while skipping files. A write failure still
  exits 74, ahead of 65.
- `analyzer: exclude:` in `analysis_options.yaml` is honoured by default: a file
  matching its own package's excludes is left alone. Unlike `dart analyze`, a
  parent package's excludes never reach a nested package (a parent's
  `exclude: [example/**]` does not hide an `example/` with its own
  `pubspec.yaml`). `--no-analyzer-excludes`
  (`Sanitizer(analyzerExcludes: false)`) processes them; they are listed in
  `SanitizeResult.excluded`.
- `--skip` entries must be `Type.member`, `prefix.Type.member` or `member`;
  anything else is a usage error (exit 64). Padding around the commas of a list
  is trimmed. `Sanitizer(skips: ...)` takes entries as given and throws an
  `ArgumentError` for any other shape, instead of splitting commas and trimming.
- `FileResult` takes `prunedImports` (`List<PrunedImport>`: line, URI,
  `library;` replacement, deleted or kept trailing comment) instead of a
  `removedImports` count, which is now a getter. The text report names every
  pruned import under its file (`1: import 'fit.dart' -> removed`), also in a
  file that converted sites of its own, together with any trailing comment
  deleted with it, a `library;` it left, or an `// ignore_for_file:` comment
  kept on the line; this replaces `pruned N orphaned import(s)`. JSON files
  carry the same as `prunedImports`.
- A `///` or `/** … */` doc comment counts as a generated banner only when it
  opens with the marker (`/// Generated file. Do not edit.`, as slang writes),
  and ends the banner either way. A handwritten library doc that mentions
  generated code is no longer skipped as generated.
- Directory walks skip a `build/` directory only at a package root, where
  Flutter writes its output; a `build/` directory of sources deeper in a package
  is processed.
- A set `DART_SDK` that is not a Dart SDK is an error (exit 69) instead of being
  ignored in favour of another SDK. `sdkPath()` returns null for it, and
  `Sanitizer.run` throws a `StateError` when no SDK is found instead of
  analyzing with an unspecified one.

### Added

- Every file left alone is reported. Generated files are counted on stderr, and
  listed with `--explain` and in JSON as `skippedGenerated`. A file named on the
  command line and skipped (generated or excluded) gets a warning saying why. A
  part whose library does not exist (`SanitizeResult.skippedOrphanParts`) and an
  unreadable directory (`SanitizeResult.unreadableDirectories`) get warnings
  too.
- A `--skip` entry that matched no site and an `--exclude` glob that matched no
  file get a warning (`SanitizeResult.unmatchedSkips`, `unmatchedExcludes`).
- `--explain` names the Dart SDK the run analyzes with.
- The JSON report carries `skippedWithErrors`, `skippedBelowFloor`,
  `skippedUnconfigured`, `skippedOrphanParts`, `unreadableDirectories`,
  `skippedGenerated`, `writeFailures`, `unmatchedSkips` and `unmatchedExcludes`.
- `SanitizeResult.hasSkips`, `Sanitizer.isSkipEntry`.

### Fixed

- Redirecting-factory signature comparisons ignore positional parameter names so
  forwarders whose positional parameter names differ from the target
  constructor's still convert.
- Reported lines and columns refer to the file as the run found it. A library
  processed after one of its parts, which had already pruned the library's
  imports, reported lines of that intermediate text instead.
- Expanded typed slots for licensed rebinds to include constructor field
  initializers, `yield`/`yield*`, index and binary operator operands, and
  compound assignment RHS, including across `??` RHS, `?element`, conditional
  map entries, and `FutureOr<T>`. Cascade targets, simple assignments, and
  unpinned generic arguments (typed by a type parameter of the called function
  or method, or of a class being constructed — an extension's type parameters
  are pinned by the receiver, so `check(x).equals(Fit.cover)` still converts)
  now stay prefixed in the static pre-check
  (`rebinds to Geo.all outside a typed slot` / `no context type`) so they cannot
  poison flow promotion or local type inference in later statements, without
  bisecting recovery waves across independent statements.
- Static viability and context-type propagation now distinguish selector chains
  from value-level wrappers (`(c ? Box.a : Box.b).self` and `switch (Fit.cover)`
  scrutinees report `no context type` upfront), use the operator parameter's
  context type for compound assignments (`v += .zero`), skip `@Type.member`
  metadata annotations and `new Type.named(...)` invocations, and handle
  whitespace/comments between `Type` and `.named(...)`.
- Restriction checks on licensed rebinds now also inspect annotations on the
  enclosing class/enum/extension type, allow `@visibleForTesting` under
  `integration_test/`, and allow `@protected` / `@visibleForTemplate` /
  `@visibleForOverriding` in their declaring library (or when a
  `@visibleForTesting` exemption also applies).
- Nested packages (such as `example/` with its own `pubspec.yaml`) get their own
  analysis context, language version and package config, and symlinked paths
  resolve their enclosing `pubspec.yaml` and `package_config.json` reliably.
- A dry run predicts the write exactly: each verified rewrite stays in the
  analyzer overlay for the rest of the run, so an import pruned only once an
  earlier file of the same library converted is reported by `--dry-run` too.
- Pruning the first import directive preserves any top-of-file doc comment or
  metadata annotation attached to it (emitting `library;` when no directive
  remains so the header does not attach to the first declaration), and strips
  trailing `//` comments on a pruned import line while preserving trailing
  `// ignore_for_file:` comments on their own line.
- Generated-file detection stops as soon as code follows `*/` on the same line
  as a closing block comment.
- When conversions in a part file would orphan an import in an off-limits
  library file, only the offending conversions in the part file are refused;
  other conversions in the part file still proceed.

## 0.10.0 - 2026-10-04

### Breaking

- `SanitizeResult.skippedBelowFloor` is keyed by
  `({String root, String version})`: the package root (the file's directory when
  no `pubspec.yaml` encloses it) and the `major.minor` language version.
- `Candidate` is no longer exported; it was an internal detail of the AST pass.
- `FileResult(path, sites, reverted, {removedImports})` takes a list of `Site`s;
  `converted` and `kept` are now getters derived from them and return the same
  strings as before.
- `Sanitizer.run` no longer throws when a file cannot be written. The conversion
  that needed it is dropped and recorded in `SanitizeResult.writeFailures`,
  which library callers must now check; the CLI exits 74.

### Added

- `--allow-errors` (`Sanitizer(allowErrors: true)`) also rewrites files whose
  library already has analysis errors.
- `--set-exit-if-changed` exits 1 when at least one site converted, or with
  `--dry-run` would convert, so `dotsan -n --set-exit-if-changed` can gate CI.
  Without `--dry-run` the files are still written, as with `dart format`.
- `--format=json` prints the report as one JSON document on stdout: `dryRun`,
  `files` (each with `path`, `removedImports` and `sites`), `converted`, `kept`,
  `skipListed` and `removedImports`. Each site has a 1-based `line` and
  `column`, `before`, `after` (or null) and `keptReason` (or null); kept sites
  appear only with `--explain`. Warnings stay on stderr.
- `Site` (exported): one reported site, with its 1-based position, `before`,
  `after` and `keptReason`; `FileResult.sites` lists them by line, then column.

### Changed

- The below-floor warning names the package root and its `pubspec.yaml`, one
  line per package and version, and mentions a `// @dart=` override as the other
  cause.
- A file whose library already has an error-severity diagnostic is skipped by
  default and listed on stderr (`SanitizeResult.skippedWithErrors`):
  verification cannot tell a rewrite's damage apart inside code that does not
  compile. Pass `--allow-errors` to process it anyway.
- `--skip=Type.member` also matches the declaring type, so `--skip=Fit.cover`
  keeps `m.Fit.cover` (an import prefix) and `Mode.cover` (a typedef of `Fit`)
  prefixed too.
- Report file lines show the path relative to the working directory when the
  file is inside it, else absolute (`FileResult.path` stays absolute).
- The report lists every file a run writes. A library pruned for one of its
  parts gets its own entry, in text and JSON, with its own `removedImports`, and
  with `sites: []` when it has no conversion of its own. `SanitizeResult.files`
  therefore no longer lists only files with a conversion, as 0.9.0's did.
- The agent skill directory is renamed to `skills/shorthand-sanitizer-dotsan/`
  (skill name `shorthand-sanitizer-dotsan`). Install it with
  `dart run skills@ get --package shorthand_sanitizer --agent claude --all`
  (name your agent with `--agent`; without it, a project with no agent directory
  yet gets nothing installed).

### Fixed

- Verification compares the whole library's diagnostics as a multiset across
  errors, warnings and infos. A duplicate of an existing error, or a new
  deprecation info, now keeps the site prefixed.
- A typedef that fixes type arguments (`typedef IntG = G<int>`) no longer
  converts: `IntG.of(1)` builds a `G<int>`, while `.of(1)` in a `G<num>` slot
  builds a `G<num>`. A same-element shorthand must now keep the site's static
  type, so these sites stay prefixed.
- Static types are compared by a library-qualified key, not by their displayed
  name. Two classes named `X` in different libraries both display as `X`, so
  `final G<b.X> g = AG.of(const a.X());` (with `typedef AG = G<a.X>`) became
  `.of(const a.X())` and built a `G<b.X>` instead of a `G<a.X>`. 0.9.0 had the
  same hole. The same key now decides typed slots and redirecting-factory
  signatures.
- A licensed rebind (a const alias or a redirecting-factory forwarder) converts
  only in a slot typed exactly as the rebind: an argument, a typed declaration,
  a return, a collection element or a parameter default. A cascade target
  (`Box.all(1)..log()`) or an assignment (`g = Box.all(2)`) observed the
  forwarder's wider static type and could dispatch another extension or lose a
  promotion; these sites now stay prefixed with
  `rebinds to Geo.all outside a typed slot`.
- A shorthand that resolves to a `@useResult` member (static method, getter or
  constructor, same element or licensed rebind) stays prefixed. `dart analyze`
  reports `unused_result` on every such shorthand, even where its value is used,
  but the bundled analyzer does not, so `Geo.make(x)` used to become `.make(x)`
  and gain a warning. 0.9.0 had the same hole.
- A licensed rebind is also refused when its target carries a use-restricting
  annotation the original lacks (`@visibleForTesting`, `@internal`,
  `@protected`, `@visibleForOverriding`, `@visibleOutsideTemplate`,
  `@doNotSubmit`, `@experimental`, `@Deprecated`), with the reason
  `rebinds to Geo.all, which is @visibleForTesting`. As in the SDK analyzer,
  `@internal` is allowed within its own package, and `@visibleForTesting` in its
  declaring library or under the package's `test/`. Before, `use(Box.all(1))`
  became `use(.all(1))` onto a `@visibleForTesting` forwarder. That adds an
  `invalid_use_of_visible_for_testing_member` warning, which `dart analyze`
  reports but the bundled analyzer missed.
- A package with no entry in the package config the analyzer used is skipped
  with a warning naming its root and asking to run `dart pub get` there
  (`SanitizeResult.skippedUnconfigured`). Before, a package without
  `dart pub get`, or an `example/` resolved only through its parent, was
  analyzed at the analyzer's default or the parent's language version and could
  be rewritten below the 3.10 floor. The version is never inferred from pubspec
  text.
- Rewriting a part now prunes the import it orphans in its library (or another
  part), and the pruned library is re-verified; if pruning would leave any
  diagnostic, nothing in that file converts and each site says
  `pruning its orphaned imports leaves …`. Before, the orphaned import stayed
  behind as a new `unused_import` warning.
- Generated-file detection skips a leading UTF-8 BOM, reads `/* … */`
  block-comment banners, and reads a banner of any length; before, it only
  looked at the first 1024 bytes of `//` lines.
- A rewrite keeps the file's UTF-8 BOM, in every unit it writes.
- Overlapping path arguments (`lib lib lib/.`, a file inside a directory also
  given, or one file reached through a symlink and directly) process each file
  once.
- A relative `--exclude` glob now matches a file reached through a symlinked
  path argument (macOS `/tmp` and `/var` are symlinks). The path is resolved
  before matching.
- A path argument that does not exist, or a file that is not a `.dart` file, is
  a usage error (exit 64) instead of a silent no-op.
- An invalid `--exclude` glob is a usage error (exit 64) instead of an unhandled
  exception.
- Windows: an installed `dotsan` (AOT, no `DART_SDK`) crashed looking up `dart`
  with `which`; it now uses `where` there and takes the first match. When no SDK
  is found at all, `dotsan` says so and exits 69.
- Pruning a part's orphaned import never edits a library file the run leaves
  alone: one that is `--exclude`d, has a generated header, or is not among the
  given paths. The part's sites stay prefixed instead, with the reason
  `pruning its orphaned imports would edit lib.dart, which is excluded`.
- A file `dotsan` cannot write (read-only, for example) is an error on stderr
  with exit code 74 instead of an unhandled `PathAccessException` that aborted
  the run. Each file's conversion, together with the imports it prunes elsewhere
  in its library, is written all or nothing: every target is checked as writable
  before the first write. Files converted earlier in the run, even in the same
  library, stay written. Library: `SanitizeResult.writeFailures`.
- With two imports of the same URI, pruning removes the one the rewrite orphaned
  and keeps the one you had already left unused.
- A library processed after one of its parts now sees the part's rewritten text.
  Each file is written while its overlay still holds the same text, so the
  analyzer no longer re-reads the pre-write disk and leaves an orphaned import
  behind in the library.

### Removed

- `.pubignore`: `.gitignore` already keeps editor and build directories out of
  the package, and pub never publishes dot-directories.

## 0.9.0

- `--explain` (`-e`) lists every site left prefixed after each file's
  conversions, each with its reason. Sites the static pre-check rules out before
  any resolve show `no context type`,
  `context type Color declares no static red` or
  `neither Foo nor a supertype declares static bar`. Sites the verify loop
  refuses show `rebinds to Base.a`, the analyzer's own error on the shorthand,
  or `introduces an error: …`; `skip-listed` sites say so. Files with nothing
  converted are listed too, and the summary gains `, N kept`. Library:
  `Sanitizer(explain: true)`, `FileResult.kept`, `SanitizeResult.keptCount`;
  without the flag, `files` still lists only files with a conversion. Point it
  at one file: a Flutter app keeps thousands of `Theme.of(context)`-style sites
  prefixed (8,067 on a 589-file app).

- `--exclude` globs: a leading `**/` now also matches zero directories, so
  `**/legacy/**` excludes a `legacy/` directory directly under the working
  directory, which it previously missed (`glob` ^2.2.0). Also requires
  `cli_util` ^0.6.0.

- Evaluated and declined: parallel analysis across isolates (`--jobs`). Every
  isolate loads its own SDK, Flutter and app element model. On a 589-file app, 4
  workers cut a warm run at best from 7.5 s to 5.2 s at twice the memory (2.1
  GB), and made a cold run slower (20.3 s → 24.6 s, 5.7 GB).

## 0.8.1

- README: the native install is now `dart install shorthand_sanitizer` (Dart
  3.10+), which compiles `dotsan` into its own bin directory. The hand-rolled
  recipe in the 0.5.0–0.6.0 READMEs compiled into `~/.pub-cache/bin`, and pub
  reads every file there as a text stub: a native binary in that directory fails
  **every** `dart pub global activate`/`deactivate`, for any package, with
  `Failed to decode data using encoding 'utf-8'` (0.5.1 scoped this to dotsan's
  own upgrade). If you used that recipe, run `rm ~/.pub-cache/bin/dotsan` before
  any other `dart pub global` command.

## 0.8.0

- Fix `EdgeInsets.all(16)`, `.symmetric(...)`, `.only(...)`, `.fromLTRB(...)`
  (and `BorderRadius.circular(8)`, `BorderRadius.all(...)`) never converting in
  a `padding:`/`margin:`/`borderRadius:` slot on Flutter ≥ 3.32 — the README's
  own headline example. The shorthand binds the slot type's forwarder
  (`const factory EdgeInsetsGeometry.all(double value) = EdgeInsets.all;`), a
  different element, so the verdict refused it. A redirecting factory passes its
  arguments through untouched, so the rebind is now accepted when the chain ends
  at the original constructor with the same formal parameters (named ones
  compared by name, not order). Forwarders with a body, with differing parameter
  types, or landing on another constructor still stay prefixed;
  `const EdgeInsets.symmetric(...)` becomes `const .symmetric(...)`.

- Performance: on a 514-file Flutter app a dry run drops from 35 s to 16 s, and
  to under 5 s with a warm cache, at a third of the peak memory. Sites that can
  never verify are ruled out before any resolve — `Theme.of(context).x` (the
  shorthand resolves `of` against the chain's context type), `Colors.red` in a
  `Color` slot (no supertype of the value declares `red`),
  `final size = MediaQuery.sizeOf(context)` (no context type), `throw`,
  `as`/`is`, interpolations, binary left operands. On Flutter code these were
  the bulk of the candidates, each costing a speculative resolve per recovery
  wave; every rule is a necessary condition only, what passes is still verified.
  Reverted counts include them. Also: doc-comment references are not sites, lint
  rules no longer run on speculative resolves, analysis contexts are located per
  root rather than per file.

- Linked element models (SDK, packages, the project's libraries) persist across
  runs under the user cache home (`~/Library/Caches/dotsan`,
  `$XDG_CACHE_HOME/dotsan`, `%LOCALAPPDATA%\dotsan`; 1 GiB, LRU). Linking
  dominates a first run; `--dry-run` then the real run, or the next project on
  the same SDK, finds them ready. Content-keyed, safe to delete.

- Sites starved by a doomed neighbour in an earlier statement now convert:
  `final theme = Theme.of(context)` never converts, but applying it
  speculatively made `theme` an invalid type and took every later
  `theme.copyWith(side: BorderSide.none)` down across the statement boundary the
  recovery pass relies on. Never applying it keeps the rest resolving.

## 0.7.0

- Fix nested arguments never converting in files where **every** outer call is
  context-less — e.g. a design-token file of inferred
  `static const brXs = BorderRadius.all(Radius.circular(xs));` fields reported 0
  sites. Round one drops all candidates (the context-less outer starves its own
  argument of a context type), and the recovery pass refused to run without at
  least one verified conversion as a base. It now recovers from an empty base —
  the original file trivially resolves — so the inner `Radius.circular` sites
  convert while the outers correctly stay prefixed.

- Adopt `package:cli_util` (`cli_logging`): a TTY-only `analyzing` spinner with
  elapsed time while the analyzer resolves — piped stdout stays byte-identical,
  since the non-ANSI `Progress` fallback would print into the parseable report —
  and the language-version warning now renders its `warning:` token yellow when
  stderr is an ANSI terminal. Evaluated and declined the rest of the package:
  `sdkPath` is the resolvedExecutable step alone (would regress AOT and
  Flutter-shim runs the hand-rolled locator handles), `BaseDirectories` has no
  config to home, `cli_components` is interactive-only.

- Performance: directory traversal prunes hidden and `build/` trees instead of
  listing then filtering; recovery skips redundant analyzer resolves when a wave
  yields no winners; constant lookups are memoized and the resolved SDK path
  cached; synthetic `Enum.values` accesses are pre-filtered instead of collected
  and reverted.

## 0.6.0

- CLI ported to `package:args`: short flags `-v` (`--version`), `-h` (`--help`),
  `-n` (`--dry-run`); generated, aligned usage; unknown options fail with exit
  64 and the usage instead of a bare error. `--skip`/`--exclude` now also accept
  repeated occurrences in addition to comma lists.

## 0.5.1

- README: correct the AOT upgrade recipe — `pub global activate`/`deactivate`
  refuse a foreign binary at the shim path
  (`Failed to decode data using encoding 'utf-8'`), so upgrading requires
  `rm ~/.pub-cache/bin/dotsan` first; 0.5.0 wrongly claimed activate rewrites
  the shim in place.

## 0.5.0

- `dotsan` with no path arguments now scans every conventional root directory
  that exists — `lib`, `bin`, `test`, `example`, `tool`, `integration_test`,
  `benchmark` — instead of only `lib`, and exits 64 when none exist.
- Warn when files are skipped because their package's language version predates
  3.10 (dot shorthands' floor), counted per version. Previously such a run
  reported an ordinary "converted 0 site(s)", indistinguishable from having
  nothing to convert.
- Generated-file detection now requires the marker inside the **leading comment
  block** (word-boundary match on `generated code/file/by`, `auto-generated`),
  instead of `generat` anywhere in the first 300 bytes — a file whose opening
  doc comment merely mentions generation is no longer skipped.
- Recovery pass groups co-failed candidates by enclosing statement: type
  inference cannot cross a statement boundary, so one re-resolve now retries one
  candidate per group instead of one per round — fewer analyzer passes on files
  with many collisions.
- README: the AOT install recipe now compiles over the `~/.pub-cache/bin/dotsan`
  shim (no `<version>` placeholder, no extra `PATH` directory), so a later
  `dart pub global activate` can never leave a stale binary shadowing the
  upgrade.

- Convert a rebind onto a `static const` **alias** of the original —
  `Alignment.topCenter` in an `AlignmentGeometry` slot now becomes `.topCenter`.
  The shorthand binds a different element (`AlignmentGeometry.topCenter`), but
  const canonicalization makes it the identical object, so the rewrite is
  observably a no-op. Const-value identity is the oracle; it still refuses
  non-const forwarders (`EdgeInsetsGeometry.all` allocates), same-valued
  constants of a different type (`AlignmentDirectional.center` vs
  `Alignment.center`), and aliases declared in the file being rewritten.

## 0.4.0

- Not documented.

## 0.3.1

- Fix `dotsan --version` reporting a stale version — the hardcoded CLI constant
  had drifted from `pubspec.yaml`. A test now pins the two together so it cannot
  drift again.
- Harden `PropertyAccess` collection with the receiver-position guard
  `PrefixedIdentifier` already had: `Type.staticGetter.member` keeps its prefix
  instead of being collected and reverted downstream.

## 0.3.0

- Convert statics reached through an import prefix (`p.Type.member`) and through
  a type alias (`typedef Alias = Type; Alias.member`) — the target's element is
  resolved past the prefix/alias to the underlying `InterfaceElement` before
  collecting.
- Convert static getters and fields accessed as a `PropertyAccess`
  (`prefix.Type.staticGetter`), not just `PrefixedIdentifier` and
  method-invocation forms.
- Static-method collection accepts any resolvable target expression, not only a
  bare `SimpleIdentifier`, so prefixed and aliased receivers
  (`p.Type.staticMethod(...)`) convert.

## 0.2.0

- Prune imports the rewrite orphans: dropping a `Type` prefix can leave the
  import that supplied `Type` with no remaining referent. The final verified
  resolve is the oracle — any `unused_import`/`unnecessary_import` it reports
  that the original file did not is a self-inflicted orphan whose directive is
  removed. Imports the file already left unused are untouched.
- `dotsan` reports pruned imports in its summary;
  `SanitizeResult.removedImportCount` / `FileResult.removedImports` expose the
  count.

## 0.1.0

- Initial release: type-resolved `Type.member` → `.member` batch codemod,
  shipped as the `dotsan` executable.
- Element-identity verification — unwitnessed contexts, sibling-namespace
  members (`Colors.red` in a `Color` slot), `Enum.values`, forwarder rebinds
  (`EdgeInsets.all` in geometry slots), and silent same-name rebinds all revert.
- Enum values, static getters/fields/methods, named/factory/const constructors;
  operator expressions split per-operand (`Pad.all(1) + .only(2)`).
- `--dry-run`, `--skip=Type.member|member`, `--exclude=globs`,
  `--include-generated`, `--version`.
- Generated files detected by leading-comment marker (build_runner, FlutterFire,
  pigeon, protoc, slang) — handwritten double-extension files like
  `*.preview.dart` are sanitized normally.
- AOT-friendly SDK discovery (`DART_SDK` → executable → `dart` on PATH / Flutter
  shim).
