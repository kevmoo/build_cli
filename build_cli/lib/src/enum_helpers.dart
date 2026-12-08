import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:source_helper/source_helper.dart';

import 'util.dart';

String enumValueMapFromType(DartType targetType, LibraryElement library) {
  final enumType = _enumTargetSource(targetType, library);
  final items = targetType.enumConstants.map(
    (e) =>
        '  $enumType.${e.name}: '
        '${escapeDartString(e.name!.kebab)}',
  );

  return 'const ${enumConstMapName(targetType, library)} = '
      '<$enumType, String>{\n${items.join(',\n')}\n};';
}

String enumConstMapName(DartType targetType, LibraryElement library) {
  if (targetType.element case final EnumElement enumElement
      when _tryStaticTarget(enumElement.thisType, library) == null) {
    final aliasName = _unwrapTypeParameterAlias(targetType).alias?.element.name;
    if (aliasName != null) {
      return '_\$${aliasName}EnumMapBuildCli';
    }
  }
  return '_\$${targetType.element!.name}EnumMapBuildCli';
}

String _enumTargetSource(DartType targetType, LibraryElement library) {
  if (targetType.element case final EnumElement enumElement) {
    if (_tryStaticTarget(enumElement.thisType, library) case final name?) {
      return name;
    }
  }
  final unwrapped = _unwrapTypeParameterAlias(targetType);
  return _tryStaticTarget(unwrapped, library) ??
      typeToSource(
        unwrapped,
        library: library,
        onUnresolvable: (e) => throwUnresolvable(e, library),
      );
}

String? _tryStaticTarget(DartType type, LibraryElement library) {
  final code = typeToSource(type, library: library, onUnresolvable: (_) => '');
  final genericStart = code.indexOf('<');
  final stripped = genericStart == -1 ? code : code.substring(0, genericStart);
  final base = stripped.endsWith('?')
      ? stripped.substring(0, stripped.length - 1)
      : stripped;
  return base.isEmpty ? null : base;
}

DartType _unwrapTypeParameterAlias(DartType type) {
  var current = type;
  while (true) {
    final alias = current.alias;
    if (alias?.element.aliasedType case final TypeParameterType param) {
      final index = alias!.element.typeParameters.indexOf(param.element);
      if (index >= 0) {
        current = alias.typeArguments[index];
        continue;
      }
    }
    return current;
  }
}

const enumValueHelperFunctionName = r'_$enumValueHelper';

const enumValueHelper =
    '''
T $enumValueHelperFunctionName<T>(Map<T, String> enumValues, String source) =>
 enumValues
    .entries
    .singleWhere((e) => e.value == source,
        orElse: () => throw ArgumentError(
            '`\$source` is not one of the supported values: '
            '\${enumValues.values.join(', ')}',),)
    .key;
''';

const nullableEnumValueHelperFunctionName =
    r'_$nullableEnumValueHelperNullable';

const nullableEnumValueHelper =
    '''
T? $nullableEnumValueHelperFunctionName<T>(
  Map<T, String> enumValues,
  String? source,
) =>
  source == null ? null : $enumValueHelperFunctionName(enumValues, source);
''';
