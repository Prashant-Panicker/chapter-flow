import 'package:flutter/material.dart';

import '../models/chapter.dart';
import '../services/background_processing.dart';
import '../services/interface_labels.dart';
import '../services/narration_controller.dart';
import '../services/storage_service.dart';
import '../services/translation_service.dart';

enum GlossaryRepair { existing, rebuild, ignore }

/// Fresh translations are staged in memory. The saved chapter is replaced
/// only after the whole new translation succeeds; cancel/failure keep it.
Future<Chapter?> showRetranslateDialog(
    BuildContext context, Chapter chapter) async {
  final mode = await StorageService.instance.getTranslationMode();
  if (!context.mounted) return null;
  return showDialog<Chapter>(
    context: context,
    barrierDismissible: false,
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
    ChapterWrite? write;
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
      final translator =
          TranslationService(apiKey: key, mode: _mode, provider: provider);
      _translator = translator;
      final chapter = widget.chapter;
      final currentWrite =
          _storage.beginTranslation(chapter.id, chapter.seriesKey);
      write = currentWrite;
      bool cancelled() =>
          _cancelled ||
          !mounted ||
          !_storage.translationIsCurrent(currentWrite);
      final old = _storage.glossaryFor(chapter.seriesKey);
      // Website interface exclusions still apply when ignoring story terms.
      var glossary = _repair == GlossaryRepair.ignore
          ? old.where(InterfaceLabels.isInterfaceLabel).toList()
          : old;
      GlossaryRebuild? rebuild;
      if (_repair == GlossaryRepair.rebuild) {
        setState(() => _status = 'Rebuilding glossary…');
        final locked = old.where((e) => e.locked).toList();
        final fresh = await translator.extractGlossary(
            rawText: chapter.rawText, known: locked, shouldCancel: cancelled);
        if (fresh.isEmpty &&
            old.any((e) => !e.locked &&
                !InterfaceLabels.isInterfaceLabel(e) &&
                chapter.rawText.contains(e.source))) {
          throw StateError('No replacement glossary terms returned');
        }
        rebuild = _storage.prepareRebuild(currentWrite, chapter.rawText, fresh);
        glossary = rebuild.entries;
      }
      if (cancelled()) throw TranslationCancelledException();
      final result = await translator.translateChapter(
          rawText: chapter.rawText,
          glossary: () => glossary,
          shouldCancel: cancelled,
          onProgress: (current, total, _) {
            if (mounted) {
              setState(() {
                _total = total;
                _status = 'Translating $current/$total…';
              });
            }
          },
          onChunkComplete: (completed, total, _) {
            if (mounted) {
              setState(() {
                _completed = completed;
                _total = total;
              });
            }
          });
      if (cancelled()) throw TranslationCancelledException();
      if (result.trim().isEmpty) throw StateError('Empty translation');
      if (!_storage.isInitialized) {
        throw StateError('Library storage unavailable');
      }
      setState(() {
        _saving = true;
        _status = 'Saving…';
      });
      final replacement = chapter.copyWith(
          translatedText: result,
          completedSourceChunks: 0,
          translationMode: _mode.name,
          checkpointVersion: Chapter.currentCheckpointVersion,
          lastReadAt: DateTime.now(),
          scrollPosition: 0);
      final published = await _storage.publishTranslation(
        currentWrite,
        replacement,
        cancelled: cancelled,
        rebuild: rebuild,
        preserveProgress: false,
      );
      if (published == null) throw StateError('Library storage unavailable');
      if (mounted) Navigator.pop(context, published);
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
      if (write != null) _storage.endTranslation(write);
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
