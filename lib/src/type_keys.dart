part of 'sanitizer.dart';

/// `ReturnType(params)` of a constructor, instantiated as resolved — the
/// identity [_ResolvedShorthand.forwardsTo] compares across a redirect.
String _constructorSignature(ConstructorElement e) =>
    '${_typeKey(e.returnType)}${_parametersOf(e)}';

/// The formal parameter list of [e]: kind and type of each (plus name for
/// named parameters; positional parameter names are ignored because callers
/// cannot reference them), positional in order, named sorted by name —
/// `only({left, right, top, bottom})` and `only({left, top, right, bottom})`
/// accept the same calls.
String _parametersOf(ConstructorElement e) {
  final positional = [
    for (final p in e.formalParameters)
      if (!p.isNamed) 'p:${p.isOptional ? 'o' : 'r'}:${_typeKey(p.type)}',
  ];
  final named = [
    for (final p in e.formalParameters)
      if (p.isNamed)
        'n:${p.name}:${p.isOptional ? 'o' : 'r'}:${_typeKey(p.type)}',
  ]..sort();
  return '(${[...positional, ...named].join(', ')})';
}

/// Type identity across two resolves. `getDisplayString` names a class
/// without its library, so two distinct classes called `X` display alike;
/// this key names every interface by library URI and name, recursively over
/// type arguments, function and record types, with nullability.
String _typeKey(
  DartType type, [
  Map<TypeParameterElement, String> local = const {},
]) {
  final nullable = switch (type.nullabilitySuffix) {
    .question => '?',
    .star => '*',
    .none => '',
  };
  String key(DartType t) => _typeKey(t, local);
  String keys(Iterable<DartType> types) => types.map(key).join(', ');
  String named(RecordTypeNamedField f) => '${key(f.type)} ${f.name}';
  return switch (type) {
    InterfaceType(:final element, :final typeArguments) =>
      '${element.library.uri}::${element.name}'
          '${typeArguments.isEmpty ? '' : '<${keys(typeArguments)}>'}'
          '$nullable',
    TypeParameterType(:final element) => switch (local[element]) {
      final position? => '$position$nullable',
      null =>
        '${element.library?.uri}::${element.enclosingElement?.displayName}'
            '.${element.name}$nullable',
    },
    FunctionType() => '${_functionKey(type, local)}$nullable',
    RecordType(:final positionalFields, :final namedFields) =>
      '(${keys(positionalFields.map((f) => f.type))}; '
          '${namedFields.map(named).join(', ')})$nullable',
    // dynamic, void, Never, invalid: no library to qualify.
    _ => type.getDisplayString(),
  };
}

/// A generic function type's own type parameters have no declaration that
/// identifies them across two resolves, so they are keyed by position,
/// bounds included: `T Function<T>(T)` keys alike wherever it is written.
String _functionKey(FunctionType f, Map<TypeParameterElement, String> outer) {
  final local = {
    ...outer,
    for (final (i, t) in f.typeParameters.indexed) t: '#${outer.length + i}',
  };
  String typeParameter(TypeParameterElement t) => switch (t.bound) {
    final bound? => '${local[t]} extends ${_typeKey(bound, local)}',
    null => '${local[t]}',
  };
  return '${_typeKey(f.returnType, local)} '
      'Function<${f.typeParameters.map(typeParameter).join(', ')}>'
      '(${f.formalParameters.map((p) => _parameterKey(p, local)).join(', ')})';
}

String _parameterKey(
  FormalParameterElement p, [
  Map<TypeParameterElement, String> local = const {},
]) => switch (p) {
  _ when p.isNamed =>
    '{${p.isRequired ? 'required ' : ''}${_typeKey(p.type, local)} ${p.name}}',
  _ when p.isOptionalPositional => '[${_typeKey(p.type, local)}]',
  _ => _typeKey(p.type, local),
};

/// Annotations that restrict where [element] may be used. A licensed rebind
/// onto a member carrying one the original lacks is a new restricted use,
/// which the analyzer does not always report: analyzer 14.4 skips its
/// `@visibleForTesting` check on a dot-shorthand constructor invocation.
Set<String> _restrictionsOf(Element? element) => {
  for (final holder in _holdersOf(element)) ...{
    if (holder.metadata.hasDeprecated) '@Deprecated',
    if (holder.metadata.hasDoNotSubmit) '@doNotSubmit',
    if (holder.metadata.hasExperimental) '@experimental',
    if (holder.metadata.hasInternal) '@internal',
    if (holder.metadata.hasProtected) '@protected',
    if (holder.metadata.hasVisibleForOverriding) '@visibleForOverriding',
    if (holder.metadata.hasVisibleForTemplate) '@visibleForTemplate',
    if (holder.metadata.hasVisibleForTesting) '@visibleForTesting',
    if (holder.metadata.hasVisibleOutsideTemplate) '@visibleOutsideTemplate',
  },
};

/// A field's annotations sit on the field, not on its getter; container-level
/// annotations (e.g. `@internal` or `@visibleForTesting` on the enclosing
/// class/enum/extension type) also restrict its members.
List<Element> _holdersOf(Element? element) => [
  ?element,
  if (element is PropertyAccessorElement) element.variable,
  ?element?.enclosingElement,
];

int _byOffset(_Candidate a, _Candidate b) {
  final unitCmp = a.unitPath.compareTo(b.unitPath);
  return unitCmp != 0 ? unitCmp : a.deleteStart.compareTo(b.deleteStart);
}

_DiagKey _keyOf(String path, Diagnostic d) => (
  path: path,
  severity: d.severity.name,
  code: d.diagnosticCode.lowerCaseName,
  message: d.message,
);

Map<_DiagKey, int> _census(ResolvedLibraryResult lib) {
  final counts = <_DiagKey, int>{};
  for (final unit in lib.units) {
    for (final d in unit.diagnostics) {
      counts.update(_keyOf(unit.path, d), (n) => n + 1, ifAbsent: () => 1);
    }
  }
  return counts;
}

List<Diagnostic> _byPosition(List<Diagnostic> diagnostics) =>
    [...diagnostics]..sort((a, b) => a.offset.compareTo(b.offset));
