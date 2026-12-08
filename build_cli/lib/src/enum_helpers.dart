import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:source_helper/source_helper.dart';

import 'util.dart';

String enumValueMapFromType(DartType targetType, LibraryElement library) {
  final enumType = switch (targetType.element) {
    final EnumElement enumElement =>
      tryStaticTargetTypeCode(enumElement.thisType, library) ??
          staticTargetTypeCode(targetType, library),
    _ => staticTargetTypeCode(targetType, library),
  };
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
      when tryStaticTargetTypeCode(enumElement.thisType, library) == null) {
    final aliasName = unwrapTypeParameterAlias(targetType).alias?.element.name;
    if (aliasName != null) {
      return '_\$${aliasName}EnumMapBuildCli';
    }
  }
  return '_\$${targetType.element!.name}EnumMapBuildCli';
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
