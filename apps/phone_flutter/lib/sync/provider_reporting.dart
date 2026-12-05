import 'dart:async';
import 'dart:convert';
import 'dart:io' hide BytesBuilder;
import 'dart:math';
import 'dart:typed_data';

import '../dashboard/dashboard_models.dart';
import 'data_mode.dart';
import 'provider_sync_logger.dart';

enum ProviderReportingFailure {
  authentication,
  permissionDenied,
  rateLimited,
  unavailable,
  invalidResponse,
}

/// Reporting failure with details that never carry raw provider payloads.
final class ProviderReportingException implements Exception {
  const ProviderReportingException(this.failure, {this.details, this.outcome});

  final ProviderReportingFailure failure;
  final String? details;

  /// Nonsecret provenance for a classified preflight rejection.
  final ConnectionReportingOutcome? outcome;

  @override
  String toString() => 'Provider reporting failed: ${failure.name}.';
}

abstract interface class ProviderHttpTransport {
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  });

  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  });
}

final class ProviderHttpResponse {
  const ProviderHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });

  final int statusCode;

  /// Lower-cased response header names.
  final Map<String, String> headers;
  final String body;
}

typedef ProviderStreamResponse =
    ({int statusCode, Map<String, String> headers, Stream<List<int>> body});

typedef ProviderStreamRequest =
    ({
      Future<ProviderStreamResponse> Function(Map<String, String>) send,
      void Function() abort,
    });

/// Opt-in transport for a single GET with independently bounded setup and body.
abstract interface class ProviderStreamingHttpTransport
    implements ProviderHttpTransport {
  Future<ProviderStreamRequest> openGet(Uri uri);
}

final class IoProviderHttpTransport implements ProviderStreamingHttpTransport {
  IoProviderHttpTransport({HttpClient? client})
    : _client = client ?? (HttpClient()..connectionTimeout = _timeout);

  static const _timeout = Duration(seconds: 30);

  final HttpClient _client;

  @override
  Future<ProviderStreamRequest> openGet(Uri uri) async {
    final request = await _client.getUrl(uri);
    request.followRedirects = false;
    return (
      send: (headers) async {
        headers.forEach(request.headers.set);
        final response = await request.close();
        return (
          statusCode: response.statusCode,
          headers: _responseHeaders(response),
          body: response,
        );
      },
      abort: () {
        request.done.ignore();
        request.abort();
      },
    );
  }

  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) {
    return _send(() => _client.getUrl(uri), headers);
  }

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) {
    return _send(() => _client.postUrl(uri), headers, body: body);
  }

  Future<ProviderHttpResponse> _send(
    Future<HttpClientRequest> Function() open,
    Map<String, String> headers, {
    String? body,
  }) async {
    DataModeOperation.admitTransport();
    final request = await open().timeout(_timeout);
    // Credential headers must never reach an origin other than the configured one.
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    // Declared length keeps the request unchunked for provider gateways.
    final bytes = body == null ? null : utf8.encode(body);
    if (bytes != null) request.contentLength = bytes.length;
    // Ownership is rechecked after setup; a retired operation never sends.
    final response = await DataModeOperation.sendRequest(
      request,
      write: () {
        if (bytes != null) request.add(bytes);
      },
      timeout: _timeout,
    );
    if (response.statusCode >= 300 && response.statusCode < 400) {
      await response.drain<void>().timeout(_timeout);
      return ProviderHttpResponse(
        statusCode: response.statusCode,
        headers: const {},
        body: '',
      );
    }
    return ProviderHttpResponse(
      statusCode: response.statusCode,
      headers: _responseHeaders(response),
      body: await response.transform(utf8.decoder).join().timeout(_timeout),
    );
  }

  static Map<String, String> _responseHeaders(HttpClientResponse response) {
    final headers = <String, String>{};
    response.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(',');
    });
    return headers;
  }
}

sealed class BoundedReportingResult {}

final class BoundedReportingResponse implements BoundedReportingResult {
  const BoundedReportingResponse(this.response, this.bytes);

  final ProviderHttpResponse response;
  final int bytes;
}

enum ReportingReadLimit implements BoundedReportingResult { bytes, deadline }

/// Shared retry and status mapping for every provider reporting client.
final class ProviderReportingHttp {
  ProviderReportingHttp({
    ProviderHttpTransport? transport,
    Future<void> Function(Duration)? delay,
    double Function()? random,
    DateTime Function()? clock,
  }) : _transport = transport ?? IoProviderHttpTransport(),
       _delay = delay ?? Future<void>.delayed,
       _random = random ?? Random().nextDouble,
       _clock = clock ?? DateTime.now;

  static const _maxRetries = 2;

