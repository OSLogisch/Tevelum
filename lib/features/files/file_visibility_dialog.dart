import 'package:flutter/material.dart';

typedef VisibilityFile = ({String id, String name, DateTime? deletedAt});

Future<String?> showFileVisibilityDialog(
  BuildContext context, {
  required Future<List<VisibilityFile>> Function(String? after) load,
  bool trash = false,
}) => showDialog<String>(
  context: context,
  builder: (_) => _FileVisibilityDialog(load: load, trash: trash),
);

class _FileVisibilityDialog extends StatefulWidget {
  const _FileVisibilityDialog({required this.load, required this.trash});

  final Future<List<VisibilityFile>> Function(String?) load;
  final bool trash;

  @override
  State<_FileVisibilityDialog> createState() => _FileVisibilityDialogState();
}

class _FileVisibilityDialogState extends State<_FileVisibilityDialog> {
  final _files = <VisibilityFile>[];
  bool _busy = true;
  bool _failed = false;
  bool _hasMore = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final files = await widget.load(_files.lastOrNull?.id);
      if (!mounted) return;
      setState(() {
        _files.addAll(files);
        _hasMore = files.length == 50;
      });
    } on Object {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.trash ? 'Papierkorb' : 'Ausgeblendete Dateien'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_failed) const Text('Dateien konnten nicht geladen werden.'),
        if (!_busy && !_failed && _files.isEmpty)
          Text(
            widget.trash
                ? 'Der Papierkorb ist leer.'
                : 'Keine ausgeblendeten Dateien.',
          ),
        for (final file in _files)
          ListTile(
            dense: true,
            title: Text(file.name),
            subtitle: file.deletedAt == null
                ? null
                : Text(
                    MaterialLocalizations.of(
                      context,
                    ).formatMediumDate(file.deletedAt!.toLocal()),
                  ),
            trailing: IconButton(
              tooltip: widget.trash ? 'Wiederherstellen' : 'Einblenden',
              icon: Icon(
                widget.trash ? Icons.restore : Icons.visibility_outlined,
              ),
              onPressed: () => Navigator.pop(context, file.id),
            ),
          ),
        if (!_busy && (_hasMore || _failed))
          TextButton(
            onPressed: _load,
            child: Text(_failed ? 'Erneut laden' : 'Weitere Dateien laden'),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Schließen'),
      ),
    ],
  );
}
