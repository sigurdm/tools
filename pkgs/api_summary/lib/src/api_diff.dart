// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'api_declaration.dart';
import 'api_type.dart';

/// Minimum semantic version bump required by a public API change.
enum ApiVersionBump {
  none,
  patch,
  minor,
  major;

  /// Returns the higher of `this` and [other].
  ApiVersionBump max(ApiVersionBump other) =>
      index >= other.index ? this : other;
}

/// A single structural change between two [ApiSummary] models.
final class ApiSummaryChange {
  /// Hierarchical declaration path
  /// (e.g. `['Class Greeter', 'Method farewell']`).
  final List<String> scope;

  /// Human-readable description of the change.
  final String description;

  /// Machine-readable change classification code.
  final String changeCode;

  /// Semantic version bump required by this change.
  final ApiVersionBump bump;

  ApiSummaryChange({
    required List<String> scope,
    required this.description,
    required this.changeCode,
    required this.bump,
  }) : scope = List.unmodifiable(scope);

  /// Whether this change is potentially breaking (`major`).
  bool get isBreaking => bump == ApiVersionBump.major;

  Map<String, Object?> toJson() => {
    'scope': scope,
    'description': description,
    'changeCode': changeCode,
    'isBreaking': isBreaking,
    'type': bump.name,
  };
}

/// Result of comparing two [ApiSummary] instances.
final class ApiSummaryDiff {
  /// All detected API changes.
  final List<ApiSummaryChange> changes;

  /// Compact hierarchical diff of the canonical `api.txt` representation,
  /// retaining only changed lines and their enclosing library/declaration headers.
  final String textDiff;

  ApiSummaryDiff({
    required List<ApiSummaryChange> changes,
    required this.textDiff,
  }) : changes = List.unmodifiable(changes);

  /// Potentially breaking (`major`) changes.
  List<ApiSummaryChange> get breakingChanges =>
      changes.where((c) => c.isBreaking).toList();

  /// Non-breaking (`minor` or `patch`) changes.
  List<ApiSummaryChange> get nonBreakingChanges =>
      changes.where((c) => !c.isBreaking).toList();

  /// Highest semantic version bump required across all [changes].
  ApiVersionBump get requiredVersionBump {
    var result = ApiVersionBump.none;
    for (final change in changes) {
      result = result.max(change.bump);
    }
    return result;
  }
}

/// Computes a structural and textual API diff between [oldSummary] and
/// [newSummary].
ApiSummaryDiff diffApiSummaries(ApiSummary oldSummary, ApiSummary newSummary) {
  final changes = <ApiSummaryChange>[];
  _DiffBuilder(oldSummary, newSummary, changes).run();
  final textDiff = renderHierarchicalTextDiff(
    oldSummary.toString(),
    newSummary.toString(),
  );
  return ApiSummaryDiff(changes: changes, textDiff: textDiff);
}

final class _DiffBuilder {
  final ApiSummary oldSummary;
  final ApiSummary newSummary;
  final List<ApiSummaryChange> changes;

  _DiffBuilder(this.oldSummary, this.newSummary, this.changes);

  void run() {
    _diffExecutables();
    _diffLibraries();
    _diffEnvironment();
  }

  void _diffExecutables() {
    final oldExecs = oldSummary.executables;
    final newExecs = newSummary.executables;
    for (final name in oldExecs.keys) {
      if (!newExecs.containsKey(name)) {
        changes.add(
          ApiSummaryChange(
            scope: const ['Executables'],
            description: 'Executable "$name" removed',
            changeCode: 'EXECUTABLE_REMOVED',
            bump: ApiVersionBump.major,
          ),
        );
      }
    }
    for (final name in newExecs.keys) {
      if (!oldExecs.containsKey(name)) {
        changes.add(
          ApiSummaryChange(
            scope: const ['Executables'],
            description: 'Executable "$name" added',
            changeCode: 'EXECUTABLE_ADDED',
            bump: ApiVersionBump.minor,
          ),
        );
      }
    }
  }

  void _diffEnvironment() {
    final oldEnv = oldSummary.environment;
    final newEnv = newSummary.environment;
    final allKeys = {...oldEnv.keys, ...newEnv.keys}.toList()..sort();
    for (final key in allKeys) {
      final oldVal = oldEnv[key];
      final newVal = newEnv[key];
      if (oldVal != newVal) {
        changes.add(
          ApiSummaryChange(
            scope: const ['Environment'],
            description:
                'Environment "$key" constraint changed '
                '(${oldVal ?? 'none'} -> ${newVal ?? 'none'})',
            changeCode: 'ENVIRONMENT_CHANGED',
            bump: ApiVersionBump.patch,
          ),
        );
      }
    }
  }

