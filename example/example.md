# shorthand_sanitizer example

Install the `shorthand` command, then run it from your project root:

```bash
dart install shorthand_sanitizer

shorthand                          # every existing root (lib, bin, test, ...)
shorthand --dart-format            # rewrite and format modified files
shorthand lib test --dry-run       # report only
shorthand --skip=AsyncValue.error  # keep listed members prefixed
```

For example:

<!-- no-compile -->

```dart
// Before
const heading = [
  FontVariation.weight(600),
  FontVariation.width(100),
  FontVariation.opticalSize(24),
];

final style = TextStyle(
  fontVariations: heading,
  decoration: TextDecoration.combine([
    TextDecoration.underline,
    TextDecoration.lineThrough,
  ]),
);

Widget title(String label) => Padding(
  padding: EdgeInsets.all(16),
  child: Text(
    label,
    style: style,
    textAlign: TextAlign.center,
    overflow: TextOverflow.ellipsis,
  ),
);

// After `shorthand --dart-format`
const heading = <FontVariation>[.weight(600), .width(100), .opticalSize(24)];

final style = TextStyle(
  fontVariations: heading,
  decoration: .combine([.underline, .lineThrough]),
);

Widget title(String label) => Padding(
  padding: .all(16),
  child: Text(label, style: style, textAlign: .center, overflow: .ellipsis),
);
```

`shorthand` hoists `<FontVariation>` on the untyped list and drops every
verified prefix; `--dart-format` runs `dart format` on modified files to reflow
what fits in 80 columns, cutting the snippet from 23 lines to 11.
