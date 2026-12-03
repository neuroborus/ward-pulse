import 'dart:convert';

import 'provider_reporting.dart';
import 'report_period.dart';

/// Reads one complete project-scoped Cloud Monitoring traversal.
final class GeminiMonitoringClient {
  GeminiMonitoringClient({
    ProviderReportingHttp? http,
    DateTime Function()? clock,
  }) : _http = http ?? ProviderReportingHttp(),
       _clock = clock ?? DateTime.now;

  static const _label = 'Gemini API monitoring';
  static const _metric = 'serviceruntime.googleapis.com/api/request_count';
  static const _service = 'generativelanguage.googleapis.com';
  static const _maxRequests = 20;
  static const _maxBytes = 8 * 1024 * 1024;
  static const _deadline = Duration(seconds: 30);

  final ProviderReportingHttp _http;
  final DateTime Function() _clock;

  Future<String> fetchReport({
    required String projectId,
    required String accessToken,
    required Future<void> Function() confirmCurrent,
  }) async {
    final stopwatch = Stopwatch()..start();
    final period = ReportPeriodBounds.utc(_clock());
    final end = period.todayStart;
    final start = end.subtract(const Duration(days: 30));
    final pages = <Map<String, String>>[];
    final cursors = <String>{};
    var remainingBytes = _maxBytes;
    var requests = 0;
    String? cursor;
    while (requests < _maxRequests && remainingBytes > 0) {
      final read = await _http.getBounded(
        Uri(
          scheme: 'https',
          host: 'monitoring.googleapis.com',
          pathSegments: ['v3', 'projects', projectId, 'timeSeries'],
          queryParameters: {
            'filter':
                'project = ${jsonEncode(projectId)} AND '
                'resource.type = "consumed_api" AND '
                'resource.labels.service = "$_service" AND '
                'metric.type = "$_metric"',
            'interval.startTime': start.toIso8601String(),
            'interval.endTime': end.toIso8601String(),
            'aggregation.alignmentPeriod': '86400s',
            'aggregation.perSeriesAligner': 'ALIGN_SUM',
            'view': 'FULL',
            if (cursor != null) 'pageToken': cursor,
          },
        ),
        headers: {'Authorization': 'Bearer $accessToken'},
        label: _label,
        maxBytes: remainingBytes,
        elapsed: () => stopwatch.elapsed,
        deadline: _deadline,
        retryRateLimits: true,
        statusOnlyErrors: true,
        classifyUnauthorized: (_) => ProviderReportingFailure.permissionDenied,
        beforeDispatch: () async {
          if (requests >= _maxRequests) throw _limit;
          await confirmCurrent();
        },
        onDispatch: (_) => requests++,
      );
      if (read is! BoundedReportingResponse) throw _limit;
      remainingBytes -= read.bytes;
      final body = read.response.body;
      final Object? decoded;
      try {
        decoded = jsonDecode(body);
      } on FormatException {
        throw _invalidPage;
      }
      if (decoded is! Map<String, dynamic>) throw _invalidPage;
      final next = decoded['nextPageToken'];
      if (next != null && next is! String) throw _invalidPage;
      pages.add({
        if (cursor != null) 'pageToken': cursor,
        'responseJson': body,
      });
      if (next == null || next == '') {
        final remaining = _deadline - stopwatch.elapsed;
        if (remaining <= Duration.zero) throw _limit;
        await confirmCurrent().timeout(
          remaining,
          onTimeout: () => throw _limit,
        );
        if (stopwatch.elapsed >= _deadline) throw _limit;
        return jsonEncode({
          'accountId': 'google-project-local',
          'projectId': projectId,
          'requestedAtMicros': period.generatedAt.microsecondsSinceEpoch,
          'retrievedAtMicros': _clock().microsecondsSinceEpoch,
          'pages': pages,
        });
      }
      cursor = next as String;
      if (!cursors.add(cursor)) throw _invalidPage;
    }
    throw _limit;
  }

  static const _limit = ProviderReportingException(
    ProviderReportingFailure.unavailable,
    details: 'Gemini API monitoring · Read limit reached',
  );
  static const _invalidPage = ProviderReportingException(
    ProviderReportingFailure.invalidResponse,
    details: 'Gemini API monitoring · Invalid page',
  );
}