  void _diffLibraries() {
    final oldLibs = {
      for (final lib in oldSummary.libraries)
        if (lib.isPublicEntryPoint) lib.uri: lib,
    };
    final newLibs = {
      for (final lib in newSummary.libraries)
        if (lib.isPublicEntryPoint) lib.uri: lib,
    };

    final multiLib = oldLibs.length > 1 || newLibs.length > 1;
    String libScopeName(String uri) {
      final prefix = 'package:${newSummary.name}/';
      return uri.startsWith(prefix) ? uri.substring(prefix.length) : uri;
    }

    for (final entry in oldLibs.entries) {
      if (!newLibs.containsKey(entry.key)) {
        changes.add(
          ApiSummaryChange(
            scope: [libScopeName(entry.key)],
            description: 'Public library "${entry.key}" removed',
            changeCode: 'LIBRARY_REMOVED',
            bump: ApiVersionBump.major,
          ),
        );
      }
    }

    for (final entry in newLibs.entries) {
      if (!oldLibs.containsKey(entry.key)) {
        changes.add(
          ApiSummaryChange(
            scope: [libScopeName(entry.key)],
            description: 'Public library "${entry.key}" added',
            changeCode: 'LIBRARY_ADDED',
            bump: ApiVersionBump.minor,
          ),
        );
      }
    }

    // Track declarations across all public libraries so moving an export or
    // re-exporting in the same library is compared accurately.
    for (final entry in newLibs.entries) {
      final oldLib = oldLibs[entry.key];
      if (oldLib == null) continue;
      final baseScope = multiLib
          ? <String>[libScopeName(entry.key)]
          : const <String>[];
      _diffLibrary(oldLib, entry.value, baseScope);
    }
  }

  void _diffLibrary(
    ApiLibrary oldLib,
    ApiLibrary newLib,
    List<String> baseScope,
  ) {
    _diffDeclarationMap<ApiClass>(
      oldItems: {
        for (final c in oldLib.classes)
          if (c.status == ApiDeclarationStatus.public) c.name: c,
      },
      newItems: {
        for (final c in newLib.classes)
          if (c.status == ApiDeclarationStatus.public) c.name: c,
      },
      kindLabel: 'Class',
      baseScope: baseScope,
      diffMatched: (oldC, newC, scope) =>
          _diffClass(oldC, newC, scope, isEnum: false, isMixin: false),
    );

    _diffDeclarationMap<ApiClass>(
      oldItems: {
        for (final e in oldLib.enums)
          if (e.status == ApiDeclarationStatus.public) e.name: e,
      },
      newItems: {
        for (final e in newLib.enums)
          if (e.status == ApiDeclarationStatus.public) e.name: e,
      },
      kindLabel: 'Enum',
      baseScope: baseScope,
      diffMatched: (oldE, newE, scope) =>
          _diffClass(oldE, newE, scope, isEnum: true, isMixin: false),
    );

    _diffDeclarationMap<ApiClass>(
      oldItems: {
        for (final m in oldLib.mixins)
          if (m.status == ApiDeclarationStatus.public) m.name: m,
      },
      newItems: {
        for (final m in newLib.mixins)
          if (m.status == ApiDeclarationStatus.public) m.name: m,
      },
      kindLabel: 'Mixin',
      baseScope: baseScope,
      diffMatched: (oldM, newM, scope) =>
          _diffClass(oldM, newM, scope, isEnum: false, isMixin: true),
    );

    _diffDeclarationMap<ApiExtension>(
      oldItems: {
        for (final e in oldLib.extensions)
          if (e.status == ApiDeclarationStatus.public && e.name.isNotEmpty)
            e.name: e,
      },
      newItems: {
        for (final e in newLib.extensions)
          if (e.status == ApiDeclarationStatus.public && e.name.isNotEmpty)
            e.name: e,
      },
      kindLabel: 'Extension',
      baseScope: baseScope,
      diffMatched: _diffExtension,
    );

    _diffDeclarationMap<ApiExtensionType>(
      oldItems: {
        for (final e in oldLib.extensionTypes)
          if (e.status == ApiDeclarationStatus.public) e.name: e,
      },
      newItems: {
        for (final e in newLib.extensionTypes)
          if (e.status == ApiDeclarationStatus.public) e.name: e,
      },
      kindLabel: 'ExtensionType',
      baseScope: baseScope,
      diffMatched: _diffExtensionType,
    );

    _diffDeclarationMap<ApiTypeAlias>(
      oldItems: {
        for (final t in oldLib.typeAliases)
          if (t.status == ApiDeclarationStatus.public) t.name: t,
      },
      newItems: {
        for (final t in newLib.typeAliases)
          if (t.status == ApiDeclarationStatus.public) t.name: t,
      },
      kindLabel: 'Typedef',
      baseScope: baseScope,
      diffMatched: _diffTypeAlias,
    );

    _diffExecutablesList(
      oldExecs: [
        for (final f in oldLib.functions)
          if (f.status == ApiDeclarationStatus.public) f,
      ],
      newExecs: [
        for (final f in newLib.functions)
          if (f.status == ApiDeclarationStatus.public) f,
      ],
      parentScope: baseScope,
    );
  }

