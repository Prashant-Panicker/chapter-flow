import 'dart:async';

import 'package:flutter/material.dart';

import '../services/narration_controller.dart';
import 'narration_voice_picker.dart';

/// Optional player above the existing navigation, not inside the title bar.
class NarrationBar extends StatefulWidget {
  const NarrationBar({
    super.key,
    required this.chapterId,
    required this.title,
    required this.book,
    required this.text,
  });

  final String chapterId;
  final String title;
  final String book;
  final String text;

  @override
  State<NarrationBar> createState() => _NarrationBarState();
}

class _NarrationBarState extends State<NarrationBar> {
  final _owner = Object();
  final _player = NarrationController.instance;
  bool _expanded = true;
  double? _seeking;

  @override
  void didUpdateWidget(covariant NarrationBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chapterId != widget.chapterId || oldWidget.text != widget.text) {
      _seeking = null;
      unawaited(Future<void>.microtask(() => _player.close(_owner)));
    }
  }

  @override
  void dispose() {
    unawaited(Future<void>.microtask(() => _player.close(_owner)));
    super.dispose();
  }

  Future<void> _start() async {
    setState(() => _expanded = true);
    await _player.start(
      owner: _owner,
      chapterId: widget.chapterId,
      title: widget.title,
      book: widget.book,
      text: widget.text,
    );
  }

  Future<void> _chooseVoice() async {
    if (!mounted) return;
    await showNarrationVoicePicker(context);
  }

  String _clock(Duration value) {
    final seconds = value.inSeconds.clamp(0, 1 << 30);
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  String _speed(double value) => '${value.toString().replaceFirst(RegExp(r'\.0

  Widget _playPause() => IconButton.filled(
        tooltip: _player.isPlaying ? 'Pause narration' : 'Play narration',
        onPressed: _player.toggle,
        icon: Icon(_player.isPlaying ? Icons.pause : Icons.play_arrow),
      );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _player,
      builder: (context, _) {
        final phase = _player.owns(_owner) ? _player.phase : NarrationPhase.idle;
        final colors = Theme.of(context).colorScheme;
        if (phase == NarrationPhase.idle) {
          return Material(
            color: colors.surface,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                TextButton.icon(
                  onPressed: _player.phase == NarrationPhase.idle ? _start : null,
                  icon: const Icon(Icons.headphones_outlined, size: 20),
                  label: const Text('Listen'),
                ),
                IconButton(
                  tooltip: 'Offline voice settings',
                  onPressed: _player.phase == NarrationPhase.idle ? _chooseVoice : null,
                  icon: const Icon(Icons.tune, size: 20),
                ),
              ],
            ),
          );
        }
        final maximum = _player.duration.inMilliseconds.toDouble().clamp(1.0, double.infinity).toDouble();
        return Material(
          color: colors.surfaceContainerHigh,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(children: [
                  const Icon(Icons.headphones_outlined, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      phase == NarrationPhase.preparing
                          ? (_player.total == 0
                              ? 'Checking offline voice…'
                              : 'Preparing audio ${_player.completed}/${_player.total}')
                          : phase == NarrationPhase.stopping
                              ? 'Closing audiobook…'
                              : phase == NarrationPhase.failed
                                  ? 'Audio unavailable'
                                  : 'Audiobook · ${_clock(_player.position)} / ${_clock(_player.duration)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                    ),
                  ),
                  if (phase == NarrationPhase.ready && !_expanded) _playPause(),
                  if (phase == NarrationPhase.ready)
                    IconButton(
                      tooltip: _expanded ? 'Collapse audiobook player' : 'Expand audiobook player',
                      icon: Icon(_expanded ? Icons.expand_more : Icons.expand_less),
                      onPressed: () => setState(() => _expanded = !_expanded),
                    ),
                  IconButton(
                    tooltip: phase == NarrationPhase.preparing ? 'Cancel audio preparation' : 'Close audiobook',
                    onPressed: phase == NarrationPhase.stopping ? null : () => _player.close(_owner),
                    icon: const Icon(Icons.close, size: 20),
                  ),
                ]),
                if (phase == NarrationPhase.preparing)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: LinearProgressIndicator(
                      value: _player.total == 0 ? null : _player.completed / _player.total,
                    ),
                  ),
                if (phase == NarrationPhase.failed) ...[
                  Text(_player.error ?? 'Could not prepare narration.', style: TextStyle(color: colors.error)),
                  Wrap(spacing: 8, children: [
                    TextButton(onPressed: _chooseVoice, child: const Text('Choose voice')),
                    TextButton(onPressed: _start, child: const Text('Retry')),
                  ]),
                ],
                if (phase == NarrationPhase.ready && _expanded) ...[
                  Row(children: [
                    Text(_clock(Duration(milliseconds: (_seeking ?? _player.position.inMilliseconds).round())), style: const TextStyle(fontSize: 11)),
                    Expanded(
                      child: Slider(
                        value: (_seeking ?? _player.position.inMilliseconds.toDouble()).clamp(0.0, maximum).toDouble(),
                        max: maximum,
                        onChanged: _player.duration == Duration.zero ? null : (value) => setState(() => _seeking = value),
                        onChangeEnd: (value) async {
                          await _player.seek(Duration(milliseconds: value.round()));
                          if (mounted) setState(() => _seeking = null);
                        },
                      ),
                    ),
                    Text(_clock(_player.duration), style: const TextStyle(fontSize: 11)),
                  ]),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      TextButton.icon(
                        onPressed: () => _player.skip(-1),
                        icon: const Icon(Icons.replay),
                        label: Text('${_player.skipSeconds}s'),
                      ),
                      _playPause(),
                      TextButton.icon(
                        onPressed: () => _player.skip(1),
                        icon: const Icon(Icons.forward),
                        label: Text('${_player.skipSeconds}s'),
                      ),
                    ],
                  ),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 6,
                    children: [
                      PopupMenuButton<double>(
                        tooltip: 'Playback speed',
                        onSelected: _player.setSpeed,
                        itemBuilder: (_) => [
                          for (final rate in [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0])
                            PopupMenuItem(value: rate, child: Text(_speed(rate))),
                        ],
                        child: Padding(padding: const EdgeInsets.all(10), child: Text(_speed(_player.speed))),
                      ),
                      PopupMenuButton<int>(
                        tooltip: 'Rewind and forward interval',
                        onSelected: _player.setSkip,
                        itemBuilder: (_) => [
                          for (final seconds in [5, 10, 15])
                            PopupMenuItem(value: seconds, child: Text('$seconds seconds')),
                        ],
                        child: Padding(padding: const EdgeInsets.all(10), child: Text('Jump ${_player.skipSeconds}s')),
                      ),
                      PopupMenuButton<int>(
                        tooltip: 'Sleep timer',
                        onSelected: (minutes) => _player.setSleepTimer(minutes == 0 ? null : Duration(minutes: minutes)),
                        itemBuilder: (_) => [
                          const PopupMenuItem(value: 0, child: Text('Off')),
                          for (final minutes in [10, 15, 30, 45, 60])
                            PopupMenuItem(value: minutes, child: Text('$minutes min')),
                        ],
                        child: Padding(padding: const EdgeInsets.all(10), child: Text(_player.sleepUntil == null ? 'Sleep timer' : 'Timer on')),
                      ),
                    ],
                  ),
                  Text('${_player.voiceLabel} · Offline audio', style: Theme.of(context).textTheme.bodySmall, overflow: TextOverflow.ellipsis),
                  if (_player.error != null) Text(_player.error!, style: TextStyle(color: colors.error)),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
), '')}×';

  Widget _playPause() => IconButton.filled(
        tooltip: _player.isPlaying ? 'Pause narration' : 'Play narration',
        onPressed: _player.toggle,
        icon: Icon(_player.isPlaying ? Icons.pause : Icons.play_arrow),
      );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _player,
      builder: (context, _) {
        final phase = _player.owns(_owner) ? _player.phase : NarrationPhase.idle;
        final colors = Theme.of(context).colorScheme;
        if (phase == NarrationPhase.idle) {
          return Material(
            color: colors.surface,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                TextButton.icon(
                  onPressed: _player.phase == NarrationPhase.idle ? _start : null,
                  icon: const Icon(Icons.headphones_outlined, size: 20),
                  label: const Text('Listen'),
                ),
                IconButton(
                  tooltip: 'Offline voice settings',
                  onPressed: _player.phase == NarrationPhase.idle ? _chooseVoice : null,
                  icon: const Icon(Icons.tune, size: 20),
                ),
              ],
            ),
          );
        }
        final maximum = _player.duration.inMilliseconds.toDouble().clamp(1.0, double.infinity).toDouble();
        return Material(
          color: colors.surfaceContainerHigh,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(children: [
                  const Icon(Icons.headphones_outlined, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      phase == NarrationPhase.preparing
                          ? (_player.total == 0
                              ? 'Checking offline voice…'
                              : 'Preparing audio ${_player.completed}/${_player.total}')
                          : phase == NarrationPhase.stopping
                              ? 'Closing audiobook…'
                              : phase == NarrationPhase.failed
                                  ? 'Audio unavailable'
                                  : 'Audiobook · ${_clock(_player.position)} / ${_clock(_player.duration)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                    ),
                  ),
                  if (phase == NarrationPhase.ready && !_expanded) _playPause(),
                  if (phase == NarrationPhase.ready)
                    IconButton(
                      tooltip: _expanded ? 'Collapse audiobook player' : 'Expand audiobook player',
                      icon: Icon(_expanded ? Icons.expand_more : Icons.expand_less),
                      onPressed: () => setState(() => _expanded = !_expanded),
                    ),
                  IconButton(
                    tooltip: phase == NarrationPhase.preparing ? 'Cancel audio preparation' : 'Close audiobook',
                    onPressed: phase == NarrationPhase.stopping ? null : () => _player.close(_owner),
                    icon: const Icon(Icons.close, size: 20),
                  ),
                ]),
                if (phase == NarrationPhase.preparing)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: LinearProgressIndicator(
                      value: _player.total == 0 ? null : _player.completed / _player.total,
                    ),
                  ),
                if (phase == NarrationPhase.failed) ...[
                  Text(_player.error ?? 'Could not prepare narration.', style: TextStyle(color: colors.error)),
                  Wrap(spacing: 8, children: [
                    TextButton(onPressed: _chooseVoice, child: const Text('Choose voice')),
                    TextButton(onPressed: _start, child: const Text('Retry')),
                  ]),
                ],
                if (phase == NarrationPhase.ready && _expanded) ...[
                  Row(children: [
                    Text(_clock(Duration(milliseconds: (_seeking ?? _player.position.inMilliseconds).round())), style: const TextStyle(fontSize: 11)),
                    Expanded(
                      child: Slider(
                        value: (_seeking ?? _player.position.inMilliseconds.toDouble()).clamp(0.0, maximum).toDouble(),
                        max: maximum,
                        onChanged: _player.duration == Duration.zero ? null : (value) => setState(() => _seeking = value),
                        onChangeEnd: (value) async {
                          await _player.seek(Duration(milliseconds: value.round()));
                          if (mounted) setState(() => _seeking = null);
                        },
                      ),
                    ),
                    Text(_clock(_player.duration), style: const TextStyle(fontSize: 11)),
                  ]),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      TextButton.icon(
                        onPressed: () => _player.skip(-1),
                        icon: const Icon(Icons.replay),
                        label: Text('${_player.skipSeconds}s'),
                      ),
                      _playPause(),
                      TextButton.icon(
                        onPressed: () => _player.skip(1),
                        icon: const Icon(Icons.forward),
                        label: Text('${_player.skipSeconds}s'),
                      ),
                    ],
                  ),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 6,
                    children: [
                      PopupMenuButton<double>(
                        tooltip: 'Playback speed',
                        onSelected: _player.setSpeed,
                        itemBuilder: (_) => [
                          for (final rate in [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0])
                            PopupMenuItem(value: rate, child: Text(_speed(rate))),
                        ],
                        child: Padding(padding: const EdgeInsets.all(10), child: Text(_speed(_player.speed))),
                      ),
                      PopupMenuButton<int>(
                        tooltip: 'Rewind and forward interval',
                        onSelected: _player.setSkip,
                        itemBuilder: (_) => [
                          for (final seconds in [5, 10, 15])
                            PopupMenuItem(value: seconds, child: Text('$seconds seconds')),
                        ],
                        child: Padding(padding: const EdgeInsets.all(10), child: Text('Jump ${_player.skipSeconds}s')),
                      ),
                      PopupMenuButton<int>(
                        tooltip: 'Sleep timer',
                        onSelected: (minutes) => _player.setSleepTimer(minutes == 0 ? null : Duration(minutes: minutes)),
                        itemBuilder: (_) => [
                          const PopupMenuItem(value: 0, child: Text('Off')),
                          for (final minutes in [10, 15, 30, 45, 60])
                            PopupMenuItem(value: minutes, child: Text('$minutes min')),
                        ],
                        child: Padding(padding: const EdgeInsets.all(10), child: Text(_player.sleepUntil == null ? 'Sleep timer' : 'Timer on')),
                      ),
                    ],
                  ),
                  Text('${_player.voiceLabel} · Offline audio', style: Theme.of(context).textTheme.bodySmall, overflow: TextOverflow.ellipsis),
                  if (_player.error != null) Text(_player.error!, style: TextStyle(color: colors.error)),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
