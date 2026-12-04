import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../providers/connection_lifecycle.dart';
import '../sync/automatic_poll.dart';
import '../sync/data_mode.dart';
import '../sync/foreground_activity.dart';
import '../sync/gemini_apps_browser.dart';
import '../sync/gemini_apps_receipt.dart';
import 'dashboard_models.dart';
import 'google_plan_connection.dart';

enum GeminiAppsImportIntent { connect, refresh, reconnect }

enum GeminiAppsBinding { unbound, connected, recovery }

typedef GeminiAppsPreview =
    ({String fingerprint, List<AllowanceState> windows});

typedef _RetrySelection =
    ({
      GeminiAppsImportIntent intent,
      int generation,
      CredentialVersion version,
    });

final class GeminiAppsImportAction {
  GeminiAppsImportAction._({
    required this.code,
    required this.intent,
    required int request,
    required DateTime startedAt,
    required DataModeOperation mode,
    required String session,
    required CredentialVersion version,
    required String selectionMode,
    required String? boundFingerprint,
  }) : _request = request,
       _startedAt = startedAt,
       _mode = mode,
       _session = session,
       _version = version,
       _selectionMode = selectionMode,
       _boundFingerprint = boundFingerprint;

  final String code;
  final GeminiAppsImportIntent intent;
  final int _request;
  final DateTime _startedAt;
  final DataModeOperation _mode;
  final String _session;
  final CredentialVersion _version;
  final String _selectionMode;
  final String? _boundFingerprint;
  final _retired = Completer<void>();
  Future<void> get retired => _retired.future;
  Timer? _timer;
  String? _activityTicket;
  GeminiAppsReceipt? _receipt;
  bool _opened = false;
  bool _approving = false;
}

/// One explicit receipt import, bound to the Activity, Live mode and source.
final class GeminiAppsImport {
  GeminiAppsImport({
    required GooglePlanConnection connection,
    required ConnectionCredentialStorage access,
    required DataModeAuthority modeAuthority,
    required GeminiAppsBrowser browser,
    ForegroundActivity activity = const MethodChannelForegroundActivity(),
    DateTime Function()? clock,
  }) : _connection = connection,
       _access = access,
       _modeAuthority = modeAuthority,
       _browser = browser,
       _activity = activity,
       _clock = clock ?? DateTime.now;

  final GooglePlanConnection _connection;
  final ConnectionCredentialStorage _access;
  final DataModeAuthority _modeAuthority;
  final GeminiAppsBrowser _browser;
  final ForegroundActivity _activity;
  final DateTime Function() _clock;
  final _random = Random.secure();
  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  final _controlBusy = ValueNotifier(false);
  GeminiAppsImportAction? _pending;
  _RetrySelection? _retrySelection;
  int _request = 0;

  ValueListenable<bool> get controlBusy => _controlBusy;

  /// Keeps the tapped control busy through recovery and dialog dismissal,
  /// including when Providers rebuilds the row during reconciliation.
  Future<void> runControl(Future<void> Function() work) async {
    if (_controlBusy.value) return;
    _controlBusy.value = true;
    try {
      await work();
    } finally {
      _controlBusy.value = false;
    }
  }

  Never _superseded() => throw ConnectionFetchRetired(_access.connection);

  Future<DataModeOperation> _beginLive() async {
    if (AutomaticPollContext.current != null) throw DataModeRetired();
    final mode = await _modeAuthority.begin();
    if (!mode.allowsLiveWork) throw DataModeRetired();
    return mode;
  }

  Future<GeminiAppsBinding> readBinding() async {
    final mode = await _beginLive();
    return mode.run(() async {
      if (await _access.isPairedSelectionFenced()) {
        return GeminiAppsBinding.recovery;
      }
      try {
        return await _access.read() == null
            ? GeminiAppsBinding.unbound
            : GeminiAppsBinding.connected;
      } catch (_) {
        if (await _access.isPairedSelectionFenced() ||
            (await _observeSelection()).mode == 'active') {
          return GeminiAppsBinding.recovery;
        }
        rethrow;
      }
    });
  }

  Future<({String mode, CredentialVersion? version})>
  _observeSelection() async {
    late ({String mode, CredentialVersion? version}) observed;
    await _access.observeLifecycle((mode, version) {
      observed = (mode: mode, version: version);
    });
    return observed;
  }

  Future<GeminiAppsImportAction> begin(GeminiAppsImportIntent intent) {
    _retrySelection = null;
    return _begin(intent);
  }