  void _diffDeclarationMap<T extends ApiDeclaration>({
    required Map<String, T> oldItems,
    required Map<String, T> newItems,
    required String kindLabel,
    required List<String> baseScope,
    required void Function(T oldDecl, T newDecl, List<String> scope)
    diffMatched,
  }) {
    for (final entry in oldItems.entries) {
      if (!newItems.containsKey(entry.key)) {
        changes.add(
          ApiSummaryChange(
            scope: [...baseScope, '$kindLabel ${entry.key}'],
            description: '$kindLabel "${entry.key}" removed',
            changeCode: 'DECLARATION_REMOVED',
            bump: ApiVersionBump.major,
          ),
        );
      }
    }
    for (final entry in newItems.entries) {
      final oldDecl = oldItems[entry.key];
      final scope = [...baseScope, '$kindLabel ${entry.key}'];
      if (oldDecl == null) {
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description: '$kindLabel "${entry.key}" added',
            changeCode: 'DECLARATION_ADDED',
            bump: ApiVersionBump.minor,
          ),
        );
      } else {
        _diffDeprecation(oldDecl, entry.value, scope);
        diffMatched(oldDecl, entry.value, scope);
      }
    }
  }

  void _diffDeprecation(
    ApiDeclaration oldDecl,
    ApiDeclaration newDecl,
    List<String> scope,
  ) {
    if (!oldDecl.isDeprecated && newDecl.isDeprecated) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description: '"${newDecl.name}" marked @deprecated',
          changeCode: 'DEPRECATED_ADDED',
          bump: ApiVersionBump.minor,
        ),
      );
    }
  }

  void _diffClass(
    ApiClass oldClass,
    ApiClass newClass,
    List<String> scope, {
    required bool isEnum,
    required bool isMixin,
  }) {
    if (!isEnum) {
      final oldMods = oldClass.modifiers.toSet();
      final newMods = newClass.modifiers.toSet();

      // Restrictive modifiers that prevent extending, implementing, or
      // instantiating.
      const restrictiveModifiers = {
        ApiClassModifier.isFinal,
        ApiClassModifier.isInterface,
        ApiClassModifier.isBase,
        ApiClassModifier.isSealed,
        ApiClassModifier.isAbstract,
      };

      for (final mod in restrictiveModifiers) {
        if (!oldMods.contains(mod) && newMods.contains(mod)) {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Class modifier "${mod.jsonName}" added',
              changeCode: 'CLASS_MODIFIER_RESTRICTED',
              bump: ApiVersionBump.major,
            ),
          );
        } else if (oldMods.contains(mod) && !newMods.contains(mod)) {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Class modifier "${mod.jsonName}" removed',
              changeCode: 'CLASS_MODIFIER_RELAXED',
              bump: ApiVersionBump.minor,
            ),
          );
        }
      }

      if (!isMixin) {
        if (oldMods.contains(ApiClassModifier.isMixin) &&
            !newMods.contains(ApiClassModifier.isMixin)) {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Class modifier "mixin" removed',
              changeCode: 'CLASS_MODIFIER_RESTRICTED',
              bump: ApiVersionBump.major,
            ),
          );
        } else if (!oldMods.contains(ApiClassModifier.isMixin) &&
            newMods.contains(ApiClassModifier.isMixin)) {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Class modifier "mixin" added',
              changeCode: 'CLASS_MODIFIER_RELAXED',
              bump: ApiVersionBump.minor,
            ),
          );
        }
      }
    }

    _diffTypeParameters(
      oldClass.typeParameters,
      newClass.typeParameters,
      scope,
    );

    final oldSuper = oldClass.supertype != null
        ? _formatType(oldClass.supertype!)
        : null;
    final newSuper = newClass.supertype != null
        ? _formatType(newClass.supertype!)
        : null;
    if (oldSuper != newSuper) {
      if (oldSuper == null || oldSuper == 'Object') {
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description: 'Supertype "$newSuper" added',
            changeCode: 'SUPERTYPE_ADDED',
            bump: ApiVersionBump.minor,
          ),
        );
      } else {
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description:
                'Supertype changed from "$oldSuper" to '
                '"${newSuper ?? 'Object'}"',
            changeCode: 'SUPERTYPE_CHANGED',
            bump: ApiVersionBump.major,
          ),
        );
      }
    }

    _diffTypeSet(
      oldTypes: oldClass.interfaces,
      newTypes: newClass.interfaces,
      scope: scope,
      label: 'interface',
      addedBump: ApiVersionBump.minor,
      removedBump: ApiVersionBump.major,
    );

    _diffTypeSet(
      oldTypes: oldClass.mixins,
      newTypes: newClass.mixins,
      scope: scope,
      label: 'mixin',
      addedBump: ApiVersionBump.minor,
      removedBump: ApiVersionBump.major,
    );

    _diffTypeSet(
      oldTypes: oldClass.superclassConstraints,
      newTypes: newClass.superclassConstraints,
      scope: scope,
      label: 'superclass constraint',
      addedBump: ApiVersionBump.major,
      removedBump: ApiVersionBump.minor,
    );

    _diffExecutablesList(
      oldExecs: [
        for (final c in oldClass.constructors)
          if (c.status == ApiDeclarationStatus.public) c,
      ],
      newExecs: [
        for (final c in newClass.constructors)
          if (c.status == ApiDeclarationStatus.public) c,
      ],
      parentScope: scope,
    );

    _diffExecutablesList(
      oldExecs: [
        for (final m in oldClass.methods)
          if (m.status == ApiDeclarationStatus.public) m,
      ],
      newExecs: [
        for (final m in newClass.methods)
          if (m.status == ApiDeclarationStatus.public) m,
      ],
      parentScope: scope,
    );
  }

  void _diffExtension(
    ApiExtension oldExt,
    ApiExtension newExt,
    List<String> scope,
  ) {
    _diffTypeParameters(oldExt.typeParameters, newExt.typeParameters, scope);
    final oldTarget = _formatType(oldExt.extendedType);
    final newTarget = _formatType(newExt.extendedType);
    if (oldTarget != newTarget) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description:
              'Extended type changed from "$oldTarget" to "$newTarget"',
          changeCode: 'EXTENDED_TYPE_CHANGED',
          bump: ApiVersionBump.major,
        ),
      );
    }
    _diffExecutablesList(
      oldExecs: [
        for (final m in oldExt.methods)
          if (m.status == ApiDeclarationStatus.public) m,
      ],
      newExecs: [
        for (final m in newExt.methods)
          if (m.status == ApiDeclarationStatus.public) m,
      ],
      parentScope: scope,
    );
  }

  void _diffExtensionType(
    ApiExtensionType oldExt,
    ApiExtensionType newExt,
    List<String> scope,
  ) {
    _diffTypeParameters(oldExt.typeParameters, newExt.typeParameters, scope);
    final oldRep = _formatType(oldExt.representationType);
    final newRep = _formatType(newExt.representationType);
    if (oldRep != newRep) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description:
              'Representation type changed from "$oldRep" to "$newRep"',
          changeCode: 'REPRESENTATION_TYPE_CHANGED',
          bump: ApiVersionBump.major,
        ),
      );
    }
    _diffTypeSet(
      oldTypes: oldExt.interfaces,
      newTypes: newExt.interfaces,
      scope: scope,
      label: 'interface',
      addedBump: ApiVersionBump.minor,
      removedBump: ApiVersionBump.major,
    );
    _diffExecutablesList(
      oldExecs: [
        for (final c in oldExt.constructors)
          if (c.status == ApiDeclarationStatus.public) c,
      ],
      newExecs: [
        for (final c in newExt.constructors)
          if (c.status == ApiDeclarationStatus.public) c,
      ],
      parentScope: scope,
    );
    _diffExecutablesList(
      oldExecs: [
        for (final m in oldExt.methods)
          if (m.status == ApiDeclarationStatus.public) m,
      ],
      newExecs: [
        for (final m in newExt.methods)
          if (m.status == ApiDeclarationStatus.public) m,
      ],
      parentScope: scope,
    );
  }

  void _diffTypeAlias(
    ApiTypeAlias oldAlias,
    ApiTypeAlias newAlias,
    List<String> scope,
  ) {
    _diffTypeParameters(
      oldAlias.typeParameters,
      newAlias.typeParameters,
      scope,
    );
    final oldTarget = _formatType(oldAlias.aliasedType);
    final newTarget = _formatType(newAlias.aliasedType);
    if (oldTarget != newTarget) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description: 'Aliased type changed from "$oldTarget" to "$newTarget"',
          changeCode: 'TYPEDEF_CHANGED',
          bump: ApiVersionBump.major,
        ),
      );
    }
  }

  void _diffTypeParameters(
    Map<String, ApiType?> oldParams,
    Map<String, ApiType?> newParams,
    List<String> scope,
  ) {
    final oldFormatted = _formatTypeParameters(oldParams);
    final newFormatted = _formatTypeParameters(newParams);
    if (oldFormatted != newFormatted) {
      final oldLabel = oldFormatted.isEmpty ? 'none' : oldFormatted;
      final newLabel = newFormatted.isEmpty ? 'none' : newFormatted;
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description:
              'Type parameters changed from "$oldLabel" to "$newLabel"',
          changeCode: 'TYPE_PARAMETERS_CHANGED',
          bump: ApiVersionBump.major,
        ),
      );
    }
  }

  void _diffTypeSet({
    required List<ApiType> oldTypes,
    required List<ApiType> newTypes,
    required List<String> scope,
    required String label,
    required ApiVersionBump addedBump,
    required ApiVersionBump removedBump,
  }) {
    final oldSet = oldTypes.map(_formatType).toSet();
    final newSet = newTypes.map(_formatType).toSet();
    for (final t in oldSet.difference(newSet)) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description: 'Removed $label "$t"',
          changeCode: 'SUPERTYPE_REMOVED',
          bump: removedBump,
        ),
      );
    }
    for (final t in newSet.difference(oldSet)) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description: 'Added $label "$t"',
          changeCode: 'SUPERTYPE_ADDED',
          bump: addedBump,
        ),
      );
    }
  }

  void _diffExecutablesList({
    required List<ApiExecutable> oldExecs,
    required List<ApiExecutable> newExecs,
    required List<String> parentScope,
  }) {
    final oldMap = {for (final e in oldExecs) (e.kind, e.name): e};
    final newMap = {for (final e in newExecs) (e.kind, e.name): e};

    for (final entry in oldMap.entries) {
      if (!newMap.containsKey(entry.key)) {
        final exec = entry.value;
        final label = _executableLabel(exec);
        changes.add(
          ApiSummaryChange(
            scope: [...parentScope, '$label ${exec.name}'],
            description: '$label "${exec.name}" removed',
            changeCode: 'MEMBER_REMOVED',
            bump: ApiVersionBump.major,
          ),
        );
      }
    }

    for (final entry in newMap.entries) {
      final newExec = entry.value;
      final oldExec = oldMap[entry.key];
      final label = _executableLabel(newExec);
      final scope = [...parentScope, '$label ${newExec.name}'];
      if (oldExec == null) {
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description: '$label "${newExec.name}" added',
            changeCode: 'MEMBER_ADDED',
            bump: ApiVersionBump.minor,
          ),
        );
      } else {
        _diffDeprecation(oldExec, newExec, scope);
        _diffExecutable(oldExec, newExec, scope);
      }
    }
  }

  void _diffExecutable(
    ApiExecutable oldExec,
    ApiExecutable newExec,
    List<String> scope,
  ) {
    if (oldExec.isStatic != newExec.isStatic) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description:
              'Static modifier changed '
              '(${oldExec.isStatic} -> ${newExec.isStatic})',
          changeCode: 'STATIC_CHANGED',
          bump: ApiVersionBump.major,
        ),
      );
    }

    if (oldExec.isConst && !newExec.isConst) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description: 'Modifier "const" removed',
          changeCode: 'CONST_REMOVED',
          bump: ApiVersionBump.major,
        ),
      );
    } else if (!oldExec.isConst && newExec.isConst) {
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description: 'Modifier "const" added',
          changeCode: 'CONST_ADDED',
          bump: ApiVersionBump.minor,
        ),
      );
    }

    _diffTypeParameters(oldExec.typeParameters, newExec.typeParameters, scope);

    if (newExec.kind != ApiExecutableKind.setter &&
        newExec.kind != ApiExecutableKind.constructor) {
      final oldRet = _formatType(oldExec.returnType);
      final newRet = _formatType(newExec.returnType);
      if (oldRet != newRet) {
        final isNarrowedNullability = oldRet == '$newRet?';
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description: 'Return type changed from "$oldRet" to "$newRet"',
            changeCode: isNarrowedNullability
                ? 'RETURN_TYPE_NARROWED'
                : 'RETURN_TYPE_CHANGED',
            bump: isNarrowedNullability
                ? ApiVersionBump.minor
                : ApiVersionBump.major,
          ),
        );
      }
    }

    _diffParameters(oldExec.parameters, newExec.parameters, scope);
  }

  void _diffParameters(
    List<ApiParameter> oldParams,
    List<ApiParameter> newParams,
    List<String> scope,
  ) {
    final oldPos = oldParams.where((p) => !p.isNamed).toList();
    final newPos = newParams.where((p) => !p.isNamed).toList();

    final minPos = oldPos.length < newPos.length
        ? oldPos.length
        : newPos.length;
    for (var i = 0; i < minPos; i++) {
      final oldP = oldPos[i];
      final newP = newPos[i];
      if (!oldP.isRequired && newP.isRequired) {
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description:
                'Optional positional parameter "${newP.name}" became required',
            changeCode: 'PARAM_MADE_REQUIRED',
            bump: ApiVersionBump.major,
          ),
        );
      } else if (oldP.isRequired && !newP.isRequired) {
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description:
                'Required positional parameter "${newP.name}" became optional',
            changeCode: 'PARAM_MADE_OPTIONAL',
            bump: ApiVersionBump.minor,
          ),
        );
      }
      _diffParameterType(oldP, newP, scope);
    }

    if (newPos.length < oldPos.length) {
      for (var i = newPos.length; i < oldPos.length; i++) {
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description: 'Positional parameter "${oldPos[i].name}" removed',
            changeCode: 'PARAM_REMOVED',
            bump: ApiVersionBump.major,
          ),
        );
      }
    } else if (newPos.length > oldPos.length) {
      for (var i = oldPos.length; i < newPos.length; i++) {
        final newP = newPos[i];
        if (newP.isRequired) {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Required positional parameter "${newP.name}" added',
              changeCode: 'PARAM_REQUIRED_ADDED',
              bump: ApiVersionBump.major,
            ),
          );
        } else {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Optional positional parameter "${newP.name}" added',
              changeCode: 'PARAM_OPTIONAL_ADDED',
              bump: ApiVersionBump.minor,
            ),
          );
        }
      }
    }

    final oldNamed = {
      for (final p in oldParams)
        if (p.isNamed) p.name: p,
    };
    final newNamed = {
      for (final p in newParams)
        if (p.isNamed) p.name: p,
    };

    for (final entry in oldNamed.entries) {
      if (!newNamed.containsKey(entry.key)) {
        changes.add(
          ApiSummaryChange(
            scope: scope,
            description: 'Named parameter "${entry.key}" removed',
            changeCode: 'PARAM_REMOVED',
            bump: ApiVersionBump.major,
          ),
        );
      }
    }

    for (final entry in newNamed.entries) {
      final newP = entry.value;
      final oldP = oldNamed[entry.key];
      if (oldP == null) {
        if (newP.isRequired) {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Required named parameter "${newP.name}" added',
              changeCode: 'PARAM_REQUIRED_ADDED',
              bump: ApiVersionBump.major,
            ),
          );
        } else {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Optional named parameter "${newP.name}" added',
              changeCode: 'PARAM_NAMED_ADDED',
              bump: ApiVersionBump.minor,
            ),
          );
        }
      } else {
        if (!oldP.isRequired && newP.isRequired) {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Named parameter "${newP.name}" became required',
              changeCode: 'PARAM_MADE_REQUIRED',
              bump: ApiVersionBump.major,
            ),
          );
        } else if (oldP.isRequired && !newP.isRequired) {
          changes.add(
            ApiSummaryChange(
              scope: scope,
              description: 'Named parameter "${newP.name}" became optional',
              changeCode: 'PARAM_MADE_OPTIONAL',
              bump: ApiVersionBump.minor,
            ),
          );
        }
        _diffParameterType(oldP, newP, scope);
      }
    }
  }

  void _diffParameterType(
    ApiParameter oldP,
    ApiParameter newP,
    List<String> scope,
  ) {
    final oldT = _formatType(oldP.type);
    final newT = _formatType(newP.type);
    if (oldT != newT) {
      final isWidenedNullability =
          newT == '$oldT?' || newT == 'Object?' || newT == 'dynamic';
      changes.add(
        ApiSummaryChange(
          scope: scope,
          description:
              'Parameter "${newP.name}" type changed from "$oldT" to "$newT"',
          changeCode: isWidenedNullability
              ? 'PARAM_TYPE_WIDENED'
              : 'PARAM_TYPE_CHANGED',
          bump: isWidenedNullability
              ? ApiVersionBump.minor
              : ApiVersionBump.major,
        ),
      );
    }
  }
}

