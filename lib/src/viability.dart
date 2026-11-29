part of 'sanitizer.dart';

AstNode _climb(
  AstNode node,
  bool Function(AstNode parent, AstNode child) passes,
) {
  var cur = node;
  for (
    var parent = cur.parent;
    parent != null && passes(parent, cur);
    parent = cur.parent
  ) {
    cur = parent;
  }
  return cur;
}

/// Static pre-check that a `Type.member` site can possibly verify, so that
/// sites which cannot are never handed to the resolve loop.
final class _Viability(final TypeProvider typeProvider, final Uri selfUri) {
  /// Why [site] can never verify, or null when it might.
  String? whyNot(
    Expression site,
    String member, {
    Element? memberElement,
    String? typedSlot,
  }) {
    if (_holdersOf(memberElement).any((e) => e.metadata.hasUseResult)) {
      return 'resolves to a @useResult member, whose shorthand dart analyze '
          'reports as unused';
    }
    // Selector chains (`PropertyAccess`, `MethodInvocation`, `IndexExpression`,
    // `CascadeExpression`, `PostfixExpression`) only propagate their context
    // type to a direct selector target — never through parentheses or a
    // conditional expression (`(Box.all(5)).let(...)` has no context type).
    var head = _climb(site, _isSelectorFor);
    head = _climb(head, _passesContextTo);
    final context = _contextOf(head);
    if (context != null) {
      return _refusal(
        context,
        member,
        memberElement: memberElement,
        typedSlot: typedSlot,
      );
    }
    final type = head is Expression ? head.staticType : null;
    if (type is! InterfaceType ||
        type.element.getStatic(member) != null ||
        type.element.allSupertypes.any(
          (t) => t.element.getStatic(member) != null,
        )) {
      return null;
    }
    return 'neither ${type.getDisplayString()} nor a supertype declares '
        'static $member';
  }

  /// The `_typeKey` of [site]'s slot when a licensed rebind may land there: an
  /// argument, a typed declaration, a field initializer, a return or yield, a
  /// collection or record element, a constant or relational pattern, an index
  /// or binary operator operand, a compound or non-promotable setter/cascade
  /// assignment RHS, or a parameter default whose context type is an interface
  /// type, reached only through wrappers that pass the value on unobserved
  /// ([_isTransparent]).
  /// Keyed without one trailing `?`: a nullable slot types the shorthand
  /// as its non-null class. Null elsewhere — a cascade target, a promotable
  /// assignment or an inferred declaration observes the shorthand's own static
  /// type.
  String? typedSlotOf(Expression site) {
    final head = _climb(site, _isTransparent);
    if (_isInPinnedSlot(head.parent, head)) {
      if (_contextOf(head) case final DartType rawSlot) {
        var slot = rawSlot;
        while (slot is InterfaceType && slot.isDartAsyncFutureOr) {
          slot = slot.typeArguments.first;
        }
        if (slot is InterfaceType) {
          final key = _typeKey(slot);
          return key.endsWith('?') ? key.substring(0, key.length - 1) : key;
        }
      }
    }
    return null;
  }

  bool _isInPinnedSlot(AstNode? parent, AstNode head) => switch (parent) {
    ArgumentList() => !_isUnpinnedGenericArgument(head as Argument),
    VariableDeclaration() ||
    ConstructorFieldInitializer() ||
    ListLiteral() ||
    SetOrMapLiteral() ||
    MapLiteralEntry() ||
    ConstantPattern() ||
    RelationalPattern() ||
    FormalParameterDefaultClause() => true,
    (ReturnStatement() || YieldStatement() || ExpressionFunctionBody()) &&
        final node =>
      _hasPinnedReturnSlot(node?.thisOrAncestorOfType()),
    RecordLiteral(:final fields) =>
      _recordFieldContext(parent, fields, head, pinnedOnly: true) != null,
    IndexExpression(:final index) => identical(index, head),
    BinaryExpression(:final operator, :final rightOperand) =>
      identical(rightOperand, head) &&
          operator.type != .EQ_EQ &&
          operator.type != .BANG_EQ &&
          operator.type != .QUESTION_QUESTION &&
          operator.type != .AMPERSAND_AMPERSAND &&
          operator.type != .BAR_BAR,
    AssignmentExpression(:final operator, :final rightHandSide) =>
      identical(rightHandSide, head) &&
          ((operator.type != .EQ && operator.type != .QUESTION_QUESTION_EQ) ||
              (parent.writeElement is PropertyAccessorElement &&
                  (parent.parent is ExpressionStatement ||
                      parent.parent is CascadeExpression))),
    _ => false,
  };

