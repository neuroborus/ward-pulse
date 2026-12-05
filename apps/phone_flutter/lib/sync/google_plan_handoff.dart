import 'dart:ffi' show Abi;

import '../providers/provider_connection.dart';

/// Callback provenance is supplied by the bridge, outside its report data.
final class GooglePlanRequest {
  GooglePlanRequest(this.connection, this.accountScope);

  final ProviderConnectionId connection;
  final String accountScope;
}

final class GooglePlanWindow {
  const GooglePlanWindow({this.usedPercent, this.verifiedResetAt});

  final double? usedPercent;
  final DateTime? verifiedResetAt;

  Map<String, Object?> toJson() => {
    'usedPercent': usedPercent,
    'verifiedResetAtMicros': verifiedResetAt?.microsecondsSinceEpoch,
  };
}

/// Normalized data from a single authenticated result. No raw DOM or CLI output.
final class GooglePlanObservation {
  const GooglePlanObservation({
    required this.connection,
    required this.accountScope,
    required this.observedAt,
    required this.weekly,
    this.fiveHour,
  });

  final ProviderConnectionId connection;
  final String accountScope;
  final DateTime observedAt;
  final GooglePlanWindow weekly;
  final GooglePlanWindow? fiveHour;

  Map<String, Object?> toJson() => {
    'connection': connection.storageKey,
    'accountScope': accountScope,
    'observedAtMicros': observedAt.microsecondsSinceEpoch,
    'fiveHour': fiveHour?.toJson(),
    'weekly': weekly.toJson(),
  };
}

typedef GeminiAppsCapture =
    Future<
      ({
        GooglePlanRequest request,
        Uri document,
        GooglePlanObservation observation,
      })?
    >
    Function(GooglePlanRequest request);

/// Accepts only a one-shot reply from the trusted browser action bridge. The
/// bridge qualifies the actual top-level document, never a URL from page data.
Future<GooglePlanObservation?> readGeminiAppsAllowance(
  GooglePlanRequest request,
  GeminiAppsCapture capture,
) async {
  final reply = await capture(request);
  if (reply == null ||
      !identical(reply.request, request) ||
      reply.document.scheme != 'https' ||
      reply.document.origin != 'https://gemini.google.com' ||
      reply.document.userInfo.isNotEmpty ||
      reply.document.path != '/usage') {
    return null;
  }
  return reply.observation;
}

typedef AntigravityRunCommand =
    Future<
      ({
        GooglePlanRequest request,
        int exitCode,
        GooglePlanObservation? observation,
      })?
    >
    Function(GooglePlanRequest request);

/// The foreground bridge must authenticate the Termux callback and qualify the
/// signed-in quota schema before attaching an observation to the request.
Future<GooglePlanObservation?> readAntigravityAllowance(
  GooglePlanRequest request,
  AntigravityRunCommand runCommand, {
  required Abi abi,
}) async {
  if (abi != Abi.androidArm64) return null;
  final reply = await runCommand(request);
  if (reply == null ||
      !identical(reply.request, request) ||
      reply.exitCode != 0) {
    return null;
  }
  return reply.observation;
}
