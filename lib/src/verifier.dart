part of 'sanitizer.dart';

/// Fallback reason for a candidate that only ever failed as part of a set.
const _unverified = 'not verifiable alongside the other rewrites';

/// Overlay modification stamps, rising across every file of every run: a
/// path overlaid by one file and restored by another never repeats a stamp.
var _stamp = 0;

/// The verify-and-narrow pipeline for a whole library batch: apply every
/// candidate across all in-scope units of [library] at once, read the verdict
/// off the single rewritten resolve, drop what it convicts, then re-offer what
/// a broken neighbour may merely have starved.
final class _LibrarySanitizer({
  required final AnalysisContext context,
  required final OverlayResourceProvider overlay,
  required final RunByteStore byteStore,
  required final _PathResolver resolver,
  required final ResolvedLibraryResult library,
  required final List<_UnitPlan> unitPlans,
  required final bool dryRun,
  required final Map<String, String> verified,
  required final String? Function(String path) offLimits,
  required final SanitizeResult result,
  required final String? Function(String path) packageRootOf,
  required final String Function(String unitPath) scopePathOf,
}) {
  /// Every diagnostic of [library] before the rewrite, counted per key. A
  /// rewrite may add none.
  final Map<_DiagKey, int> baseline = _census(library);

  /// Imports already unused (or unnecessary) before the rewrite: the user's
  /// to keep, so only orphans the rewrite newly creates get pruned.
  final Set<_ImportIssue> _userImportIssues = _importIssuesOf(library);
  final _constCache = <(String, String, String), DartObject?>{};

  /// A `part` the analyzer could not make a unit of may still use an import
  /// that looks orphaned, so nothing is pruned.
  final bool _hasPartWithoutUnit = library.units.any(
    (u) => u.libraryFragment.partIncludes.any(
      (part) => part.uri is! DirectiveUriWithUnit,
    ),
  );

  final List<_Candidate> allCandidates = [
    for (final plan in unitPlans) ...plan.candidates,
  ]..sort(_byOffset);

  /// Candidates still in the running; once [_clean] is set, exactly the ones
  /// it converts.
  List<_Candidate> _active = [for (final plan in unitPlans) ...plan.candidates]
    ..sort(_byOffset);
  final _dropped = <_Candidate>[];
  _LibraryRewritten? _clean;
  ResolvedLibraryResult? _cleanLibrary;

  /// The latest verdict's reason for each refused candidate.
  final _why = <_Candidate, String>{};

  /// Non-culprit hoist siblings temporarily sidelined because a partner in the
  /// same collection literal dropped below the 2-element threshold.
  final _hoistPartners = <_LiteralHoist, Set<_Candidate>>{};

  /// Directive edits to apply on write, per unit path of [library].
  var _orphanCuts = const <String, List<_DirectiveCut>>{};

  final _overlaid = <String, String>{};
  final _installKeys = <String, Set<String>>{};
  Set<String> _writtenKeys = const {};

  Future<List<FileResult>> run() async {
    Map<String, String>? texts;
    try {
      if (await _converge()) await _recover();
      texts = await _finalize();
      // Written while the overlays still hold the same text: removing them
      // first would have the analyzer re-read the pre-write disk.
      if (texts != null && !dryRun) {
        final failure = replaceFiles({
          for (final MapEntry(key: path, value: text) in texts.entries)
            path: (
              analyzed:
                  library.unitWithPath(path)?.content ??
                  (throw StateError('$path is not a unit of its library')),
              text: text,
            ),
        });
        if (failure case (:final path, :final error)) {
          final failScope = scopePathOf(path);
          final authorFiles = {
            for (final c in _active) c.scopePath,
            if (_active.isEmpty) ?unitPlans.firstOrNull?.scopePath,
          };
          for (final authorFile
              in authorFiles.isEmpty ? [failScope] : authorFiles) {
            result.writeFailures.add((
              file: authorFile,
              path: failScope,
              error: error,
            ));
          }
          _refuseAllForPath(failScope, error);
          texts = null;
        }
      }
      if (texts != null) {
        byteStore.promote(_writtenKeys, toDisk: !dryRun);
      }
    } finally {
      // Unconditional: an overlay holds speculative text, so bailing out with
      // it still installed leaks an unverified rewrite into every file
      // resolved after it in the same context. Verified texts stay in the
      // overlay so later libraries reuse the warm session.
      var changed = false;
      for (final MapEntry(key: path, value: currentOverlay)
          in _overlaid.entries) {
        if (texts?[path] case final text?) verified[path] = text;
        if (verified[path] case final text?) {
          if (currentOverlay != text) {
            overlay.setOverlay(
              path,
              content: text,
              modificationStamp: ++_stamp,
            );
            context.changeFile(path);
            changed = true;
          }
        } else {
          overlay.removeOverlay(path);
          context.changeFile(path);
          changed = true;
        }
      }
      if (changed) await context.applyPendingFileChanges();
      byteStore.clearSpeculative();
    }

    final converted = texts == null ? const <_Candidate>[] : _active;
    final cuts = texts == null
        ? const <String, List<_DirectiveCut>>{}
        : _orphanCuts;
    final done = converted.toSet();

    final withSites = <FileResult>[];
    final pruneOnly = <FileResult>[];
    final planByUnit = {for (final p in unitPlans) p.unitPath: p};

    for (final plan in unitPlans) {
      final unitConverted = [
        for (final c in converted)
          if (c.unitPath == plan.unitPath) c,
      ];
      final unitHoists = {for (final c in unitConverted) ?c.hoist};
      final edits = [
        for (final h in unitHoists)
          (
            start: h.insertOffset,
            end: h.insertOffset,
            length: h.replacement.length,
          ),
        for (final c in unitConverted)
          (
            start: c.deleteStart,
            end: c.deleteEnd,
            length: c.replacement.length,
          ),
      ];
      final locate = plan.original.lineInfo.getLocation;
      final unitKept = switch (plan.kept) {
        null => null,
        final kept => [
          ...kept,
          for (final c in plan.candidates)
            if (!done.contains(c))
              (
                offset: c.deleteStart,
                display: c.display,
                reason: _why[c] ?? _unverified,
              ),
        ],
      };
      final sites = [
        for (final c in unitConverted)
          _siteAt(locate, c.deleteStart, c.display, after: '.${c.memberName}'),
        if (unitKept != null) ..._keptSites(locate, unitKept),
      ];
      final unitPruned = [
        for (final cut in cuts[plan.unitPath] ?? const <_DirectiveCut>[])
          cut.info(locate(_unapply(edits, cut.keyword)).lineNumber),
      ];
      final hoisted = [
        for (final h in unitHoists)
          _hoistedTypeAt(locate, h.insertOffset, h.replacement),
      ];
      final revertedCount =
          plan.candidates.where((c) => !done.contains(c)).length +
          plan.unviable;
      result._reverted += revertedCount;
      if (sites.isNotEmpty || plan.kept != null && unitPruned.isNotEmpty) {
        withSites.add(
          .new(
            plan.scopePath,
            sites,
            revertedCount,
            prunedImports: unitPruned,
            hoistedTypes: hoisted,
          ),
        );
      } else if (unitPruned.isNotEmpty) {
        pruneOnly.add(
          .new(
            plan.scopePath,
            const [],
            revertedCount,
            prunedImports: unitPruned,
          ),
        );
      }
    }

    for (final unit in library.units) {
      if (planByUnit.containsKey(unit.path)) continue;
      if (cuts[unit.path] case final pruned? when pruned.isNotEmpty) {
        final reported = [
          for (final cut in pruned)
            cut.info(unit.lineInfo.getLocation(cut.keyword).lineNumber),
        ];
        pruneOnly.add(
          .new(scopePathOf(unit.path), const [], 0, prunedImports: reported),
        );
      }
    }

    return [...withSites, ...pruneOnly];
  }

  /// Narrows [_active] to a set that verifies clean, if one exists. Returns
  /// false when the speculative text stopped resolving at all.
  Future<bool> _converge() async {
    while (_active.isNotEmpty) {
      final a = await _attempt(_active);
      if (a == null) return false;
      if (a.isClean) {
        _accept(a);
        return true;
      }
      if (a.culprits.isNotEmpty) {
        final groupCounts = <(String, int), int>{};
        for (final c in _active) {
          groupCounts.update(c.groupKey, (n) => n + 1, ifAbsent: () => 1);
        }
        for (final c in a.culprits) {
          if ((groupCounts[c.groupKey] ?? 0) > 1) _dropped.add(c);
        }
        _active = _pruneLonelyHoists([
          for (final c in _active)
            if (!a.culprits.contains(c)) c,
        ], savePartners: true);
        continue;
      }
      final (:set, :clean) = await _largestClean(_active, initialAttempt: a);
      if (set.isEmpty || clean != null) {
        _active = set;
        if (clean != null) _accept(clean);
        return true;
      }
      if (set.length < _active.length) {
        _active = set;
        continue;
      }
      final chunks = _chunksOf(set);
      if (chunks.length < 2) {
        _dropped.addAll(set);
        _active = const [];
        continue;
      }
      final mid = chunks.length ~/ 2;
      _dropped.addAll(chunks.sublist(0, mid).expand((c) => c));
      _active = chunks.sublist(mid).expand((c) => c).toList();
    }
    return true;
  }

  List<List<_Candidate>> _chunksOf(List<_Candidate> set) {
    final chunks = <List<_Candidate>>[];
    final byHoist = <_LiteralHoist, List<_Candidate>>{};
    for (final c in set) {
      if (c.hoist case final h?) {
        final group = byHoist[h];
        if (group == null) {
          final fresh = [c];
          byHoist[h] = fresh;
          chunks.add(fresh);
        } else {
          group.add(c);
        }
      } else {
        chunks.add([c]);
      }
    }
    return chunks;
  }

  List<_Candidate> _pruneLonelyHoists(
    List<_Candidate> list, {
    bool savePartners = false,
  }) {
    final counts = <_LiteralHoist, int>{};
    for (final c in list) {
      if (c.hoist case final h?) {
        counts.update(h, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    if (counts.values.every((n) => n >= 2)) return list;
    final kept = <_Candidate>[];
    for (final c in list) {
      if (c.hoist case final h? when (counts[h] ?? 0) < 2) {
        _why[c] ??= 'no context type';
        if (savePartners) (_hoistPartners[h] ??= {}).add(c);
      } else {
        kept.add(c);
      }
    }
    return kept;
  }

  /// Largest subset of [rawSet] that verifies clean.
  Future<({List<_Candidate> set, _Attempt? clean})> _largestClean(
    List<_Candidate> rawSet, {
    _Attempt? initialAttempt,
  }) async {
    final set = _pruneLonelyHoists(rawSet);
    if (set.isEmpty) return (set: set, clean: null);
    final a = set.length == rawSet.length && initialAttempt != null
        ? initialAttempt
        : await _attempt(set);
    if (a == null) return (set: const <_Candidate>[], clean: null);
    if (a.isClean) return (set: set, clean: a);
    final firstHoist = set.first.hoist;
    final singleHoist =
        firstHoist != null && set.every((c) => identical(c.hoist, firstHoist));
    if (set.length == 1 || (singleHoist && set.length == 2)) {
      if (a.stray case final stray?) {
        for (final c in set) {
          _why[c] = 'introduces $stray';
        }
      }
      return (set: const <_Candidate>[], clean: null);
    }
    if (singleHoist) {
      return (set: await _largestCleanSingleHoist(set, a.stray), clean: null);
    }
    final chunks = _chunksOf(set);
    final mid = chunks.length ~/ 2;
    final left = await _largestClean([
      for (final ch in chunks.sublist(0, mid)) ...ch,
    ]);
    final right = await _largestClean([
      for (final ch in chunks.sublist(mid)) ...ch,
    ]);
    return (set: [...left.set, ...right.set], clean: null);
  }

  Future<List<_Candidate>> _largestCleanSingleHoist(
    List<_Candidate> set,
    String? outerStray,
  ) async {
    final clean = await _findCleanHoistSubset(set, alreadyTried: true);
    if (clean.isEmpty) {
      if (outerStray != null) {
        for (final c in set) {
          _why[c] ??= 'introduces $outerStray';
        }
      }
      return const [];
    }
    final cleanSet = clean.toSet();
    final remaining = [
      for (final c in set)
        if (!cleanSet.contains(c)) c,
    ];
    return await _expandHoistAnchor(
      clean,
      remaining,
      knownDirtyLength: set.length,
      fallbackStray: outerStray,
    );
  }

  Future<List<_Candidate>> _findCleanHoistSubset(
    List<_Candidate> sub, {
    bool alreadyTried = false,
  }) async {
    if (sub.length < 2) return const [];
    if (!alreadyTried) {
      final a = await _attempt(sub);
      if (a == null) return const [];
      if (a.isClean) return sub;
    }
    if (sub.length == 2) return const [];
    if (sub.length == 3) {
      for (final pair in [
        [sub[1], sub[2]],
        [sub[0], sub[2]],
        [sub[0], sub[1]],
      ]) {
        final pa = await _attempt(pair);
        if (pa != null && pa.isClean) return pair;
      }
      return const [];
    }
    final mid = sub.length ~/ 2;
    final left = await _findCleanHoistSubset(sub.sublist(0, mid));
    if (left.isNotEmpty) return left;
    return await _findCleanHoistSubset(sub.sublist(mid));
  }

  Future<List<_Candidate>> _expandHoistAnchor(
    List<_Candidate> anchor,
    List<_Candidate> candidates, {
    required int knownDirtyLength,
    required String? fallbackStray,
  }) async {
    if (candidates.isEmpty) return anchor;
    var dirtyLen = knownDirtyLength;
    var stray = fallbackStray;
    if (anchor.length + candidates.length < dirtyLen) {
      final trial = [...anchor, ...candidates]..sort(_byOffset);
      final a = await _attempt(trial);
      if (a == null) return anchor;
      if (a.isClean) return trial;
      dirtyLen = trial.length;
      stray = a.stray ?? stray;
    }
    if (candidates.length == 1) {
      if (stray != null) _why[candidates.single] = 'introduces $stray';
      return anchor;
    }
    final mid = candidates.length ~/ 2;
    final withLeft = await _expandHoistAnchor(
      anchor,
      candidates.sublist(0, mid),
      knownDirtyLength: dirtyLen,
      fallbackStray: stray,
    );
    return await _expandHoistAnchor(
      withLeft,
      candidates.sublist(mid),
      knownDirtyLength: dirtyLen,
      fallbackStray: stray,
    );
  }

  /// Re-offers the dropped candidates: one may have been unresolvable only
  /// because a broken neighbour in the same statement starved it of a context
  /// type. Candidates under different [_Candidate.groupKey]s cannot interact,
  /// so a whole wave across all units of the library is judged at once,
  /// bisecting if a wave introduces a cross-statement diagnostic.
  Future<void> _recover() async {
    Future<bool> offer(List<List<_Candidate>> chunks) async {
      if (chunks.isEmpty) return true;
      final offered = <_Candidate>{};
      for (final chunk in chunks) {
        for (final c in chunk) {
          offered.add(c);
          if (c.hoist case final h?) {
            if (_hoistPartners[h] case final partners?) {
              offered.addAll(partners);
            }
          }
        }
      }
      final trial = _pruneLonelyHoists(
        {..._active, ...offered}.toList()..sort(_byOffset),
      );
      if (trial.length == _active.length) return true;

      Future<bool> split(
        List<List<_Candidate>> parts, {
        String? stray,
        Set<_Candidate> culprits = const {},
      }) async {
        if (parts.length >= 2) {
          final mid = parts.length ~/ 2;
          if (!await offer(parts.sublist(0, mid))) return false;
          return await offer(parts.sublist(mid));
        }
        if (stray != null && trial.length != allCandidates.length) {
          for (final c in parts.single) {
            if (!culprits.contains(c)) _why[c] = '$_unverified: $stray';
          }
        }
        return true;
      }

      if (trial.length == allCandidates.length) {
        return await split(chunks);
      }

      final a = await _attempt(trial);
      if (a == null) return false;
      if (a.isClean) {
        _active = trial;
        for (final c in _active) {
          if (c.hoist case final h?) _hoistPartners[h]?.remove(c);
        }
        _accept(a);
        return true;
      }
      if (a.culprits.isEmpty) {
        return await split(chunks, stray: a.stray);
      }
      final regained = _pruneLonelyHoists([
        for (final c in trial)
          if (!a.culprits.contains(c)) c,
      ]);
      if (regained.length > _active.length) {
        final settled = await _attempt(regained);
        if (settled == null) return false;
        if (settled.isClean) {
          _active = regained;
          for (final c in _active) {
            if (c.hoist case final h?) _hoistPartners[h]?.remove(c);
          }
          _accept(settled);
          return true;
        }
        if (settled.culprits.isEmpty) {
          final remaining = [
            for (final chunk in chunks)
              [
                for (final c in chunk)
                  if (!a.culprits.contains(c)) c,
              ],
          ].where((chunk) => chunk.isNotEmpty).toList();
          if (remaining.isEmpty) return true;
          return await split(
            remaining,
            stray: settled.stray,
            culprits: a.culprits,
          );
        }
      }
      return true;
    }

    var pending = _dropped;
    while (pending.isNotEmpty) {
      final activeHoists = {
        for (final c in _active) ?c.hoist,
        for (final MapEntry(:key, :value) in _hoistPartners.entries)
          if (value.isNotEmpty) key,
      };
      final seen = <(String, int)>{};
      final unanchoredHoists = <_LiteralHoist>{};
      final wave = <_Candidate>[];
      final rest = <_Candidate>[];
      for (final c in pending) {
        final h = c.hoist;
        final joinUnanchored = h != null && unanchoredHoists.contains(h);
        if (joinUnanchored || seen.add(c.groupKey)) {
          wave.add(c);
          if (h != null && !activeHoists.contains(h)) unanchoredHoists.add(h);
        } else {
          rest.add(c);
        }
      }
      pending = rest;
      if (!await offer(_chunksOf(wave))) break;
    }
  }

  void _accept(_Attempt a) {
    _clean = a.rewritten;
    _cleanLibrary = a.library;
    _writtenKeys = a.cacheKeys;
    _orphanCuts = _hasPartWithoutUnit
        ? const {}
        : _orphanRanges(a.library, _userImportIssues);
  }

  /// The texts to write — [_clean] and every unit losing an orphaned import,
  /// pruned — or null when nothing converts. Pruning is re-verified: if the
  /// pruned library gains any diagnostic, nothing converts.
  Future<Map<String, String>?> _finalize() async {
    if (!await _dropOffLimitsOrphans()) return null;
    final clean = _clean;
    if (clean == null || _active.isEmpty) return null;
    final activeUnits = {for (final c in _active) c.unitPath};
    final texts = {
      for (final MapEntry(key: path, value: text) in clean.texts.entries)
        if (activeUnits.contains(path)) path: text,
    };
    if (_orphanCuts.isEmpty) return texts;

    for (final MapEntry(key: path, value: cuts) in _orphanCuts.entries) {
      final base =
          texts[path] ??
          clean.texts[path] ??
          library.unitWithPath(path)?.content;
      if (base != null) texts[path] = _stripRanges(base, cuts);
    }
    byteStore.beginWave();
    final changedPaths = <String>[];
    for (final plan in unitPlans) {
      final path = plan.unitPath;
      if (_overlay(
        path,
        texts[path] ?? clean.texts[path] ?? plan.original.content,
        plan.original.content,
      )) {
        changedPaths.add(path);
      }
    }
    for (final MapEntry(key: path, value: text) in texts.entries) {
      if (!unitPlans.any((p) => p.unitPath == path)) {
        if (_overlay(path, text, library.unitWithPath(path)?.content)) {
          changedPaths.add(path);
        }
      }
    }
    await context.applyPendingFileChanges();
    final check = await context.currentSession.getResolvedLibraryContaining(
      unitPlans.first.unitPath,
    );
    final keys = byteStore.endWave();
    for (final path in changedPaths) {
      _installKeys[path] = keys;
    }
    final stray = check is ResolvedLibraryResult
        ? _firstNew(check, (_, _) => false)
        : null;
    if (check is ResolvedLibraryResult && stray == null) {
      _writtenKeys = {
        ...keys,
        for (final path in _overlaid.keys) ...?_installKeys[path],
      };
      return texts;
    }

    final leaves = stray == null ? 'an unresolvable library' : _describe(stray);
    _refuseAll('pruning its orphaned imports leaves $leaves');
    return null;
  }

  /// Drops candidates whose conversion orphans an import in an [offLimits]
  /// unit, re-verifying the remaining set. Returns false when no convertible
  /// subset remains.
  Future<bool> _dropOffLimitsOrphans() async {
    while (_clean != null && _active.isNotEmpty && _orphanCuts.isNotEmpty) {
      var retried = false;
      for (final path in _orphanCuts.keys) {
        if (offLimits(path) case final why?) {
          final offenders = _offLimitsOffenders(
            _cleanLibrary?.unitWithPath(path),
          );
          String reasonFor(_Candidate c) {
            final shown = p.relative(
              scopePathOf(path),
              from: p.dirname(c.scopePath),
            );
            return 'pruning its orphaned imports would edit $shown, '
                'which is $why';
          }

          if (offenders.isEmpty || offenders.length == _active.length) {
            for (final c in _active) {
              _why[c] = reasonFor(c);
            }
            _active = [];
            return false;
          }
          for (final c in offenders) {
            _why[c] = reasonFor(c);
          }
          _active = _pruneLonelyHoists([
            for (final c in _active)
              if (!offenders.contains(c)) c,
          ]);
          if (_active.isEmpty) return false;
          final retry = await _attempt(_active);
          if (retry == null || !retry.isClean) {
            for (final c in _active) {
              _why[c] = reasonFor(c);
            }
            _active = [];
            return false;
          }
          _accept(retry);
          retried = true;
          break;
        }
      }
      if (!retried) return true;
    }
    return _clean != null && _active.isNotEmpty;
  }

  Set<_Candidate> _offLimitsOffenders(ResolvedUnitResult? checkUnit) {
    if (checkUnit == null) return const {};
    const shownPrefix = '$_unusedShownNameCode:';
    final offenders = <_Candidate>{};
    for (final d in checkUnit.diagnostics) {
      if (_importIssueOf(checkUnit, d) case (_, final idx, final code)
          when !_userImportIssues.contains((checkUnit.path, idx, code))) {
        final directive = checkUnit.unit.directives[idx];
        if (directive is! ImportDirective) continue;
        final shownName = code.startsWith(shownPrefix)
            ? code.substring(shownPrefix.length)
            : null;
        final expectedOwner = switch ((shownName, directive.prefix)) {
          (final name?, final prefix?) => '${prefix.name}.$name',
          (final name?, null) => name,
          (null, _) => null,
        };
        for (final c in _active) {
          if (expectedOwner != null && c.owner != expectedOwner) continue;
          if (directive.libraryImport?.namespace.get2(c.owner) != null) {
            offenders.add(c);
          }
        }
      }
    }
    return offenders;
  }

  void _refuseAll(String reason) {
    for (final c in _active) {
      _why[c] = reason;
    }
    _active = [];
  }

  void _refuseAllForPath(String failedPath, String error) {
    for (final c in _active) {
      final shown = p.relative(failedPath, from: p.dirname(c.scopePath));
      _why[c] = 'cannot write $shown: $error';
    }
    _active = [];
  }

  bool _overlay(String path, String text, [String? originalContent]) {
    final current = _overlaid[path] ?? originalContent;
    if (current == text) return false;
    overlay.setOverlay(path, content: text, modificationStamp: ++_stamp);
    _overlaid[path] = text;
    context.changeFile(path);
    return true;
  }

  /// Rewrites all units in [unitPlans] with [set] applied and resolves the
  /// library once.
  Future<_Attempt?> _attempt(List<_Candidate> set) async {
    final rewritten = _apply(set);
    byteStore.beginWave();
    final changedPaths = <String>[];
    for (final plan in unitPlans) {
      if (_overlay(
        plan.unitPath,
        rewritten.texts[plan.unitPath] ?? plan.original.content,
        plan.original.content,
      )) {
        changedPaths.add(plan.unitPath);
      }
    }
    await context.applyPendingFileChanges();
    final check = await context.currentSession.getResolvedLibraryContaining(
      unitPlans.first.unitPath,
    );
    final keys = byteStore.endWave();
    for (final path in changedPaths) {
      _installKeys[path] = keys;
    }
    if (check is! ResolvedLibraryResult) return null;
    return await _verdict(
      rewritten,
      check,
      cacheKeys: {
        ...keys,
        for (final path in _overlaid.keys) ...?_installKeys[path],
      },
    );
  }

  _LibraryRewritten _apply(List<_Candidate> set) {
    final byUnit = <String, List<_Candidate>>{};
    final hoistCounts = <_LiteralHoist, int>{};
    for (final c in set) {
      (byUnit[c.unitPath] ??= []).add(c);
      if (c.hoist case final h?) {
        hoistCounts.update(h, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final hoistsByUnit = <String, List<_LiteralHoist>>{};
    for (final MapEntry(key: h, value: count) in hoistCounts.entries) {
      if (count >= 2) (hoistsByUnit[h.unitPath] ??= []).add(h);
    }
    final texts = <String, String>{};
    final newOffsets = <_Candidate, int>{};
    final newHoistBrackets = <_LiteralHoist, int>{};
    for (final plan in unitPlans) {
      final unitSet = byUnit[plan.unitPath];
      final content = plan.original.content;
      if (unitSet == null || unitSet.isEmpty) {
        texts[plan.unitPath] = content;
        continue;
      }
      unitSet.sort(_byOffset);
      final unitHoists = hoistsByUnit[plan.unitPath] ?? const <_LiteralHoist>[];
      if (unitHoists.length > 1) {
        unitHoists.sort((a, b) => a.insertOffset.compareTo(b.insertOffset));
      }
      final buffer = StringBuffer();
      var cursor = 0;
      var delta = 0;
      var hi = 0;
      var ci = 0;
      while (hi < unitHoists.length || ci < unitSet.length) {
        if (hi < unitHoists.length &&
            (ci >= unitSet.length ||
                unitHoists[hi].insertOffset <= unitSet[ci].deleteStart)) {
          final h = unitHoists[hi++];
          buffer
            ..write(content.substring(cursor, h.insertOffset))
            ..write(h.replacement);
          newHoistBrackets[h] = h.insertOffset + delta + h.replacement.length;
          delta += h.replacement.length;
          cursor = h.insertOffset;
        } else {
          final c = unitSet[ci++];
          buffer
            ..write(content.substring(cursor, c.deleteStart))
            ..write(c.replacement);
          newOffsets[c] = c.deleteStart + delta;
          delta += c.replacement.length - (c.deleteEnd - c.deleteStart);
          cursor = c.deleteEnd;
        }
      }
      buffer.write(content.substring(cursor));
      texts[plan.unitPath] = buffer.toString();
    }
    return .new(texts, newOffsets, newHoistBrackets);
  }

  /// Node-level verdict on an applied set across all units in [unitPlans].
  Future<_Attempt> _verdict(
    _LibraryRewritten rewritten,
    ResolvedLibraryResult checkLib, {
    required Set<String> cacheKeys,
  }) async {
    final activeUnitPaths = {
      for (final c in rewritten.newOffsets.keys) c.unitPath,
    };
    final indices = <String, _ShorthandIndex>{};
    final unitsByPath = <String, ResolvedUnitResult>{};
    for (final unitPath in activeUnitPaths) {
      final unit = checkLib.unitWithPath(unitPath);
      if (unit != null) {
        unitsByPath[unitPath] = unit;
        final idx = _ShorthandIndex(
          targetHoistBrackets: {
            for (final MapEntry(key: hoist, value: bracket)
                in rewritten.newHoistBrackets.entries)
              if (hoist.unitPath == unitPath) bracket,
          },
        );
        unit.unit.accept(idx);
        indices[unitPath] = idx;
      }
    }
    final selfUri = checkLib.element.uri.toString();

    final shorthandOffsetsByUnit = <String, Set<int>>{};
    for (final MapEntry(key: c, value: offset)
        in rewritten.newOffsets.entries) {
      (shorthandOffsetsByUnit[c.unitPath] ??= {}).add(offset);
    }

    final failedHoistReasons = <_LiteralHoist, String>{};
    for (final MapEntry(key: hoist, value: bracketOffset)
        in rewritten.newHoistBrackets.entries) {
      final idx = indices[hoist.unitPath];
      final actual = idx?.literalTypesByBracket[bracketOffset];
      if (actual != hoist.expectedStaticType) {
        failedHoistReasons[hoist] = 'changes the collection static type';
      } else if (!_hoistElementsMatch(
        hoist.expectedElementTypes,
        idx?.literalElementsByBracket[bracketOffset],
        shorthandOffsetsByUnit[hoist.unitPath],
      )) {
        failedHoistReasons[hoist] = 'changes an element static type';
      }
    }

    final culprits = <_Candidate>{};
    for (final MapEntry(key: candidate, value: offset)
        in rewritten.newOffsets.entries) {
      if (candidate.hoist case final h?) {
        if (failedHoistReasons[h] case final reason?) {
          culprits.add(candidate);
          _why[candidate] = reason;
          continue;
        }
      }
      final checkUnit = unitsByPath[candidate.unitPath];
      final shorthands = indices[candidate.unitPath];
      if (checkUnit == null || shorthands == null) {
        culprits.add(candidate);
        continue;
      }
      final resolved = shorthands.byOffset[offset];
      if (resolved == null || resolved.libraryUri == null) {
        culprits.add(candidate);
        _why[candidate] =
            _errorOn(checkUnit, offset, candidate.memberName) ??
            'the shorthand does not resolve';
      } else if (resolved.useResult) {
        culprits.add(candidate);
        _why[candidate] =
            'resolves to a @useResult member, whose shorthand dart analyze '
            'reports as unused';
      } else if (resolved.matches(candidate)) {
        if (resolved.staticType != candidate.staticType) {
          culprits.add(candidate);
          final to = resolved.shownType == candidate.shownType
              ? 'a different ${resolved.shownType}'
              : resolved.shownType;
          _why[candidate] =
              'changes the static type from ${candidate.shownType} to $to';
        } else if (candidate.typeArgTypes != null &&
            resolved.typeArgTypes != null &&
            resolved.typeArgTypes != candidate.typeArgTypes) {
          culprits.add(candidate);
          _why[candidate] = 'pruning type arguments changes the inferred type';
        }
      } else {
        final target = [?resolved.containerName, resolved.memberName].join('.');
        final typeArgsMatch =
            candidate.typeArgTypes == null ||
            resolved.typeArgTypes == null ||
            resolved.typeArgTypes == candidate.typeArgTypes;
        final licensed =
            typeArgsMatch &&
            (resolved.forwardsTo(candidate) ||
                await _isConstAlias(
                  candidate,
                  resolved,
                  selfUri,
                  candidate.unitPath,
                ));
        final inSlot =
            candidate.typedSlot != null &&
            candidate.typedSlot == resolved.staticType;
        final gained = resolved.restrictions
            .difference(candidate.restrictions)
            .where((r) => !_mayUse(r, resolved, selfUri, candidate.scopePath))
            .toList();
        if (!licensed || !inSlot || gained.isNotEmpty) {
          culprits.add(candidate);
          _why[candidate] = switch ((licensed, inSlot)) {
            (false, _) => 'rebinds to $target',
            (true, false) => 'rebinds to $target outside a typed slot',
            (true, true) => 'rebinds to $target, which is ${gained.join(', ')}',
          };
        }
      }
    }

    final stray = culprits.isEmpty
        ? _firstNew(checkLib, (_, d) => _isExcusedImportDiagnostic(d))
        : null;
    return .new(
      rewritten,
      checkLib,
      culprits,
      stray: stray == null ? null : _describe(stray),
      cacheKeys: cacheKeys,
    );
  }

  Diagnostic? _firstNew(
    ResolvedLibraryResult lib,
    bool Function(String path, Diagnostic d) excused,
  ) {
    final seen = <_DiagKey, int>{};
    final inScopePaths = {for (final p in unitPlans) p.unitPath};
    for (final unit in [
      ...lib.units.where((u) => inScopePaths.contains(u.path)),
      ...lib.units.where((u) => !inScopePaths.contains(u.path)),
    ]) {
      for (final d in _byPosition(unit.diagnostics)) {
        if (excused(unit.path, d)) continue;
        final key = _keyOf(unit.path, d);
        final count = seen.update(key, (n) => n + 1, ifAbsent: () => 1);
        if (count > (baseline[key] ?? 0)) return d;
      }
    }
    return null;
  }

  bool _mayUse(
    String annotation,
    _ResolvedShorthand target,
    String selfUri,
    String file,
  ) {
    final root = packageRootOf(file);
    return switch (annotation) {
      '@internal' => switch ((root, target.libraryPath)) {
        (final root?, final path?) => switch (packageRootOf(path)) {
          final other? => resolver.real(other) == resolver.real(root),
          null => false,
        },
        _ => false,
      },
      '@visibleForTesting' =>
        target.libraryUri == selfUri ||
            (root != null &&
                (p.isWithin(p.join(root, 'test'), file) ||
                    p.isWithin(p.join(root, 'integration_test'), file))),
      '@protected' || '@visibleForTemplate' =>
        target.libraryUri == selfUri ||
            (target.restrictions.contains('@visibleForTesting') &&
                _mayUse('@visibleForTesting', target, selfUri, file)),
      '@visibleForOverriding' => target.libraryUri == selfUri,
      _ => false,
    };
  }

  Future<bool> _isConstAlias(
    _Candidate candidate,
    _ResolvedShorthand resolved,
    String selfUri,
    String unitPath,
  ) async {
    if (candidate.libraryUri == selfUri ||
        resolved.libraryUri == selfUri ||
        resolved.libraryPath == unitPath) {
      return false;
    }

    final before = await _constantOf(
      candidate.libraryUri,
      candidate.containerName,
      candidate.memberName,
    );
    if (before == null || !before.hasKnownValue) return false;

    final after = await _constantOf(
      resolved.libraryUri,
      resolved.containerName,
      resolved.memberName,
    );
    return after != null && after.hasKnownValue && before == after;
  }

  Future<DartObject?> _constantOf(
    String? uri,
    String? container,
    String member,
  ) async {
    if (uri == null || container == null) return null;
    final key = (uri, container, member);
    if (_constCache.containsKey(key)) return _constCache[key];

    final lib = await context.currentSession.getLibraryByUri(uri);
    if (lib is! LibraryElementResult) return _constCache[key] = null;
    final holder =
        lib.element.getClass(container) ??
        lib.element.getEnum(container) ??
        lib.element.getMixin(container) ??
        lib.element.getExtensionType(container);
    return _constCache[key] = holder?.getField(member)?.computeConstantValue();
  }
}

/// The analyzer's error on the shorthand head `.member` whose `.` sits at
/// [offset] in [check] — why that shorthand failed, in the analyzer's words.
String? _errorOn(ResolvedUnitResult check, int offset, String member) {
  final end = offset + 1 + member.length;
  for (final d in check.diagnostics) {
    if (d.severity == .error &&
        d.offset < end &&
        d.offset + d.length > offset) {
      return _sentence(d.message);
    }
  }
  return null;
}

String _describe(Diagnostic d) =>
    '${switch (d.severity) {
      .error => 'an error',
      .warning => 'a warning',
      .info => 'an info',
    }}: ${_sentence(d.message)}';

String _sentence(String message) =>
    message.endsWith('.') ? message.substring(0, message.length - 1) : message;

final class _ShorthandIndex({required final Set<int> targetHoistBrackets})
    extends RecursiveAstVisitor<void> {
  final byOffset = <int, _ResolvedShorthand>{};
  final literalTypesByBracket = <int, String?>{};
  final literalElementsByBracket = <int, List<_HoistExprSig>>{};

  @override
  void visitListLiteral(ListLiteral node) {
    final offset = node.leftBracket.offset;
    if (targetHoistBrackets.contains(offset)) {
      final type = node.staticType;
      literalTypesByBracket[offset] = type == null ? null : _typeKey(type);
      literalElementsByBracket[offset] = _hoistElementSignatures(node);
    }
    super.visitListLiteral(node);
  }

  @override
  void visitSetOrMapLiteral(SetOrMapLiteral node) {
    final offset = node.leftBracket.offset;
    if (targetHoistBrackets.contains(offset)) {
      final type = node.staticType;
      literalTypesByBracket[offset] = type == null ? null : _typeKey(type);
      if (node.isSet) {
        literalElementsByBracket[offset] = _hoistElementSignatures(node);
      }
    }
    super.visitSetOrMapLiteral(node);
  }

  void _add(
    int offset,
    String memberName,
    Element? element,
    DartType? type, {
    List<DartType>? typeArgTypes,
  }) {
    byOffset[offset] = .new(
      memberName,
      element?.enclosingElement?.displayName,
      element?.library?.uri.toString(),
      redirectTarget: element is ConstructorElement
          ? _redirectTargetOf(element)
          : null,
      typeArgTypes: typeArgTypes?.map(_typeKey).join(', '),
      staticType: type == null ? null : _typeKey(type),
      shownType: type?.getDisplayString(),
      restrictions: _restrictionsOf(element),
      useResult: _holdersOf(element).any((e) => e.metadata.hasUseResult),
      libraryPath: element?.library?.firstFragment.source.fullName,
    );
  }

  static _ResolvedShorthand? _redirectTargetOf(ConstructorElement entry) {
    final params = _parametersOf(entry);
    final seen = <ConstructorElement>{};
    var cur = entry;
    while (cur.isFactory) {
      final next = cur.redirectedConstructor;
      if (next == null) break;
      if (!seen.add(cur.baseElement)) return null;
      cur = next;
      if (_parametersOf(cur) != params) return null;
    }
    if (identical(cur, entry)) return null;
    final targetName = cur.name;
    return .new(
      targetName == null || targetName.isEmpty ? 'new' : targetName,
      cur.enclosingElement.displayName,
      cur.library.uri.toString(),
      signature: '${_typeKey(cur.returnType)}$params',
    );
  }

  @override
  void visitDotShorthandPropertyAccess(DotShorthandPropertyAccess node) {
    _add(
      node.period.offset,
      node.propertyName.name,
      node.propertyName.element,
      node.staticType,
    );
    super.visitDotShorthandPropertyAccess(node);
  }

  @override
  void visitDotShorthandInvocation(DotShorthandInvocation node) {
    _add(
      node.period.offset,
      node.memberName.name,
      node.memberName.element,
      node.staticType,
      typeArgTypes: node.typeArgumentTypes,
    );
    super.visitDotShorthandInvocation(node);
  }

  @override
  void visitDotShorthandConstructorInvocation(
    DotShorthandConstructorInvocation node,
  ) {
    _add(
      node.period.offset,
      node.constructorName.name,
      node.constructorName.element,
      node.staticType,
    );
    super.visitDotShorthandConstructorInvocation(node);
  }
}