  /// A provider-mandated wait longer than this is left to the next scheduled
  /// sync, which is minutes away, instead of stalling the refresh in progress.
  static const _maxRetryDelay = Duration(seconds: 5);

  final ProviderHttpTransport _transport;
  final Future<void> Function(Duration) _delay;
  final double Function() _random;
  final DateTime Function() _clock;

  /// [deadline] is absolute on the [elapsed] clock, including any retry waits.
  /// [beforeOpen] can retire an attempt before opening a connection.
  /// [beforeDispatch] runs under dispatch admission immediately before each send.
  /// By default the caller owns retry and pagination decisions.
  Future<BoundedReportingResult> getBounded(
    Uri uri, {
    required Map<String, String> headers,
    required String label,
    required int maxBytes,
    required Duration Function() elapsed,
    required Duration deadline,
    Future<void> Function()? beforeOpen,
    Future<void> Function()? beforeDispatch,
    void Function(Duration)? onDispatch,
    ProviderReportingFailure Function(String)? classifyUnauthorized,
    bool retryRateLimits = false,
    bool statusOnlyErrors = false,
  }) async {
    final transport = _transport;
    if (transport is! ProviderStreamingHttpTransport) {
      throw StateError('Bounded reporting requires a streaming transport.');
    }
    for (var attempt = 0; ; attempt += 1) {
      final result = await _BoundedGet(
        elapsed: elapsed,
        deadline: deadline,
        maxBytes: maxBytes,
        label: label,
        readUnauthorizedBody: !statusOnlyErrors,
      ).read(transport, uri, headers, beforeOpen, beforeDispatch, onDispatch);
      if (result is! BoundedReportingResponse) return result;
      final response = result.response;
      final wait = retryRateLimits ? _rateLimitWait(response, attempt) : null;
      if (wait != null && wait < deadline - elapsed()) {
        await _delay(wait);
        if (elapsed() < deadline) continue;
      }
      _requireOk(
        statusOnlyErrors
            ? ProviderHttpResponse(
              statusCode: response.statusCode,
              headers: const {},
              body: '',
            )
            : response,
        label,
        classifyUnauthorized: classifyUnauthorized,
      );
      return result;
    }
  }

  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    required String label,
  }) {
    return _send(() => _transport.get(uri, headers: headers), label: label);
  }

  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
    required String label,
    ProviderReportingFailure Function(String)? classifyUnauthorized,
  }) {
    return _send(
      () => _transport.post(uri, headers: headers, body: body),
      label: label,
      classifyUnauthorized: classifyUnauthorized,
    );
  }

  Future<ProviderHttpResponse> _send(
    Future<ProviderHttpResponse> Function() request, {
    required String label,
    ProviderReportingFailure Function(String)? classifyUnauthorized,
  }) async {
    for (var attempt = 0; ; attempt += 1) {
      final ProviderHttpResponse response;
      try {
        response = await request();
      } on IOException {
        throw ProviderReportingException(
          ProviderReportingFailure.unavailable,
          details: '$label · Network error',
        );
      } on TimeoutException {
        throw ProviderReportingException(
          ProviderReportingFailure.unavailable,
          details: '$label · Request timed out',
        );
      }

      if (_rateLimitWait(response, attempt) case final wait?) {
        await _delay(wait);
        continue;
      }

      return _requireOk(
        response,
        label,
        classifyUnauthorized: classifyUnauthorized,
      );
    }
  }

  static ProviderHttpResponse _requireOk(
    ProviderHttpResponse response,
    String label, {
    ProviderReportingFailure Function(String)? classifyUnauthorized,
  }) => switch (response.statusCode) {
    HttpStatus.ok => response,
    HttpStatus.unauthorized =>
      throw ProviderReportingException(
        classifyUnauthorized?.call(response.body) ??
            ProviderReportingFailure.authentication,
        details: reportResponseDetails(label, response),
      ),
    HttpStatus.forbidden =>
      throw ProviderReportingException(
        ProviderReportingFailure.permissionDenied,
        details: reportResponseDetails(label, response),
      ),
    HttpStatus.tooManyRequests =>
      throw ProviderReportingException(
        ProviderReportingFailure.rateLimited,
        details: reportResponseDetails(label, response),
      ),
    _ =>
      throw ProviderReportingException(
        ProviderReportingFailure.unavailable,
        details: reportResponseDetails(label, response),
      ),
  };

  Duration? _rateLimitWait(ProviderHttpResponse response, int attempt) {
    if (response.statusCode != HttpStatus.tooManyRequests ||
        attempt >= _maxRetries) {
      return null;
    }
    final wait = _retryDelay(response, attempt);
    return wait <= _maxRetryDelay ? wait : null;
  }

  Duration _retryDelay(ProviderHttpResponse response, int attempt) {
    final retryAfter = response.headers['retry-after']?.trim();
    final seconds = int.tryParse(retryAfter ?? '');
    if (seconds != null && seconds >= 0) {
      return Duration(seconds: seconds);
    }
    if (retryAfter != null) {
      try {
        final until = HttpDate.parse(retryAfter).difference(_clock().toUtc());
        if (!until.isNegative) {
          return until;
        }
      } on FormatException {
        // Fall through to exponential backoff.
      }
    }

    final baseMilliseconds = 1000 * (1 << attempt);
    final jitter = 0.5 + (_random().clamp(0.0, 1.0) * 0.5);
    return Duration(milliseconds: (baseMilliseconds * jitter).round());
  }
}