String _executableLabel(ApiExecutable exec) => switch (exec.kind) {
  ApiExecutableKind.constructor => 'Constructor',
  ApiExecutableKind.getter => exec.isEnumConstant ? 'EnumValue' : 'Getter',
  ApiExecutableKind.setter => 'Setter',
  ApiExecutableKind.method => 'Method',
  ApiExecutableKind.function => 'Function',
};

String _formatTypeParameters(Map<String, ApiType?> typeParameters) {
  if (typeParameters.isEmpty) return '';
  final parts = <String>[];
  for (final entry in typeParameters.entries) {
    if (entry.value != null) {
      parts.add('${entry.key} extends ${_formatType(entry.value!)}');
    } else {
      parts.add(entry.key);
    }
  }
  return '<${parts.join(', ')}>';
}

String _formatType(ApiType type) => switch (type) {
  ApiDynamicType() => 'dynamic',
  ApiVoidType() => 'void',
  ApiTypeParameterType(:final name, :final isNullable) =>
    '$name${isNullable ? '?' : ''}',
  ApiInterfaceType(:final name, :final typeArguments, :final isNullable) => [
    name,
    if (typeArguments.isNotEmpty)
      '<${typeArguments.map(_formatType).join(', ')}>',
    if (isNullable) '?',
  ].join(),
  ApiRecordType(
    :final positionalFields,
    :final namedFields,
    :final isNullable,
  ) =>
    [
      '(',
      [
        ...positionalFields.map(_formatType),
        if (namedFields.isNotEmpty)
          '{${namedFields.map(_formatRecordNamedField).join(', ')}}',
      ].join(', '),
      if (positionalFields.length == 1 && namedFields.isEmpty) ',',
      ')',
      if (isNullable) '?',
    ].join(),
  ApiFunctionType(
    :final returnType,
    :final typeParameters,
    :final parameters,
    :final isNullable,
  ) =>
    [
      _formatType(returnType),
      ' Function',
      _formatTypeParameters(typeParameters),
      '(',
      _formatParamsList(parameters),
      ')',
      if (isNullable) '?',
    ].join(),
};

