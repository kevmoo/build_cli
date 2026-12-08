import 'dart:async';

import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/nullability_suffix.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:build/build.dart' show AssetId, BuildStep;
import 'package:pub_semver/pub_semver.dart';
import 'package:source_gen/source_gen.dart';
import 'package:source_helper/source_helper.dart';
import 'package:yaml/yaml.dart';

Never throwBugFound(FieldElement element) => throwUnsupported(
  element,
  "You've hit a bug in build_cli!",
  todo:
      'Please rerun your build with --verbose and file as issue '
      'with the stace trace.',
);

Never throwUnsupported(FieldElement element, String message, {String? todo}) =>
    throw InvalidGenerationSourceError(
      'Could not handle field `${element.displayName}`. $message',
      element: element,
      todo: todo ?? '',
    );

final _lowestSdkSupported = Version.parse('2.0.0');

String baseReleaseVersion(String version) =>
    version.split(RegExp(r'[-+]')).first;

Future<void> validateSdkConstraint(BuildStep buildStep) async {
  if (buildStep.toString().contains('_MockBuildStep')) {
    // This is a throw-away class from `source_gen_test` – ignore!
    return;
  }
  final uri = Uri.parse('asset:${buildStep.inputId.package}/pubspec.yaml');
  final thing = await buildStep.readAsString(AssetId.resolve(uri));

  validatePubspecSdkConstraint(
    thing,
    packageName: buildStep.inputId.package,
    sourceUrl: uri,
  );
}

void validatePubspecSdkConstraint(
  String pubspecContent, {
  required String packageName,
  Uri? sourceUrl,
}) {
  final pubSpecYaml = loadYaml(pubspecContent, sourceUrl: sourceUrl);
  if (pubSpecYaml is! YamlMap) return;

  final environment = pubSpecYaml['environment'];

  if (environment is YamlMap) {
    final sdk = environment['sdk'];
    if (sdk is String) {
      final constraint = VersionConstraint.parse(sdk);

      if (constraint.allowsAny(VersionRange(max: _lowestSdkSupported))) {
        throw InvalidGenerationSourceError(
          'The SDK constraint on `package:$packageName` is '
          'not valid: `$constraint`. '
          'The minimum supported Dart SDK must be `>=$_lowestSdkSupported`.',
        );
      }
    }
  }
}

DartType promoteNonNullable(DartType type, LibraryElement library) {
  if (type.alias case final alias?) {
    final instantiated = alias.element.instantiate(
      typeArguments: alias.typeArguments,
      nullabilitySuffix: NullabilitySuffix.none,
    );
    if (instantiated.nullabilitySuffix == NullabilitySuffix.none) {
      return instantiated;
    }
  }
  return library.typeSystem.promoteToNonNull(type);
}

DartType _makeNullable(DartType type, LibraryElement library) {
  if (type.alias case final alias?) {
    return alias.element.instantiate(
      typeArguments: alias.typeArguments,
      nullabilitySuffix: NullabilitySuffix.question,
    );
  }
  return library.typeSystem.leastUpperBound(
    type,
    library.typeProvider.nullType,
  );
}

String _stripTypeArguments(String code) {
  final genericStart = code.indexOf('<');
  return genericStart == -1 ? code : code.substring(0, genericStart);
}

Never _throwUnresolvable(Element element, LibraryElement library) {
  final name = element.displayName;
  final source = switch (element.library?.uri) {
    final uri? => ' from `$uri`',
    null => '',
  };
  final hint = element.isPrivate
      ? '`$name` is private to its declaring library.'
      : library.firstFragment.scope.lookup(name).getter != null
      ? 'Add a prefixed import for `$name`.'
      : 'Add an import for `$name`.';
  throw InvalidGenerationSourceError(
    'Cannot refer to `$name`$source in `${library.uri}`. $hint',
    element: element,
  );
}

/// Returns Dart source for [type] that is valid in [library] and its parts.
///
/// When [allowUnresolvable] is `false` (the default, for emitted Dart source),
/// throws [InvalidGenerationSourceError] if a declaration cannot be referred to
/// in [library]. Pass `allowUnresolvable: true` for diagnostic or doc-comment
/// formatting.
String typeToCode(
  DartType type, {
  required LibraryElement library,
  bool forceNullable = false,
  bool allowUnresolvable = false,
}) {
  final target = forceNullable ? _makeNullable(type, library) : type;
  try {
    return typeToSource(
      target,
      library: library,
      onUnresolvable: allowUnresolvable
          ? (element) => element.displayName
          : (element) => _throwUnresolvable(element, library),
    );
    // ignore: avoid_catching_errors
  } on UnsupportedError {
    if (allowUnresolvable) {
      return target.getDisplayString();
    }
    rethrow;
  }
}

/// Unwraps any leading type alias whose target is a type parameter.
///
/// Dart forbids static member access on such aliases
/// (`instantiate_type_alias_expands_to_type_parameter`).
DartType unwrapTypeParameterAlias(DartType type) {
  var current = type;
  while (true) {
    final alias = current.alias;
    if (alias == null) return current;
    if (alias.element.aliasedType case final TypeParameterType aliasedParam) {
      final index = alias.element.typeParameters.indexOf(aliasedParam.element);
      if (index >= 0) {
        current = alias.typeArguments[index];
        continue;
      }
    }
    return current;
  }
}

/// Like [staticTargetTypeCode], but returns `null` if [type] cannot be
/// referred to in [library] instead of throwing.
String? tryStaticTargetTypeCode(DartType type, LibraryElement library) {
  final unwrapped = promoteNonNullable(unwrapTypeParameterAlias(type), library);
  // Return '' for unresolvable elements so private or unimported type
  // arguments (stripped below) do not fail resolution; if the target itself
  // is unresolvable, `target` is empty and callers can fall back or throw.
  final code = typeToSource(
    unwrapped,
    library: library,
    onUnresolvable: (_) => '',
  );
  final target = _stripTypeArguments(code);
  return target.isEmpty ? null : target;
}

/// Returns Dart source for referencing static members (such as enum constants)
/// on [type] inside [library], preserving any import prefix or non-identity
/// alias.
///
/// Unwraps type-parameter aliases and omits type arguments, both of which Dart
/// forbids on static member access (`class_instantiation_access_to_member`).
String staticTargetTypeCode(DartType type, LibraryElement library) =>
    tryStaticTargetTypeCode(type, library) ??
    typeToCode(
      promoteNonNullable(unwrapTypeParameterAlias(type), library),
      library: library,
    );
