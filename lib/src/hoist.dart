part of 'sanitizer.dart';

typedef _HoistEntry = ({_Candidate candidate, Element? targetElement});

extension _TypedLiteralBracket on TypedLiteral {
  int leftBracketOffset() => switch (this) {
    ListLiteral(:final leftBracket) ||
    SetOrMapLiteral(:final leftBracket) => leftBracket.offset,
  };

  NodeList<CollectionElement> literalElements() => switch (this) {
    ListLiteral(:final elements) ||
    SetOrMapLiteral(:final elements) => elements,
  };
}

InterfaceType? _literalInferredElement(TypedLiteral literal) {
  if (literal.typeArguments != null) return null;
  final type = literal.staticType;
  if (type is! InterfaceType || type.typeArguments.length != 1) return null;
  if (literal is ListLiteral && !type.isDartCoreList) return null;
  if (literal is SetOrMapLiteral && (!literal.isSet || !type.isDartCoreSet)) {
    return null;
  }
  final elem = type.typeArguments.first;
  if (elem is! InterfaceType || elem.isDartCoreObject) return null;
  return elem;
}

String _stripNullable(String key) =>
    key.endsWith('?') ? key.substring(0, key.length - 1) : key;

Set<String> _enclosingTypeParamNames(AstNode node) {
  final names = <String>{};
  for (AstNode? cur = node; cur != null; cur = cur.parent) {
    final params = switch (cur) {
      ClassDeclaration(:final namePart) => namePart.typeParameters,
      EnumDeclaration(:final namePart) => namePart.typeParameters,
      ExtensionTypeDeclaration(:final namePart) => namePart.typeParameters,
      MixinDeclaration(:final typeParameters) ||
      ExtensionDeclaration(:final typeParameters) ||
      MethodDeclaration(:final typeParameters) ||
      FunctionExpression(:final typeParameters) ||
      GenericTypeAlias(:final typeParameters) ||
      FunctionTypeAlias(:final typeParameters) => typeParameters,
      _ => null,
    };
    if (params != null) {
      for (final p in params.typeParameters) {
        names.add(p.name.lexeme);
      }
    }
  }
  return names;
}

String? _spellLiteralTypeArg(
  TypedLiteral literal,
  List<_HoistEntry> entries,
  ResolvedUnitResult unit,
) {
  final elemType = _literalInferredElement(literal);
  if (elemType == null) return null;
  final shadowed = _enclosingTypeParamNames(literal);
  final isNullable = elemType.nullabilitySuffix == .question;
  final nullSuffix = isNullable ? '?' : '';
  final nonNullKey = _stripNullable(_typeKey(elemType));

  for (final (:candidate, :targetElement) in entries) {
    final unshadowed =
        candidate.owner.contains('.') || !shadowed.contains(candidate.owner);
    if (targetElement is TypeAliasElement &&
        targetElement.typeParameters.isEmpty &&
        unshadowed) {
      final aliased = targetElement.aliasedType;
      if (_stripNullable(_typeKey(aliased)) == nonNullKey) {
        final aliasNullable = aliased.nullabilitySuffix == .question;
        if (!aliasNullable) return '${candidate.owner}$nullSuffix';
        if (isNullable) return candidate.owner;
      }
    }
  }

  for (final (:candidate, :targetElement) in entries) {
    final unshadowed =
        candidate.owner.contains('.') || !shadowed.contains(candidate.owner);
    if (targetElement is InterfaceElement &&
        targetElement.baseElement == elemType.element.baseElement &&
        unshadowed) {
      if (elemType.typeArguments.isEmpty) {
        return '${candidate.owner}$nullSuffix';
      }
      final args = <String>[];
      for (final arg in elemType.typeArguments) {
        final spelled = _spellInScopeType(arg, unit, shadowed);
        if (spelled == null) return null;
        args.add(spelled);
      }
      return '${candidate.owner}<${args.join(', ')}>$nullSuffix';
    }
  }

  return _spellInScopeType(elemType, unit, shadowed);
}

String? _spellInScopeType(
  DartType type,
  ResolvedUnitResult unit,
  Set<String> shadowed,
) {
  if (type is DynamicType) return 'dynamic';
  if (type is VoidType) return 'void';
  if (type is NeverType) {
    return type.nullabilitySuffix == .question ? 'Never?' : 'Never';
  }
  if (type is! InterfaceType) return null;
  final element = type.element.baseElement;
  final name = element.name;
  if (name == null || name.isEmpty) return null;
  final ownerName = _lookupInScopeName(element, name, unit, shadowed);
  if (ownerName == null) return null;
  final nullSuffix = type.nullabilitySuffix == .question ? '?' : '';
  if (type.typeArguments.isEmpty) return '$ownerName$nullSuffix';
  final args = <String>[];
  for (final arg in type.typeArguments) {
    final spelled = _spellInScopeType(arg, unit, shadowed);
    if (spelled == null) return null;
    args.add(spelled);
  }
  return '$ownerName<${args.join(', ')}>$nullSuffix';
}

