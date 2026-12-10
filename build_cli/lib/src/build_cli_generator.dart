import 'dart:async';
import 'dart:collection';

import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/nullability_suffix.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:build/build.dart' show BuildStep, log;
import 'package:build_cli_annotations/build_cli_annotations.dart';
import 'package:source_gen/source_gen.dart';
import 'package:source_helper/source_helper.dart';

import 'arg_info.dart';
import 'enum_helpers.dart';
import 'util.dart';

/// A `package:source_gen` `Generator` which generates CLI parsing code
/// for classes annotated with [CliOptions].
///
/// Developers shouldn't need to access this class directly unless they are
/// configuring a `package:source_gen` `PartBuilder` in code.
class CliGenerator extends GeneratorForAnnotation<CliOptions> {
  const CliGenerator() : super(throwOnUnresolved: false);

  @override
  Stream<String> generateForAnnotatedElement(
    Element element,
    ConstantReader annotation,
    BuildStep buildStep,
  ) async* {
    await validateSdkConstraint(buildStep);
    yield* Stream.fromIterable(
      _generateForAnnotatedElement(element, annotation, onWarning: log.warning),
    );
  }
}

const _cliOptionsChecker = TypeChecker.typeNamed(CliOptions);

String generateCliForLibrary(
  LibraryReader library, {
  required void Function(String) onWarning,
}) {
  final values = <String>{};
  for (final annotatedElement in library.annotatedWith(
    _cliOptionsChecker,
    throwOnUnresolved: false,
  )) {
    for (final chunk in _generateForAnnotatedElement(
      annotatedElement.element,
      annotatedElement.annotation,
      onWarning: onWarning,
    )) {
      final trimmed = chunk.trim();
      if (trimmed.isNotEmpty) {
        values.add(trimmed);
      }
    }
  }
  return values.join('\n\n');
}

Iterable<String> _generateForAnnotatedElement(
  Element element,
  ConstantReader annotation, {
  required void Function(String) onWarning,
}) sync* {
  if (element is! ClassElement) {
    final friendlyName = element.displayName;
    throw InvalidGenerationSourceError(
      'Generator cannot target `$friendlyName`. '
      '`@CliOptions` can only be applied to a class.',
      todo: 'Remove the `@CliOptions` annotation from `$friendlyName`.',
      element: element,
    );
  }

  // Get all of the fields that need to be assigned
  // TODO: We only care about constructor things + writable fields, right?
  final fieldsList = createSortedFieldSet(
    element,
    keepObjectMemberOverride: (_) => true,
  ).toSet();

  // Explicitly using `LinkedHashMap` – we want these ordered.
  final fields = LinkedHashMap<String, FieldElement>.fromIterable(
    fieldsList,
    key: (f) => (f as FieldElement).name!,
  );

  final library = element.library;

  // Get the constructor to use for the factory
  final populateParserName = '_\$populate${element.name}Parser';
  final parserFieldName = '_\$parserFor${element.name}';
  final resultParserName = '_\$parse${element.name}Result';

  yield* _enumAndNumHelpers(fieldsList);

  final buffer = StringBuffer()
    ..write('''
${element.name} $resultParserName(ArgResults result) =>''');

  String deserializeForField(
    String fieldName, {
    FormalParameterElement? ctorParam,
  }) => _deserializeForField(fields[fieldName]!, ctorParam, fields, library);

  final usedFields = _writeConstructorInvocation(
    buffer,
    element,
    fields.keys,
    fields.values.where((fe) => !fe.isFinal).map((fe) => fe.name!),
    {},
    deserializeForField,
  );

  final unusedFields = fields.keys.toSet()..removeAll(usedFields);

  if (unusedFields.isNotEmpty) {
    final fieldsString = unusedFields.map((f) => '`$f`').join(', ');
    onWarning('Skipping unassignable fields on `$element`: $fieldsString');

    unusedFields.forEach(fields.remove);
  }
  yield buffer.toString();

  yield* _generatePopulateParser(populateParserName, fields, library);

  yield 'final $parserFieldName = $populateParserName(ArgParser());';

  yield '''
${element.name} parse${element.name}(List<String> args) {
  final result = $parserFieldName.parse(args);
  return $resultParserName(result);
}
''';

  final createCommand = annotation.read('createCommand').boolValue;
  if (createCommand) {
    yield '''
abstract class _\$${element.name}Command<T> extends Command<T> {
  _\$${element.name}Command() {
    $populateParserName(argParser);
  }

  late final _options = $resultParserName(argResults!);
}
      ''';
  }
}

