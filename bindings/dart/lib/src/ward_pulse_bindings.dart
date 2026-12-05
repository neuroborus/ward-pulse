import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

typedef _NativeSnapshotResultJson = Pointer<Utf8> Function();
typedef _DartSnapshotResultJson = Pointer<Utf8> Function();
typedef _NativeSeededResultJson = Pointer<Utf8> Function(Uint64);
typedef _DartSeededResultJson = Pointer<Utf8> Function(int);
typedef _NativeDatedResultJson = Pointer<Utf8> Function(Uint64, Pointer<Utf8>);
typedef _DartDatedResultJson = Pointer<Utf8> Function(int, Pointer<Utf8>);
typedef _NativeJsonTransform = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _DartJsonTransform = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _NativeStringFree = Void Function(Pointer<Utf8>);
typedef _DartStringFree = void Function(Pointer<Utf8>);

const _libraryName = 'libward_pulse_ffi.so';

final class WardPulseBindingsException implements Exception {
  const WardPulseBindingsException([
    this.message = 'The Rust core did not return a dashboard snapshot.',
  ]);

  final String message;

  @override
  String toString() => message;
}

final class _WardPulseBindings {
  _WardPulseBindings(DynamicLibrary library)
    : _dashboardSnapshotResultJson = library
          .lookupFunction<_NativeSnapshotResultJson, _DartSnapshotResultJson>(
            'ward_pulse_dashboard_snapshot_result_json',
          ),
      _debugDashboardSnapshotResultJson = library
          .lookupFunction<_NativeSeededResultJson, _DartSeededResultJson>(
            'ward_pulse_debug_dashboard_snapshot_result_json',
          ),
      _datedDebugDashboardSnapshotResultJson = library
          .lookupFunction<_NativeDatedResultJson, _DartDatedResultJson>(
            'ward_pulse_debug_dashboard_snapshot_at_result_json',
          ),
      _demoDashboardSnapshotResultJson = library
          .lookupFunction<_NativeDatedResultJson, _DartDatedResultJson>(
            'ward_pulse_demo_dashboard_snapshot_at_result_json',
          ),
      _openAiDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_openai_dashboard_snapshot_result_json',
          ),
      _codexDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_codex_dashboard_snapshot_result_json',
          ),
      _anthropicDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_anthropic_dashboard_snapshot_result_json',
          ),
      _claudeDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_claude_dashboard_snapshot_result_json',
          ),
      _cursorPlanDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_cursor_plan_dashboard_snapshot_result_json',
          ),
      _cursorPlatformDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_cursor_platform_dashboard_snapshot_result_json',
          ),
      _openRouterPlanDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_openrouter_plan_dashboard_snapshot_result_json',
          ),
      _openRouterPlatformDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_openrouter_platform_dashboard_snapshot_result_json',
          ),
      _geminiApiPlatformDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_gemini_api_platform_dashboard_snapshot_result_json',
          ),
      _deepSeekPlatformDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_deepseek_platform_dashboard_snapshot_result_json',
          ),
      _googlePlanDashboardSnapshotResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_google_plan_dashboard_snapshot_result_json',
          ),
      _mergeDashboardSnapshotsResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_merge_dashboard_snapshots_result_json',
          ),
      _applyAlertSettingsResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_apply_alert_settings_result_json',
          ),
      _exhaustedWindowsResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_exhausted_windows_result_json',
          ),
      _planRecoveriesResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_plan_recoveries_result_json',
          ),
      _reconcilePlanRecoveriesResultJson = library
          .lookupFunction<_NativeJsonTransform, _DartJsonTransform>(
            'ward_pulse_reconcile_plan_recoveries_result_json',
          ),
      _budgetDeclarationsResultJson = library
          .lookupFunction<_NativeSnapshotResultJson, _DartSnapshotResultJson>(
            'ward_pulse_budget_declarations_result_json',
          ),
      _stringFree = library.lookupFunction<_NativeStringFree, _DartStringFree>(
        'ward_pulse_string_free',
      );

  factory _WardPulseBindings.open() {
    return _WardPulseBindings(DynamicLibrary.open(_libraryName));
  }

  final _DartSnapshotResultJson _dashboardSnapshotResultJson;
  final _DartSeededResultJson _debugDashboardSnapshotResultJson;
  final _DartDatedResultJson _datedDebugDashboardSnapshotResultJson;
  final _DartDatedResultJson _demoDashboardSnapshotResultJson;
  final _DartJsonTransform _openAiDashboardSnapshotResultJson;
  final _DartJsonTransform _codexDashboardSnapshotResultJson;
  final _DartJsonTransform _anthropicDashboardSnapshotResultJson;
  final _DartJsonTransform _claudeDashboardSnapshotResultJson;
  final _DartJsonTransform _cursorPlanDashboardSnapshotResultJson;
  final _DartJsonTransform _cursorPlatformDashboardSnapshotResultJson;
  final _DartJsonTransform _openRouterPlanDashboardSnapshotResultJson;
  final _DartJsonTransform _openRouterPlatformDashboardSnapshotResultJson;
  final _DartJsonTransform _geminiApiPlatformDashboardSnapshotResultJson;
  final _DartJsonTransform _deepSeekPlatformDashboardSnapshotResultJson;
  final _DartJsonTransform _googlePlanDashboardSnapshotResultJson;
  final _DartJsonTransform _mergeDashboardSnapshotsResultJson;
  final _DartJsonTransform _applyAlertSettingsResultJson;
  final _DartJsonTransform _exhaustedWindowsResultJson;
  final _DartJsonTransform _planRecoveriesResultJson;
  final _DartJsonTransform _reconcilePlanRecoveriesResultJson;
  final _DartSnapshotResultJson _budgetDeclarationsResultJson;
  final _DartStringFree _stringFree;

  String loadDashboardSnapshotJson() {
    return _decodeResultJson(_dashboardSnapshotResultJson());
  }

  String loadDebugDashboardSnapshotJson(int seed, {String? captureAnchor}) {
    if (captureAnchor == null) {
      return _decodeResultJson(_debugDashboardSnapshotResultJson(seed));
    }
    return _loadDatedSnapshotJson(
      seed,
      captureAnchor,
      _datedDebugDashboardSnapshotResultJson,
    );
  }

  String loadDemoDashboardSnapshotJson(int seed, String captureAnchor) {
    return _loadDatedSnapshotJson(
      seed,
      captureAnchor,
      _demoDashboardSnapshotResultJson,
    );
  }

  String _loadDatedSnapshotJson(
    int seed,
    String captureAnchor,
    _DartDatedResultJson load,
  ) {
    if (captureAnchor.contains('\u0000')) {
      throw const WardPulseBindingsException(
        'Capture anchor contains a null character.',
      );
    }
    final request = captureAnchor.toNativeUtf8();
    try {
      return _decodeResultJson(load(seed, request));
    } finally {
      malloc.free(request);
    }
  }

  String normalizeOpenAiReportJson(String reportJson) {
    return _normalizeReportJson(reportJson, _openAiDashboardSnapshotResultJson);
  }

  String normalizeCodexReportJson(String reportJson) {
    return _normalizeReportJson(reportJson, _codexDashboardSnapshotResultJson);
  }

  String normalizeAnthropicReportJson(String reportJson) {
    return _normalizeReportJson(
      reportJson,
      _anthropicDashboardSnapshotResultJson,
    );
  }

  String normalizeClaudeReportJson(String reportJson) {
    return _normalizeReportJson(reportJson, _claudeDashboardSnapshotResultJson);
  }

  String normalizeCursorPlanReportJson(String reportJson) {
    return _normalizeReportJson(
      reportJson,
      _cursorPlanDashboardSnapshotResultJson,
    );
  }

  String normalizeCursorPlatformReportJson(String reportJson) {
    return _normalizeReportJson(
      reportJson,
      _cursorPlatformDashboardSnapshotResultJson,
    );
  }

  String normalizeOpenRouterPlanReportJson(String reportJson) {
    return _normalizeReportJson(
      reportJson,
      _openRouterPlanDashboardSnapshotResultJson,
    );
  }

  String normalizeOpenRouterPlatformReportJson(String reportJson) {
    return _normalizeReportJson(
      reportJson,
      _openRouterPlatformDashboardSnapshotResultJson,
    );
  }

  String normalizeGeminiApiPlatformReportJson(String reportJson) {
    return _normalizeReportJson(
      reportJson,
      _geminiApiPlatformDashboardSnapshotResultJson,
    );
  }

  String normalizeDeepSeekPlatformReportJson(String reportJson) {
    return _normalizeReportJson(
      reportJson,
      _deepSeekPlatformDashboardSnapshotResultJson,
    );
  }

  String normalizeGooglePlanReportJson(String reportJson) {
    return _normalizeReportJson(
      reportJson,
      _googlePlanDashboardSnapshotResultJson,
    );
  }

  String mergeDashboardSnapshotsJson(Iterable<String> snapshotsJson) {
    final request = jsonEncode([
      for (final snapshotJson in snapshotsJson) jsonDecode(snapshotJson),
    ]);
    return _normalizeReportJson(request, _mergeDashboardSnapshotsResultJson);
  }

  String applyAlertSettingsJson(String snapshotJson, String settingsJson) {
    final request = jsonEncode({
      'snapshot': jsonDecode(snapshotJson),
      'settings': jsonDecode(settingsJson),
    });
    return _normalizeReportJson(request, _applyAlertSettingsResultJson);
  }

  /// Plan windows this snapshot reports as spent, to keep until the next poll.
  String exhaustedWindowsJson(String snapshotJson) {
    return _normalizeReportJson(
      snapshotJson,
      _exhaustedWindowsResultJson,
      payloadKey: 'windowsJson',
    );
  }

  /// Windows from [exhaustedJson] that [snapshotJson] reports usable again.
  String planRecoveriesJson(String snapshotJson, String exhaustedJson) {
    final request = jsonEncode({
      'snapshot': jsonDecode(snapshotJson),
      'exhausted': jsonDecode(exhaustedJson),
    });
    return _normalizeReportJson(
      request,
      _planRecoveriesResultJson,
      payloadKey: 'recoveriesJson',
    );
  }

  String reconcilePlanRecoveriesJson(String snapshotJson, String pendingJson) {
    return _normalizeReportJson(
      jsonEncode({
        'snapshot': jsonDecode(snapshotJson),
        'pending': jsonDecode(pendingJson),
      }),
      _reconcilePlanRecoveriesResultJson,
      payloadKey: 'reconciliationJson',
    );
  }

  /// Budget periods, spend coverage and optional automatic floor by connection.
  String loadBudgetDeclarationsJson() {
    return _decodeResultJson(
      _budgetDeclarationsResultJson(),
      payloadKey: 'budgetDeclarationsJson',
    );
  }

  String _normalizeReportJson(
    String reportJson,
    Pointer<Utf8> Function(Pointer<Utf8>) normalize, {
    String payloadKey = 'dashboardJson',
  }) {
    final request = reportJson.toNativeUtf8();
    try {
      return _decodeResultJson(normalize(request), payloadKey: payloadKey);
    } finally {
      malloc.free(request);
    }
  }

  /// Unwraps the result envelope every entry point returns, then frees it.
  ///
  /// [payloadKey] names what the envelope carries: entry points that build a
  /// dashboard say `dashboardJson`, and the ones that answer a question about
  /// one name their own answer.
  String _decodeResultJson(
    Pointer<Utf8> value, {
    String payloadKey = 'dashboardJson',
  }) {
    if (value == nullptr) {
      throw const WardPulseBindingsException();
    }

    try {
      final result = jsonDecode(value.toDartString());
      if (result is! Map<String, dynamic>) {
        throw const WardPulseBindingsException();
      }

      return switch (result['status']) {
        'success' when result[payloadKey] is String =>
          result[payloadKey] as String,
        'error' when result['message'] is String =>
          throw WardPulseBindingsException(result['message'] as String),
        _ => throw const WardPulseBindingsException(),
      };
    } finally {
      _stringFree(value);
    }
  }
}