  bool _hasPinnedReturnSlot(FunctionBody? body) => switch (body?.parent) {
    ConstructorDeclaration() => true,
    MethodDeclaration(:final returnType, :final declaredFragment) =>
      returnType != null ||
          declaredFragment?.element.returnType is! DynamicType,
    FunctionExpression(parent: FunctionDeclaration(:final returnType)) =>
      returnType != null,
    final FunctionExpression closure =>
      _closureReturnType(closure, pinnedOnly: true) != null,
    _ => false,
  };

  /// Whether [parent] passes [child]'s value through to its own slot
  /// unobserved. A switch scrutinee is observed by its patterns.
  static bool _isTransparent(AstNode parent, AstNode child) => switch (parent) {
    ParenthesizedExpression() ||
    NamedArgument() ||
    RecordLiteralNamedField() ||
    ForElement() ||
    NullAwareElement() => true,
    ConditionalExpression(:final thenExpression, :final elseExpression) =>
      identical(thenExpression, child) || identical(elseExpression, child),
    BinaryExpression(
      :final operator,
      :final leftOperand,
      :final rightOperand,
    ) =>
      operator.type == .QUESTION_QUESTION &&
          (identical(leftOperand, child) || identical(rightOperand, child)),
    SwitchExpressionCase(:final expression) => identical(expression, child),
    SwitchExpression(:final expression) => !identical(expression, child),
    IfElement(:final thenElement, :final elseElement) =>
      identical(thenElement, child) || identical(elseElement, child),
    _ => false,
  };

  /// Whether [parent] is a selector expression whose direct target is [child].
  static bool _isSelectorFor(AstNode? parent, AstNode child) =>
      switch (parent) {
        PropertyAccess(:final target) => identical(target, child),
        MethodInvocation(:final target) => identical(target, child),
        IndexExpression(:final target) => identical(target, child),
        CascadeExpression(:final target) => identical(target, child),
        PostfixExpression(:final operand) => identical(operand, child),
        _ => false,
      };

  /// Whether [parent] hands its own context type down to [child] as a
  /// value-level syntactic wrapper.
  static bool _passesContextTo(AstNode? parent, AstNode child) =>
      switch (parent) {
        ParenthesizedExpression() ||
        AwaitExpression() ||
        NamedArgument() ||
        RecordLiteralNamedField() ||
        ForElement() ||
        NullAwareElement() => true,
        SwitchExpression(:final expression) => !identical(expression, child),
        ConditionalExpression(:final thenExpression, :final elseExpression) =>
          identical(thenExpression, child) || identical(elseExpression, child),
        BinaryExpression(:final operator, :final leftOperand) =>
          operator.type == .QUESTION_QUESTION && identical(leftOperand, child),
        SwitchExpressionCase(:final expression) => identical(expression, child),
        IfElement(:final thenElement, :final elseElement) =>
          identical(thenElement, child) || identical(elseElement, child),
        _ => false,
      };

