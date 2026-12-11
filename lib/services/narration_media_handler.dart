import 'package:audio_service/audio_service.dart';

import 'narration_controller.dart';

/// A single chapter-wide media session. System seeks use the same global
/// timeline as the reader instead of jumping within the current WAV file.
class NarrationMediaHandler extends BaseAudioHandler with SeekHandler {
  NarrationMediaHandler(this.controller) {
    controller.addListener(_publish);
    _publish();
  }

  final NarrationController controller;
  String? _lastItemId;
  Duration? _lastDuration;
  String? _lastTitle;

  void _publish() {
    final phase = controller.phase;
    if (!controller.hasSession || phase == NarrationPhase.stopping ||
        phase == NarrationPhase.failed) {
      _lastItemId = null;
      _lastDuration = null;
      _lastTitle = null;
      mediaItem.add(null);
      playbackState.add(PlaybackState(processingState: AudioProcessingState.idle));
      return;
    }

    final id = controller.chapterId;
    final duration = controller.duration;
    if (id != _lastItemId || duration != _lastDuration || controller.title != _lastTitle) {
      _lastItemId = id;
      _lastDuration = duration;
      _lastTitle = controller.title;
      mediaItem.add(MediaItem(
        id: id,
        title: controller.title,
        album: controller.book,
        artist: 'ChapterFlow',
        duration: duration > Duration.zero ? duration : null,
      ));
    }

    final preparing = phase == NarrationPhase.preparing;
    final waiting = controller.waitingForAudio;
    final ended = controller.allAudioReady && duration > Duration.zero &&
        controller.position >= duration && !controller.isPlaying;
    playbackState.add(PlaybackState(
      controls: [
        MediaControl.rewind,
        if (controller.isPlaying) MediaControl.pause else MediaControl.play,
        MediaControl.fastForward,
        MediaControl.stop,
      ],
      androidCompactActionIndices: const [0, 1, 2],
      systemActions: const {MediaAction.seek, MediaAction.seekForward, MediaAction.seekBackward},
      processingState: preparing || waiting
          ? AudioProcessingState.buffering
          : ended ? AudioProcessingState.completed : AudioProcessingState.ready,
      playing: controller.isPlaying,
      updatePosition: controller.position,
      bufferedPosition: duration,
      // Do not let Android extrapolate past available audio while buffering.
      speed: preparing || waiting ? 0.0 : controller.speed,
    ));
  }

  @override
  Future<void> play() => controller.playSession();

  @override
  Future<void> pause() => controller.pauseSession();

  @override
  Future<void> seek(Duration position) => controller.seek(position);

  @override
  Future<void> rewind() => controller.skip(-1);

  @override
  Future<void> fastForward() => controller.skip(1);

  @override
  Future<void> stop() => controller.stopSession();

  @override
  Future<void> onTaskRemoved() => stop();

  @override
  Future<void> onNotificationDeleted() => stop();
}
