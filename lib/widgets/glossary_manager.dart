import 'package:flutter/material.dart';

import '../models/glossary_entry.dart';
import '../services/storage_service.dart';

Future<bool> showGlossaryManager(BuildContext context, String seriesKey, {
  Future<void> Function()? beforeChange,
}) async {
  final changed = await showModalBottomSheet<bool>(
    context: context, isScrollControlled: true, useSafeArea: true,
    showDragHandle: true, isDismissible: false, enableDrag: false,
    builder: (_) => _GlossaryManager(seriesKey, beforeChange),
  );
  return changed ?? false;
}

class _GlossaryManager extends StatefulWidget {
  const _GlossaryManager(this.seriesKey, this.beforeChange);
  final String seriesKey;
  final Future<void> Function()? beforeChange;

  @override
  State<_GlossaryManager> createState() => _GlossaryManagerState();
}

class _GlossaryManagerState extends State<_GlossaryManager> {
  final _storage = StorageService.instance;
  String _query = '';
  bool _changed = false;
  bool _prepared = false;
  bool _busy = false;

  Future<void> _change(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      if (!_prepared) {
        await widget.beforeChange?.call();
        _prepared = true;
      }
      if (!mounted) return;
      await action();
      _changed = true;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not save glossary change.')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit([GlossaryEntry? entry]) async {
    final result = await showDialog<GlossaryEntry>(
      context: context, builder: (_) => _EditTerm(entry));
    if (result == null || !mounted) return;
    if (entry != null && entry.source == result.source &&
        entry.english == result.english && entry.type == result.type &&
        entry.style == result.style && entry.locked == result.locked) {
      return;
    }
    await _change(() => _storage.editGlossary(widget.seriesKey, result, previous: entry));
  }

  Future<void> _reset() async {
    final yes = await showDialog<bool>(context: context, builder: (context) =>
      AlertDialog(
        title: const Text('Reset glossary?'),
        content: const Text('Remove all mappings, including locked terms. Saved chapters remain.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Reset')),
        ],
      ));
    if (yes == true && mounted && _storage.glossaryFor(widget.seriesKey).isNotEmpty) {
      await _change(() => _storage.resetGlossary(widget.seriesKey));
    }
  }

  @override
  Widget build(BuildContext context) {
    final query = _query.toLowerCase();
    final entries = _storage.glossaryFor(widget.seriesKey).where((e) =>
        '${e.source} ${e.english} ${e.type}'.toLowerCase().contains(query)).toList()
      ..sort((a, b) => a.english.toLowerCase().compareTo(b.english.toLowerCase()));
    return PopScope(canPop: !_busy, child: SizedBox(
      height: MediaQuery.sizeOf(context).height * .74,
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 0, 16, MediaQuery.viewInsetsOf(context).bottom.clamp(0.0, 140.0).toDouble()),
        child: Column(children: [
          Row(children: [
            Expanded(child: Text('Glossary', style: Theme.of(context).textTheme.titleLarge)),
            IconButton(tooltip: 'Add term', onPressed: _busy ? null : () => _edit(), icon: const Icon(Icons.add)),
            TextButton(onPressed: _busy ? null : _reset, child: const Text('Reset')),
            IconButton(tooltip: 'Done', onPressed: _busy ? null : () => Navigator.pop(context, _changed), icon: const Icon(Icons.close)),
          ]),
          TextField(decoration: const InputDecoration(hintText: 'Search names or terms', prefixIcon: Icon(Icons.search)),
            onChanged: (value) => setState(() => _query = value)),
          if (_busy) const LinearProgressIndicator(),
          Expanded(child: entries.isEmpty ? const Center(child: Text('No matching terms')) :
            ListView.builder(itemCount: entries.length, itemBuilder: (context, i) {
              final e = entries[i];
              return ListTile(
                dense: true,
                title: Text(e.english),
                subtitle: Text('${e.source}${e.type.isEmpty ? '' : ' · ${e.type}'}'),
                leading: e.locked ? const Icon(Icons.lock_outline) : null,
                onTap: _busy ? null : () => _edit(e),
                trailing: IconButton(tooltip: 'Delete term', icon: const Icon(Icons.delete_outline),
                  onPressed: _busy ? null : () => _change(() => _storage.removeGlossaryEntry(widget.seriesKey, e))),
              );
            })),
        ]),
      ),
    ));
  }
}

class _EditTerm extends StatefulWidget {
  const _EditTerm(this.entry);
  final GlossaryEntry? entry;
  @override
  State<_EditTerm> createState() => _EditTermState();
}

class _EditTermState extends State<_EditTerm> {
  late final _source = TextEditingController(text: widget.entry?.source);
  late final _english = TextEditingController(text: widget.entry?.english);
  late final _type = TextEditingController(text: widget.entry?.type);
  late bool _name = widget.entry?.style == GlossaryStyle.transliteration;
  late bool _locked = widget.entry?.locked ?? true;
  String? _error;

  @override
  void dispose() {
    _source.dispose();
    _english.dispose();
    _type.dispose();
    super.dispose();
  }

  void _save() {
    final entry = GlossaryEntry.tryParse({
      'source': _source.text, 'english': _english.text,
      'style': _name ? 'transliteration' : 'english', 'type': _type.text,
    });
    if (entry == null) {
      setState(() => _error = 'Enter a valid original term and translation.');
      return;
    }
    Navigator.pop(context, GlossaryEntry(source: entry.source, english: entry.english,
      style: entry.style, type: entry.type, locked: _locked));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.entry == null ? 'Add term' : 'Edit term'),
    content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
      TextField(controller: _source, decoration: const InputDecoration(labelText: 'Original term')),
      TextField(controller: _english, decoration: const InputDecoration(labelText: 'English')),
      TextField(controller: _type, decoration: const InputDecoration(labelText: 'Type (optional)')),
      SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Personal name'),
        value: _name, onChanged: (v) => setState(() => _name = v)),
      SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Lock mapping'),
        value: _locked, onChanged: (v) => setState(() => _locked = v)),
      if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
    ])),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: _save, child: const Text('Save')),
    ],
  );
}
