import 'dart:convert';
import 'dart:math';

import '../dashboard/dashboard_models.dart';
import '../providers/cursor_session_token.dart';
import '../providers/provider_connection.dart';
import '../providers/scoped_reporting_credential.dart';
import 'data_mode.dart';
import 'provider_reporting.dart';
import 'report_period.dart';

final class DeepSeekWalletClient {
  DeepSeekWalletClient({ProviderReportingHttp? http})
    : _http = http ?? ProviderReportingHttp();

  final ProviderReportingHttp _http;

  Future<String> fetchBalance({
    required String apiKey,
    required Future<void> Function() confirmCurrent,
  }) => _fetchForegroundKeyReport(
    _http,
    Uri.https('api.deepseek.com', '/user/balance'),
    label: 'DeepSeek balance',
    apiKey: apiKey,
    confirmCurrent: confirmCurrent,
  );
}

final class OpenRouterPlanClient {
  OpenRouterPlanClient({ProviderReportingHttp? http})
    : _http = http ?? ProviderReportingHttp();

  final ProviderReportingHttp _http;

  Future<String> fetchCurrentKey({
    required String apiKey,
    required Future<void> Function() confirmCurrent,
  }) => _fetchForegroundKeyReport(
    _http,
    Uri.https('openrouter.ai', '/api/v1/key'),
    label: 'OpenRouter Plan',
    apiKey: apiKey,
    confirmCurrent: confirmCurrent,
  );
}

Future<String> _fetchForegroundKeyReport(
  ProviderReportingHttp http,
  Uri uri, {
  required String label,
  required String apiKey,
  required Future<void> Function() confirmCurrent,
}) async {
  final operation = DataModeOperation.current;
  if (operation == null ||
      !operation.allowsLiveWork ||
      !await operation.isCurrent()) {
    throw DataModeRetired();
  }
  final stopwatch = Stopwatch()..start();
  final read = await http.getBounded(
    uri,
    headers: {'Authorization': 'Bearer $apiKey'},
    label: label,
    maxBytes: 64 * 1024,
    elapsed: () => stopwatch.elapsed,
    deadline: const Duration(seconds: 30),
    beforeOpen: confirmCurrent,
    beforeDispatch: confirmCurrent,
    retryRateLimits: true,
    statusOnlyErrors: true,
  );
  if (read is BoundedReportingResponse) return read.response.body;
  throw ProviderReportingException(
    ProviderReportingFailure.unavailable,
    details:
        read == ReportingReadLimit.bytes
            ? '$label · Response too large'
            : '$label · Request timed out',
  );
}

final class OpenRouterReportingClient {
  OpenRouterReportingClient({ProviderReportingHttp? http})
    : _http = http ?? ProviderReportingHttp();

  static const _activityDeadline = Duration(seconds: 30);
  static const _maxActivityBytes = 8 * 1024 * 1024;
  final ProviderReportingHttp _http;

  Future<String> fetchActivity(
    ScopedReportingCredential credential, {
    required Future<void> Function() confirmCurrent,
  }) async {
    final stopwatch = Stopwatch()..start();
    final read = await _http.getBounded(
      Uri.https('openrouter.ai', '/api/v1/activity', {
        'workspace_id': credential.scope,
        'group_by': 'workspace',
      }),
      headers: {'Authorization': 'Bearer ${credential.secret}'},
      label: 'OpenRouter activity',
      maxBytes: _maxActivityBytes,
      elapsed: () => stopwatch.elapsed,
      deadline: _activityDeadline,
      beforeDispatch: confirmCurrent,
      retryRateLimits: true,
      statusOnlyErrors: true,
    );
    if (read is BoundedReportingResponse) return read.response.body;
    throw ProviderReportingException(
      ProviderReportingFailure.unavailable,
      details:
          read == ReportingReadLimit.bytes
              ? 'OpenRouter activity · Response too large'
              : 'OpenRouter activity · Request timed out',
    );
  }
}

final class AnthropicReportingClient {
  AnthropicReportingClient({ProviderReportingHttp? http, Uri? baseUri})
    : _http = http ?? ProviderReportingHttp(),
      _baseUri = baseUri ?? Uri.parse('https://api.anthropic.com');

  final ProviderReportingHttp _http;
  final Uri _baseUri;