Iterable<String> _enumAndNumHelpers(Set<FieldElement> fieldsList) sync* {
  if (fieldsList.any((fe) => fe.type.isEnum)) {
    yield enumValueHelper;

    if (fieldsList.any(
      (fe) =>
          fe.type.isEnum && fe.type.nullabilitySuffix != NullabilitySuffix.none,
    )) {
      yield nullableEnumValueHelper;
    }
  }

  if (fieldsList.any((fe) => numChecker.isAssignableFromType(fe.type))) {
    yield r'''
T _$badNumberFormat<T extends num>(
  String source,
  String type,
  String argName,
) =>
  throw FormatException(
    'Cannot parse "$source" into `$type` for option "$argName".',
  );
''';
  }
}

Iterable<String> _generatePopulateParser(
  String populateParserName,
  Map<String, FieldElement> fields,
  LibraryElement library,
) sync* {
  final provideOverrides = fields.map(
    (k, v) => MapEntry(k, ArgInfo.fromField(v)),
  )..removeWhere((k, v) => !(v.optionData?.provideDefaultToOverride ?? false));

  final fyis = <String>[];

  /// If an override has a converter, then we don't support passing the
  /// override in via the source type. You have to pass it in as a [String].
  String typeForOverride(String fieldName, ArgInfo info) {
    assert(info.optionData!.provideDefaultToOverride);
    if (converterDataFromOptions(info.optionData!) == null) {
      final typeInfo = typeToSource(
        info.dartType,
        library: library,
        nullable: true,
        onUnresolvable: (e) => throwUnresolvableElement(e, library),
      );
      return '$typeInfo ${_overrideParamName(fieldName)},';
    }

    final targetType = typeToSource(
      info.dartType,
      library: library,
      nullable: false,
      onUnresolvable: (e) => e.displayName,
    );
    fyis.add(
      'The value for [${_overrideParamName(fieldName)}] must be a '
      '[String] that is convertible to [$targetType].',
    );
    return 'String? ${_overrideParamName(fieldName)},';
  }

  var overrideArgs = '';
  if (provideOverrides.isNotEmpty) {
    overrideArgs = provideOverrides.entries
        .map((e) => typeForOverride(e.key, e.value))
        .join('\n');
    overrideArgs = ',{$overrideArgs}';
  }

  final buffer = StringBuffer()
    ..writeAll(fyis.map((e) => '/// $e\n'))
    ..write(
      'ArgParser $populateParserName(ArgParser parser$overrideArgs) => parser',
    );
  final enumMapNames = <String>{};
  for (var f in fields.values) {
    if (f.type.isEnum && enumMapNames.add(enumConstMapName(f.type, library))) {
      yield enumValueMapFromType(f.type, library);
    }

    _parserOptionFor(buffer, f, library);
  }
  buffer.write(';');
  yield buffer.toString();
}

String _overrideParamName(String fieldName) => '${fieldName}DefaultOverride';

final _numCheckers = <TypeChecker, String>{
  numChecker: 'num',
  const TypeChecker.typeNamed(int, inPackage: 'core', inSdk: true): 'int',
  const TypeChecker.typeNamed(double, inPackage: 'core', inSdk: true): 'double',
};

String _deserializeForField(
  FieldElement field,
  FormalParameterElement? ctorParam,
  Map<String, FieldElement> allFields,
  LibraryElement library,
) {
  final info = ArgInfo.fromField(field);
  final special = _deserializeSpecialField(info.argType, field, allFields);
  if (special != null) {
    return special;
  }

  final targetType = ctorParam?.type ?? field.type;
  final argName = _getArgNameStringLiteral(field);
  final argAccess = 'result[$argName]';

  final convertData = converterDataFromOptions(info.optionData!);
  if (convertData != null) {
    assert(info.argType == ArgType.option);
    final convertName = elementToSource(
      convertData.function,
      library: library,
      onUnresolvable: (e) => throwUnresolvableElement(e, library),
    );
    final nullableBit = convertData.nullable ? '?' : '';
    return '$convertName($argAccess as String$nullableBit)';
  }

  if (stringChecker.isExactlyType(targetType) ||
      boolChecker.isExactlyType(targetType)) {
    final suffix = targetType.nullabilitySuffix == NullabilitySuffix.question
        ? '?'
        : '';
    return '$argAccess as ${targetType.element!.name}$suffix';
  }

  if (targetType.isEnum) {
    final helperName = targetType.isNullableType
        ? nullableEnumValueHelperFunctionName
        : enumValueHelperFunctionName;
    final nullableBit = targetType.isNullableType ? '?' : '';
    return '$helperName('
        '${enumConstMapName(targetType, library)}, '
        '$argAccess as String$nullableBit,)';
  }

  if (info.argType == ArgType.multiOption) {
    return _deserializeMultiOption(field, targetType, argAccess);
  }

  final numResult = _deserializeNumField(field, targetType, argAccess);
  if (numResult != null) {
    return numResult;
  }

  throwUnsupported(field, 'The type `$targetType` is not supported.');
}