  Future<GeminiAppsImportAction> _begin(
    GeminiAppsImportIntent intent, {
    _RetrySelection? retry,
  }) async {
    final cancellation = cancelPending();
    final request = _request;
    await cancellation;
    final mode = await _beginLive();
    return mode.run(() async {
      final saved = await _access.read();
      final connecting = intent == GeminiAppsImportIntent.connect;
      if (connecting != (saved == null)) _superseded();
      final (mode: selectionMode, :version) = await _observeSelection();
      final expectedMode = connecting ? 'deleted' : 'active';
      if (request != _request ||
          selectionMode != expectedMode ||
          version == null ||
          (retry != null &&
              (mode.generation != retry.generation ||
                  !retry.version.sameCache(version) ||
                  retry.version.revision != version.revision)) ||
          (saved != null &&
              (!saved.version.sameCache(version) ||
                  saved.version.revision != version.revision))) {
        _superseded();
      }
      final session = await _browser.begin(() {
        if (request == _request) unawaited(cancelPending());
      });
      if (session == null) throw const ForegroundActivityRetired();
      if (!await mode.isCurrent() || request != _request) _superseded();
      final action = GeminiAppsImportAction._(
        code: List.generate(12, (_) => _alphabet[_random.nextInt(32)]).join(),
        intent: intent,
        request: request,
        startedAt: _now(),
        mode: mode,
        session: session,
        version: version,
        selectionMode: expectedMode,
        boundFingerprint: saved?.value,
      );
      _pending = action;
      action._timer = Timer(
        GeminiAppsReceipt.lifetime,
        () => unawaited(cancel(action)),
      );
      return action;
    });
  }

  DateTime _now() => DateTime.fromMillisecondsSinceEpoch(
    _clock().millisecondsSinceEpoch,
    isUtc: true,
  );

  Future<void> _confirm(GeminiAppsImportAction action) async {
    if (!identical(_pending, action)) _superseded();
    final now = _now();
    if (now.isBefore(action._startedAt) ||
        !now.isBefore(action._startedAt.add(GeminiAppsReceipt.lifetime)) ||
        !await action._mode.isCurrent() ||
        !await _browser.isCurrent(action._session) ||
        !identical(_pending, action)) {
      _superseded();
    }
  }

  Future<void> confirmPresentation(GeminiAppsImportAction action) =>
      _confirm(action);

  Future<void> openFirefox(GeminiAppsImportAction action) async {
    await _confirm(action);
    if (!await _browser.openFirefox(action._session)) {
      throw StateError('Firefox unavailable.');
    }
    if (identical(_pending, action)) action._opened = true;
  }

  DashboardSnapshot _normalize(
    GeminiAppsImportAction action,
    GeminiAppsReceipt receipt,
  ) {
    final now = _now();
    if (receipt.code != action.code ||
        receipt.capturedAt.isBefore(action._startedAt) ||
        receipt.capturedAt.isAfter(now) ||
        !now.isBefore(receipt.capturedAt.add(GeminiAppsReceipt.lifetime)) ||
        !now.isBefore(action._startedAt.add(GeminiAppsReceipt.lifetime)) ||
        (action.intent == GeminiAppsImportIntent.refresh &&
            receipt.fingerprint != action._boundFingerprint)) {
      throw const FormatException(
        'Gemini Apps receipt does not match this import.',
      );
    }
    return _connection.normalizeGeminiAppsReceipt(
      receipt,
      requestedAt: action._startedAt,
      receivedAt: now,
    );
  }

  Future<GeminiAppsPreview> paste(GeminiAppsImportAction action) async {
    if (!action._opened || action._approving) _superseded();
    action._receipt = null;
    await _confirm(action);
    final text = await _browser.paste(action._session);
    await _confirm(action);
    if (text == null)
      throw const FormatException('Plain-text receipt required.');
    final receipt = GeminiAppsReceipt.parse(text);
    final normalized = _normalize(action, receipt);
    action._receipt = receipt;
    return (
      fingerprint: receipt.fingerprint,
      windows: normalized.accounts.single.allowances,
    );
  }

