part of 'sanitizer.dart';

final class _Unviable({
  required final int offset,
  @override required final String display,
  @override required final String memberName,
  @override required final String? containerName,
  required final String reason,
}) implements _SiteName;

final class _CandidateCollector({
  required final TypeProvider typeProvider,
  required final Uri selfUri,
  required final String unitPath,
  required final String scopePath,
}) extends RecursiveAstVisitor<void> {
  final List<_Candidate> candidates = [];

  /// Candidates inside an untyped list or set literal that only gain a context
  /// type if `<Type>` is hoisted onto that literal.
  final Map<TypedLiteral, List<_HoistEntry>> hoistGroups = {};

  /// Sites ruled out by [_viability] before any resolve.
  final List<_Unviable> unviable = [];

  /// Every site considered — viable or not, plus receiver-position static
  /// accesses — so `unmatchedSkips` knows whether a skip entry named anything
  /// in the run.
  final List<_SiteName> sites = [];
  final _viability = _Viability(typeProvider, selfUri);
  var _inAnnotation = false;

  /// Doc-comment `[Foo.bar]` references resolve as `PrefixedIdentifier`s;
  /// they are prose, not expressions.
  @override
  void visitComment(Comment node) {}

  /// `@MyAnnot.instance` is an `Annotation` node, not an expression: Dart
  /// metadata grammar does not allow `@.instance`. Arguments inside
  /// `@Annot(Fit.cover)` ARE expressions and may convert.
  @override
  void visitAnnotation(Annotation node) {
    final prev = _inAnnotation;
    _inAnnotation = true;
    node.name.accept(this);
    _inAnnotation = prev;
    node.typeArguments?.accept(this);
    node.arguments?.accept(this);
  }

  void _add({
    required Expression node,
    required Token startToken,
    required Token endToken,
    required String owner,
    required String display,
    required String memberName,
    required Element? memberElement,
    required Element? targetElement,
    String replacement = '',
    bool isEndExclusive = true,
    String? typeArgTypes,
  }) {
    if (_inAnnotation) return;
    final container = memberElement?.enclosingElement?.displayName;
    sites.add(
      .new(display: display, memberName: memberName, containerName: container),
    );
    if (_hasInteriorComment(startToken, endToken)) {
      unviable.add(
        .new(
          offset: startToken.offset,
          display: display,
          memberName: memberName,
          containerName: container,
          reason: 'comment inside prefix',
        ),
      );
      return;
    }
    var slot = _viability.typedSlotOf(node);
    TypedLiteral? hoistLiteral;
    if (_viability.whyNot(
          node,
          memberName,
          memberElement: memberElement,
          typedSlot: slot,
        )
        case final reason?) {
      final rescue = reason == 'no context type'
          ? _viability.hoistTargetFor(
              node,
              memberName,
              memberElement: memberElement,
            )
          : null;
      if (rescue == null) {
        unviable.add(
          .new(
            offset: startToken.offset,
            display: display,
            memberName: memberName,
            containerName: container,
            reason: reason,
          ),
        );
        return;
      }
      hoistLiteral = rescue.literal;
      slot = rescue.typedSlot;
    }
    final type = node.staticType;
    final candidate = _Candidate(
      unitPath: unitPath,
      scopePath: scopePath,
      deleteStart: startToken.offset,
      deleteEnd: isEndExclusive ? endToken.offset : endToken.end,
      replacement: replacement,
      owner: owner,
      display: display,
      memberName: memberName,
      containerName: container,
      libraryUri: memberElement?.library?.uri.toString(),
      signature: memberElement is ConstructorElement
          ? _constructorSignature(memberElement)
          : null,
      typeArgTypes: typeArgTypes,
      staticType: type == null ? null : _typeKey(type),
      shownType: type?.getDisplayString(),
      typedSlot: slot,
      restrictions: _restrictionsOf(memberElement),
      groupKey: (unitPath, _groupKeyOf(node)),
    );
    if (hoistLiteral != null) {
      (hoistGroups[hoistLiteral] ??= []).add((
        candidate: candidate,
        targetElement: targetElement,
      ));
    } else {
      candidates.add(candidate);
    }
  }

  /// Whether any comment token sits between [start] and [end] (or on [end]
  /// before it when [end] is the `.` token).
  static bool _hasInteriorComment(Token start, Token end) {
    for (
      Token? tok = start;
      tok != null && tok.offset <= end.offset;
      tok = tok.next
    ) {
      if (tok != start && tok.precedingComments != null) return true;
      if (tok == end) break;
    }
    return false;
  }

  /// Whether a receiver-position static access [node] (e.g. `Box.a.self`) has
  /// a selector chain head whose static type (or a supertype) declares static
  /// [member], so `.a.self` has a chance to resolve against the chain's
  /// context type. Cross-type chains like `Fit.cover.name` (`String` has no
  /// `cover`) or `Scaler.noScaling.pixels` (`int` has no `noScaling`) return
  /// false upfront without polluting `--explain`.
  static bool _canChainResolve(Expression node, String member) {
    final head = _climb(node, _Viability._isSelectorFor);
    final type = head is Expression ? head.staticType : null;
    if (type is! InterfaceType) return false;
    return type.element.getStatic(member) != null ||
        type.element.allSupertypes.any(
          (t) => t.element.getStatic(member) != null,
        );
  }

  static int _groupKeyOf(AstNode node) {
    var best = -1;
    for (AstNode? cur = node; cur != null; cur = cur.parent) {
      if ((cur is Statement && cur is! Block) || cur is VariableDeclaration) {
        best = cur.offset;
      } else if (cur is CompilationUnitMember || cur is ClassMember) {
        return best != -1 ? best : cur.offset;
      }
    }
    return best;
  }

  /// `EnumType.value` or `Class.staticField` / `Class.staticGetter`.
  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    final member = node.identifier.element;
    if (_isTypeRef(node.prefix) && _isStaticMember(member)) {
      if (_isReceiverPosition(node) &&
          !_canChainResolve(node, node.identifier.name)) {
        sites.add(
          .new(
            display: '${node.prefix.name}.${node.identifier.name}',
            memberName: node.identifier.name,
            containerName: member?.enclosingElement?.displayName,
          ),
        );
      } else {
        _add(
          node: node,
          startToken: node.prefix.beginToken,
          endToken: node.period,
          owner: node.prefix.name,
          display: '${node.prefix.name}.${node.identifier.name}',
          memberName: node.identifier.name,
          memberElement: member,
          targetElement: node.prefix.element,
        );
      }
    }
    super.visitPrefixedIdentifier(node);
  }

  /// `prefix.Type.staticField` / `prefix.Type.staticGetter` — an import prefix
  /// makes the type reference itself a `PrefixedIdentifier`, so the member
  /// access above it parses as a `PropertyAccess` rather than a second
  /// `PrefixedIdentifier`.
  @override
  void visitPropertyAccess(PropertyAccess node) {
    final target = node.target;
    final member = node.propertyName.element;
    if (target is Identifier &&
        !node.isCascaded &&
        _isTypeRef(target) &&
        _isStaticMember(member)) {
      final owner = target.toSource();
      if (_isReceiverPosition(node) &&
          !_canChainResolve(node, node.propertyName.name)) {
        sites.add(
          .new(
            display: '$owner.${node.propertyName.name}',
            memberName: node.propertyName.name,
            containerName: member?.enclosingElement?.displayName,
          ),
        );
      } else {
        _add(
          node: node,
          startToken: target.beginToken,
          endToken: node.operator,
          owner: owner,
          display: '$owner.${node.propertyName.name}',
          memberName: node.propertyName.name,
          memberElement: member,
          targetElement: target.element,
        );
      }
    }
    super.visitPropertyAccess(node);
  }

  /// `Type.staticMethod(...)` or `prefix.Type.staticMethod(...)`, including
  /// `Type.staticMethod<T>(...)` when `<T>` is inferred identically by
  /// `.staticMethod(...)`.
  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.target;
    final dot = node.operator;
    final typeArgs = node.typeArguments;
    if (target is Identifier &&
        dot != null &&
        _isTypeRef(target) &&
        _isStaticMember(node.methodName.element)) {
      final owner = target.toSource();
      final name = node.methodName.name;
      if (typeArgs == null) {
        _add(
          node: node,
          startToken: target.beginToken,
          endToken: dot,
          owner: owner,
          display: '$owner.$name',
          memberName: name,
          memberElement: node.methodName.element,
          targetElement: target.element,
        );
      } else {
        _add(
          node: node,
          startToken: target.beginToken,
          endToken: typeArgs.endToken,
          isEndExclusive: false,
          replacement: '.$name',
          owner: owner,
          display: '$owner.$name',
          memberName: name,
          memberElement: node.methodName.element,
          targetElement: target.element,
          typeArgTypes: node.typeArgumentTypes?.map(_typeKey).join(', '),
        );
      }
    }
    super.visitMethodInvocation(node);
  }

  /// `Type.named(...)` and `new Type.named(...)`.
  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final name = node.constructorName.name;
    final period = node.constructorName.period;
    final type = node.constructorName.type;
    final isNewKeyword = node.keyword?.keyword == .NEW;
    final startToken = isNewKeyword
        ? (node.keyword ?? node.constructorName.beginToken)
        : node.constructorName.beginToken;
    if (name != null && period != null && type.typeArguments == null) {
      _add(
        node: node,
        startToken: startToken,
        endToken: period,
        owner: type.qualifiedName(),
        display: '${type.qualifiedName()}.${name.name}',
        memberName: name.name,
        memberElement: node.constructorName.element,
        targetElement: type.element,
      );
    }
    super.visitInstanceCreationExpression(node);
  }

  /// Whether [target] names a type — directly or through a type alias — so
  /// its prefix is a namespace the shorthand can drop rather than a value.
  static bool _isTypeRef(Expression target) {
    if (target is! Identifier) return false;
    final element = target.element;
    if (element is InterfaceElement) return true;
    return element is TypeAliasElement && element.aliasedType is InterfaceType;
  }

  static bool _isStaticMember(Element? element) {
    if (element is PropertyAccessorElement &&
        element.name == 'values' &&
        element.enclosingElement is EnumElement) {
      return false;
    }
    return switch (element) {
      ExecutableElement(:final isStatic) => isStatic,
      FieldElement(:final isStatic) => isStatic,
      _ => false,
    };
  }

  /// `Foo.bar.baz` / `Foo.bar()` — the node is itself a receiver. `.bar.baz`
  /// resolves `.bar` against the chain's context type (see [_Viability]);
  /// cross-type chains where the outer type cannot declare `bar` are filtered
  /// by [_canChainResolve].
  static bool _isReceiverPosition(Expression node) {
    final parent = node.parent;
    return (parent is PropertyAccess && identical(parent.target, node)) ||
        (parent is MethodInvocation && identical(parent.target, node));
  }
}

extension _NamedTypeQualifiedName on NamedType {
  String qualifiedName() => switch (importPrefix) {
    final prefix? => '${prefix.name.lexeme}.${name.lexeme}',
    null => name.lexeme,
  };
}