final _bindings = _WardPulseBindings.open();

String loadDashboardSnapshotJson() {
  return _bindings.loadDashboardSnapshotJson();
}

/// Optional explicit whole-second UTC anchor, validated by Rust without fallback.
String loadDebugDashboardSnapshotJson(int seed, {String? captureAnchor}) {
  return _bindings.loadDebugDashboardSnapshotJson(
    seed,
    captureAnchor: captureAnchor,
  );
}

/// Seeded public Demo sample at a required whole-second UTC anchor.
String loadDemoDashboardSnapshotJson(int seed, String captureAnchor) {
  return _bindings.loadDemoDashboardSnapshotJson(seed, captureAnchor);
}

String normalizeOpenAiReportJson(String reportJson) {
  return _bindings.normalizeOpenAiReportJson(reportJson);
}

String normalizeCodexReportJson(String reportJson) {
  return _bindings.normalizeCodexReportJson(reportJson);
}

String normalizeAnthropicReportJson(String reportJson) {
  return _bindings.normalizeAnthropicReportJson(reportJson);
}

String normalizeClaudeReportJson(String reportJson) {
  return _bindings.normalizeClaudeReportJson(reportJson);
}

String normalizeCursorPlanReportJson(String reportJson) {
  return _bindings.normalizeCursorPlanReportJson(reportJson);
}

