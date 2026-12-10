import 'package:build_cli_annotations/build_cli_annotations.dart';

enum PrefixedEnum { alpha, beta }

enum HiddenEnum { first, second }

typedef PrefixedEnumAlias = HiddenEnum;

class PrefixedCustomValue {}

PrefixedCustomValue? convertPrefixedValue(String? source) => null;

String? _privateConverter(String? source) => source;

class PrivateConverterBase {
  @CliOption(convert: _privateConverter)
  String? hiddenConverted;
}

enum UnimportedEnum { a, b }

class UnimportedEnumBase {
  UnimportedEnum? hiddenEnum;
}
