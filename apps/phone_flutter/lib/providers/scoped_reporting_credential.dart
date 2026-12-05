import 'dart:convert';

/// Scope and authorization committed together as one encrypted value.
final class ScopedReportingCredential {
  const ScopedReportingCredential({required this.scope, required this.secret});

  final String scope;
  final String secret;

  static final _invalidCharacters = RegExp(r'\s|[\x00-\x1f\x7f]');

  static bool isValidValue(String value) =>
      value.isNotEmpty && !_invalidCharacters.hasMatch(value);

  String encode() => jsonEncode({'scope': scope, 'secret': secret});

  static ScopedReportingCredential decode(String value) {
    try {
      if (jsonDecode(value) case {
        'scope': final String scope,
        'secret': final String secret,
      } when isValidValue(scope) && isValidValue(secret)) {
        return ScopedReportingCredential(scope: scope, secret: secret);
      }
    } on FormatException {
      // Discard parser errors, which may contain the saved secret.
    }
    throw const FormatException('Invalid scoped reporting credential.');
  }
}