/// Owns the request and stream until their phase or the traversal expires.
final class _BoundedGet {
  _BoundedGet({
    required this.elapsed,
    required this.deadline,
    required this.maxBytes,
    required this.label,
    required this.readUnauthorizedBody,
  });

  final Duration Function() elapsed;
  final Duration deadline;
  final int maxBytes;
  final String label;
  final bool readUnauthorizedBody;
  final _phaseExpired = Completer<BoundedReportingResponse>();
  Timer? _phaseTimer;
  bool _finished = false;
  ProviderStreamRequest? _request;
  ProviderStreamResponse? _headers;
  StreamIterator<List<int>>? _body;

  Future<BoundedReportingResult> read(
    ProviderStreamingHttpTransport transport,
    Uri uri,
    Map<String, String> headers,
    Future<void> Function()? beforeOpen,
    Future<void> Function()? beforeDispatch,
    void Function(Duration)? onDispatch,
  ) async {
    DataModeOperation.admitTransport();
    try {
      final remaining = deadline - _checkDeadline();
      final response = Future.any([
        _read(transport, uri, headers, beforeOpen, beforeDispatch, onDispatch),
        _phaseExpired.future,
      ]);
      return await response.timeout(
        remaining,
        onTimeout: () => throw ReportingReadLimit.deadline,
      );
    } on ReportingReadLimit catch (limit) {
      if (_headerRejection() case final rejection?) return rejection;
      if (_headers?.statusCode == HttpStatus.unauthorized) {
        throw _unavailable('Could not read response');
      }
      return limit;
    } on IOException {
      throw _unavailable('Network error');
    } on TimeoutException {
      throw _unavailable('Request timed out');
    } on FormatException {
      throw _unavailable('Could not read response');
    } finally {
      _finished = true;
      _phaseTimer?.cancel();
      _abortRequest();
      if (_body case final body?) {
        body.cancel().ignore();
      } else if (_headers case final response?) {
        _discard(response.body);
      }
    }
  }

  Future<BoundedReportingResponse> _read(
    ProviderStreamingHttpTransport transport,
    Uri uri,
    Map<String, String> headers,
    Future<void> Function()? beforeOpen,
    Future<void> Function()? beforeDispatch,
    void Function(Duration)? onDispatch,
  ) async {
    final request = await _phase(() async {
      if (beforeOpen != null) {
        await beforeOpen();
        _checkDeadline();
      }
      final opened = await transport.openGet(uri);
      if (_finished) {
        opened.abort();
        throw ReportingReadLimit.deadline;
      }
      _request = opened;
      return opened;
    });
    _checkDeadline();
    final response = await DataModeOperation.dispatch(
      () {
        return _phase(() async {
          final dispatchAt = _checkDeadline();
          onDispatch?.call(dispatchAt);
          final response = await request.send(headers);
          if (_finished) {
            _discard(response.body);
            throw ReportingReadLimit.deadline;
          }
          _request = null;
          _headers = response;
          return response;
        });
      },
      beforeSend:
          beforeDispatch == null
              ? null
              : () {
                final remaining = deadline - _checkDeadline();
                return beforeDispatch().timeout(
                  remaining,
                  onTimeout: () => throw ReportingReadLimit.deadline,
                );
              },
      abort: _abortRequest,
    );
    _checkDeadline();

    final status = response.statusCode;
    if (status != HttpStatus.ok &&
        (status != HttpStatus.unauthorized || !readUnauthorizedBody)) {
      return _result(response, '', 0);
    }
    final iterator = _body = StreamIterator(response.body);
    final bytes = await _phase(() async {
      final bytes = BytesBuilder();
      while (await iterator.moveNext()) {
        _checkDeadline();
        final chunk = iterator.current;
        if (chunk.length > maxBytes - bytes.length) {
          throw ReportingReadLimit.bytes;
        }
        bytes.add(chunk);
      }
      _checkDeadline();
      return bytes.takeBytes();
    });
    try {
      return _result(response, utf8.decode(bytes), bytes.length);
    } on FormatException {
      if (status == HttpStatus.unauthorized) rethrow;
      throw ProviderReportingException(
        ProviderReportingFailure.invalidResponse,
        details: '$label · Invalid UTF-8',
      );
    }
  }

