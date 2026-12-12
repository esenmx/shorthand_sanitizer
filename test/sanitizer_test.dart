import 'dart:io';

import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:shorthand_sanitizer/shorthand_sanitizer.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Writes [source] beside [files] into a fresh package, sanitizes it, and
/// returns the resulting content (unchanged content when nothing converted).
Future<String> sanitize(
  String source, {
  Map<String, String> files = const {},
  Set<String> skips = const {},
}) async {
  final file = write(fixture('fixture', files), 'lib/case.dart', source);
  final result = await Sanitizer(skips: skips).run([file.path]);
  // A fixture with an analysis error is skipped whole: the assertion would
  // pass without testing anything.
  check(because: 'fixture has errors', result.skippedWithErrors).isEmpty;
  return file.readAsStringSync();
}

/// `Dep` appears in a consumer only as the prefix of `Dep.instance`, in a
/// slot Sink's parameter witnesses: the rewrite orphans dep.dart's import.
const orphaning = {
  'lib/dep.dart': '''
class Dep {
  const Dep._();
  static const Dep instance = Dep._();
}
''',
  'lib/sink.dart': '''
import 'dep.dart';
class Sink {
  Sink(this.d);
  final Dep d;
}
''',
};

void main() {
  test('enum values convert at witnessed slots', () async {
    final out = await sanitize('''
enum Fit { cover, contain }
Fit pick(bool b) => b ? Fit.cover : Fit.contain;
void use(Fit f) {}
void main() {
  use(Fit.cover);
  final Fit f = switch (1) { 1 => Fit.cover, _ => Fit.contain };
  if (f == Fit.contain) return;
}
''');
    check(out).not(.it()..contains('Fit.cover'));
    check(out).not(.it()..contains('Fit.contain'));
    check(out).contains('b ? .cover : .contain');
    check(out).contains('use(.cover)');
    check(out).contains('1 => .cover');
    check(out).contains('== .contain');
  });

  test(
    'static const fields, getters, methods, named/factory ctors convert',
    () async {
      final out = await sanitize(r'''
class Insets {
  const Insets.all(this.v);
  factory Insets.zeroed() => const Insets.all(0);
  final double v;
  static const Insets zero = Insets.all(0);
  static Insets get unit => const Insets.all(1);
  static Insets parse(String s) => Insets.all(double.parse(s));
}
void main() {
  final Insets a = Insets.all(4);
  final Insets z = Insets.zero;
  final Insets u = Insets.unit;
  final Insets p = Insets.parse('2');
  final Insets f = Insets.zeroed();
  print('$a $z $u $p $f');
}
''');
      check(out).contains('final Insets a = .all(4)');
      check(out).contains('final Insets z = .zero');
      check(out).contains('final Insets u = .unit');
      check(out).contains("final Insets p = .parse('2')");
      check(out).contains('final Insets f = .zeroed()');
      check(out).contains('static const Insets zero = .all(0)');
      // explicit `const` before the ctor — the shorthand node starts at `const`
      check(out).contains('static Insets get unit => const .all(1)');
      check(out).contains('factory Insets.zeroed() => const .all(0)');
    },
  );

  test('nested args convert when every outer ctor is context-less', () async {
    // Token-file shape: every declaration is an inferred `static const`
    // wrapping a nested ctor. Round one drops all candidates — the
    // context-less outer starves its own argument — so only a recovery
    // pass that runs from an empty verified base can rescue the inners.
    final out = await sanitize('''
class Item {
  const Item.named(this.v);
  final int v;
}
class Wrap {
  const Wrap.all(Item item) : first = item;
  final Item first;
}
class Tokens {
  static const a = Wrap.all(Item.named(1));
  static const b = Wrap.all(Item.named(2));
}
''');
    check(out).contains('static const a = Wrap.all(.named(1))');
    check(out).contains('static const b = Wrap.all(.named(2))');
  });

  test('unwitnessed contexts stay prefixed', () async {
    const source = r'''
enum Fit { cover, contain }
void main() {
  final Object o = Fit.cover;
  final list = [Fit.cover];
  print('$o $list');
}
''';
    final out = await sanitize(source);
    check(out).contains('final Object o = Fit.cover');
    check(out).contains('[Fit.cover]');
  });

  test(
    'member on sibling namespace stays prefixed (Colors.red analog)',
    () async {
      const source = '''
class Color {
  const Color(this.v);
  final int v;
}
class Palette {
  static const Color red = Color(1);
}
void main() {
  const Color c = Palette.red;
  print(c);
}
''';
      final out = await sanitize(source);
      check(out).contains('const Color c = Palette.red');
    },
  );

  test(
    'silent rebind to same-named static on context type is refused',
    () async {
      const source = '''
class Base {
  const Base.id(this.tag);
  final String tag;
  static const Base a = Base.id('base');
}
class Sub extends Base {
  const Sub.id() : super.id('sub');
  static const Sub a = Sub.id();
}
void main() {
  const Base x = Sub.a;
  print(x.tag);
}
''';
      final out = await sanitize(source);
      // `.a` compiles but resolves to Base.a — a different constant. Must stay.
      check(out).contains('const Base x = Sub.a');
    },
  );

  test('Enum.values never converts — context is List, not the enum', () async {
    const source = '''
enum Fit { cover, contain }
List<Fit> all() => Fit.values;
void main() {
  for (final f in Fit.values) {
    print(f);
  }
  final List<Fit> l = Fit.values;
  print(all() == l);
}
''';
    final out = await sanitize(source);
    check('Fit.values'.allMatches(out).length).equals(3);
  });

  test(
    'operator +: LHS keeps prefix (no context), RHS argument converts',
    () async {
      const source = '''
class Pad {
  const Pad.all(this.v);
  const Pad.only(this.v);
  final double v;
  Pad operator +(Pad other) => Pad.all(v + other.v);
}
void main() {
  final Pad p = Pad.all(1) + Pad.only(2);
  print(p.v);
}
''';
      final out = await sanitize(source);
      check(out).contains('final Pad p = Pad.all(1) + .only(2)');
      check(out).contains('=> .all(v + other.v)'); // return-typed body converts
    },
  );

  test(
    'redirecting-factory forwarder is accepted (EdgeInsetsGeometry analog)',
    () async {
      const source = '''
abstract class Geo {
  const factory Geo.all(double v) = Box.all;
  const factory Geo.sym({double h, double v}) = Box.sym;
}
class Box implements Geo {
  const Box.all(this.v) : h = 0;
  const Box.sym({this.h = 0, this.v = 0});
  final double h;
  final double v;
}
class Pad {
  const Pad(this.g);
  final Geo g;
}
void take(Geo g) {}
void main() {
  take(Box.all(1));
  take(const Box.sym(h: 4));
  const Pad(Box.sym(v: 2));
}
''';
      final out = await sanitize(source);
      // `.all(1)` binds Geo.all, which forwards the call untouched to
      // Box.all — same object, same defaults.
      check(out).contains('take(.all(1))');
      check(out).contains('take(const .sym(h: 4))');
      check(out).contains('const Pad(.sym(v: 2))');
    },
  );

  test(
    'forwarder declaring named parameters in another order is accepted',
    () async {
      const source = '''
abstract class Geo {
  const factory Geo.only({double l, double r, double t, double b}) = Box.only;
}
class Box implements Geo {
  const Box.only({this.l = 0, this.t = 0, this.r = 0, this.b = 0});
  final double l;
  final double t;
  final double r;
  final double b;
}
void take(Geo g) {}
void main() => take(Box.only(l: 1));
''';
      final out = await sanitize(source);
      check(out).contains('take(.only(l: 1))');
    },
  );

  test('forwarder whose parameter types differ is refused', () async {
    const source = '''
abstract class Geo {
  const factory Geo.all(double v) = Box.all;
}
class Box implements Geo {
  const Box.all(this.v);
  final num v;
}
void take(Geo g) {}
void main() => take(Box.all(1));
''';
    final out = await sanitize(source);
    // Through Geo.all the literal `1` is typed double, not int.
    check(out).contains('take(Box.all(1))');
  });

  test('forwarder with a body, not a redirect, is refused', () async {
    const source = '''
abstract class Geo {
  factory Geo.all(double v) => Box.all(v);
}
class Box implements Geo {
  const Box.all(this.v);
  final double v;
}
void take(Geo g) {}
void main() => take(Box.all(1));
''';
    final out = await sanitize(source);
    check(out).contains('take(Box.all(1))');
  });

  test('forwarder onto a different constructor is refused', () async {
    const source = '''
abstract class Geo {
  const factory Geo.all(double v) = Box.other;
}
class Box implements Geo {
  const Box.all(this.v);
  const Box.other(this.v);
  final double v;
}
void take(Geo g) {}
void main() => take(Box.all(1));
''';
    final out = await sanitize(source);
    check(out).contains('take(Box.all(1))');
  });

  test('prunes an import the dropped prefix orphaned', () async {
    final file = write(fixture('prune', orphaning), 'lib/consumer.dart', '''
import 'dep.dart';
import 'sink.dart';
final sink = Sink(Dep.instance);
''');
    final result = await Sanitizer().run([file.path]);
    final out = file.readAsStringSync();
    check(out).contains('Sink(.instance)');
    check(out).not(.it()..contains("import 'dep.dart';"));
    check(out).contains("import 'sink.dart';"); // still used, kept
    check(result.removedImportCount).equals(1);
  });

  test('leaves a pre-existing unused import alone', () async {
    // dep2.dart stays used (Box), so nothing is orphaned; dart:async is unused
    // before we touch anything (the user's, not ours) — it must survive.
    final pkg = fixture('unused', {});
    write(pkg, 'lib/dep2.dart', '''
class Dep2 {
  const Dep2._();
  static const Dep2 instance = Dep2._();
}
class Box {
  Box(this.d);
  final Dep2 d;
}
''');
    final file = write(pkg, 'lib/consumer2.dart', '''
import 'dart:async';
import 'dep2.dart';
final box = Box(Dep2.instance);
''');
    await Sanitizer().run([file.path]);
    final out = file.readAsStringSync();
    check(out).contains('Box(.instance)');
    check(out).contains("import 'dart:async';"); // pre-existing unused, kept
  });

  group('isGenerated', () {
    // The leading comment decides; the file name proves nothing.
    for (final (description, name, header, generated) in [
      (
        'a build_runner marker counts',
        'm.g.dart',
        '// GENERATED CODE - DO NOT MODIFY BY HAND\n',
        true,
      ),
      (
        'a FlutterFire marker on a single-dot name counts',
        'firebase_options.dart',
        '// File generated by FlutterFire CLI.\n',
        true,
      ),
      (
        'a handwritten *.preview.dart is not generated',
        'page.preview.dart',
        "import 'page.dart';\n",
        false,
      ),
      (
        'prose about regeneration is not a marker',
        'foot_slab.dart',
        '// The foot slab regenerates its tear line when the tint changes.\n',
        false,
      ),
      (
        'a marker below a directive describes code, not the file',
        'runner.dart',
        "import 'dart:io';\n\n"
            '// GENERATED CODE - DO NOT MODIFY BY HAND\n'
            'const template = 1;\n',
        false,
      ),
      (
        'a protoc marker past an empty comment line counts',
        'm.pb.dart',
        '//\n// Generated code. Do not modify.\n',
        true,
      ),
      (
        'a pigeon marker counts',
        'p.g.dart',
        '// Autogenerated from Pigeon (v9.2.5).\n',
        true,
      ),
      (
        'a doc banner past a license block counts',
        'strings.g.dart',
        '// Copyright 2026\n\n/// Generated file. Do not edit.\n',
        true,
      ),
      (
        'SS-11 a marker after a block comment and code is not one',
        'ss11_code.dart',
        "/* header */ import 'dart:core';\n"
            '// GENERATED CODE - DO NOT MODIFY\n',
        false,
      ),
      (
        'SS-B7 a marker behind a BOM counts',
        'bom.g.dart',
        '\uFEFF// GENERATED CODE - DO NOT MODIFY BY HAND\n',
        true,
      ),
      (
        'SS-B7 a marker in a block comment counts',
        'block.g.dart',
        '/* GENERATED CODE - DO NOT MODIFY BY HAND */\n',
        true,
      ),
      (
        'SS-B7 a marker past a long license counts',
        'late.g.dart',
        '${'// Licensed under the Apache License, Version 2.0.\n' * 120}'
            '// GENERATED CODE - DO NOT MODIFY BY HAND\n',
        true,
      ),
      (
        'AU-2 a library doc that mentions generated code is not a banner',
        'doc_gen.dart',
        '/// Helpers for reading generated code from protoc.\nlibrary;\n',
        false,
      ),
      (
        'AU-2 a doc banner that opens with the marker counts (slang)',
        'strings.g.dart',
        '/// Generated file. Do not edit.\n///\n/// Source: lib/i18n\n'
            '// ignore_for_file: type=lint\n',
        true,
      ),
      for (final banner in [
        '// DO NOT EDIT. This is code generated via package:intl/x.dart',
        '// This is code generated via package:intl/generate_localized.dart',
        '// automatically generated',
        '// Automatically generated file. DO NOT MODIFY',
        '// This file is automatically generated. DO NOT EDIT.',
        '// This file was generated using a tool and should not be edited.',
        '// THIS FILE IS AUTO GENERATED. DO NOT EDIT.',
        '// This is a generated file - do not edit.',
        '// This is an auto-generated file.',
        '// Code generated by protoc-gen-dart. DO NOT EDIT.',
        '// Mocks generated by Mockito 5.4.6 from annotations',
        '// AUTO GENERATED FILE, DO NOT EDIT.',
        '// AUTO-GENERATED',
        '// @generated by protoc',
        '// Generated from schema.graphql',
        '// ***** GENERATED CODE *****',
        '// DO NOT MODIFY - generated by build.dart',
        '/*\n * Copyright 2026\n * Generated by build.dart\n */',
        '/// Autogenerated from Pigeon (v9.2.5).',
        '/**\n * Generated by build.dart\n */',
        "// Don't modify this file by hand! It's generated by tool/generate.dart.",
        '// BEGIN GENERATED CODE - DO NOT MODIFY BY HAND',
        '// Do not edit this file. It is generated by tool/generate.dart.',
        '// WARNING: This file is auto-generated.',
        '// NOTE: generated by tool/generate.dart',
        '// Do not edit by hand. The code is generated from data in the spec.',
        '/// DO NOT MODIFY BY HAND, Generated by version_gen',
        '///\n/// Generated file. Do not edit.',
        '// This is a generated file (see the discoveryapis_generator project).',
        '// This is an auto-generated file (see the generator).',
        '// This is an autogenerated file (see the generator).',
        '// This is an automatically generated file (see the generator).',
        '// This is generated code that should not be edited.',
        '// GENERATED FILE — do not edit',
        '// GENERATED CODE – do not edit',
        '// GENERATED CODE DO NOT EDIT',
        '// Code generated using SVG Painter package',
        '// Generated with protoc',
        '// Generated via protoc',
        '// Generated using protoc',
        '// Generated automatically',
        '// Generated code by protoc',
        '// Generated!',
        '// Generated:',
        '// Generated;',
        '// Generated, do not edit',
        '// ==== GENERATED CODE ====',
        '// ---- GENERATED CODE ----',
        '// <auto-generated />',
        '// @generated',
        '// NOTE - generated by build.dart',
        "// Dont edit. It's generated by build.dart",
        '// Don’t edit this! It’s generated by build.dart',
        '// Do not modify, generated by build.dart',
        '// Do not edit: generated by build.dart',
        '// Do not edit this. It was generated by build.dart',
        '// Do not edit this. The file is generated by build.dart',
        '// This code was generated, keep out',
        '// This file has been generated, keep out',
        '// This is generated.',
        '// file generated by build.dart',
        '// Copyright 2026.\n// generated by build.dart',
        '// Long header ended with a blank line\n\n// generated by build.dart',
        '// Long header ended with an empty comment\n//\n// generated by build.dart',
        '# generated by build.dart',
        '// ====\n// generated by build.dart',
        '// ---\n// generated by build.dart',
        '// ignore_for_file: type=lint\n// generated by build.dart',
        '// ignore: type=lint\n// generated by build.dart',
        '// dart format off\n// generated by build.dart',
        '// coverage:ignore-file\n// generated by build.dart',
        '// SPDX-License-Identifier: MIT\n// generated by build.dart',
        '// @dart=3.10\n// generated by build.dart',
        '#!/usr/bin/env dart\n// generated by build.dart',
        '// -*- mode: dart -*-\n// generated by build.dart',
        '/// Date/time symbols\n// DO NOT EDIT. This file is autogenerated.',
        '/// Helpers.\n/// More helpers.\n// Generated by build.dart',
      ])
        (
          'a real banner counts: ${banner.replaceAll('\n', ' ')}',
          'banner.dart',
          '$banner\n',
          true,
        ),
      for (final prose in [
        '// See the generated file for the schema.',
        '// Keeps the generated code in sync with the schema.',
        '// Tokens generated by the server are opaque.',
        '// This file wraps generated code.',
        '// This file is not generated.',
        '// This is a generated token.',
        '// Generated tokens are opaque.',
        '// Not auto-generated: edit freely.',
        '// Do not edit without reading the generated code.',
        '/* Uses code generated by protoc. */',
        '/**\n * Wraps pigeons.\n * Generated by build.dart\n */',
        '/// See the generated file.',
        '// It is generated by the auth service.',
        '// The token comes from the server.\n// It is generated on login.',
        '// Note that generated code is excluded.',
        '// Warning: tokens are generated by the server.',
        '// Beginning with generated code is a mistake.',
        '///\n/// Helpers for reading generated code.',
        '// Tests for the parser\n// generated from the grammar.',
        '// - generated code in lib/gen',
        '// * generated code in lib/gen',
        '// + generated code in lib/gen',
        '// - generated by protoc',
        '// * generated by protoc',
        '// + generated by protoc',
        '/* ...\n * generated by protoc. */',
        '// Note: generated code is excluded from coverage.',
        '// Generated, then cached, tokens are opaque.',
        '/// Generated code helpers.',
        '/**\n * Generated code helpers.\n */',
        '// Generated-tokens are opaque.',
        '// Regenerated by the nightly job.',
        '// generated.dart holds the constants',
        '// Generated.swift has the constants',
        '// Generated:foo holds the constants',
        '/// Helpers.\n/// Generated by build.dart',
        '// Copyright 2026 ACME\n// generated by a contractor',
      ])
        (
          'prose is not a banner: ${prose.replaceAll('\n', ' ')}',
          'prose.dart',
          '$prose\n',
          false,
        ),
    ]) {
      test(description, () {
        final dir = fixture('generated', {'lib/$name': header}, pubGet: false);
        check(Sanitizer.isGenerated(p.join(dir.path, 'lib', name)))
            .equals(generated);
      });
    }
  });

  test('handwritten *.preview.dart files are sanitized', () async {
    final file = write(fixture('preview', {}), 'lib/card.preview.dart', '''
enum Fit { cover, contain }
Fit preview() => Fit.cover;
''');
    await Sanitizer().run([file.path]);
    check(file.readAsStringSync()).contains('=> .cover');
  });

  test('--exclude globs and generated headers keep files untouched', () async {
    const source = '''
enum Fit { cover }
Fit f() => Fit.cover;
''';
    final pkg = fixture('excludes', {});
    final excluded = write(pkg, 'lib/firebase_options.dart', source);
    final generated = write(
      pkg,
      'lib/options.dart',
      '// File generated by FlutterFire CLI.\n$source',
    );
    final normal = write(pkg, 'lib/normal_case.dart', source);
    final sanitizer = Sanitizer(excludes: ['firebase_options.dart']);
    await sanitizer.run([excluded.path, generated.path, normal.path]);
    check(excluded.readAsStringSync()).contains('Fit.cover');
    check(generated.readAsStringSync()).contains('Fit.cover');
    check(normal.readAsStringSync()).contains('=> .cover');
  });

  test('sanitized output keeps compiling and means the same thing', () async {
    final pkg = fixture('roundtrip', {});
    final file = write(pkg, 'lib/roundtrip.dart', r'''
enum Fit { cover, contain }
class Insets {
  const Insets.all(this.v);
  final double v;
  static const Insets zero = Insets.all(0);
}
String render() {
  final Insets a = Insets.all(4);
  final Insets z = Insets.zero;
  final Fit f = Fit.cover;
  final Object o = Fit.contain;
  return '${a.v} ${z.v} $f $o';
}
void main() => print(render());
''');
    final before = Process.runSync('dart', [
      'run',
      file.path,
    ], workingDirectory: pkg.path);
    check(because: '${before.stderr}', before.exitCode).equals(0);
    await Sanitizer().run([file.path]);
    final after = Process.runSync('dart', [
      'run',
      file.path,
    ], workingDirectory: pkg.path);
    check(because: '${after.stderr}', after.exitCode).equals(0);
    check(after.stdout).equals(before.stdout);
  });

  test('abstract interface class static const converts', () async {
    final out = await sanitize('''
abstract interface class TextScaler {
  static const TextScaler noScaling = _NoScalingTextScaler();
}
class _NoScalingTextScaler implements TextScaler {
  const _NoScalingTextScaler();
}
void main() {
  const TextScaler ts = TextScaler.noScaling;
  print(ts);
}
''');
    check(out).contains('const TextScaler ts = .noScaling;');
  });

  test('static const on prefixed-imported class converts', () async {
    const scaler = '''
class Scaler {
  const Scaler.all();
  static const Scaler noScaling = Scaler.all();
}
''';
    final out = await sanitize(
      '''
import 'dep_class.dart' as p;
void main() {
  const p.Scaler ts = p.Scaler.noScaling;
  print(ts);
}
''',
      files: {'lib/dep_class.dart': scaler},
    );
    check(out).contains('const p.Scaler ts = .noScaling;');
  });

  test('static method on prefixed-imported class converts', () async {
    const scaler = '''
class Scaler {
  const Scaler.all();
  static Scaler scale(double v) => Scaler.all();
}
''';
    final out = await sanitize(
      '''
import 'dep_class2.dart' as p;
void main() {
  final p.Scaler ts = p.Scaler.scale(5);
  print(ts);
}
''',
      files: {'lib/dep_class2.dart': scaler},
    );
    check(out).contains('final p.Scaler ts = .scale(5);');
  });

  test('static const on type alias / typedef converts', () async {
    final out = await sanitize('''
class BaseScaler {
  const BaseScaler.all();
  static const BaseScaler noScaling = BaseScaler.all();
}
typedef Scaler = BaseScaler;
void main() {
  const Scaler ts = Scaler.noScaling;
  print(ts);
}
''');
    check(out).contains('const Scaler ts = .noScaling;');
  });

  group('rebind onto a const alias', () {
    // `Geo` mirrors Flutter's AlignmentGeometry: it re-declares its subtype's
    // constants as its own (`topCenter`, `center`) and forwards a factory
    // (`all`). A `Geo` slot therefore binds every shorthand to `Geo`, never to
    // the `Align`/`Directional` the source names.
    const geometry = {
      'lib/geometry.dart': '''
abstract class Geo {
  static const Geo topCenter = Align.topCenter;
  static const Geo center = Align.center;
  static final Geo lazy = Align.lazy;
  static Geo all(double v) => Align.all(v);
}
class Align implements Geo {
  const Align(this.v);
  final double v;
  static const Align topCenter = Align(0);
  static const Align center = Align(5);
  static const Align lazy = Align(7);
  static Align all(double v) => Align(v);
}
class Directional implements Geo {
  const Directional(this.v);
  final double v;
  static const Directional center = Directional(5);
}
''',
    };

    test(
      'const alias converts — canonicalization makes it the same object',
      () async {
        final out = await sanitize('''
import 'geometry.dart';
void main() {
  const Geo g = Align.topCenter;
  print(g);
}
''', files: geometry);
        check(out).contains('const Geo g = .topCenter;');
      },
    );

    test('non-const forwarder stays prefixed', () async {
      final out = await sanitize('''
import 'geometry.dart';
void main() {
  final Geo g = Align.all(3);
  print(g);
}
''', files: geometry);
      // `.all(3)` binds Geo.all, which allocates a fresh instance — no
      // constant value, so nothing proves the two equivalent.
      check(out).contains('final Geo g = Align.all(3);');
    });

    test('non-const `static final` alias stays prefixed', () async {
      final out = await sanitize('''
import 'geometry.dart';
void main() {
  final Geo g = Align.lazy;
  print(g);
}
''', files: geometry);
      // Geo.lazy is `final`, not `const` — no compile-time value, so both
      // sides being the same object is unprovable even though they are.
      check(out).contains('final Geo g = Align.lazy;');
    });

    test('same-valued constant of another type stays prefixed', () async {
      final out = await sanitize('''
import 'geometry.dart';
void main() {
  const Geo g = Directional.center;
  print(g);
}
''', files: geometry);
      // Directional(5) and Geo.center's Align(5) carry identical field state;
      // only their type tells them apart, and it must.
      check(out).contains('const Geo g = Directional.center;');
    });

    test('alias declared in the file under rewrite stays prefixed', () async {
      // Its value would be read out of the speculative text — circular, since
      // the rewrite could be what changed the value being judged.
      final out = await sanitize('''
abstract class Box {
  static const Box wide = Fixed.wide;
}
class Fixed implements Box {
  const Fixed(this.v);
  final int v;
  static const Fixed wide = Fixed(1);
}
void main() {
  const Box b = Fixed.wide;
  print(b);
}
''');
      check(out).contains('static const Box wide = Fixed.wide;');
      check(out).contains('const Box b = Fixed.wide;');
    });

    test('converted alias stays identical to what the source named', () async {
      final pkg = fixture('alias', geometry);
      final file = write(pkg, 'lib/alias_roundtrip.dart', '''
import 'geometry.dart';
void main() {
  const Geo g = Align.topCenter;
  print(identical(g, Align.topCenter));
}
''');
      await Sanitizer().run([file.path]);
      check(file.readAsStringSync()).contains('const Geo g = .topCenter;');
      final run = Process.runSync('dart', [
        'run',
        file.path,
      ], workingDirectory: pkg.path);
      check(because: '${run.stderr}', run.exitCode).equals(0);
      check(run.stdout.toString().trim()).equals('true');
    });
  });

  test(
    'receiver-position static access on a further member stays prefixed',
    () async {
      final out = await sanitize('''
class Scaler {
  const Scaler.all();
  static const Scaler noScaling = Scaler.all();
  int get pixels => 3;
}
void main() {
  final int px = Scaler.noScaling.pixels;
  print(px);
}
''');
      // `Scaler.noScaling` is the receiver of `.pixels` — dropping the prefix
      // would yield `.noScaling.pixels`, an illegal shorthand position.
      check(out).contains('Scaler.noScaling.pixels');
    },
  );

  test(
    'valid sites survive unconvertible neighbours in the same call',
    () async {
      // Every statement mixes one convertible site with two that can never
      // convert — namespace-class statics landing in slots of an unrelated
      // type. Attribution by proximity blamed the valid site for its
      // neighbours' errors and recovered one per round, so all but the first
      // stayed prefixed.
      const clusters = 8;
      const cluster =
          '  consume(Holders.make(count: Numbers.one, label: Labels.a)\n'
          '      .pick(t: flagged ? Tag.marked : null));';
      final rows = List.filled(clusters, cluster).join('\n');
      final out = await sanitize('''
final class Tag {
  const Tag._();
  static const Tag marked = Tag._();
}
final class Holder {
  const Holder();
  Tag? pick({Tag? t}) => t;
}
abstract final class Numbers {
  static const int one = 1;
}
abstract final class Labels {
  static const String a = 'x';
}
abstract final class Holders {
  static Holder make({int? count, String? label}) => const Holder();
}
void consume(Tag? t) {}
void main() {
  const flagged = true;
$rows
}
''');

      check('.pick(t: flagged ? .marked'.allMatches(out).length)
          .equals(clusters);
      check(out).not(.it()..contains('Tag.marked : null'));
      // The neighbours are genuinely unconvertible and must stay as written.
      check('Numbers.one'.allMatches(out).length).equals(clusters);
      check('Labels.a'.allMatches(out).length).equals(clusters);
    },
  );

  test('skips a package pinned below the dot-shorthand floor', () async {
    final old = fixture('old_fixture', {
      'pubspec.yaml': 'name: old_fixture\nenvironment:\n  sdk: ^3.9.0\n',
      'lib/case.dart': 'enum Fit { cover }\nFit f() => Fit.cover;\n',
    });
    final file = File(p.join(old.path, 'lib', 'case.dart'));
    final result = await Sanitizer().run([file.path]);

    // Untouched, and the run says why rather than reporting an empty success.
    check(file.readAsStringSync()).contains('Fit.cover');
    check(result.skippedBelowFloor)
        .deepEquals({(root: canonical(old.path), version: '3.9'): 1});
    check(result.convertedCount).equals(0);
  });

  test('skips hidden directories and build folder during traversal', () async {
    const source = 'enum Fit { cover }\nFit f() => Fit.cover;\n';
    final pkg = fixture('traversal', {});
    write(pkg, '.hidden/ignored.dart', source);
    write(pkg, 'build/ignored.dart', source);
    final normalFile = write(pkg, 'src/converted.dart', source);
    final result = await Sanitizer().run([pkg.path]);
    check(result.files.any((f) => f.path.contains('.hidden'))).isFalse;
    check(result.files.any((f) => f.path.contains('build'))).isFalse;
    check(result.files.any((f) => f.path == normalFile.path)).isTrue;
  });

  group('static pre-check', () {
    // The check must never rule out a site the resolve would accept: every
    // context-bearing position it reasons about is exercised here.
    const box = '''
import 'dart:async';
class Box {
  const Box.named(this.v);
  final int v;
  static const Box a = Box.named(1);
  static Box make() => const Box.named(2);
  static Box? maybe() => const Box.named(3);
  static Future<Box> load() async => const Box.named(4);
  Box get self => this;
  Box operator +(Box o) => Box.named(v + o.v);
}
T id<T>(T x) => x;
void take(Box p, {required Box n}) {}
void dflt({Box b = Box.a}) {}
''';

    test('context-bearing positions all convert', () async {
      final out = await sanitize('''
$box
Box ret() { return Box.a; }
Box arrow() => Box.make();
Future<Box> asyncRet() async { return Box.a; }
Future<Box> awaited() async { Box b = await Box.load(); return b; }
Box Function() closure() => () => Box.make();
Box? nullable() => Box.maybe();
FutureOr<Box> futureOr() => Box.a;
Box switched(int x) => switch (x) { 1 => Box.a, _ => Box.make() };
Box cond(bool c) => c ? Box.a : Box.make();
Box coalesce(Box? p) => p ?? Box.a;
Box bang() => Box.maybe()!;
Box chain() => Box.make().self;
Box cascade() => Box.a..v;
Box generic() => id(Box.a);
Box rhs() => Box.a + Box.make();
List<Box> list(bool c) => [Box.a, if (c) Box.make()];
Map<String, Box> map() => {'k': Box.a};
void main() {
  take(Box.a, n: Box.make());
  Box typed = Box.a;
  typed = Box.make();
  if (typed == Box.a) return;
}
''');
      [
        '{ return .a; }',
        'arrow() => .make();',
        'async { return .a; }',
        'await .load()',
        '() => .make();',
        'nullable() => .maybe();',
        'futureOr() => .a;',
        '1 => .a, _ => .make()',
        'c ? .a : .make()',
        'p ?? .a',
        'bang() => .maybe()!',
        'chain() => .make().self',
        'cascade() => .a..v',
        'generic() => id(.a)',
        'rhs() => Box.a + .make()',
        '[.a, if (c) .make()]',
        "{'k': .a}",
        'take(.a, n: .make())',
        'Box typed = .a;',
        'typed = .make();',
        'typed == .a',
        'dflt({Box b = .a})',
        'static const Box a = .named(1)',
      ].forEach(check(out).contains);
    });

    test('positions without a context type stay prefixed', () async {
      final file = write(fixture('context', {}), 'lib/case.dart', '''
$box
class Err implements Exception { const Err.code(this.c); final int c; }
/// Prose about [Box.a] is not a site.
Future<void> main() async {
  Box.make();
  await Box.load();
  final untyped = Box.a;
  final Object cast = Box.a as Object;
  final String interp = '\${Box.a}';
  final Box lhs = Box.a + Box.a;
  final int other = Box.make().v;
  if (untyped.v > 9) throw Err.code(1);
  print('\$cast \$interp \$lhs \$other');
}
''');
      final result = await Sanitizer().run([file.path]);
      final out = file.readAsStringSync();
      [
        '[Box.a] is not a site',
        '  Box.make();',
        'await Box.load();',
        'final untyped = Box.a;',
        'Box.a as Object',
        r"'${Box.a}'",
        'Box.a + .a;',
        'int other = Box.make().v;',
        'throw Err.code(1)',
      ].forEach(check(out).contains);
      // Sites the check rules out are reported as reverted like any other;
      // the doc-comment reference is prose, not a ninth.
      check(result.files.single.reverted).equals(8);
    });
  });

  group('explain', () {
    test('lists every site left prefixed, with the reason', () async {
      final file = write(fixture('explain', {}), 'lib/case.dart', '''
class Color {
  const Color(this.v);
  final int v;
}
class Palette {
  static const Color red = Color(1);
}
class Base {
  const Base.id(this.tag);
  final String tag;
  static const Base a = Base.id('base');
}
class Sub extends Base {
  const Sub.id() : super.id('sub');
  static const Sub a = Sub.id();
}
abstract class Geo {
  const factory Geo.all(double v) = Box.all;
}
class Box implements Geo {
  const Box.all(this.v);
  final double v;
  static const Box zero = Box.all(0);
  static const Box unit = Box.all(1);
}
enum Fit { cover, contain }
T id<T>(T x) => x;
void main() {
  final Fit f = Fit.cover;
  final untyped = Fit.contain;
  const Color c = Palette.red;
  const Base x = Sub.a;
  final y = id(Box.zero);
  final Geo g = Box.all(1)..v;
  final Box skipped = Box.unit;
  print([f, untyped, c, x, y, g, skipped]);
}
''');
      final result = await Sanitizer(
        skips: {'Box.unit'},
        dryRun: true,
        explain: true,
      ).run([file.path]);

      final fileResult = result.files.single;
      check(fileResult.kept).length.equals(6);
      // Ruled out by the static pre-check, before any resolve.
      check(fileResult.kept[0]).equals('30: Fit.contain kept: no context type');
      check(fileResult.kept[1]).equals(
        '31: Palette.red kept: context type Color declares no static red',
      );
      // Refused by the verify loop: a rebind, the analyzer's own error on
      // the shorthand, and damage only bisection pins on the site (`..v`
      // reads a getter the forwarder's class lacks).
      check(fileResult.kept[2]).equals('32: Sub.a kept: rebinds to Base.a');
      check(fileResult.kept[3])
          .matchesPattern(RegExp(r'^33: Box\.zero kept: .*context type'));
      check(fileResult.kept[4])
          .equals('34: Box.all kept: rebinds to Geo.all outside a typed slot');
      check(fileResult.kept[5]).equals('35: Box.unit kept: skip-listed');
      check(fileResult.converted).length.equals(5);
      // Every kept site but the skip-listed one counts as reverted.
      check(fileResult.reverted).equals(5);
      check(result.keptCount).equals(6);
    });

    test(
      'a file with nothing to convert is reported only when explaining',
      () async {
        final file = write(fixture('quiet', {}), 'lib/case.dart', '''
enum Fit { cover }
void main() {
  final untyped = Fit.cover;
  print(untyped);
}
''');
        final plain = await Sanitizer(dryRun: true).run([file.path]);
        check(plain.files).isEmpty;

        final explained = await Sanitizer(
          dryRun: true,
          explain: true,
        ).run([file.path]);
        check(explained.files.single.converted).isEmpty;
        check(explained.files.single.kept)
            .deepEquals(['3: Fit.cover kept: no context type']);
      },
    );
  });

  test('SS-1 licensed rebinds convert in new typed-slot positions', () async {
    final out = await sanitize('''
import 'dart:async';
abstract class Geo {
  const factory Geo.all(double v) = Box.all;
  static Geo? maybe(double v) => Box.maybe(v);
}
class Box implements Geo {
  const Box.all(this.v);
  static Box? maybe(double v) => Box.all(v);
  final double v;
}
class Holder {
  Holder() : g = Box.all(1);
  final Geo g;
}
class Table {
  void operator []=(Geo k, int v) {}
}
class Vec {
  Vec operator +(Geo g) => this;
}
FutureOr<Geo> futureOrGeo() => Box.all(2);
Iterable<Geo> genGeo() sync* {
  yield Box.all(3);
}
void f(Geo? custom, bool b, Table t, Vec v) {
  final Geo coalesced = custom ?? Box.all(4);
  final Geo leftCoalesced = Box.maybe(5) ?? Box.all(4);
  final list = <Geo>[?(b ? Box.all(6) : null)];
  final map = <String, Geo>{if (b) 'k': Box.all(7)};
  t[Box.all(8)] = 1;
  final sum = v + Box.all(9);
  print([coalesced, leftCoalesced, list, map, sum]);
}
''');
    check(out).contains(': g = .all(1);');
    check(out).contains('futureOrGeo() => .all(2);');
    check(out).contains('yield .all(3);');
    check(out).contains('custom ?? .all(4);');
    check(out).contains('Box.maybe(5) ?? .all(4);');
    check(out).contains('<Geo>[?(b ? .all(6) : null)];');
    check(out).contains("if (b) 'k': .all(7)};");
    check(out).contains('t[.all(8)] = 1;');
    check(out).contains('v + .all(9);');
  });

  test('extension type parameters are pinned by the receiver', () async {
    final out = await sanitize('''
enum Fit { cover, fill }
class Subject<T> {}
extension Checks<T> on Subject<T> {
  void equals(T other) {}
  void same<U>(U other) {}
}
Subject<Fit> check(Fit a) => Subject<Fit>();
T id<T>(T x) => x;
void main() {
  check(Fit.fill).equals(Fit.cover);
  check(Fit.fill).same(Fit.cover);
  print(id(Fit.cover));
}
''');
    check(out).contains('check(.fill).equals(.cover);');
    check(out).contains('check(.fill).same(Fit.cover);');
    check(out).contains('print(id(Fit.cover));');
  });

  test(
    'SS-2 compound assignment += uses operator parameter context type',
    () async {
      final out = await sanitize('''
class Delta {
  const Delta(this.v);
  final int v;
  static const Delta zero = Delta(0);
}
class Vec {
  Vec operator +(Delta d) => this;
}
void main() {
  var v = Vec();
  v += Delta.zero;
  print(v);
}
''');
      check(out).contains('v += .zero;');
    },
  );

  test('SS-3 switch scrutinee and ternary receiver have no context', () async {
    final file = write(fixture('ss3', {}), 'lib/case.dart', '''
enum Fit { cover, contain }
class Box {
  const Box();
  static const Box a = Box();
  static const Box b = Box();
  Box get self => this;
}
void f(bool c) {
  final String s = switch (Fit.cover) { _ => 'b' };
  final Box x = (c ? Box.a : Box.b).self;
  print([s, x]);
}
''');
    final result = await Sanitizer(
      dryRun: true,
      explain: true,
    ).run([file.path]);
    check(result.skippedWithErrors).isEmpty;
    check(result.files.single.kept).deepEquals([
      '9: Fit.cover kept: no context type',
      '10: Box.a kept: no context type',
      '10: Box.b kept: no context type',
    ]);
  });

  test(
    'SS-4 skips @Annot.member, converts new Type.named(), keeps gap',
    () async {
      final out = await sanitize('''
class MyAnnot {
  const MyAnnot._();
  static const MyAnnot instance = MyAnnot._();
}
class Inner {
  const Inner.named(this.v);
  final int v;
}
class Box {
  const Box.all(this.v) : inner = null;
  Box.wrap(this.inner) : v = 0;
  final int v;
  final Inner? inner;
}
@MyAnnot.instance
void main() {
  final Box a = new Box.all(1);
  final Box b = new Box.wrap(Inner.named(2));
  final Box c = Box.
    all(3);
  print([a, b, c]);
}
''');
      check(out).contains('@MyAnnot.instance');
      check(out).contains('final Box a = .all(1);');
      check(out).contains('final Box b = .wrap(.named(2));');
      check(out).contains('final Box c = .\n    all(3);');
    },
  );

  test('SS-5 doomed assignment does not poison later promotion', () async {
    final out = await sanitize('''
class Geo {
  const Geo();
  const factory Geo.all(int v) = Box.all;
}
class Box extends Geo {
  const Box.all(this.v);
  const Box.only(this.v);
  final int v;
  void boxOnly(Box b) {}
}
T id<T>(T x) => x;
void promoted() {
  Geo g = const Geo();
  if (g is Box) return;
  g = Box.all(2);
  g.boxOnly(Box.only(3));
}
void inferred() {
  final x = id(Box.all(2));
  x.boxOnly(Box.only(4));
}
''');
    check(out).contains('g = Box.all(2);');
    check(out).contains('g.boxOnly(.only(3));');
    check(out).contains('final x = id(Box.all(2));');
    check(out).contains('x.boxOnly(.only(4));');
  });

  test(
    'SS-6 pruning first import keeps /// doc and strips trailing //',
    () async {
      final file = write(fixture('ss6', orphaning), 'lib/ss6_consumer.dart', '''
/// Library doc comment.
import 'dep.dart'; // trailing comment
import 'sink.dart';

final sink = Sink(Dep.instance);
''');
      await Sanitizer().run([file.path]);
      final out = file.readAsStringSync();
      check(out).startsWith("/// Library doc comment.\nimport 'sink.dart';");
      check(out).not(.it()..contains('trailing comment'));
      check(out).contains('Sink(.instance)');
    },
  );

  test(
    'SS-7 part keeps valid rewrites when another orphans off-limits import',
    () async {
      final pkg = fixture('ss7', {});
      write(pkg, 'lib/ss7_dep.dart', '''
class Dep {
  const Dep._();
  static const Dep instance = Dep._();
}
''');
      write(pkg, 'lib/ss7_sink.dart', '''
import 'ss7_dep.dart';
enum Fit { cover }
class Sink {
  Sink(this.d);
  final Dep d;
}
''');
      write(pkg, 'lib/ss7_lib.dart', '''
import 'ss7_dep.dart';
import 'ss7_sink.dart';
part 'ss7_part.dart';
''');
      final partFile = write(pkg, 'lib/ss7_part.dart', '''
part of 'ss7_lib.dart';
final Fit f = Fit.cover;
final sink = Sink(Dep.instance);
''');
      final result = await Sanitizer(explain: true).run([partFile.path]);
      final out = partFile.readAsStringSync();
      check(out).contains('final Fit f = .cover;');
      check(out).contains('final sink = Sink(Dep.instance);');
      const keptReason =
          '3: Dep.instance kept: pruning its orphaned imports would edit '
          'ss7_lib.dart, which is not among the given paths';
      check(result.files.single.kept).deepEquals([keptReason]);
    },
  );

  test(
    'SS-8 allows @protected+@visibleForTesting in test/ and checks class meta',
    () async {
      final root = fixture('ss8_pkg', {
        'pubspec.yaml':
            'name: ss8_pkg\nenvironment:\n  sdk: ^3.10.0\n'
            'dependencies:\n  meta: ^1.15.0\n',
        'lib/defs.dart': '''
import 'package:meta/meta.dart';

class Geo {
  const Geo();
  @protected
  @visibleForTesting
  const factory Geo.both(int v) = Box.both;
  @visibleForTesting
  const factory Geo.vft(int v) = Box.vft;
}
class Box extends Geo {
  const Box.both(this.v);
  const Box.vft(this.v);
  final int v;
}
@visibleForTesting
class VftHost {
  const VftHost();
  const factory VftHost.make(int v) = VftSub.make;
}
class VftSub extends VftHost {
  const VftSub.make(this.v);
  final int v;
}
void takeGeo(Geo g) {}
void takeHost(VftHost h) {}
''',
        'lib/use.dart': '''
import 'defs.dart';
void f() {
  takeGeo(Box.both(1));
  takeHost(VftSub.make(2));
}
''',
        'test/use_test.dart': '''
import 'package:ss8_pkg/defs.dart';
void main() {
  takeGeo(Box.both(1));
  takeHost(VftSub.make(2));
}
''',
        'integration_test/app_test.dart': '''
import 'package:ss8_pkg/defs.dart';
void main() {
  takeGeo(Box.vft(1));
  takeHost(VftSub.make(2));
}
''',
      });
      final libUse = File(p.join(root.path, 'lib', 'use.dart'));
      final testUse = File(p.join(root.path, 'test', 'use_test.dart'));
      final itUse = File(
        p.join(root.path, 'integration_test', 'app_test.dart'),
      );
      await Sanitizer().run([libUse.path, testUse.path, itUse.path]);
      check(libUse.readAsStringSync()).contains('takeGeo(Box.both(1));');
      check(libUse.readAsStringSync()).contains('takeHost(VftSub.make(2));');
      check(testUse.readAsStringSync()).contains('takeGeo(.both(1));');
      check(testUse.readAsStringSync()).contains('takeHost(.make(2));');
      check(itUse.readAsStringSync()).contains('takeGeo(.vft(1));');
      check(itUse.readAsStringSync()).contains('takeHost(.make(2));');
    },
  );

  test('SS-I3 Sanitizer takes skip entries as given', () async {
    check(() => Sanitizer(skips: {' Fit.cover , contain '}))
        .throws<ArgumentError>()
        .has('name', (e) => e.name)
        .equals('skips');
    final out = await sanitize(
      '''
enum Fit { cover, contain, fill }
void main() {
  final Fit a = Fit.cover;
  final Fit b = Fit.contain;
  final Fit c = Fit.fill;
  print([a, b, c]);
}
''',
      skips: {'Fit.cover', 'contain'},
    );
    check(out).contains('final Fit a = Fit.cover;');
    check(out).contains('final Fit b = Fit.contain;');
    check(out).contains('final Fit c = .fill;');
  });

  test(
    'E1 forwarder with different positional parameter name converts',
    () async {
      final out = await sanitize('''
abstract class Geo {
  const factory Geo.pair(double a) = Box.pair;
}
class Box implements Geo {
  const Box.pair(this.v);
  final double v;
}
void take(Geo g) {}
void main() => take(Box.pair(1));
''');
      check(out).contains('take(.pair(1))');
    },
  );

  test(
    'pruning import with trailing ignore_for_file keeps comment on own line',
    () async {
      final file = write(
        fixture('ignore', orphaning),
        'lib/ig_consumer.dart',
        '''
import 'dep.dart'; // ignore_for_file: avoid_print
import 'sink.dart';

final sink = Sink(Dep.instance);
''',
      );
      await Sanitizer().run([file.path]);
      final out = file.readAsStringSync();
      check(out)
          .startsWith("// ignore_for_file: avoid_print\nimport 'sink.dart';");
      check(out).contains('Sink(.instance)');
    },
  );

  test(
    'pruning sole directive with doc comment or annotation emits library;',
    () async {
      final pkg = fixture('sole', {});
      write(pkg, 'lib/sole_aliases.dart', '''
import 'sole_doc.dart';
typedef Mode = Fit;
''');
      final docFile = write(pkg, 'lib/sole_doc.dart', '''
/// Library-level notes.
import 'sole_aliases.dart';

enum Fit { cover, fill }
Fit f() => Mode.fill;
''');
      write(pkg, 'lib/sole_annot_aliases.dart', '''
import 'sole_annot.dart';
typedef Mode2 = Fit2;
''');
      final annotFile = write(pkg, 'lib/sole_annot.dart', '''
@Deprecated('lib')
import 'sole_annot_aliases.dart';

enum Fit2 { cover, fill }
Fit2 f2() => Mode2.fill;
''');
      await Sanitizer().run([docFile.path, annotFile.path]);
      check(docFile.readAsStringSync())
          .startsWith('/// Library-level notes.\nlibrary;\n\nenum Fit');
      check(annotFile.readAsStringSync())
          .startsWith("@Deprecated('lib')\nlibrary;\n\nenum Fit2");
    },
  );

  test(
    'refused rebind wave does not bisect across statements in _recover',
    () async {
      final calls = List.generate(40, (_) => '  take(Sub.a);').join('\n');
      final sw = Stopwatch()..start();
      final out = await sanitize('''
class Base {
  const Base(this.v);
  static const Base a = Base(1);
  final int v;
}
class Sub extends Base {
  const Sub() : super(2);
  static const Sub a = Sub();
}
enum Fit { cover }
void take(Base b) {}
void takeFit(Fit f) {}
void main() {
  takeFit(Fit.cover);
$calls
}
''');
      sw.stop();
      check(out).contains('takeFit(.cover);');
      check(out).contains('take(Sub.a);');
      check(sw.elapsedMilliseconds).isLessThan(5000);
    },
  );

  test(
    'keeps innocent sites when an interacting pair introduces a diagnostic',
    () async {
      final pkg = fixture('interacting_pair', {});
      final file = write(pkg, 'lib/main.dart', '''
enum E { a, b }
typedef _T = E;

void main() {
  E c = E.a;
  E x = _T.a;
  E y = _T.b;
  print([c, x, y]);
}
''');
      final res = await Sanitizer(explain: true).run([file.path]);
      check(res.convertedCount).equals(2);
      final out = file.readAsStringSync();
      check(out).contains('E c = .a;');
      final convertedTypedef =
          (out.contains('E x = .a;') ? 1 : 0) +
          (out.contains('E y = .b;') ? 1 : 0);
      check(convertedTypedef).equals(1);
      check(res.files.single.kept).length.equals(1);
    },
  );

  test(
    'recovers innocent wave sibling and keeps interacting partner when trial '
    'has a culprit',
    () async {
      final pkg = fixture('culprit_recover_wave', {});
      final file = write(pkg, 'lib/main.dart', '''
enum E { a, b }
typedef _T = E;

class Box<T> {
  const Box();
  static Box<T> of<T>(T v) => Box<T>();
}

void pair(Box<num> b, E d) {}

void main() {
  E c = E.a;
  E a = _T.a;
  pair(Box.of<int>(1), E.b);
  E b = _T.b;
  print([c, a, b]);
}
''');
      final res = await Sanitizer(explain: true).run([file.path]);
      check(res.convertedCount).equals(3);
      final out = file.readAsStringSync();
      check(out)
        ..contains('E c = .a;')
        ..contains('pair(Box.of<int>(1), .b);')
        ..contains('E b = .b;')
        ..contains('E a = _T.a;');
      check(res.files.single.kept).any(.it()..startsWith('13: _T.a kept: '));
    },
  );

  group('library-batched multi-part engine', () {
    test(
      'batches library and multiple parts in one pass and prunes shared import',
      () async {
        final pkg = fixture('batch', {});
        write(pkg, 'lib/batch_fit.dart', '''
enum Fit { cover, contain }
''');
        write(pkg, 'lib/batch_sink.dart', '''
import 'batch_fit.dart';
void take(Fit f) {}
''');
        final libFile = write(pkg, 'lib/batch_lib.dart', '''
import 'batch_fit.dart';
import 'batch_sink.dart';
part 'batch_part_a.dart';
part 'batch_part_b.dart';
void fromLib() => take(Fit.cover);
''');
        final partA = write(pkg, 'lib/batch_part_a.dart', '''
part of 'batch_lib.dart';
void fromA() => take(Fit.cover);
''');
        final partB = write(pkg, 'lib/batch_part_b.dart', '''
part of 'batch_lib.dart';
void fromB() => take(Fit.contain);
''');

        final result = await Sanitizer().run([
          partA.path,
          partB.path,
          libFile.path,
        ]);
        check(result.convertedCount).equals(3);
        check(result.removedImportCount).equals(1);
        check(libFile.readAsStringSync()).equals(
          "import 'batch_sink.dart';\n"
          "part 'batch_part_a.dart';\n"
          "part 'batch_part_b.dart';\n"
          'void fromLib() => take(.cover);\n',
        );
        check(partA.readAsStringSync()).equals(
          "part of 'batch_lib.dart';\n"
          'void fromA() => take(.cover);\n',
        );
        check(partB.readAsStringSync()).equals(
          "part of 'batch_lib.dart';\n"
          'void fromB() => take(.contain);\n',
        );
      },
    );
  });

  test(
    'leaves unnamed constructor calls alone while converting explicit .new and '
    'new Type.named(...)',
    () async {
      final out = await sanitize('''
class EdgeInsets {
  const EdgeInsets(this.v);
  const EdgeInsets.all(this.v);
  final double v;
}
void main() {
  const EdgeInsets a = EdgeInsets(8);
  const EdgeInsets b = EdgeInsets.new(8);
  final EdgeInsets c = new EdgeInsets.all(8);
  print([a, b, c]);
}
''');
      check(out).contains('const EdgeInsets a = EdgeInsets(8);');
      check(out).contains('const EdgeInsets b = .new(8);');
      check(out).contains('final EdgeInsets c = .all(8);');
    },
  );

  group('generic static method shorthands', () {
    test('converts Type.method<T>(...) when T is inferred and keeps '
        'non-shorthand <T>', () async {
      final out = await sanitize('''
enum Fit { cover, contain }
class Insets {
  const Insets.all(this.v);
  static const Insets zero = Insets.all(0);
  final double v;
  static T pick<T>(T a) => a;
}
T id<T>(T x) => x;
void main() {
  final List<Fit> l = <Fit>[Fit.cover];
  final Fit f = id<Fit>(Fit.cover);
  final Insets p = Insets.pick<Insets>(Insets.zero);
  print([l, f, p]);
}
''');
      check(out).contains('final List<Fit> l = <Fit>[.cover];');
      check(out).contains('final Fit f = id<Fit>(.cover);');
      check(out).contains('final Insets p = .pick(.zero);');
    });

    test(
      'reports Type.method<T>(...) in --skip and --explain like any shorthand',
      () async {
        final file = write(fixture('generic', {}), 'lib/case.dart', '''
class Box {
  const Box();
  static T pick<T>(T a) => a;
  static Box raw<T>(T a) => const Box();
}
void main() {
  final Box a = Box.pick<Box>(const Box());
  final untyped = Box.pick<Box>(const Box());
  final Box widened = Box.raw<num>(1);
  print([a, untyped, widened]);
}
''');
        final res = await Sanitizer(
          skips: {'Box.pick'},
          explain: true,
          dryRun: true,
        ).run([file.path]);
        check(res.unmatchedSkips).isEmpty;
        check(res.skippedByList).equals(1);
        check(res.files.single.kept).deepEquals([
          '7: Box.pick kept: skip-listed',
          '8: Box.pick kept: no context type',
          '9: Box.raw kept: pruning type arguments changes the inferred type',
        ]);
      },
    );
  });

  test(
    'off-limits unused_shown_name reverts only the orphaned shown symbol',
    () async {
      final pkg = fixture('offlimits', {});
      write(pkg, 'lib/off_defs.dart', '''
enum Fit { cover, contain }
enum Mode { on, off }
void take(Fit f, Mode m) {}
''');
      write(pkg, 'lib/off_side.dart', '''
enum Side { l, r }
void side(Side s) {}
''');
      write(pkg, 'lib/off_lib.dart', '''
import 'off_defs.dart' show Fit, Mode, take;
import 'off_defs.dart' as d show Fit, Mode, take;
import 'off_side.dart';
part 'off_part.dart';
void inLib() {
  take(.cover, Mode.off);
  d.take(.cover, d.Mode.off);
  side(Side.r);
}
''');
      final partFile = write(pkg, 'lib/off_part.dart', '''
part of 'off_lib.dart';
void inPart() {
  take(Fit.contain, Mode.on);
  d.take(d.Fit.contain, d.Mode.on);
  side(Side.l);
}
''');
      final res = await Sanitizer(explain: true).run([partFile.path]);
      final rewritten = partFile.readAsStringSync();
      check(rewritten).contains('take(Fit.contain, .on);');
      check(rewritten).contains('d.take(d.Fit.contain, .on);');
      check(rewritten).contains('side(.l);');
      check(res.files.single.converted).deepEquals([
        '3: Mode.on -> .on',
        '4: d.Mode.on -> .on',
        '5: Side.l -> .l',
      ]);
      const expectedUnprefixed =
          '3: Fit.contain kept: pruning its orphaned imports would edit '
          'off_lib.dart, which is not among the given paths';
      const expectedPrefixed =
          '4: d.Fit.contain kept: pruning its orphaned imports would edit '
          'off_lib.dart, which is not among the given paths';
      check(res.files.single.kept)
          .deepEquals([expectedUnprefixed, expectedPrefixed]);
    },
  );

  group('git-incremental mode', () {
    void git(Directory dir, List<String> args) {
      final r = Process.runSync('git', args, workingDirectory: dir.path);
      if (r.exitCode != 0) {
        throw StateError('git ${args.join(' ')} failed: ${r.stderr}');
      }
    }

    /// A package holding [files], committed to a fresh git repository.
    Directory repo(String name, Map<String, String> files) {
      final dir = fixture(name, files);
      for (final args in [
        ['init'],
        ['config', 'user.email', 'test@example.com'],
        ['config', 'user.name', 'Test'],
        ['add', '.'],
        ['commit', '-m', 'init'],
      ]) {
        git(dir, args);
      }
      return dir;
    }

    test('changed and since filter to git-modified files', () async {
      final dir = repo('git_pkg', {
        'lib/committed.dart': '''
enum Fit { cover }
Fit f() => Fit.cover;
''',
        'lib/modified.dart': '''
enum Fit { cover, contain }
Fit f() => Fit.cover;
''',
      });
      final committed = File(p.join(dir.path, 'lib', 'committed.dart'));
      final modified = write(dir, 'lib/modified.dart', '''
enum Fit { cover, contain }
Fit f() => Fit.contain;
''');
      final untracked = write(dir, 'lib/untracked.dart', '''
enum Fit { cover }
Fit g() => Fit.cover;
''');

      final changedRes = await Sanitizer(
        changed: true,
        dryRun: true,
      ).run([p.join(dir.path, 'lib')]);
      check(changedRes.files.map((f) => p.basename(f.path)).toList())
          .deepEquals(['modified.dart', 'untracked.dart']);

      git(dir, ['add', 'lib/modified.dart']);
      git(dir, ['commit', '-m', 'second']);
      untracked.deleteSync();

      final sinceRes = await Sanitizer(
        since: 'HEAD~1',
        dryRun: true,
      ).run([p.join(dir.path, 'lib')]);
      check(sinceRes.files.map((f) => p.basename(f.path)).toList())
          .deepEquals(['modified.dart']);
      check(committed.readAsStringSync()).contains('Fit.cover');

      check(
            () =>
                Sanitizer(since: 'nonexistent_ref_xyz')
                    .run([p.join(dir.path, 'lib')]),
          )
          .throws<GitException>()
          .has('message', (e) => e.message)
          .equals('unknown git revision "nonexistent_ref_xyz"');

      // A branch sharing a directory's name (`lib`) must not trigger git's
      // ambiguous argument failure when `lib` is also passed as a target.
      git(dir, ['branch', 'lib', 'HEAD~1']);
      final ambiguousBranchRes = await Sanitizer(
        since: 'lib',
        dryRun: true,
      ).run([p.join(dir.path, 'lib')]);
      check(ambiguousBranchRes.files.map((f) => p.basename(f.path)).toList())
          .deepEquals(['modified.dart']);

      // `--changed` with `--exclude` / `--skip` does not emit false
      // unmatched warnings for files git filtered out.
      final filteredWarnings = await Sanitizer(
        changed: true,
        dryRun: true,
        excludes: ['**/committed.dart'],
        skips: {'Fit.cover'},
      ).run([p.join(dir.path, 'lib')]);
      check(filteredWarnings.unmatchedExcludes).isEmpty;
      check(filteredWarnings.unmatchedSkips).isEmpty;

      // Running from a parent directory (or parent repo) resolves the nested
      // target's own git repo root.
      modified.writeAsStringSync('''
enum Fit { cover, contain }
Fit f() => Fit.cover;
''');
      final fromOutsideRes = await Sanitizer(
        changed: true,
        dryRun: true,
      ).run([p.join(dir.path, 'lib')]);
      check(fromOutsideRes.files.map((f) => p.basename(f.path)).toList())
          .deepEquals(['modified.dart']);

      // Running with `--changed` on a path outside any git repository throws
      // `GitException`.
      final nonRepo = fixture('nonrepo', {
        'a.dart': 'void main() {}\n',
      }, pubGet: false);
      check(() => Sanitizer(changed: true, dryRun: true).run([nonRepo.path]))
          .throws<GitException>()
          .has('message', (e) => e.message)
          .equals('not a git repository: ${nonRepo.path}');
    });

    test('changed with since is rejected, on any argument', () {
      check(() => Sanitizer(changed: true, since: 'HEAD'))
          .throws<ArgumentError>()
          .has('message', (e) => e.message)
          .equals('changed and since cannot be combined');
    });

    for (final revision in ['', '-x', '--all']) {
      test('since "$revision" is misuse, not a git failure', () {
        check(() => Sanitizer(since: revision))
            .throws<ArgumentError>()
            .has('name', (e) => e.name)
            .equals('since');
      });
    }

    test('changed lists a staged file', () async {
      final dir = repo('git_staged', {});
      write(
        dir,
        'lib/staged.dart',
        'enum Fit { cover }\nFit f() => Fit.cover;\n',
      );
      git(dir, ['add', 'lib/staged.dart']);
      final result = await Sanitizer(
        changed: true,
        dryRun: true,
      ).run([p.join(dir.path, 'lib')]);
      check([for (final f in result.files) p.basename(f.path)])
          .deepEquals(['staged.dart']);
    });

    test('deduplicates rev-parse across multiple paths in one repo', () {
      final dir = repo('git_mono', {
        'lib/a/a.dart': 'enum Fit { cover }\nFit f() => Fit.cover;\n',
        'lib/b/b.dart': 'enum Fit { cover }\nFit g() => Fit.cover;\n',
      });
      write(
        dir,
        'lib/a/a.dart',
        'enum Fit { cover, contain }\nFit f() => Fit.cover;\n',
      );
      write(
        dir,
        'lib/b/b.dart',
        'enum Fit { cover, contain }\nFit g() => Fit.cover;\n',
      );

      final realGit = Process.runSync('which', [
        'git',
      ]).stdout.toString().trim();
      final bin = tempDir('fake_git_bin');
      final log = File(p.join(bin.path, 'rev_parse.log'));
      final wrapper = File(p.join(bin.path, 'git'))
        ..writeAsStringSync('''
#!/bin/sh
for arg in "\$@"; do
  if [ "\$arg" = "--show-toplevel" ]; then
    echo "\$*" >> "${log.path}"
    break
  fi
done
exec "$realGit" "\$@"
''');
      Process.runSync('chmod', ['755', wrapper.path]);

      final run = shorthand(
        [
          '-n',
          '--changed',
          p.join(dir.path, 'lib', 'a'),
          p.join(dir.path, 'lib', 'b'),
        ],
        cwd: dir.path,
        environment: {'PATH': '${bin.path}:${Platform.environment['PATH']}'},
      );
      check(because: '${run.stderr}', run.exitCode).equals(0);
      check(run.stdout as String).contains('would convert 2 site(s)');
      check(log.readAsLinesSync()).length.equals(1);
    }, testOn: '!windows');

    test('discovers modified files inside a nested git repository', () async {
      final outer = repo('git_outer', {
        'lib/a.dart': 'enum Fit { cover }\nFit f() => Fit.cover;\n',
      });
      final nestedSub = Directory(p.join(outer.path, 'vendor', 'sub'))
        ..createSync(recursive: true);
      write(
        nestedSub,
        'pubspec.yaml',
        'name: git_sub\nenvironment:\n  sdk: ^3.10.0\n',
      );
      write(
        nestedSub,
        'lib/b.dart',
        'enum Fit { cover }\nFit g() => Fit.cover;\n',
      );
      pubGetIn(nestedSub.path);
      for (final args in [
        ['init'],
        ['config', 'user.email', 'test@example.com'],
        ['config', 'user.name', 'Test'],
        ['add', '.'],
        ['commit', '-m', 'init'],
      ]) {
        git(nestedSub, args);
      }
      write(
        nestedSub,
        'lib/b.dart',
        'enum Fit { cover, contain }\nFit g() => Fit.contain;\n',
      );

      final result = await Sanitizer(
        changed: true,
        dryRun: true,
      ).run([p.join(outer.path, 'lib'), p.join(nestedSub.path, 'lib')]);
      check([for (final f in result.files) p.basename(f.path)])
          .deepEquals(['b.dart']);
    });

    test(
      'discovers modified files when a subdir is a symlink to another repo',
      () async {
        final outer = repo('git_sym_outer', {
          'lib/a.dart': 'enum Fit { cover }\nFit f() => Fit.cover;\n',
        });
        final other = repo('git_sym_other', {
          'lib/x.dart': 'enum Fit { cover }\nFit g() => Fit.cover;\n',
        });
        write(
          other,
          'lib/x.dart',
          'enum Fit { cover, contain }\nFit g() => Fit.contain;\n',
        );
        Link(p.join(outer.path, 'lib', 'linked'))
            .createSync(p.join(other.path, 'lib'));

        final result = await Sanitizer(
          changed: true,
          dryRun: true,
        ).run([p.join(outer.path, 'lib'), p.join(outer.path, 'lib', 'linked')]);
        check([for (final f in result.files) p.basename(f.path)])
            .deepEquals(['x.dart']);
      },
      testOn: '!windows',
    );
  });

  group('untyped collection hoisting', () {
    test(
      'hoists <Type> on untyped lists and sets with 2+ convertible elements',
      () async {
        final out = await sanitize('''
enum Fit { cover, contain, fill }

class Pad {
  const Pad.all(this.v);
  const Pad.sym({this.v = 0});
  static const Pad zero = Pad.all(0);
  final double v;
}

extension type const Meters._(int v) {
  const Meters.of(int v) : this._(v);
}

class Box<T> {
  const Box.of(this.v);
  final T v;
}

typedef AliasFit = Fit;

void demo(bool flag, Fit? maybe) {
  final list = [Fit.cover, Fit.contain, Fit.fill];
  final set = {Fit.cover, Fit.contain};
  final constLit = const [Fit.cover, Fit.contain];
  const constDecl = {Fit.cover, Fit.contain};
  final nullable = [Fit.cover, null, Fit.contain];
  final pads = [Pad.all(4), Pad.sym(v: 8), Pad.zero];
  final meters = [Meters.of(1), Meters.of(2)];
  final boxes = [Box.of(1), Box.of(2)];
  final aliased = [AliasFit.cover, AliasFit.contain];
  final flow = [
    Fit.cover,
    if (flag) Fit.contain else Fit.fill,
    ?maybe,
    ...[Fit.cover],
  ];
  final mixedSpread = [1, ...[Fit.cover, Fit.contain]];
  final contains = {Fit.cover, Fit.contain}.contains(maybe);
  final unpinnedList = List.of([Fit.cover, Fit.contain]);
  final unpinnedSet = Set.of([Fit.cover, Fit.contain]);
  final List<Fit> pinnedList = List.of([Fit.cover, Fit.contain]);
  for (final f in [Fit.cover, Fit.contain]) {
    print(f);
  }
  for (final _ in [Fit.cover, Fit.contain]) {}
  for (final Fit f in [Fit.cover, Fit.contain]) {
    print(f);
  }
  print([
    list,
    set,
    constLit,
    constDecl,
    nullable,
    pads,
    meters,
    boxes,
    aliased,
    flow,
    mixedSpread,
    contains,
    unpinnedList,
    unpinnedSet,
    pinnedList,
  ]);
}
''');
        check(out)
          ..contains('final list = <Fit>[.cover, .contain, .fill];')
          ..contains('final set = <Fit>{.cover, .contain};')
          ..contains('final constLit = const <Fit>[.cover, .contain];')
          ..contains('const constDecl = <Fit>{.cover, .contain};')
          ..contains('final nullable = <Fit?>[.cover, null, .contain];')
          ..contains('final pads = <Pad>[.all(4), .sym(v: 8), .zero];')
          ..contains('final meters = <Meters>[.of(1), .of(2)];')
          ..contains('final boxes = <Box<int>>[.of(1), .of(2)];')
          ..contains('final aliased = <AliasFit>[.cover, .contain];')
          ..contains(
            'final flow = <Fit>[\n'
            '    .cover,\n'
            '    if (flag) .contain else .fill,\n'
            '    ?maybe,\n'
            '    ...[.cover],\n'
            '  ];',
          )
          ..contains('final mixedSpread = [1, ...<Fit>[.cover, .contain]];')
          ..contains(
            'final contains = <Fit>{.cover, .contain}.contains(maybe);',
          )
          ..contains('final unpinnedList = List.of(<Fit>[.cover, .contain]);')
          ..contains('final unpinnedSet = Set.of(<Fit>[.cover, .contain]);')
          ..contains('final List<Fit> pinnedList = .of([.cover, .contain]);')
          ..contains('for (final f in <Fit>[.cover, .contain])')
          ..contains('for (final _ in <Fit>[.cover, .contain])')
          ..contains('for (final Fit f in [.cover, .contain])');
      },
    );

    test('preserves import prefixes and licensed forwarders in hoisted '
        'collections', () async {
      final pkg = fixture('hoist_prefix', {
        'lib/fit.dart': 'enum Fit { cover, contain }\n',
        'lib/geo.dart': '''
import 'box.dart';
abstract class Geo {
  const factory Geo.all(double v) = Box.all;
}
''',
        'lib/box.dart': '''
import 'geo.dart';
class Box implements Geo {
  const Box.all(this.v);
  final double v;
}
''',
      });
      final mainFile = write(pkg, 'lib/main.dart', '''
import 'box.dart';
import 'fit.dart' as f;
import 'geo.dart';

final fits = [f.Fit.cover, f.Fit.contain];
final geos = [Geo.all(1), Box.all(2)];
''');
      final res = await Sanitizer().run([mainFile.path]);
      check(res.convertedCount).equals(4);
      check(res.removedImportCount).equals(1);
      check(mainFile.readAsStringSync())
        ..not(.it()..contains("import 'box.dart';"))
        ..contains("import 'fit.dart' as f;")
        ..contains("import 'geo.dart';")
        ..contains('final fits = <f.Fit>[.cover, .contain];')
        ..contains('final geos = <Geo>[.all(1), .all(2)];');
    });

    test('leaves 1-element, skip-reduced, widened, sibling-namespace, map, and '
        'verify-rejected collections untyped', () async {
      final pkg = fixture('hoist_neg', {});
      final mainFile = write(pkg, 'lib/main.dart', '''
enum Fit { cover, contain, fill }

class Color {
  const Color(this.v);
  final int v;
}

class Palette {
  static const Color red = Color(1);
  static const Color blue = Color(2);
}

class Gen {
  static Gen of<T>(T v) => Gen();
}

void main(Object listOrOther) {
  final singleList = [Fit.cover];
  final singleSet = {Fit.cover};
  final skipReduced = [Fit.cover, Fit.fill];
  final List<Object?> widened = [Fit.contain, Fit.fill];
  final sibling = [Palette.red, Palette.blue];
  final untypedMap = {Fit.contain: 1, Fit.fill: 2};
  final oneVerifyBad = [Gen.of<num>(1), Gen.of<int>(2)];
  final twoVerifyGood = [Gen.of<num>(1), Gen.of<int>(2), Gen.of<String>('a')];
  if (listOrOther case [Fit.contain, Fit.fill]) {
    print('matched');
  }
  print([
    singleList,
    singleSet,
    skipReduced,
    widened,
    sibling,
    untypedMap,
    oneVerifyBad,
    twoVerifyGood,
  ]);
}
''');
      final res = await Sanitizer(
        skips: {'Fit.cover'},
        explain: true,
      ).run([mainFile.path]);
      check(res.convertedCount).equals(2);
      final out = mainFile.readAsStringSync();
      check(out)
        ..contains('final singleList = [Fit.cover];')
        ..contains('final singleSet = {Fit.cover};')
        ..contains('final skipReduced = [Fit.cover, Fit.fill];')
        ..contains('final List<Object?> widened = [Fit.contain, Fit.fill];')
        ..contains('final sibling = [Palette.red, Palette.blue];')
        ..contains('final untypedMap = {Fit.contain: 1, Fit.fill: 2};')
        ..contains('final oneVerifyBad = [Gen.of<num>(1), Gen.of<int>(2)];')
        ..contains(
          "final twoVerifyGood = <Gen>[Gen.of<num>(1), .of(2), .of('a')];",
        )
        ..contains('if (listOrOther case [Fit.contain, Fit.fill])');
      final kept = res.files.single.kept;
      check(kept).contains('20: Fit.cover kept: skip-listed');
      check(kept).contains('20: Fit.fill kept: no context type');
    });

    test('refuses hoisting when <Type> re-infers a non-converted '
        'element', () async {
      final pkg = fixture('hoist_elem_reinfer', {});
      final mainFile = write(pkg, 'lib/main.dart', '''
class Box<T> {
  const Box(this.v);
  static Box<T> of<T>(T v) => Box(v);
  static const Box<num> zero = Box(0);
  static const Box<num> one = Box(1);
  final T v;
}

void demo(bool flag, Box<num>? maybe) {
  final xs = [Box.of(1), Box.zero, Box.one];
  final ys = [Box(1), Box.zero, Box.one];
  final cond = [flag ? Box(1) : Box.zero, Box.zero, Box.one];
  final spread = [...[Box(1)], Box.zero, Box.one];
  final lhsCoalesced = [(flag ? Box(1) : null) ?? Box.zero, Box.zero, Box.one];
  final rhsCoalesced = [maybe ?? Box(1), Box.zero, Box.one];
  final pinned = [Box.of<int>(1), Box.zero, Box.one];
  print([xs, ys, cond, spread, lhsCoalesced, rhsCoalesced, pinned]);
}
''');
      final res = await Sanitizer(explain: true).run([mainFile.path]);
      check(res.convertedCount).equals(5);
      final out = mainFile.readAsStringSync();
      check(out)
        ..contains('final xs = [Box.of(1), Box.zero, Box.one];')
        ..contains('final ys = [Box(1), Box.zero, Box.one];')
        ..contains(
          'final cond = [flag ? Box(1) : Box.zero, Box.zero, Box.one];',
        )
        ..contains('final spread = [...[Box(1)], Box.zero, Box.one];')
        ..contains(
          'final lhsCoalesced = '
          '[(flag ? Box(1) : null) ?? .zero, Box.zero, Box.one];',
        )
        ..contains(
          'final rhsCoalesced = <Box<num>>[maybe ?? Box(1), .zero, .one];',
        )
        ..contains('final pinned = <Box<num>>[Box.of<int>(1), .zero, .one];');
      final kept = res.files.single.kept;
      check(kept)
        ..contains(
          '10: Box.of kept: changes the static type from Box<int> to Box<num>',
        )
        ..contains('10: Box.zero kept: changes an element static type')
        ..contains('11: Box.zero kept: changes an element static type');
    });

    test('single-hoist _largestClean keeps the largest clean subset and bounds '
        'all-dirty resolves', () async {
      final pkg = fixture('hoist_largest_clean', {
        'old_pkg/pubspec.yaml': '''
name: old_pkg
environment:
  sdk: ^3.10.0
''',
        'old_pkg/lib/old.dart': '''
enum Fit { a, b, c, d, e, f }

@Deprecated('use Fit')
typedef OldFit = Fit;
''',
        'pubspec.yaml': '''
name: hoist_largest_clean
environment:
  sdk: ^3.10.0
dependencies:
  old_pkg:
    path: old_pkg
''',
      });
      final mainFile = write(pkg, 'lib/main.dart', '''
import 'package:old_pkg/old.dart';

typedef PubFit = Fit;
typedef _OnlyOnce = Fit;

void demo() {
  final subset = [
    PubFit.a,
    _OnlyOnce.b,
    Fit.c,
    Fit.d,
  ];
  final allDirty = [
    // ignore: deprecated_member_use
    OldFit.a,
    // ignore: deprecated_member_use
    OldFit.b,
    // ignore: deprecated_member_use
    OldFit.c,
    // ignore: deprecated_member_use
    OldFit.d,
    // ignore: deprecated_member_use
    OldFit.e,
    // ignore: deprecated_member_use
    OldFit.f,
  ];
  print([subset, allDirty]);
}
''');
      final res = await Sanitizer(explain: true).run([mainFile.path]);
      check(res.convertedCount).equals(3);
      final out = mainFile.readAsStringSync();
      check(out)
        ..contains(
          'final subset = <PubFit>[\n'
          '    .a,\n'
          '    _OnlyOnce.b,\n'
          '    .c,\n'
          '    .d,\n'
          '  ];',
        )
        ..contains('final allDirty = [');
      final kept = res.files.single.kept;
      check(kept).any(.it()..startsWith('9: _OnlyOnce.b kept: introduces '));
      check(kept).every(.it()..not(.it()..contains('11: Fit.d kept')));
    });

    test('recovers a sidelined hoist partner across multiple waves without '
        'duplicating candidates', () async {
      final pkg = fixture('hoist_partner_waves', {});
      final mainFile = write(pkg, 'lib/main.dart', '''
class Box<T> {
  const Box(this.v);
  static Box<T> of<T>(T v) => Box(v);
  final T v;
}

class Pad {
  const Pad();
  static const Pad zero = Pad();
  static SubPad<T> from<T>(Box<T> b) => SubPad<T>();
  static Pad bad<T>(T x) => const Pad();
}

class SubPad<T> extends Pad {
  const SubPad();
}

void demo() {
  final Pad extra = Pad.bad<num>(1);
  final xs = [
    Pad.from(Box.of<num>(1)),
    Pad.bad<num>(1),
    Pad.zero,
  ];
  print([extra, xs]);
}
''');
      final res = await Sanitizer().run([mainFile.path]);
      check(res.convertedCount).equals(2);
      check(mainFile.readAsStringSync()).contains(
        'final xs = <Pad>[\n'
        '    .from(Box.of<num>(1)),\n'
        '    Pad.bad<num>(1),\n'
        '    .zero,\n'
        '  ];',
      );
    });
  });

  test('language 3.15 promotion-chain joins analyze clean', () async {
    final out = await sanitize(
      '''
enum Fit { cover, contain }

abstract class A {}

abstract class B {}

class C implements A, B {
  Fit get fit => Fit.cover;
}

Fit pick(Object o, bool b) {
  if (b) {
    if (o is! A) return Fit.contain;
    if (o is! C) return Fit.contain;
  } else {
    if (o is! B) return Fit.contain;
    if (o is! C) return Fit.contain;
  }
  return o.fit;
}
''',
      files: {'pubspec.yaml': 'name: fixture\nenvironment:\n  sdk: ^3.15.0\n'},
    );
    check(out)
      ..contains('Fit get fit => .cover;')
      ..contains('if (o is! C) return .contain;');
  });

  test('primary constructors convert and re-analyze clean', () async {
    final root = fixture('primary', {
      'pubspec.yaml': 'name: primary\nenvironment:\n  sdk: ^3.13.0\n',
    });
    final file = write(root, 'lib/case.dart', '''
enum Fit { cover, contain }

class Frame.of([final Fit fit = Fit.cover, final int depth = 1]) {
  this : assert(fit != Fit.contain || depth > 0);

  factory () => Frame.of(Fit.contain);
}

extension type const Meters(int v) {
  static const Meters zero = Meters(0);
}

class Ruler({final Meters length = Meters.zero});

Frame build() => Frame.of(Fit.contain, 2);
Meters measure() => Meters.zero;
''');
    final result = await Sanitizer().run([file.path]);
    check(because: 'fixture has errors', result.skippedWithErrors).isEmpty;
    check(file.readAsStringSync()).equals('''
enum Fit { cover, contain }

class Frame.of([final Fit fit = .cover, final int depth = 1]) {
  this : assert(fit != .contain || depth > 0);

  factory () => .of(.contain);
}

extension type const Meters(int v) {
  static const Meters zero = Meters(0);
}

class Ruler({final Meters length = .zero});

Frame build() => .of(.contain, 2);
Meters measure() => .zero;
''');
    final analyze = Process.runSync('dart', [
      'analyze',
      '--format=machine',
      '.',
    ], workingDirectory: root.path);
    check(
      because: '${analyze.stdout}${analyze.stderr}',
      analyze.exitCode,
    ).equals(0);
  });
}
