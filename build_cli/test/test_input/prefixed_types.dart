enum PrefixedEnum { alpha, beta }

typedef PrefixedEnumDirectAlias = PrefixedEnum;

enum HiddenEnum { first, second }

typedef PrefixedEnumAlias = HiddenEnum;

class _PrivateTypeArg {}

enum PrefixedGenericEnum<T> { intVal<int>(), privateVal<_PrivateTypeArg>() }

class PrefixedCustomValue {}

enum UnimportedEnum { a, b }

class UnimportedEnumBase {
  UnimportedEnum? hiddenEnum;
}

// ignore: unused_field
enum _PrivateEnum { a, b }

class PrivateEnumBase {
  // ignore: library_private_types_in_public_api
  _PrivateEnum? privateEnum;
}

enum ShadowedEnum { a, b }

class ShadowedEnumBase {
  ShadowedEnum? shadowedEnum;
}
