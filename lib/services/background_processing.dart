import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Owns the native processing session while one or more jobs hold a lease.
class BackgroundProcessing {
  BackgroundProcessing._(this._channel, this._supportsForegroundService) {
    _channel.setMethodCallHandler((call) async {
      final session = call.arguments;
      if (call.method != 'interrupted' || session is! int || session != _session) return;
      _interruptedSession = _session;
      // Return immediately so a native start acknowledgement can still arrive.
      unawaited(_serialize(() async {
        if (_session != session) return;
        _session = null;
        _protected = false;
        _leases.clear();
        _interruptions.add(null);
      }));
    });
  }

  static final instance = BackgroundProcessing._(
    const MethodChannel('chapterflow/background_processing'),
    () => Platform.isAndroid,
  );

  @visibleForTesting
  factory BackgroundProcessing.forTest(MethodChannel channel) =>
      BackgroundProcessing._(channel, () => true);

  final MethodChannel _channel;
  final bool Function() _supportsForegroundService;
  final Set<Object> _leases = {};
  final _interruptions = StreamController<void>.broadcast();
  Future<void> _operations = Future.value();
  bool _protected = false;
  int _lastId = DateTime.now().microsecondsSinceEpoch;
  int? _session;
  int? _interruptedSession;

  bool get isProtected => _protected && _interruptedSession != _session;
  Stream<void> get interruptions => _interruptions.stream;

  Future<void> _serialize(Future<void> Function() action) {
    final task = _operations.then((_) => action());
    _operations = task.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return task;
  }

  Future<void> acquire(Object lease) {
    if (!_supportsForegroundService()) return Future.value();
    return _serialize(() async {
      _leases.add(lease);
      if (isProtected) return;
      final session = ++_lastId;
      _session = session;
      _protected = false;
      try {
        final started = await _channel.invokeMethod<bool>('start', session)
            .timeout(const Duration(seconds: 8));
        _protected = started == true && _interruptedSession != session;
        if (started != true && _interruptedSession != session) _session = null;
      } catch (_) {
        await _stop(session);
        if (_interruptedSession != session) _session = null;
      }
    });
  }

  Future<void> _stop(int session) async {
    try {
      await _channel.invokeMethod<void>('stop', session)
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // A bounded platform acknowledgement must not block later Dart leases.
    }
  }

  Future<void> release(Object lease) {
    if (!_supportsForegroundService()) return Future.value();
    return _serialize(() async {
      _leases.remove(lease);
      final session = _session;
      if (_leases.isNotEmpty || session == null ||
          session == _interruptedSession) {
        return;
      }
      _session = null;
      _protected = false;
      await _stop(session);
    });
  }

  Future<void> openNotificationSettings() async {
    if (!_supportsForegroundService()) return;
    await _channel.invokeMethod<void>('notificationSettings')
        .timeout(const Duration(seconds: 3));
  }

  Future<void> requestNotificationPermission() async {
    if (!_supportsForegroundService()) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      const key = 'preparation_notifications_requested';
      if (prefs.getBool(key) == true) return;
      await prefs.setBool(key, true);
      await _channel.invokeMethod<void>('requestNotifications')
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // Preparation can run with notifications denied.
    }
  }
}
