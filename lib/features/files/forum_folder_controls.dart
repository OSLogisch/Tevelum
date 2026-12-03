import 'package:flutter/material.dart';

import '../../services/forum_folders.dart';

typedef ForumFolderEdit = ({String name, int icon, int color});

Widget forumFolderIcon(BuildContext context, ForumFolderStyle style) => Icon(
  const [
    Icons.folder_outlined,
    Icons.photo_library_outlined,
    Icons.description_outlined,
    Icons.star_outline,
  ][style.icon],
  color: [
    Theme.of(context).colorScheme.primary,
    Colors.amberAccent,
    Colors.lightBlueAccent,
    Colors.lightGreenAccent,
    Colors.pinkAccent,
  ][style.color],
);

Future<ForumFolderEdit?> showForumFolderEdit(
  BuildContext context, {
  required String title,
  String name = '',
  ForumFolderStyle style = (icon: 0, color: 0),
  bool appearance = true,
  bool rename = true,
}) => showDialog<ForumFolderEdit>(
  context: context,
  builder: (_) => _FolderEditor(title, name, style, appearance, rename),
);

class _FolderEditor extends StatefulWidget {
  const _FolderEditor(
    this.title,
    this.name,
    this.style,
    this.appearance,
    this.rename,
  );

  final String title;
  final String name;
  final ForumFolderStyle style;
  final bool appearance;
  final bool rename;

  @override
  State<_FolderEditor> createState() => _FolderEditorState();
}

class _FolderEditorState extends State<_FolderEditor> {
  late final _name = TextEditingController(text: widget.name);
  late var _icon = widget.style.icon;
  late var _color = widget.style.color;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: _name,
          autofocus: widget.rename,
          readOnly: !widget.rename,
          decoration: const InputDecoration(labelText: 'Ordnername'),
          onChanged: (_) => setState(() {}),
        ),
        if (widget.appearance) ...[
          DropdownButtonFormField<int>(
            initialValue: _icon,
            decoration: const InputDecoration(labelText: 'Symbol'),
            items: [
              for (final (index, name) in [
                'Ordner',
                'Bilder',
                'Dokumente',
                'Stern',
              ].indexed)
                DropdownMenuItem(value: index, child: Text(name)),
            ],
            onChanged: (value) => setState(() => _icon = value!),
          ),
          DropdownButtonFormField<int>(
            initialValue: _color,
            decoration: const InputDecoration(labelText: 'Farbe'),
            items: [
              for (final (index, name) in [
                'Akzent',
                'Gelb',
                'Blau',
                'Grün',
                'Pink',
              ].indexed)
                DropdownMenuItem(value: index, child: Text(name)),
            ],
            onChanged: (value) => setState(() => _color = value!),
          ),
        ],
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: ForumFolderRecord.validName(_name.text.trim())
            ? () => Navigator.pop(context, (
                name: _name.text.trim(),
                icon: _icon,
                color: _color,
              ))
            : null,
        child: const Text('Speichern'),
      ),
    ],
  );
}
