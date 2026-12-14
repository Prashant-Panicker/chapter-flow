import 'package:flutter/material.dart';

import '../models/chapter.dart';
import '../models/glossary_entry.dart';
import '../services/background_processing.dart';
import '../services/interface_labels.dart';
import '../services/narration_controller.dart';
import '../services/storage_service.dart';
import '../services/translation_service.dart';

enum GlossaryRepair { existing, rebuild, ignore }

/// Fresh translations are staged in memory. The saved chapter is replaced
/// only after the whole new translation succeeds; cancel/failure keep it.
Future<Chapter?> showRetranslateDialog(BuildContext context, Chapter chapter) async {
  final mode = await StorageService.instance.getTranslationMode();
  if (!context.mounted) return null;
  return showDialog<Chapter>(
    context: context, barrierDismissible: false,
    builder: (_) => _RetranslateDialog(chapter, mode),
  );
}

class _RetranslateDialog extends StatefulWidget {
  const _RetranslateDialog(this.chapter, this.mode);
  final Chapter chapter;
  final TranslationMode mode;
  @override
  State<_RetranslateDialog> createState() => _RetranslateDialogState();
}

class _RetranslateDialogState extends State<_RetranslateDialog> {
  final _storage = StorageService.instance;
  TranslationMode get _mode => widget.mode;
  GlossaryRepair _repair = GlossaryRepair.existing;
  TranslationService? _translator;
  bool _running = false;
  bool _cancelled = false;
  bool _saving = false;
  String? _error;
  String _status = 'Preparing…';
  int _completed = 0;
  int _total = 0;

  Future<void> _run() async {
    setState(() {
      _running = true;
      _cancelled = false;
      _error = null;
      _status = 'Preparing…';
      _completed = 0;
      _total = 0;
    });
    final background = BackgroundProcessing.instance;
    final lease = Object();
    final interruption = background.interruptions.listen((_) {
      if (!_saving) {
        _cancelled = true;
        _translator?.cancel();
      }
    });
    try {
      await NarrationController.instance.stopSession();
      await background.acquire(lease);
      final provider = await _storage.getAiProvider();
      final key = await _storage.getApiKeyFor(provider);
      if (key == null || key.isEmpty) throw MissingApiKeyException();
      if (_cancelled || !mounted) throw TranslationCancelledException();
      final translator = TranslationService(apiKey: key, mode: _mode, provider: provider);
      _translator = translator;
      final chapter = widget.chapter;
      final old = _storage.glossaryFor(chapter.seriesKey);
      // Interface exclusions are not translation mappings and still apply in ignore mode.
      var glossary = _repair == GlossaryRepair.ignore
          ? old.where(InterfaceLabels.isInterfaceLabel).toList() : old;
      var fresh = <GlossaryEntry>[];
      if (_repair == GlossaryRepair.rebuild) {
        setState(() => _status = 'Rebuilding glossary…');
        final locked = old.where((e) => e.locked).toList();
        fresh = await translator.extractGlossary(rawText: chapter.rawText, known: locked,
          shouldCancel: () => _cancelled || !mounted);
        if (fresh.isEmpty && old.any((e) => !e.locked && chapter.rawText.contains(e.source))) {
          throw StateError('No replacement glossary terms returned');
        }
        final sources = locked.map((e) => e.source).toSet();
        // Keep the same one-binding-per-style invariant as stored glossaries.
        final seen = <String>{};
        fresh = fresh.where((e) => !sources.contains(e.source) &&
            seen.add('${e.source}|${e.style.name}')).toList();
        glossary = [...locked, ...fresh, ...old.where(InterfaceLabels.isInterfaceLabel)];
      }
      if (_cancelled || !mounted) throw TranslationCancelledException();
      final result = await translator.translateChapter(rawText: chapter.rawText,
        glossary: () => glossary, shouldCancel: () => _cancelled || !mounted,
        onProgress: (current, total, _) {
          if (mounted) setState(() { _total = total; _status = 'Translating $current/$total…'; });
        },
        onChunkComplete: (completed, total, _) {
          if (mounted) setState(() { _completed = completed; _total = total; });
        });
      if (_cancelled || !mounted) throw TranslationCancelledException();
      if (result.trim().isEmpty) throw StateError('Empty translation');
      if (!_storage.isInitialized) throw StateError('Library storage unavailable');
      setState(() { _saving = true; _status = 'Saving…'; });
      final replacement = chapter.copyWith(translatedText: result, completedSourceChunks: 0,
        translationMode: _mode.name, checkpointVersion: Chapter.currentCheckpointVersion,
        lastReadAt: DateTime.now(), scrollPosition: 0);
      if (_repair == GlossaryRepair.rebuild) {
        await _storage.rebuildChapterGlossary(chapter.seriesKey, chapter.rawText, fresh);
      }
      await _storage.saveChapter(replacement);
      if (mounted) Navigator.pop(context, replacement);
    } on TranslationCancelledException {
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = 'Retranslation failed. Previous chapter kept.';
          _running = false;
          _saving = false;
        });
      }
    } finally {
      _translator?.dispose();
      _translator = null;
      await interruption.cancel();
      await background.release(lease);
    }
  }

  @override
  void dispose() {
    _cancelled = true;
    _translator?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_running,
    child: AlertDialog(
      title: const Text('Retranslate chapter'),
      content: _running
        ? Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_status), const SizedBox(height: 12),
            LinearProgressIndicator(value: _total == 0 ? null : _completed / _total),
          ])
        : SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('Style: ${_mode.label}'),
            for (final repair in GlossaryRepair.values)
              ListTile(
                dense: true, contentPadding: EdgeInsets.zero,
                leading: Icon(_repair == repair ? Icons.radio_button_checked : Icons.radio_button_unchecked),
                title: Text(switch (repair) {
                  GlossaryRepair.existing => 'Use existing glossary',
                  GlossaryRepair.rebuild => 'Rebuild chapter glossary',
                  GlossaryRepair.ignore => 'Ignore saved glossary',
                }),
                onTap: () => setState(() => _repair = repair),
              ),
            if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ])),
      actions: [
        TextButton(onPressed: _saving ? null : () {
          if (_running) {
            _cancelled = true;
            _translator?.cancel();
          } else {
            Navigator.pop(context);
          }
        }, child: const Text('Cancel')),
        if (!_running) FilledButton(onPressed: _run, child: const Text('Retranslate')),
      ],
    ),
  );
}