  Future<({List<String> usage, List<String> costs})> fetchDailyReports({
    required String apiKey,
    required DateTime start,
    required DateTime end,
  }) async {
    if (validateAnthropicReportingKey(apiKey) != null) {
      throw const ProviderReportingException(
        ProviderReportingFailure.authentication,
        outcome: ConnectionReportingOutcome(
          connection: ProviderConnections.anthropicPlatform,
          category: ReportingOutcomeCategory.authenticationRejected,
          source: ReportingOutcomeSource.local,
        ),
      );
    }
    if (!start.isBefore(end))
      return (usage: const <String>[], costs: const <String>[]);

    final utcEnd = end.toUtc();
    final midnight = DateTime.utc(utcEnd.year, utcEnd.month, utcEnd.day);
    // Cost selection compares daily bucket ends, including today's next midnight.
    final costMidnight =
        utcEnd == midnight ? midnight : midnight.add(const Duration(days: 1));
    final costEnd = costMidnight.add(const Duration(seconds: 1));
    final usage = <String>[];
    if (start.isBefore(midnight)) {
      usage.addAll(
        await _fetchPages(
          path: '/v1/organizations/usage_report/messages',
          apiKey: apiKey,
          start: start,
          end: midnight,
          bucketWidth: '1d',
          limit: 31,
          groupByModel: true,
          label: 'Usage',
        ),
      );
    }
    usage.addAll(
      await _fetchPages(
        path: '/v1/organizations/usage_report/messages',
        apiKey: apiKey,
        start: start.isAfter(midnight) ? start : midnight,
        end: utcEnd,
        bucketWidth: '1m',
        limit: 1440,
        groupByModel: true,
        label: 'Usage',
      ),
    );
    final costs = await _fetchPages(
      path: '/v1/organizations/cost_report',
      apiKey: apiKey,
      start: start,
      end: costEnd,
      bucketWidth: '1d',
      limit: 31,
      groupByModel: false,
      label: 'Costs',
    );
    return (usage: List<String>.unmodifiable(usage), costs: costs);
  }

  Future<List<String>> _fetchPages({
    required String path,
    required String apiKey,
    required DateTime start,
    required DateTime end,
    required String bucketWidth,
    required int limit,
    required bool groupByModel,
    required String label,
  }) async {
    if (!start.isBefore(end)) return const [];

    final pages = <String>[];
    final seen = <String>{};
    String? cursor;

    do {
      final parameters = <String, dynamic>{
        'starting_at': start.toUtc().toIso8601String(),
        'ending_at': end.toUtc().toIso8601String(),
        'bucket_width': bucketWidth,
        'limit': '$limit',
        if (groupByModel) 'group_by[]': 'model',
        if (cursor != null) 'page': cursor,
      };
      final response = await _http.get(
        _baseUri.replace(path: path, queryParameters: parameters),
        headers: {'x-api-key': apiKey, 'anthropic-version': '2023-06-01'},
        label: label,
      );
      pages.add(response.body);
      final page = decodeReportObject(response.body);
      final hasMore = page['has_more'] == true;
      final next = page['next_page'];
      if (hasMore) {
        if (next is! String || next.isEmpty) {
          throw const ProviderReportingException(
            ProviderReportingFailure.invalidResponse,
            details: 'Invalid pagination cursor',
          );
        }
        cursor = next;
      } else {
        cursor = null;
      }
      if (cursor != null && !seen.add(cursor)) {
        throw const ProviderReportingException(
          ProviderReportingFailure.invalidResponse,
          details: 'Repeated pagination cursor',
        );
      }
    } while (cursor != null);

    return List.unmodifiable(pages);
  }
}

final class CursorPlanClient {
  CursorPlanClient({ProviderReportingHttp? http, Uri? baseUri})
    : _http = http ?? ProviderReportingHttp(),
      _baseUri = baseUri ?? Uri.parse('https://cursor.com');

  final ProviderReportingHttp _http;
  final Uri _baseUri;

  Future<String> fetchUsageSummary({required String sessionToken}) async {
    final response = await _http.get(
      _baseUri.replace(path: '/api/usage-summary'),
      headers: {'Cookie': '$cursorSessionCookieName=$sessionToken'},
      label: 'Cursor usage',
    );
    return response.body;
  }
}

enum CursorBillingStop { workLimit, rateLimited }

typedef CursorPlatformReports =
    ({
      List<String> dailyUsage,
      List<String> billingItemPages,
      CursorBillingStop? billingStop,
    });

final class CursorPlatformClient {
  CursorPlatformClient({
    ProviderReportingHttp? http,
    Uri? baseUri,
    Duration Function()? monotonicElapsed,
    Future<void> Function(Duration)? delay,
  }) : _http = http ?? ProviderReportingHttp(),
       _baseUri = baseUri ?? Uri.parse('https://api.cursor.com'),
       _monotonicElapsed = monotonicElapsed,
       _delay = delay ?? Future<void>.delayed;

  /// Daily usage window kept in step with the dashboard usage history.
  static const _usageWindow = Duration(days: 14);

  static const _billingPageSize = 500;

  static const _maxBillingPages = 100;
  static const _billingDeadline = Duration(seconds: 150);
  static const _pageSpacing = Duration(milliseconds: 1100);
  static const _maxPageBytes = 1024 * 1024;
  static const _maxBillingBytes = 16 * _maxPageBytes;
  static const _missingReportingScope =
      'Team API key missing required scope: read:*';

  final ProviderReportingHttp _http;
  final Uri _baseUri;
  final Duration Function()? _monotonicElapsed;
  final Future<void> Function(Duration) _delay;