  Future<void> approve(
    GeminiAppsImportAction action, {
    Future<void> Function()? onSelectionChanged,
  }) async {
    final receipt = action._receipt;
    if (receipt == null || action._approving) _superseded();
    action._approving = true;
    var committed = false;
    var savingPair = false;
    Future<void> save(ForegroundActivityProof activity) async {
      final ran = await action._mode.guard(() async {
        await activity.confirm();
        if (!await _access.admitForegroundSelection(
          action._version,
          mode: action._selectionMode,
          generation: action._mode.generation,
          activity: activity,
        )) {
          _superseded();
        }
        await activity.confirm();
        final snapshot = _normalize(action, receipt);
        action._receipt = null;
        savingPair = action.intent != GeminiAppsImportIntent.refresh;
        await _connection.saveGeminiAppsReceipt(
          access: _access,
          version: action._version,
          selectionMode: action._selectionMode,
          fingerprint: receipt.fingerprint,
          snapshot: snapshot,
          activity: activity,
          refresh: action.intent == GeminiAppsImportIntent.refresh,
          onCommitted: () {
            committed = true;
            unawaited(_notifySelectionChanged(onSelectionChanged));
          },
        );
      });
      if (!ran) throw DataModeRetired();
    }

    try {
      await _confirm(action);
      await _withActivity(action._mode, save, action: action);
    } catch (error, stack) {
      if (!committed && savingPair) {
        try {
          if (await _access.isPairedSelectionFenced()) {
            if (identical(_pending, action)) {
              _retrySelection = (
                intent: action.intent,
                generation: action._mode.generation,
                version: action._version,
              );
            }
            unawaited(_notifySelectionChanged(onSelectionChanged));
          }
        } catch (_) {
          // Failure to inspect the fence cannot change the save result.
        }
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      await _retire(action);
    }
  }

  /// Approval retires its action while retaining ownership of its feedback.
  Future<bool> isApprovalCurrent(GeminiAppsImportAction action) async {
    try {
      return action._request == _request &&
          await _browser.isCurrent(action._session) &&
          await action._mode.isCurrent() &&
          action._request == _request;
    } catch (_) {
      return false;
    }
  }

  Future<void> _notifySelectionChanged(
    Future<void> Function()? callback,
  ) async {
    try {
      await callback?.call();
    } catch (_) {
      // Presentation cannot change the outcome of a storage operation.
    }
  }

  Future<void> _withActivity(
    DataModeOperation mode,
    Future<void> Function(ForegroundActivityProof) effect, {
    GeminiAppsImportAction? action,
  }) async {
    final ticket = await _activity.begin();
    if (ticket == null) throw const ForegroundActivityRetired();
    if (action != null) action._activityTicket = ticket;
    final proof = ForegroundActivityProof(ticket, () async {
      if (action != null) await _confirm(action);
      return await mode.isCurrent() && await _activity.isCurrent(ticket);
    });
    try {
      await mode.run(() => effect(proof));
    } finally {
      await _endActivity(ticket);
      if (action != null) action._activityTicket = null;
    }
  }

  Future<void> cancel(GeminiAppsImportAction action) async {
    if (identical(action, _pending)) await cancelPending();
  }

  Future<void> cancelPending() async {
    ++_request;
    final action = _pending;
    if (action != null) await _retire(action);
  }

  Future<void> _retire(GeminiAppsImportAction action) async {
    if (!identical(action, _pending)) return;
    _pending = null;
    action._timer?.cancel();
    action._receipt = null;
    action._retired.complete();
    if (action._activityTicket case final ticket?) await _endActivity(ticket);
  }

  Future<void> _endActivity(String ticket) async {
    try {
      await _activity.end(ticket);
    } catch (_) {
      // Activity detachment also retires the native ticket.
    }
  }

  Future<int> _recover({
    required bool disconnect,
    required Future<void> Function()? onSelectionChanged,
  }) async {
    final cancellation = cancelPending();
    final request = _request;
    await cancellation;
    await _withActivity(await _beginLive(), (activity) async {
      final recovered = await _access.recoverPairedSelection(
        activity,
        disconnect: disconnect,
        onCommitted: () => _notifySelectionChanged(onSelectionChanged),
      );
      if (!recovered && disconnect) {
        _superseded();
      }
    });
    return request;
  }

  Future<GeminiAppsImportAction?> retry({
    Future<void> Function()? onSelectionChanged,
  }) async {
    // A repaired binding alone does not authorize an account replacement.
    final retry = _retrySelection;
    final request = await _recover(
      disconnect: false,
      onSelectionChanged: onSelectionChanged,
    );
    if (request != _request || retry == null || _retrySelection != retry) {
      return null;
    }
    final action = await _begin(retry.intent, retry: retry);
    if (_retrySelection == retry) _retrySelection = null;
    return action;
  }

  Future<void> disconnect({Future<void> Function()? onSelectionChanged}) async {
    _retrySelection = null;
    await _recover(disconnect: true, onSelectionChanged: onSelectionChanged);
  }
}