String normalizeCursorPlatformReportJson(String reportJson) {
  return _bindings.normalizeCursorPlatformReportJson(reportJson);
}

String normalizeOpenRouterPlanReportJson(String reportJson) {
  return _bindings.normalizeOpenRouterPlanReportJson(reportJson);
}

String normalizeOpenRouterPlatformReportJson(String reportJson) {
  return _bindings.normalizeOpenRouterPlatformReportJson(reportJson);
}

String normalizeGeminiApiPlatformReportJson(String reportJson) {
  return _bindings.normalizeGeminiApiPlatformReportJson(reportJson);
}

String normalizeDeepSeekPlatformReportJson(String reportJson) {
  return _bindings.normalizeDeepSeekPlatformReportJson(reportJson);
}

String normalizeGooglePlanReportJson(String reportJson) {
  return _bindings.normalizeGooglePlanReportJson(reportJson);
}

String mergeDashboardSnapshotsJson(Iterable<String> snapshotsJson) {
  return _bindings.mergeDashboardSnapshotsJson(snapshotsJson);
}

String applyAlertSettingsJson(String snapshotJson, String settingsJson) {
  return _bindings.applyAlertSettingsJson(snapshotJson, settingsJson);
}

String exhaustedWindowsJson(String snapshotJson) {
  return _bindings.exhaustedWindowsJson(snapshotJson);
}

String planRecoveriesJson(String snapshotJson, String exhaustedJson) {
  return _bindings.planRecoveriesJson(snapshotJson, exhaustedJson);
}

String reconcilePlanRecoveriesJson(String snapshotJson, String pendingJson) {
  return _bindings.reconcilePlanRecoveriesJson(snapshotJson, pendingJson);
}

/// Source capabilities, budget periods and automatic polling by connection.
String loadBudgetDeclarationsJson() {
  return _bindings.loadBudgetDeclarationsJson();
}