  /// The context type at [head], null when the syntax doesn't tell. Positions
  /// with no context type at all report `Never`: it declares nothing, and no
  /// site with a real `Never` context could convert either.
  DartType? _contextOf(AstNode head) {
    final none = typeProvider.neverType;
    final bool = typeProvider.boolType;
    final parent = head.parent;
    if (parent == null) return null;
    if (_isSelectorFor(parent, head)) return none;
    return switch (parent) {
      ExpressionStatement() ||
      AsExpression() ||
      IsExpression() ||
      InterpolationExpression() => none,
      SwitchExpression(:final expression) || SwitchStatement(:final expression)
          when identical(expression, head) =>
        none,
      VariableDeclaration(:final parent) =>
        parent is VariableDeclarationList ? parent.type?.type ?? none : none,
      ConstructorFieldInitializer(:final fieldName) =>
        switch (fieldName.element) {
          FieldElement(:final type) => type,
          PropertyAccessorElement(:final variable) => variable.type,
          _ => null,
        },
      ThrowExpression() => typeProvider.objectType,
      PrefixExpression(:final operator) => operator.type == .BANG ? bool : none,
      IndexExpression(:final index) when identical(index, head) =>
        _indexContext(parent),
      BinaryExpression() => _binaryContext(parent, head),
      IfStatement(:final expression) ||
      IfElement(:final expression) ||
      WhileStatement(condition: final expression) ||
      DoStatement(condition: final expression) ||
      Assertion(condition: final expression) ||
      WhenClause(:final expression) when identical(expression, head) => bool,
      ConstantPattern(:final expression) when identical(expression, head) =>
        parent.matchedValueType,
      RelationalPattern(:final operand, :final operator)
          when identical(operand, head) =>
        operator.type == .EQ_EQ || operator.type == .BANG_EQ
            ? parent.matchedValueType
            : _firstParamType(parent.element),
      RecordLiteral(:final fields) => _recordFieldContext(
        parent,
        fields,
        head,
        pinnedOnly: false,
      ),
      ArgumentList() => _argumentContext(head as Argument),
      AssignmentExpression(:final operator, :final rightHandSide)
          when identical(rightHandSide, head) =>
        operator.type == .EQ || operator.type == .QUESTION_QUESTION_EQ
            ? parent.writeType
            : _firstParamType(parent.element),
      FormalParameterDefaultClause(parent: final FormalParameter param) =>
        param.declaredFragment?.element.type,
      ReturnStatement() || ExpressionFunctionBody() => switch (parent
          .thisOrAncestorOfType<FunctionBody>()) {
        final body? => _returnContext(body),
        null => null,
      },
      YieldStatement() => switch (parent.thisOrAncestorOfType<FunctionBody>()) {
        final body? => _yieldContext(parent, body),
        null => null,
      },
      ForEachPartsWithDeclaration(:final loopVariable, :final iterable)
          when identical(iterable, head) =>
        switch (loopVariable.type?.type) {
          final varType? => _forEachIterableType(parent, varType),
          null => none,
        },
      ForEachPartsWithIdentifier(:final identifier, :final iterable)
          when identical(iterable, head) =>
        switch (identifier.staticType) {
          final varType? => _forEachIterableType(parent, varType),
          null => null,
        },
      ForEachPartsWithPattern(:final pattern, :final iterable)
          when identical(iterable, head) =>
        switch (pattern) {
          WildcardPattern(:final type?) => switch (type.type) {
            final varType? => _forEachIterableType(parent, varType),
            null => null,
          },
          _ when !_patternHasType(pattern) => none,
          _ => null,
        },
      SpreadElement(:final expression) when identical(expression, head) =>
        switch (parent.parent) {
          final ListLiteral lit => switch (_downwardsElementContext(lit)) {
            final NeverType n => n,
            final elem? => typeProvider.iterableType(elem),
            null => null,
          },
          final SetOrMapLiteral lit when lit.isSet =>
            switch (_downwardsElementContext(lit)) {
              final NeverType n => n,
              final elem? => typeProvider.iterableType(elem),
              null => null,
            },
          _ => null,
        },
      ListLiteral() => _downwardsElementContext(parent),
      SetOrMapLiteral() =>
        parent.isSet ? _downwardsElementContext(parent) : none,
      MapLiteralEntry(:final key) => _downwardsMapEntryContext(
        parent,
        isKey: identical(key, head),
      ),
      _ => null,
    };
  }

  static DartType? _firstParamType(Element? element) {
    final type = element is ExecutableElement
        ? element.formalParameters.firstOrNull?.type
        : null;
    return type is TypeParameterType ? null : type;
  }

  static DartType? _indexContext(IndexExpression indexExpr) => _firstParamType(
    indexExpr.element ??
        switch (indexExpr.parent) {
          AssignmentExpression(:final leftHandSide, :final writeElement)
              when identical(leftHandSide, indexExpr) =>
            writeElement,
          PostfixExpression(:final operand, :final writeElement) ||
          PrefixExpression(
            :final operand,
            :final writeElement,
          ) when identical(operand, indexExpr) => writeElement,
          _ => null,
        },
  );

