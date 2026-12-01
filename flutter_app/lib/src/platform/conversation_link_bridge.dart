import 'dart:async';

import 'package:flutter/services.dart';

/// The Activity retains a pending link until Dart subscribes. A retained
/// Flutter engine can also receive new Activity intents after startup.
class ConversationLinkBridge {
  ConversationLinkBridge([
    this._channel = const MethodChannel(
      'top.asdb.agent/conversation_link',
    ),
  ]);

  final MethodChannel _channel;
  void Function(String)? _listener;

  void start(void Function(String) listener) {
    _listener = listener;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'available') await _takePending(listener);
    });
    unawaited(_takePending(listener));
  }

  Future<void> _takePending(void Function(String) listener) async {
    try {
      final link = await _channel.invokeMethod<String>('takePending');
      if (link != null && identical(_listener, listener)) listener(link);
    } on MissingPluginException {
      // Non-Android platforms and headless Flutter tests have no Intent bridge.
    } on PlatformException {
      // Activity can detach while the engine remains in the foreground service.
    }
  }

  void stop() {
    _listener = null;
    _channel.setMethodCallHandler(null);
  }
}
