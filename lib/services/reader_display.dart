import 'dart:io';

import 'package:flutter/services.dart';

Future<void> setReaderFullscreen(bool fullscreen) async {
  if (Platform.isAndroid) {
    try {
      final handled = await const MethodChannel('chapterflow/reader_display')
          .invokeMethod<bool>('immersive', fullscreen);
      if (handled == true) return;
    } on PlatformException {
      // Flutter can still present the reader chrome with safe insets.
    } on MissingPluginException {
      // The reader also runs in desktop widget tests and older hosts.
    }
  }
  await SystemChrome.setEnabledSystemUIMode(
    fullscreen ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
  );
}