  DartType? _binaryContext(BinaryExpression parent, AstNode head) {
    final op = parent.operator.type;
    if (op == .AMPERSAND_AMPERSAND || op == .BAR_BAR) {
      return typeProvider.boolType;
    }
    if (op == .QUESTION_QUESTION && identical(parent.rightOperand, head)) {
      final binHead = _climb(parent, _passesContextTo);
      final outer = _contextOf(binHead);
      return outer != null && outer is! NeverType
          ? outer
          : parent.leftOperand.staticType;
    }
    if (identical(parent.leftOperand, head)) return typeProvider.neverType;
    if (op == .EQ_EQ || op == .BANG_EQ) return parent.leftOperand.staticType;
    return _firstParamType(parent.element);
  }

  DartType? _recordFieldContext(
    RecordLiteral record,
    NodeList<RecordLiteralField> fields,
    AstNode field, {
    required bool pinnedOnly,
  }) {
    final head = _climb(record, pinnedOnly ? _isTransparent : _passesContextTo);
    if (pinnedOnly && !_isInPinnedSlot(head.parent, head)) return null;
    var ctx = _contextOf(head);
    while (ctx is InterfaceType && ctx.isDartAsyncFutureOr) {
      ctx = ctx.typeArguments.first;
    }
    if (ctx is NeverType) return pinnedOnly ? null : ctx;
    if (ctx is! RecordType) return null;
    if (field is RecordLiteralNamedField) {
      final name = field.name.lexeme;
      for (final f in ctx.namedFields) {
        if (f.name == name) return f.type;
      }
      return pinnedOnly ? null : typeProvider.neverType;
    }
    var posIndex = 0;
    for (final f in fields) {
      if (identical(f, field)) break;
      if (f is! RecordLiteralNamedField) posIndex++;
    }
    if (posIndex < ctx.positionalFields.length) {
      return ctx.positionalFields[posIndex].type;
    }
    return pinnedOnly ? null : typeProvider.neverType;
  }

  static bool _hasExplicitTypeArgs(AstNode? call) => switch (call) {
    MethodInvocation(:final typeArguments) ||
    FunctionExpressionInvocation(:final typeArguments) => typeArguments != null,
    InstanceCreationExpression(:final constructorName) =>
      constructorName.type.typeArguments != null,
    _ => true,
  };

  bool _callHasNoContext(Argument arg) {
    if (arg.parent?.parent case final call?) {
      var callHead = _climb(call, _isSelectorFor);
      callHead = _climb(callHead, _passesContextTo);
      return _contextOf(callHead) == typeProvider.neverType;
    }
    return false;
  }

  bool _isUnpinnedGenericArgument(Argument arg) {
    final param = arg.correspondingParameter;
    if (param == null) return false;
    final call = arg.parent?.parent;
    if (_hasExplicitTypeArgs(call)) return false;
    return switch (param.baseElement.type) {
      TypeParameterType(:final element)
          when element.enclosingElement is! InstanceElement ||
              call is InstanceCreationExpression =>
        call is! Expression || typedSlotOf(call) == null,
      _ => false,
    };
  }

  TypeParameterElement? _unpinnedReturnParam(Argument arg) {
    final param = arg.correspondingParameter;
    if (param == null) return null;
    final call = arg.parent?.parent;
    if (_hasExplicitTypeArgs(call)) return null;
    var base = param.baseElement.type;
    while (base is InterfaceType && base.isDartAsyncFutureOr) {
      base = base.typeArguments.first;
    }
    if (base is! FunctionType) return null;
    var ret = base.returnType;
    while (ret is InterfaceType &&
        (ret.isDartAsyncFuture || ret.isDartAsyncFutureOr)) {
      ret = ret.typeArguments.first;
    }
    if (ret case TypeParameterType(:final element)
        when element.enclosingElement is! InstanceElement ||
            call is InstanceCreationExpression) {
      if (call is! Expression || typedSlotOf(call) == null) {
        return element;
      }
    }
    return null;
  }

