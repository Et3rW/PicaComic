import 'package:flutter/material.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translation_store.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';
import 'package:pica_comic/tools/translations.dart';

/// Character/term name glossary for one comic and target language.
class TranslationNamesPage extends StatefulWidget {
  const TranslationNamesPage({
    super.key,
    required this.comicKey,
    required this.title,
    this.store,
    this.target,
  });

  final String comicKey;
  final String title;

  /// Defaults to [PageTranslationService.instance.store].
  final TranslationStore? store;

  /// Defaults to [TranslationSettings.instance.target].
  final TargetLanguage? target;

  @override
  State<TranslationNamesPage> createState() => _TranslationNamesPageState();
}

class _TranslationNamesPageState extends State<TranslationNamesPage> {
  TranslationStore get _store =>
      widget.store ?? PageTranslationService.instance.store;

  TargetLanguage get _target =>
      widget.target ?? TranslationSettings.instance.target;

  List<NameEntry> get _entries => _store.namesOf(widget.comicKey, _target.code);

  Future<void> _openEditor([NameEntry? entry]) async {
    await showDialog<void>(
      context: context,
      builder: (context) => _NameEditDialog(
        entry: entry,
        onSave: (source, translation) => _store.setName(
          widget.comicKey,
          _target.code,
          source,
          translation,
          oldSource: entry?.source,
        ),
        onDelete: entry == null
            ? null
            : () => _store.removeName(
                  widget.comicKey,
                  _target.code,
                  entry.source,
                ),
      ),
    );
    if (mounted) setState(() {});
  }

  void _delete(NameEntry entry) {
    _store.removeName(widget.comicKey, _target.code, entry.source);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    var entries = _entries;
    return Scaffold(
      appBar: Appbar(
        title: Text('人名对照表'.tl),
        actions: [
          Tooltip(
            message: '添加'.tl,
            child: IconButton(
              icon: const Icon(Icons.add),
              onPressed: () => _openEditor(),
            ),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              '改过之后, 重新翻译才会用上'.tl,
              style: TextStyle(color: context.colorScheme.outline),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: entries.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        '翻译时会自动收集人名, 同一个名字之后都用同一个译名'.tl,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: context.colorScheme.outline),
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: entries.length,
                    itemBuilder: (context, index) {
                      var entry = entries[index];
                      return ListTile(
                        title: Text('${entry.source} → ${entry.translation}'),
                        subtitle: entry.edited
                            ? Text(
                                '已修改'.tl,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: context.colorScheme.primary,
                                ),
                              )
                            : null,
                        trailing: Tooltip(
                          message: '删除'.tl,
                          child: IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => _delete(entry),
                          ),
                        ),
                        onTap: () => _openEditor(entry),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _NameEditDialog extends StatefulWidget {
  const _NameEditDialog({
    required this.entry,
    required this.onSave,
    this.onDelete,
  });

  final NameEntry? entry;
  final void Function(String source, String translation) onSave;
  final VoidCallback? onDelete;

  @override
  State<_NameEditDialog> createState() => _NameEditDialogState();
}

class _NameEditDialogState extends State<_NameEditDialog> {
  late final _source = TextEditingController(text: widget.entry?.source ?? '');
  late final _translation =
      TextEditingController(text: widget.entry?.translation ?? '');

  @override
  void dispose() {
    _source.dispose();
    _translation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.entry == null ? '添加人名'.tl : '编辑人名'.tl),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _source,
            autofocus: widget.entry == null,
            decoration: InputDecoration(
              labelText: '原文'.tl,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _translation,
            decoration: InputDecoration(
              labelText: '译名'.tl,
              border: const OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        if (widget.onDelete != null)
          TextButton(
            onPressed: () {
              widget.onDelete!();
              Navigator.of(context).pop();
            },
            child: Text('删除'.tl),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消'.tl),
        ),
        FilledButton(
          onPressed: () {
            var source = _source.text.trim();
            var translation = _translation.text.trim();
            if (source.isEmpty || translation.isEmpty) return;
            widget.onSave(source, translation);
            Navigator.of(context).pop();
          },
          child: Text('保存'.tl),
        ),
      ],
    );
  }
}
