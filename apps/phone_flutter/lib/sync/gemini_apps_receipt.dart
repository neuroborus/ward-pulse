import 'dart:convert';

import 'google_plan_handoff.dart';

/// A WPG1 paste is user-supplied data, independent of the trusted capture bridge.
final class GeminiAppsReceipt {
  const GeminiAppsReceipt._(
    this.code,
    this.fingerprint,
    this.capturedAt,
    this.fiveHour,
    this.weekly,
  );

  static const lifetime = Duration(minutes: 2);
  static const _prefix = 'WPG1:';
  static const _maxBytes = 1024;
  static const _maxEpochMs = 9007199254740; // JS safe integer in microseconds.
  static final _code = RegExp(r'[0-9A-HJKMNP-TV-Z]{12}');
  static final _fingerprint = RegExp(r'[0-9a-f]{64}');
  static final _percent = RegExp(
    r'(?:(?:0|[1-9][0-9]?)(?:\.[0-9]{1,13})?|100(?:\.0{1,13})?)$',
  );

  final String code;
  final String fingerprint;
  final DateTime capturedAt;
  final GooglePlanWindow fiveHour;
  final GooglePlanWindow weekly;

  static const _invalid = FormatException('Invalid Gemini Apps receipt.');

  static bool _matches(RegExp pattern, Object? value) =>
      value is String && pattern.matchAsPrefix(value)?.end == value.length;

  static DateTime _epoch(Object? value) {
    if (value is! int || value <= 0 || value > _maxEpochMs) throw _invalid;
    return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
  }

  static GooglePlanWindow _window(Object? value, DateTime capturedAt) {
    if (value is! List || value.length != 2) throw _invalid;
    final percent = value[0];
    if (percent != null && !_matches(_percent, percent)) throw _invalid;
    final reset = value[1] == null ? null : _epoch(value[1]);
    if (reset != null && !reset.isAfter(capturedAt)) throw _invalid;
    return GooglePlanWindow(
      usedPercent: percent == null ? null : double.parse(percent as String),
      verifiedResetAt: reset,
    );
  }

  static GeminiAppsReceipt parse(String text) {
    if (!text.startsWith(_prefix) ||
        text.length > _maxBytes ||
        utf8.encode(text).length > _maxBytes) {
      throw _invalid;
    }
    final Object? fields;
    try {
      fields = jsonDecode(text.substring(_prefix.length));
    } on FormatException {
      // The decoder's exception can contain the pasted text.
      throw _invalid;
    }
    if (fields is! List ||
        fields.length != 5 ||
        !_matches(_code, fields[0]) ||
        !_matches(_fingerprint, fields[1])) {
      throw _invalid;
    }
    final capturedAt = _epoch(fields[2]);
    final fiveHour = _window(fields[3], capturedAt);
    final weekly = _window(fields[4], capturedAt);
    if ((fiveHour.usedPercent == null && weekly.usedPercent == null) ||
        '$_prefix${jsonEncode(fields)}' != text) {
      throw _invalid;
    }
    return GeminiAppsReceipt._(
      fields[0] as String,
      fields[1] as String,
      capturedAt,
      fiveHour,
      weekly,
    );
  }
}