  DartType? _argumentContext(Argument arg) {
    final param = arg.correspondingParameter;
    if (param == null) return null;
    if (_isUnpinnedGenericArgument(arg)) {
      if (param.baseElement.type case TypeParameterType(:final element)) {
        if (_callHasNoContext(arg)) {
          return element.bound ?? typeProvider.neverType;
        }
        return null;
      }
    }
    final type = param.type;
    return type is TypeParameterType ? null : type;
  }

  DartType? _closureReturnType(
    FunctionExpression closure, {
    required bool pinnedOnly,
  }) {
    final head = _climb(
      closure,
      pinnedOnly ? _isTransparent : _passesContextTo,
    );
    final parent = head.parent;
    if (parent is ArgumentList && head is Argument) {
      if (_unpinnedReturnParam(head) case final element?) {
        if (pinnedOnly) return null;
        return _callHasNoContext(head)
            ? (element.bound ?? typeProvider.neverType)
            : null;
      }
    }
    if (pinnedOnly && !_isInPinnedSlot(parent, head)) return null;
    var ctx = _contextOf(head);
    while (ctx is InterfaceType && ctx.isDartAsyncFutureOr) {
      ctx = ctx.typeArguments.first;
    }
    return switch (ctx) {
      FunctionType(:final returnType) => returnType,
      NeverType() when !pinnedOnly => ctx,
      _ => null,
    };
  }

  DartType? _functionReturnType(FunctionBody body) {
    final owner = body.parent;
    return switch (owner) {
      MethodDeclaration(:final returnType) =>
        returnType == null &&
                owner.declaredFragment?.element.returnType is DynamicType
            ? typeProvider.neverType
            : owner.declaredFragment?.element.returnType,
      FunctionExpression(:final parent) when parent is FunctionDeclaration =>
        parent.returnType == null
            ? typeProvider.neverType
            : owner.declaredFragment?.element.returnType,
      FunctionExpression() => _closureReturnType(owner, pinnedOnly: false),
      _ => null,
    };
  }

  /// The context type of a `return` (or `=>` body) in [body]: its function's
  /// declared or context-derived return type, unwrapped once for an `async`
  /// body.
  DartType? _returnContext(FunctionBody body) {
    if (body.isGenerator) return null;
    final owner = body.parent;
    final type = owner is ConstructorDeclaration
        ? owner.declaredFragment?.element.returnType
        : _functionReturnType(body);
    if (body.isAsynchronous &&
        type is InterfaceType &&
        type.isDartAsyncFuture) {
      return type.typeArguments.first;
    }
    return type;
  }

  /// The context type of a `yield` (or `yield*`) in [body]: for plain `yield`,
  /// the element type `T` of the enclosing generator's `Iterable<T>` or
  /// `Stream<T>` return type; for `yield*`, the return type itself.
  DartType? _yieldContext(YieldStatement node, FunctionBody body) {
    if (!body.isGenerator) return null;
    final type = _functionReturnType(body);
    if (type is NeverType) return type;
    if (node.star != null) return type;
    if (type is InterfaceType &&
        (type.isDartCoreIterable || type.isDartAsyncStream) &&
        type.typeArguments.isNotEmpty) {
      return type.typeArguments.first;
    }
    return null;
  }

  static DartType? _elementType(DartType? literal, int index) =>
      literal is InterfaceType && literal.typeArguments.length > index
      ? literal.typeArguments[index]
      : null;

  DartType _forEachIterableType(ForEachParts parts, DartType elementType) {
    final owner = parts.parent;
    final isAsync =
        (owner is ForStatement && owner.awaitKeyword != null) ||
        (owner is ForElement && owner.awaitKeyword != null);
    return isAsync
        ? typeProvider.streamType(elementType)
        : typeProvider.iterableType(elementType);
  }