String _formatRecordNamedField(ApiRecordNamedField field) =>
    '${_formatType(field.type)} ${field.name}';

String _formatParamsList(List<ApiParameter> parameters) {
  final requiredPos = <String>[];
  final optionalPos = <String>[];
  final named = <String>[];
  for (final p in parameters) {
    final t = _formatType(p.type);
    if (p.isNamed) {
      named.add('${p.isRequired ? 'required ' : ''}$t ${p.name}');
    } else if (p.isOptionalPositional) {
      optionalPos.add(t);
    } else {
      requiredPos.add(t);
    }
  }
  final segments = <String>[
    ...requiredPos,
    if (optionalPos.isNotEmpty) '[${optionalPos.join(', ')}]',
    if (named.isNotEmpty) '{${named.join(', ')}}',
  ];
  return segments.join(', ');
}

/// Renders a compact hierarchical unified diff between two canonical `api.txt`
/// strings, emitting only modified `-`/`+` lines and their enclosing
/// indentation headers (`package:...:` and `ClassName (...):`).
String renderHierarchicalTextDiff(String oldText, String newText) {
  if (oldText == newText) return '';
  final oldLines = oldText.trimRight().split('\n');
  final newLines = newText.trimRight().split('\n');

  // Myers/LCS diff over lines.
  final ops = _diffLines(oldLines, newLines);

  // Track current ancestor headers by indentation level (0, 2, 4, ...).
  final activeContextByIndent = <int, String>{};
  final emittedContextByIndent = <int, String>{};
  final out = <String>[];

  int indentOf(String line) {
    var count = 0;
    while (count < line.length && line.codeUnitAt(count) == 0x20) {
      count++;
    }
    return count;
  }

  for (final op in ops) {
    final line = op.line;
    if (line.trim().isEmpty) continue;
    final indent = indentOf(line);

    if (op.kind == _DiffOpKind.equal) {
      activeContextByIndent[indent] = line;
      activeContextByIndent.removeWhere((k, _) => k > indent);
      continue;
    }

    // Emit any un-emitted enclosing ancestor lines (indent < current indent).
    final ancestorIndents =
        activeContextByIndent.keys.where((k) => k < indent).toList()..sort();
    for (final ancIndent in ancestorIndents) {
      final ancLine = activeContextByIndent[ancIndent]!;
      if (emittedContextByIndent[ancIndent] != ancLine) {
        out.add(' $ancLine');
        emittedContextByIndent[ancIndent] = ancLine;
        emittedContextByIndent.removeWhere((k, _) => k > ancIndent);
      }
    }

    final prefix = op.kind == _DiffOpKind.delete ? '-' : '+';
    out.add('$prefix$line');

    // A newly added or deleted header line can itself be the ancestor for
    // subsequent member lines in the same diff block.
    activeContextByIndent[indent] = line;
    activeContextByIndent.removeWhere((k, _) => k > indent);
    emittedContextByIndent[indent] = line;
    emittedContextByIndent.removeWhere((k, _) => k > indent);
  }

  return out.join('\n');
}

