import 'package:flutter/services.dart';

/// An Activity-owned operation, checked again by native storage at commit.
final class ForegroundActivityProof {
  const ForegroundActivityProof(this.ticket, this.isCurrent);

  final String ticket;
  final Future<bool> Function() isCurrent;

  Future<void> confirm() async {
    if (!await isCurrent()) throw const ForegroundActivityRetired();
  }
}

final class ForegroundActivityRetired implements Exception {
  const ForegroundActivityRetired();
}

abstract interface class ForegroundActivity {
  Future<String?> begin();
  Future<bool> isCurrent(String ticket);
  Future<void> end(String ticket);
}

final class MethodChannelForegroundActivity implements ForegroundActivity {
  const MethodChannelForegroundActivity();

  static const _channel = MethodChannel('app.wardpulse/foreground_activity');

  @override
  Future<String?> begin() => _channel.invokeMethod<String>('begin');

  @override
  Future<bool> isCurrent(String ticket) async {
    try {
      return await _channel.invokeMethod<bool>('valid', ticket) == true;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> end(String ticket) => _channel.invokeMethod<void>('end', ticket);
}