  static bool _patternHasType(DartPattern pattern) => switch (pattern) {
    DeclaredVariablePattern(:final type) ||
    WildcardPattern(:final type) => type != null,
    CastPattern() || ObjectPattern() => true,
    ParenthesizedPattern(:final pattern) ||
    NullAssertPattern(:final pattern) ||
    NullCheckPattern(:final pattern) => _patternHasType(pattern),
    LogicalAndPattern(:final leftOperand, :final rightOperand) ||
    LogicalOrPattern(
      :final leftOperand,
      :final rightOperand,
    ) => _patternHasType(leftOperand) || _patternHasType(rightOperand),
    ListPattern(:final typeArguments, :final elements) =>
      typeArguments != null ||
          elements.any(
            (e) => switch (e) {
              DartPattern() => _patternHasType(e),
              RestPatternElement(:final pattern?) => _patternHasType(pattern),
              _ => false,
            },
          ),
    MapPattern(:final typeArguments, :final elements) =>
      typeArguments != null ||
          elements.any(
            (e) => switch (e) {
              MapPatternEntry(:final value) => _patternHasType(value),
              _ => false,
            },
          ),
    RecordPattern(:final fields) => fields.any(
      (f) => _patternHasType(f.pattern),
    ),
    _ => false,
  };

  /// Element context type supplied top-down to [literal] (explicit `<T>` on the
  /// literal itself, or an enclosing `Iterable<T>` context); `Never` when the
  /// literal's element type was inferred only bottom-up from its elements.
  DartType? _downwardsElementContext(TypedLiteral literal) {
    if (literal.typeArguments != null) {
      return _elementType(literal.staticType, 0);
    }
    final head = _climb(literal, _passesContextTo);
    final parent = head.parent;
    if (parent is SpreadElement) {
      return switch (parent.parent) {
        final ListLiteral enc => _downwardsElementContext(enc),
        final SetOrMapLiteral enc when enc.isSet => _downwardsElementContext(
          enc,
        ),
        _ => typeProvider.neverType,
      };
    }
    if (parent is ArgumentList && head is Argument) {
      if (_hasUnpinnedCollectionTypeParam(head)) {
        return typeProvider.neverType;
      }
    }
    var outer = _contextOf(head);
    while (outer is InterfaceType && outer.isDartAsyncFutureOr) {
      outer = outer.typeArguments.first;
    }
    return switch (outer) {
      NeverType() || DynamicType() || VoidType() => typeProvider.neverType,
      InterfaceType() =>
        outer.asInstanceOf(typeProvider.iterableElement)?.typeArguments.first ??
            typeProvider.neverType,
      null => null,
      _ => typeProvider.neverType,
    };
  }

  DartType? _downwardsMapEntryContext(
    MapLiteralEntry entry, {
    required bool isKey,
  }) {
    final map = entry.thisOrAncestorOfType<SetOrMapLiteral>();
    if (map == null) return null;
    final index = isKey ? 0 : 1;
    if (map.typeArguments != null) return _elementType(map.staticType, index);
    final head = _climb(map, _passesContextTo);
    if (head.parent is SpreadElement) {
      return switch (head.parent?.parent) {
        final SetOrMapLiteral enc when enc.isMap => _downwardsMapLiteralContext(
          enc,
          index,
        ),
        _ => typeProvider.neverType,
      };
    }
    return _downwardsMapLiteralContext(map, index, head: head);
  }

  DartType? _downwardsMapLiteralContext(
    SetOrMapLiteral map,
    int index, {
    AstNode? head,
  }) {
    if (map.typeArguments != null) return _elementType(map.staticType, index);
    final mapHead = head ?? _climb(map, _passesContextTo);
    if (mapHead.parent is ArgumentList && mapHead is Argument) {
      if (_hasUnpinnedCollectionTypeParam(mapHead)) {
        return typeProvider.neverType;
      }
    }
    var outer = _contextOf(mapHead);
    while (outer is InterfaceType && outer.isDartAsyncFutureOr) {
      outer = outer.typeArguments.first;
    }
    return switch (outer) {
      NeverType() || DynamicType() || VoidType() => typeProvider.neverType,
      InterfaceType() =>
        outer.asInstanceOf(typeProvider.mapElement)?.typeArguments[index] ??
            typeProvider.neverType,
      null => null,
      _ => typeProvider.neverType,
    };
  }