  Future<T> _phase<T>(Future<T> Function() work) async {
    _checkDeadline();
    final timer =
        _phaseTimer = Timer(IoProviderHttpTransport._timeout, () {
          _phaseExpired.completeError(
            elapsed() >= deadline
                ? ReportingReadLimit.deadline
                : TimeoutException('Request timed out.'),
          );
        });
    try {
      return await work();
    } finally {
      timer.cancel();
    }
  }

  Duration _checkDeadline() {
    final now = elapsed();
    if (_finished || now >= deadline) throw ReportingReadLimit.deadline;
    return now;
  }

  void _abortRequest() {
    final request = _request;
    _request = null;
    request?.abort();
  }

  static void _discard(Stream<List<int>> body) =>
      body.listen(null).cancel().ignore();

  BoundedReportingResponse? _headerRejection() {
    final response = _headers;
    if (response == null) return null;
    return switch (response.statusCode) {
      HttpStatus.forbidden ||
      HttpStatus.tooManyRequests => _result(response, '', 0),
      HttpStatus.unauthorized when !readUnauthorizedBody => _result(
        response,
        '',
        0,
      ),
      _ => null,
    };
  }

  static BoundedReportingResponse _result(
    ProviderStreamResponse response,
    String body,
    int bytes,
  ) => BoundedReportingResponse(
    ProviderHttpResponse(
      statusCode: response.statusCode,
      headers: response.headers,
      body: body,
    ),
    bytes,
  );

  ProviderReportingException _unavailable(String reason) {
    final details =
        _headers?.statusCode == HttpStatus.unauthorized
            ? 'HTTP 401 · Could not read error response'
            : reason;
    return ProviderReportingException(
      ProviderReportingFailure.unavailable,
      details: '$label · $details',
    );
  }
}

/// Failure details safe to log: endpoint, status, and sanitized provider tokens.
String reportResponseDetails(
  String label,
  ProviderHttpResponse response, {
  String? reason,
}) {
  final parts = <String>[
    label,
    'HTTP ${response.statusCode}',
    if (_errorCode(response.body) case final code?) code,
    if (_safeToken(response.headers['x-request-id']) case final requestId?)
      'request $requestId',
    if (reason != null) reason,
  ];
  return parts.join(' · ');
}

/// Decodes a provider response body that must carry a JSON object.
Map<String, dynamic> decodeReportObject(String body) {
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException catch (error) {
    throw ProviderReportingException(
      ProviderReportingFailure.invalidResponse,
      details: 'Invalid JSON · ${error.message}',
    );
  }
  if (decoded is! Map<String, dynamic>) {
    throw const ProviderReportingException(
      ProviderReportingFailure.invalidResponse,
      details: 'Expected a JSON object',
    );
  }
  return decoded;
}

ProviderSyncEvent reportingSyncEvent(ProviderReportingFailure failure) {
  return switch (failure) {
    ProviderReportingFailure.authentication =>
      ProviderSyncEvent.authenticationRequired,
    ProviderReportingFailure.permissionDenied =>
      ProviderSyncEvent.permissionDenied,
    ProviderReportingFailure.rateLimited => ProviderSyncEvent.rateLimited,
    ProviderReportingFailure.unavailable => ProviderSyncEvent.unavailable,
    ProviderReportingFailure.invalidResponse =>
      ProviderSyncEvent.invalidResponse,
  };
}

DashboardSyncIssue reportingIssue(ProviderReportingFailure failure) {
  return switch (failure) {
    ProviderReportingFailure.authentication =>
      DashboardSyncIssue.authentication,
    ProviderReportingFailure.permissionDenied =>
      DashboardSyncIssue.permissionDenied,
    ProviderReportingFailure.rateLimited => DashboardSyncIssue.rateLimited,
    ProviderReportingFailure.unavailable =>
      DashboardSyncIssue.providerUnavailable,
    ProviderReportingFailure.invalidResponse =>
      DashboardSyncIssue.invalidResponse,
  };
}

String encodeBasicAuth(String username) {
  final token = base64Encode(utf8.encode('$username:'));
  return 'Basic $token';
}

String? _errorCode(String body) {
  try {
    final value = jsonDecode(body);
    if (value case {'error': final Map<String, dynamic> error}) {
      return _safeToken(error['code']) ?? _safeToken(error['type']);
    }
  } on FormatException {
    return null;
  }
  return null;
}

final _safeTokenPattern = RegExp(r'^[A-Za-z0-9_.-]+$');

String? _safeToken(Object? value) {
  if (value is! String || value.length > 128) {
    return null;
  }
  return _safeTokenPattern.hasMatch(value) ? value : null;
}