String? _deserializeSpecialField(
  ArgType argType,
  FieldElement field,
  Map<String, FieldElement> allFields,
) {
  if (argType == ArgType.rest) {
    return 'result.rest';
  }
  if (argType == ArgType.command) {
    return 'result.command';
  }
  if (argType == ArgType.wasParsed) {
    final name = field.name!;
    assert(name.endsWith(wasParsedSuffix));
    final targetFieldName = name.substring(
      0,
      name.length - wasParsedSuffix.length,
    );
    final targetField = allFields[targetFieldName];
    if (targetField == null) {
      throwUnsupported(
        field,
        'Could not find expected source field `$targetFieldName`.',
      );
    }
    return 'result.wasParsed(${_getArgNameStringLiteral(targetField)})';
  }
  return null;
}

String _deserializeMultiOption(
  FieldElement field,
  DartType targetType,
  String argAccess,
) {
  assert(isMulti(targetType));
  final args = targetType.typeArgumentsOf(listChecker)!;
  assert(args.length == 1);

  if (args.single.isDartCoreObject) {
    return '$argAccess as List<Object>';
  }
  if (args.single is DynamicType) {
    return '$argAccess as List';
  }
  if (stringChecker.isExactlyType(args.single)) {
    return '$argAccess as List<String>';
  }

  throwUnsupported(field, 'Lists of type `${args.single}` are not supported.');
}

String? _deserializeNumField(
  FieldElement field,
  DartType targetType,
  String argAccess,
) {
  for (final checker in _numCheckers.entries) {
    if (checker.key.isExactlyType(targetType)) {
      final conversionStatement =
          '${checker.value}.tryParse($argAccess as String) ?? '
          "_\$badNumberFormat($argAccess as String, '${checker.value}', "
          "'${_getArgName(field)}',)";
      return targetType.isNullableType
          ? '$argAccess != null ? $conversionStatement : null'
          : conversionStatement;
    }
  }
  return null;
}

String _getArgName(FieldElement element) =>
    ArgInfo.fromField(element).optionData?.name ?? element.name!.kebab;

String _getArgNameStringLiteral(FieldElement element) =>
    escapeDartString(_getArgName(element));

void _parserOptionFor(
  StringBuffer buffer,
  FieldElement element,
  LibraryElement library,
) {
  final info = ArgInfo.fromField(element);

  switch (info.argType) {
    case ArgType.flag:
      buffer.write('..addFlag');
    case ArgType.option:
      buffer.write('..addOption');
    case ArgType.multiOption:
      buffer.write('..addMultiOption');
    default:
      if (specialTypes.keys.contains(info.argType)) {
        return;
      }
      throwBugFound(element);
  }
  buffer.write('(${_getArgNameStringLiteral(element)}');

  final options = info.optionData!;

  if (options.abbr != null) {
    buffer.write(', abbr: ${escapeDartString(options.abbr!)}');
  }

  if (options.help != null) {
    buffer.write(', help: ${escapeDartString(options.help!)}');
  }

  if (options.valueHelp != null) {
    buffer.write(', valueHelp: ${escapeDartString(options.valueHelp!)}');
  }

  final defaultsToValues = _defaultsToValuesFor(element, info, library);
  if (defaultsToValues.isNotEmpty) {
    assert(defaultsToValues.length <= 2);
    buffer.write(', defaultsTo: ${defaultsToValues.join(' ?? ')}');
  }

  if (options.allowed != null) {
    final allowedItems = options.allowed!
        .map((e) => escapeDartString(e.toString()))
        .join(', ');
    buffer.write(', allowed: [$allowedItems]');
  }

  if (options.allowedHelp != null) {
    final allowedHelpItems = options.allowedHelp!.entries
        .map((e) {
          final escapedKey = escapeDartString(e.key.toString());
          final escapedValue = escapeDartString(e.value);
          return '$escapedKey: $escapedValue';
        })
        .join(',');
    buffer.write(', allowedHelp: <String, String>{$allowedHelpItems}');
  }

  if (options.negatable == false) {
    buffer.write(', negatable: ${options.negatable}');
  }

  if (options.hide != null) {
    buffer.write(', hide: ${options.hide}');
  }

  buffer.writeln(',)');
}