  /// Whether [arg]'s declared parameter type mentions an unconstrained type
  /// parameter of the call that no outer context on the call can pin (such as
  /// `List.of([Fit.a, Fit.b])` or `ValueNotifier([Fit.a, Fit.b])` in an
  /// untyped variable).
  bool _hasUnpinnedCollectionTypeParam(Argument arg) {
    final param = arg.correspondingParameter;
    if (param == null) return false;
    final call = arg.parent?.parent;
    if (_hasExplicitTypeArgs(call)) return false;
    final unbound = <TypeParameterElement>{};
    _collectCallTypeParams(param.baseElement.type, call, unbound);
    if (unbound.isEmpty) return false;

    final baseReturn = switch (call) {
      MethodInvocation(:final methodName) =>
        switch (methodName.element?.baseElement) {
          ExecutableElement(:final returnType) => returnType,
          _ => null,
        },
      InstanceCreationExpression(:final constructorName) =>
        constructorName.element?.baseElement.returnType,
      FunctionExpressionInvocation(:final element) =>
        element?.baseElement.returnType,
      _ => null,
    };
    AstNode? callCtxNode;
    if (call != null) {
      var callHead = _climb(call, _isSelectorFor);
      callHead = _climb(callHead, _passesContextTo);
      callCtxNode = callHead;
    }
    final callCtx = callCtxNode == null ? null : _contextOf(callCtxNode);
    final callUnconstrained =
        callCtx == null ||
        callCtx is NeverType ||
        callCtx is DynamicType ||
        callCtx is VoidType ||
        callCtx.isDartCoreObject;
    for (final tp in unbound) {
      final bound = tp.bound;
      if (bound != null && bound is! DynamicType && !bound.isDartCoreObject) {
        continue;
      }
      if (callUnconstrained ||
          (baseReturn != null && !_mentionsTypeParam(baseReturn, tp))) {
        return true;
      }
    }
    return false;
  }

  static void _collectCallTypeParams(
    DartType type,
    AstNode? call,
    Set<TypeParameterElement> out,
  ) {
    switch (type) {
      case TypeParameterType(:final element):
        if (element.enclosingElement is! InstanceElement ||
            call is InstanceCreationExpression) {
          out.add(element);
        }
      case InterfaceType(:final typeArguments):
        for (final arg in typeArguments) {
          _collectCallTypeParams(arg, call, out);
        }
      case FunctionType(:final returnType, :final formalParameters):
        _collectCallTypeParams(returnType, call, out);
        for (final p in formalParameters) {
          _collectCallTypeParams(p.type, call, out);
        }
      case RecordType(:final positionalFields, :final namedFields):
        for (final f in positionalFields) {
          _collectCallTypeParams(f.type, call, out);
        }
        for (final f in namedFields) {
          _collectCallTypeParams(f.type, call, out);
        }
    }
  }

  static bool _mentionsTypeParam(DartType type, TypeParameterElement target) =>
      switch (type) {
        TypeParameterType(:final element) => element == target,
        InterfaceType(:final typeArguments) => typeArguments.any(
          (a) => _mentionsTypeParam(a, target),
        ),
        FunctionType(:final returnType, :final formalParameters) =>
          _mentionsTypeParam(returnType, target) ||
              formalParameters.any((p) => _mentionsTypeParam(p.type, target)),
        RecordType(:final positionalFields, :final namedFields) =>
          positionalFields.any((f) => _mentionsTypeParam(f.type, target)) ||
              namedFields.any((f) => _mentionsTypeParam(f.type, target)),
        _ => false,
      };

