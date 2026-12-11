import 'dart:async';

import 'package:flutter/material.dart';

import '../services/offline_speech.dart';

Future<void> showNarrationVoicePicker(BuildContext context) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const _VoicePicker(),
    );

class _VoicePicker extends StatefulWidget {
  const _VoicePicker();
  @override
  State<_VoicePicker> createState() => _VoicePickerState();
}

class _VoicePickerState extends State<_VoicePicker> {
  OfflineVoiceList? _list;
  String? _selected;
  String? _error;
  String? _previewing;
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await OfflineSpeech.voices();
      final selected = await OfflineSpeech.selectedKey();
      if (!mounted) return;
      setState(() {
        _list = list;
        _selected = selected;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _list = null;
        _loading = false;
        _error = 'No working Android speech engine found. Check Android speech settings.';
      });
    }
  }

  Future<void> _choose(OfflineVoice voice) async {
    final list = _list;
    if (list == null || _saving) return;
    setState(() => _saving = true);
    try {
      await OfflineSpeech.select(list, voice);
      if (mounted) setState(() => _selected = list.keyFor(voice));
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not save voice selection.');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _preview(OfflineVoice voice) async {
    if (_previewing != null) return;
    setState(() {
      _previewing = voice.id;
      _error = null;
    });
    try {
      await OfflineSpeech.preview(voice);
    } catch (_) {
      await OfflineSpeech.cancel();
      if (mounted) setState(() => _error = 'Preview failed. Verify that the voice is downloaded.');
    } finally {
      if (mounted) setState(() => _previewing = null);
    }
  }

  Future<void> _settings() async {
    try {
      if (await OfflineSpeech.openSettings()) return;
    } catch (_) {}
    if (!mounted) return;
    setState(() => _error = 'Search Android Settings for Text-to-speech output and install English voice data.');
  }

  @override
  void dispose() {
    if (_previewing != null) unawaited(OfflineSpeech.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final list = _list;
    final current = list?.choose(_selected);
    final theme = Theme.of(context);
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.70,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.record_voice_over_outlined),
              const SizedBox(width: 12),
              Expanded(child: Text('Offline voices', style: theme.textTheme.titleLarge)),
              IconButton(
                tooltip: 'Refresh installed voices',
                onPressed: _loading || _previewing != null ? null : _load,
                icon: const Icon(Icons.refresh),
              ),
            ]),
            const Text('Only installed English voices are shown. No narration API charges.'),
            if (list != null)
              Text('Engine: ${list.engine}', style: theme.textTheme.bodySmall),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
              ),
            if (!_loading && list != null && list.voices.isNotEmpty && current == null)
              const Text('Your saved voice is unavailable. Please choose another voice.'),
            const SizedBox(height: 8),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : list == null || list.voices.isEmpty
                      ? const Center(child: Text(
                          'No offline English voices detected. Download one in Android speech settings, then refresh.',
                          textAlign: TextAlign.center,
                        ))
                      : ListView.separated(
                          itemCount: list.voices.length,
                          separatorBuilder: (context, index) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final voice = list.voices[index];
                            final selected = current?.id == voice.id;
                            return ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(selected ? Icons.check_circle : Icons.radio_button_unchecked),
                              title: Text(voice.label),
                              subtitle: Text(voice.id, maxLines: 1, overflow: TextOverflow.ellipsis),
                              selected: selected,
                              onTap: _saving || _previewing != null ? null : () => _choose(voice),
                              trailing: IconButton(
                                tooltip: 'Preview ${voice.label}',
                                onPressed: _previewing != null || _saving ? null : () => _preview(voice),
                                icon: _previewing == voice.id
                                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                                    : const Icon(Icons.play_circle_outline),
                              ),
                            );
                          },
                        ),
            ),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _previewing != null ? null : _settings,
                icon: const Icon(Icons.settings_outlined),
                label: const Text('Android speech settings'),
              ),
            ),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Done'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