List<String> _defaultsToValuesFor(
  FieldElement element,
  ArgInfo info,
  LibraryElement library,
) {
  final options = info.optionData!;
  final defaultsToValues = <String>[];

  if (options.provideDefaultToOverride) {
    if (info.dartType.isEnum) {
      defaultsToValues.add(
        '${enumConstMapName(element.type, library)}'
        '[${_overrideParamName(element.name!)}]',
      );
    } else {
      defaultsToValues.add(_overrideParamName(element.name!));
    }
  }

  if (info.argType == ArgType.flag &&
      element.type.nullabilitySuffix == NullabilitySuffix.question) {
    // If it's a flag (boolean) and the option is nullable, use the default
    // value – even if it's null.
    defaultsToValues.add((options.defaultsTo as bool?).toString());
  } else if (options.defaultsTo != null) {
    final defaultValueLiteral = (info.argType == ArgType.flag)
        ? (options.defaultsTo as bool).toString()
        : escapeDartString(options.defaultsTo.toString());

    if (defaultValueLiteral != 'false') {
      // Don't populate `defaultValue` if it's redundant (false)
      defaultsToValues.add(defaultValueLiteral);
    }
  }

  return defaultsToValues;
}

/// Writes the invocation of the default constructor – `new Class(...)` for the
/// type defined in [classElement] to the provided [buffer].
///
/// If a parameter is required to invoke the constructor,
/// [availableConstructorParameters] is checked to see if it is available. If
/// [availableConstructorParameters] does not contain the parameter name,
/// an [InvalidGenerationSourceError] is thrown.
///
/// To improve the error details, [unavailableReasons] is checked for the
/// unavailable constructor parameter. If the value is not `null`, it is
/// included in the [InvalidGenerationSourceError] message.
///
/// [writeableFields] are also populated, but only if they have not already
/// been defined by a constructor parameter with the same name.
///
/// The set of all constructor parameters and fields that are populated is
/// returned.
Set<String> _writeConstructorInvocation(
  StringBuffer buffer,
  ClassElement classElement,
  Iterable<String> availableConstructorParameters,
  Iterable<String> writeableFields,
  Map<String, String> unavailableReasons,
  String Function(String paramOrFieldName, {FormalParameterElement ctorParam})
  deserializeForField,
) {
  final ctor = _selectConstructor(classElement);
  final plan = planConstruction(ctor, availableConstructorParameters.toSet());
  final unpopulated = plan.unmatched
      .where((arg) => arg.isRequired || arg.isPositional)
      .firstOrNull;
  if (unpopulated != null) {
    var msg =
        'Cannot populate the required constructor '
        'argument: ${unpopulated.displayName}.';
    final additionalInfo = unavailableReasons[unpopulated.name];
    if (additionalInfo != null) {
      msg = '$msg $additionalInfo';
    }
    throw InvalidGenerationSourceError(msg, element: ctor);
  }

  final usedCtorParamsAndFields = {...plan.consumedNames};

  // fields that aren't already set by the constructor and that aren't final
  final remainingFieldsForInvocationBody = writeableFields.toSet().difference(
    usedCtorParamsAndFields,
  );

  //
  // Generate the static factory method
  //
  buffer
    ..write('${ctor.qualifiedName}(')
    ..writeAll(
      plan.positional.map(
        (e) => '${deserializeForField(e.name!, ctorParam: e)},',
      ),
    )
    ..writeAll(
      plan.named.map((paramElement) {
        final value = deserializeForField(
          paramElement.name!,
          ctorParam: paramElement,
        );
        return '${paramElement.name}: $value,';
      }),
    )
    ..write(')');
  if (remainingFieldsForInvocationBody.isEmpty) {
    buffer.writeln(';');
  } else {
    for (var field in remainingFieldsForInvocationBody) {
      buffer
        ..writeln()
        ..write('      ..$field = ')
        ..write(deserializeForField(field));
      usedCtorParamsAndFields.add(field);
    }
    buffer.writeln(';');
  }
  buffer.writeln();

  return usedCtorParamsAndFields;
}

ConstructorElement _selectConstructor(ClassElement classElement) {
  try {
    return constructorByName(classElement, '');
  } on InvalidGenerationSourceError {
    if (classElement.constructors.length == 1) {
      return classElement.constructors.single;
    }
    throw InvalidGenerationSourceError(
      'Could not pick a constructor to use.',
      element: classElement,
    );
  }
}