  /// Enclosing untyped `List` or `Set` literal whose inferred element type
  /// would give [site] a valid shorthand context if `<Type>` were hoisted onto
  /// it; null when none applies.
  ({TypedLiteral literal, String? typedSlot})? hoistTargetFor(
    Expression site,
    String member, {
    Element? memberElement,
  }) {
    if (_holdersOf(memberElement).any((e) => e.metadata.hasUseResult)) {
      return null;
    }
    var head = _climb(site, _isSelectorFor);
    head = _climb(
      head,
      (parent, child) =>
          _passesContextTo(parent, child) ||
          (parent is BinaryExpression &&
              parent.operator.type == .QUESTION_QUESTION &&
              identical(parent.rightOperand, child)),
    );
    final parent = head.parent;
    if (parent is! TypedLiteral) return null;
    final elem = _literalInferredElement(parent);
    if (elem == null || _downwardsElementContext(parent) is! NeverType) {
      return null;
    }

    var root = parent;
    var rootElem = elem;
    final rootElemKey = _typeKey(elem);
    while (true) {
      final spreadHead = _climb(root, _passesContextTo);
      if (spreadHead.parent is! SpreadElement) break;
      final enc = spreadHead.parent?.parent;
      if (enc is! TypedLiteral) break;
      final encElem = _literalInferredElement(enc);
      if (encElem == null ||
          _downwardsElementContext(enc) is! NeverType ||
          _typeKey(encElem) != rootElemKey) {
        break;
      }
      root = enc;
      rootElem = encElem;
    }

    AstNode slotHead = site;
    while (true) {
      final slotParent = slotHead.parent;
      if (slotParent != null && _isTransparent(slotParent, slotHead)) {
        slotHead = slotParent;
        continue;
      }
      if (slotParent is TypedLiteral && !identical(slotParent, root)) {
        slotHead = slotParent;
        continue;
      }
      if (slotParent is SpreadElement && slotHead is Expression) {
        slotHead = slotParent;
        continue;
      }
      break;
    }
    final rawKey = _typeKey(rootElem);
    final slotKey = identical(slotHead.parent, root)
        ? (rawKey.endsWith('?')
              ? rawKey.substring(0, rawKey.length - 1)
              : rawKey)
        : null;

    if (_refusal(
          rootElem,
          member,
          memberElement: memberElement,
          typedSlot: slotKey,
        ) !=
        null) {
      return null;
    }
    return (literal: root, typedSlot: slotKey);
  }

  /// Why a context type [type] cannot hold a static [member] the verdict
  /// would accept, or null when it could. `FutureOr<T>` resolves the
  /// shorthand on `T`; `Never` is [_contextOf]'s "no context type".
  String? _refusal(
    DartType type,
    String member, {
    Element? memberElement,
    String? typedSlot,
  }) {
    var t = type;
    while (t is InterfaceType && t.isDartAsyncFutureOr) {
      t = t.typeArguments.first;
    }
    if (t case InterfaceType(:final element)) {
      if (element.getStatic(member) case final target?) {
        final origContainer = memberElement?.enclosingElement;
        if (origContainer is InterfaceElement &&
            origContainer.baseElement != element.baseElement) {
          if (!_mayBeLicensedRebind(memberElement, target, selfUri)) {
            return 'rebinds to ${element.name}.$member';
          }
          if (typedSlot == null) {
            return 'rebinds to ${element.name}.$member outside a typed slot';
          }
        }
        return null;
      }
    }
    return switch (t) {
      TypeParameterType() || DynamicType() || InvalidType() => null,
      NeverType() => 'no context type',
      // An interface lacking it; void, function and record types declare
      // nothing.
      _ => 'context type ${t.getDisplayString()} declares no static $member',
    };
  }

  static bool _mayBeLicensedRebind(
    Element? original,
    Element target,
    Uri selfUri,
  ) {
    if (original is ConstructorElement && target is ConstructorElement) {
      final seen = <ConstructorElement>{};
      var cur = target;
      while (cur.isFactory) {
        final next = cur.redirectedConstructor;
        if (next == null || !seen.add(cur.baseElement)) break;
        cur = next;
      }
      return !identical(cur, target) && cur.baseElement == original.baseElement;
    }
    if (original is PropertyAccessorElement &&
        target is PropertyAccessorElement) {
      final origVar = original.variable;
      final targetVar = target.variable;
      if (!origVar.isConst || !targetVar.isConst) return false;
      if (original.library.uri == selfUri || target.library.uri == selfUri) {
        return false;
      }
      final v1 = origVar.computeConstantValue();
      final v2 = targetVar.computeConstantValue();
      if (v1 != null && v1.hasKnownValue && v2 != null && v2.hasKnownValue) {
        return v1 == v2;
      }
      return true;
    }
    return false;
  }
}

extension _InterfaceLookup on InterfaceElement {
  /// A static member or constructor called [name], if declared here.
  Element? getStatic(String name) {
    final method = getMethod(name);
    if (method != null && method.isStatic) return method;
    final getter = getGetter(name);
    if (getter != null && getter.isStatic) return getter;
    if (name == 'new') return unnamedConstructor ?? getNamedConstructor(name);
    return getNamedConstructor(name);
  }
}