  Future<CursorPlatformReports> fetchReports({
    required String adminApiKey,
    required ReportPeriodBounds period,
  }) async {
    final end = period.endExclusiveMs;
    final start = end - _usageWindow.inMilliseconds;
    final auth = encodeBasicAuth(adminApiKey);

    // Daily usage goes first: its known missing-scope reply classifies the key
    // before any billing request is made with it.
    final daily = await _http.post(
      _baseUri.replace(path: '/teams/daily-usage-data'),
      headers: {'Authorization': auth, 'Content-Type': 'application/json'},
      body: jsonEncode({'startDate': start, 'endDate': end}),
      label: 'Cursor daily usage',
      classifyUnauthorized: _classifyDailyUnauthorized,
    );
    if (period.requestStartMs >= end) {
      return (
        dailyUsage: [daily.body],
        billingItemPages: const <String>[],
        billingStop: null,
      );
    }

    final (pages, stop) = await _fetchBillingItemPages(
      auth: auth,
      period: period,
    );
    return (
      dailyUsage: [daily.body],
      billingItemPages: pages,
      billingStop: stop,
    );
  }

  /// The range starts at the earlier of Monday UTC and the month start, so it
  /// never exceeds Cursor's 31-day billing-items limit.
  Future<(List<String>, CursorBillingStop?)> _fetchBillingItemPages({
    required String auth,
    required ReportPeriodBounds period,
  }) async {
    final stopwatch = Stopwatch()..start();
    final elapsed = _monotonicElapsed ?? () => stopwatch.elapsed;
    final deadline = elapsed() + _billingDeadline;
    String utc(int milliseconds) =>
        DateTime.fromMillisecondsSinceEpoch(
          milliseconds,
          isUtc: true,
        ).toIso8601String();
    final parameters = {
      'startTime': utc(period.requestStartMs),
      'endTime': utc(period.endExclusiveMs),
      'pageSize': '$_billingPageSize',
    };
    final pages = <String>[];
    final cursors = <String>{};
    String? cursor;
    var remainingBytes = _maxBillingBytes;
    Duration? dispatchedAt;

    (List<String>, CursorBillingStop?) result(CursorBillingStop? stop) => (
      List.unmodifiable(pages),
      stop,
    );

    while (remainingBytes > 0) {
      if (dispatchedAt case final previous?) {
        final nextStart = previous + _pageSpacing;
        if (nextStart >= deadline) break;
        var wait = nextStart - elapsed();
        while (wait > Duration.zero) {
          await _delay(wait);
          wait = nextStart - elapsed();
        }
      }

      final BoundedReportingResult read;
      try {
        read = await _http.getBounded(
          _baseUri.replace(
            path: '/v2/teams/billing-items',
            queryParameters: {
              ...parameters,
              if (cursor != null) 'cursor': cursor,
            },
          ),
          headers: {'Authorization': auth},
          label: 'Cursor billing items',
          maxBytes: min(_maxPageBytes, remainingBytes),
          elapsed: elapsed,
          deadline: deadline,
          onDispatch: (startedAt) => dispatchedAt = startedAt,
          classifyUnauthorized: _classifyBillingUnauthorized,
        );
      } on ProviderReportingException catch (error) {
        if (error.failure != ProviderReportingFailure.rateLimited) rethrow;
        return result(CursorBillingStop.rateLimited);
      }
      if (read is! BoundedReportingResponse) break;
      remainingBytes -= read.bytes;
      final body = decodeReportObject(read.response.body);
      final items = body['data'];
      final pagination = body['pagination'];
      if (items is! List ||
          items.length > _billingPageSize ||
          items.any((item) => item is! Map) ||
          pagination is! Map) {
        throw _invalidBillingPagination;
      }
      final hasMore = pagination['hasMore'];
      final next = pagination['nextCursor'];
      // Original page text travels to Rust, which owns item validation.
      pages.add(read.response.body);
      if (hasMore == false && !pagination.containsKey('nextCursor')) {
        return result(null);
      }
      if (hasMore != true ||
          next is! String ||
          next.isEmpty ||
          !cursors.add(next)) {
        throw _invalidBillingPagination;
      }
      cursor = next;
      if (pages.length == _maxBillingPages) {
        return result(CursorBillingStop.workLimit);
      }
    }
    return result(CursorBillingStop.workLimit);
  }

  static ProviderReportingFailure _classifyDailyUnauthorized(String body) =>
      _reportingErrorMessage(body) == _missingReportingScope
          ? ProviderReportingFailure.permissionDenied
          : ProviderReportingFailure.authentication;

  static ProviderReportingFailure _classifyBillingUnauthorized(String body) {
    final message = _reportingErrorMessage(body);
    if (message == null || message.trim().isEmpty) {
      return ProviderReportingFailure.unavailable;
    }
    return message == _missingReportingScope
        ? ProviderReportingFailure.permissionDenied
        : ProviderReportingFailure.authentication;
  }

  static String? _reportingErrorMessage(String body) {
    try {
      return switch (jsonDecode(body)) {
        {'message': final String message} => message,
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  static const _invalidBillingPagination = ProviderReportingException(
    ProviderReportingFailure.invalidResponse,
    details: 'Invalid Cursor billing-item pagination',
  );
}