enum _DiffOpKind { equal, delete, insert }

final class _DiffOp {
  final _DiffOpKind kind;
  final String line;
  const _DiffOp(this.kind, this.line);
}

List<_DiffOp> _diffLines(List<String> a, List<String> b) {
  // Trim common prefix and suffix first for speed.
  var start = 0;
  while (start < a.length && start < b.length && a[start] == b[start]) {
    start++;
  }
  var endA = a.length;
  var endB = b.length;
  while (endA > start && endB > start && a[endA - 1] == b[endB - 1]) {
    endA--;
    endB--;
  }

  final result = <_DiffOp>[
    for (var i = 0; i < start; i++) _DiffOp(_DiffOpKind.equal, a[i]),
  ];

  final midA = a.sublist(start, endA);
  final midB = b.sublist(start, endB);
  final m = midA.length;
  final n = midB.length;

  if (m == 0) {
    for (final line in midB) {
      result.add(_DiffOp(_DiffOpKind.insert, line));
    }
  } else if (n == 0) {
    for (final line in midA) {
      result.add(_DiffOp(_DiffOpKind.delete, line));
    }
  } else if (m * n <= 250000) {
    final dp = List.generate(m + 1, (_) => List<int>.filled(n + 1, 0));
    for (var i = m - 1; i >= 0; i--) {
      for (var j = n - 1; j >= 0; j--) {
        if (midA[i] == midB[j]) {
          dp[i][j] = 1 + dp[i + 1][j + 1];
        } else {
          final down = dp[i + 1][j];
          final right = dp[i][j + 1];
          dp[i][j] = down >= right ? down : right;
        }
      }
    }
    var i = 0;
    var j = 0;
    while (i < m && j < n) {
      if (midA[i] == midB[j]) {
        result.add(_DiffOp(_DiffOpKind.equal, midA[i]));
        i++;
        j++;
      } else if (dp[i + 1][j] >= dp[i][j + 1]) {
        result.add(_DiffOp(_DiffOpKind.delete, midA[i]));
        i++;
      } else {
        result.add(_DiffOp(_DiffOpKind.insert, midB[j]));
        j++;
      }
    }
    while (i < m) {
      result.add(_DiffOp(_DiffOpKind.delete, midA[i++]));
    }
    while (j < n) {
      result.add(_DiffOp(_DiffOpKind.insert, midB[j++]));
    }
  } else {
    // Fallback for huge files: set-based line comparison.
    final oldSet = midA.toSet();
    final newSet = midB.toSet();
    for (final line in midA) {
      if (!newSet.contains(line)) {
        result.add(_DiffOp(_DiffOpKind.delete, line));
      } else {
        result.add(_DiffOp(_DiffOpKind.equal, line));
      }
    }
    for (final line in midB) {
      if (!oldSet.contains(line)) {
        result.add(_DiffOp(_DiffOpKind.insert, line));
      }
    }
  }

  for (var i = endA; i < a.length; i++) {
    result.add(_DiffOp(_DiffOpKind.equal, a[i]));
  }
  return result;
}