String? _lookupInScopeName(
  Element target,
  String name,
  ResolvedUnitResult unit,
  Set<String> shadowed,
) {
  final fragment = unit.unit.declaredFragment;
  if (fragment == null) return null;
  if (!shadowed.contains(name) &&
      fragment.scope.lookup(name).getter?.baseElement == target) {
    return name;
  }
  for (
    LibraryFragment? cur = fragment;
    cur != null;
    cur = cur.enclosingFragment
  ) {
    for (final imp in cur.libraryImports) {
      final prefixName = imp.prefix?.element.name;
      if (prefixName == null || prefixName.isEmpty) continue;
      if (fragment.scope.lookup(prefixName).getter is! PrefixElement) continue;
      if (imp.namespace.get2('$prefixName.$name')?.baseElement == target) {
        return '$prefixName.$name';
      }
    }
  }
  return null;
}

List<_HoistExprSig> _hoistElementSignatures(TypedLiteral literal) {
  final out = <_HoistExprSig>[];
  for (final element in literal.literalElements()) {
    _walkHoistCollectionElement(element, out);
  }
  return out;
}

void _walkHoistCollectionElement(
  CollectionElement element,
  List<_HoistExprSig> out,
) {
  switch (element) {
    case IfElement(:final thenElement, :final elseElement):
      _walkHoistCollectionElement(thenElement, out);
      if (elseElement != null) _walkHoistCollectionElement(elseElement, out);
    case ForElement(:final body):
      _walkHoistCollectionElement(body, out);
    case NullAwareElement(:final value):
      _walkHoistExpr(value, out);
    case SpreadElement(:final expression):
      _walkHoistExpr(expression, out);
    case MapLiteralEntry(:final key, :final value):
      _walkHoistExpr(key, out);
      _walkHoistExpr(value, out);
    case Expression():
      _walkHoistExpr(element, out);
    case _:
      break;
  }
}

void _walkHoistExpr(Expression expr, List<_HoistExprSig> out) {
  final shorthandOffset = switch (expr) {
    DotShorthandPropertyAccess(:final period) ||
    DotShorthandInvocation(:final period) ||
    DotShorthandConstructorInvocation(:final period) => period.offset,
    _ => null,
  };
  final type = expr.staticType;
  final baseKey = type == null ? null : _typeKey(type);
  final typeArgs = switch (expr) {
    InvocationExpression(:final typeArgumentTypes?)
        when typeArgumentTypes.isNotEmpty =>
      typeArgumentTypes.map(_typeKey).join(','),
    FunctionReference(:final typeArgumentTypes?)
        when typeArgumentTypes.isNotEmpty =>
      typeArgumentTypes.map(_typeKey).join(','),
    _ => null,
  };
  out.add((
    sig: typeArgs == null ? baseKey : '$baseKey<$typeArgs>',
    shorthandOffset: shorthandOffset,
  ));
  switch (expr) {
    case ParenthesizedExpression(:final expression) ||
        AwaitExpression(:final expression) ||
        CascadeExpression(target: final expression):
      _walkHoistExpr(expression, out);
    case PostfixExpression(:final operand, :final operator)
        when operator.type == .BANG:
      _walkHoistExpr(operand, out);
    case ConditionalExpression(:final thenExpression, :final elseExpression):
      _walkHoistExpr(thenExpression, out);
      _walkHoistExpr(elseExpression, out);
    case BinaryExpression(
          :final operator,
          :final leftOperand,
          :final rightOperand,
        )
        when operator.type == .QUESTION_QUESTION:
      _walkHoistExpr(leftOperand, out);
      _walkHoistExpr(rightOperand, out);
    case SwitchExpression(:final cases):
      for (final c in cases) {
        _walkHoistExpr(c.expression, out);
      }
    case TypedLiteral():
      for (final e in expr.literalElements()) {
        _walkHoistCollectionElement(e, out);
      }
    case RecordLiteral(:final fields):
      for (final f in fields) {
        _walkHoistExpr(f.fieldExpression, out);
      }
    case FunctionExpression(:final body):
      if (body case ExpressionFunctionBody(:final expression)) {
        _walkHoistExpr(expression, out);
      }
    case InstanceCreationExpression(:final argumentList) ||
        DotShorthandConstructorInvocation(:final argumentList) ||
        DotShorthandInvocation(:final argumentList):
      _walkHoistArgs(argumentList, out);
    case MethodInvocation(:final target, :final argumentList):
      if (target != null && !_CandidateCollector._isTypeRef(target)) {
        _walkHoistExpr(target, out);
      }
      _walkHoistArgs(argumentList, out);
    case FunctionExpressionInvocation(:final function, :final argumentList):
      _walkHoistExpr(function, out);
      _walkHoistArgs(argumentList, out);
    case PropertyAccess(:final target)
        when target != null && !_CandidateCollector._isTypeRef(target):
      _walkHoistExpr(target, out);
    case IndexExpression(:final target):
      if (target != null) _walkHoistExpr(target, out);
  }
}

void _walkHoistArgs(ArgumentList argumentList, List<_HoistExprSig> out) {
  for (final arg in argumentList.arguments) {
    _walkHoistExpr(arg.argumentExpression, out);
  }
}

bool _hoistElementsMatch(
  List<String?> expected,
  List<_HoistExprSig>? actual,
  Set<int>? activeShorthandOffsets,
) {
  if (actual == null || actual.length != expected.length) return false;
  for (var i = 0; i < expected.length; i++) {
    final (:sig, :shorthandOffset) = actual[i];
    if (shorthandOffset != null &&
        activeShorthandOffsets != null &&
        activeShorthandOffsets.contains(shorthandOffset)) {
      continue;
    }
    if (sig != expected[i]) return false;
  }
  return true;
}
