import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

/// Reference-counted native foreground protection shared by translation,
/// prefetch and synthesis. The service runs only while actual work is leased.
class BackgroundProcessing {
  BackgroundProcessing._(this._channel, this._supportsForegroundService) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'interrupted') {
        _protected = false;
        _leases.clear();
        _interruptions.add(null);
      }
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

  bool get isProtected => _protected;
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
        if (_protected) return;
        try {
          _protected = await _channel.invokeMethod<bool>('start')
              .timeout(const Duration(seconds: 8)) == true;
        } catch (_) {
          _protected = false;
          try { await _channel.invokeMethod<void>('stop'); } catch (_) {}
        }
      });
  }

  Future<void> release(Object lease) {
    if (!_supportsForegroundService()) return Future.value();
    return _serialize(() async {
        _leases.remove(lease);
        if (_leases.isNotEmpty || !_protected) return;
        _protected = false;
        try {
          await _channel.invokeMethod<void>('stop');
        } catch (_) {
          // Android will release the service when the process exits.
        }
      });
  }
}
