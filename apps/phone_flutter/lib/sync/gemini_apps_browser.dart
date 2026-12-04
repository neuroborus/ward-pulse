import 'package:flutter/services.dart';

/// The Debug Activity owns browser launch and explicit clipboard access.
abstract interface class GeminiAppsBrowser {
  Future<String?> begin(void Function() onRetired);
  Future<bool> isCurrent(String session);
  Future<bool> openFirefox(String session);
  Future<String?> paste(String session);
}

final class MethodChannelGeminiAppsBrowser implements GeminiAppsBrowser {
  const MethodChannelGeminiAppsBrowser();

  static const _channel = MethodChannel('app.wardpulse/gemini_apps_import');

  @override
  Future<String?> begin(void Function() onRetired) async {
    String? session;
    String? retired;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'retired') return;
      retired = call.arguments as String?;
      if (session != null && retired == session) onRetired();
    });
    session = await _channel.invokeMethod<String>('begin');
    return session == retired ? null : session;
  }

  @override
  Future<bool> isCurrent(String session) async =>
      await _channel.invokeMethod<bool>('valid', session) == true;

  @override
  Future<bool> openFirefox(String session) async =>
      await _channel.invokeMethod<bool>('openFirefox', session) == true;

  @override
  Future<String?> paste(String session) =>
      _channel.invokeMethod<String>('paste', session);
}
