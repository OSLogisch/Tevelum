import 'package:flutter/material.dart';

import '../../services/forum_folders.dart';

Future<ForumTransferTarget?> showForumTransferDestination(
  BuildContext context,
  ForumFolders folders, {
  required int sourceTopic,
  required ForumTransferKind kind,
  String? sourceFolder,
  required bool copy,
}) async {
  StorageTopicChoice? topic;
  final path = <ForumFolderRecord>[];
  final target = await showDialog<ForumTransferTarget>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (_, update) => SimpleDialog(
        title: Text(
          topic == null
              ? 'Zielordner auswählen'
              : [topic!.name, ...path.map((item) => item.name!)].join(' / '),
        ),
        children: [
          if (topic == null)
            for (final item in [
              if (folders.root case final root?) root,
              ...folders.mainFolders,
            ])
              if (!item.isClosed &&
                  !item.isHidden &&
                  (kind != ForumTransferKind.topic ||
                      item.ref.topicId != sourceTopic))
                SimpleDialogOption(
                  onPressed: () => update(
                    () => topic = (
                      id: item.ref.topicId,
                      name: item.isGeneral ? 'Tresor' : item.name,
                    ),
                  ),
                  child: Text(item.isGeneral ? 'Tresor' : item.name),
                ),
          if (topic != null) ...[
            SimpleDialogOption(
              onPressed: () => update(() {
                if (path.isEmpty) {
                  topic = null;
                } else {
                  path.removeLast();
                }
              }),
              child: const Text('Eine Ebene nach oben'),
            ),
            for (final child in folders.children(
              topic!.id,
              path.lastOrNull?.id,
            ))
              if (topic!.id != sourceTopic || child.id != sourceFolder)
                SimpleDialogOption(
                  onPressed: () => update(() => path.add(child)),
                  child: Text(child.name!),
                ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialog, (
                topic: topic!.id,
                parent: path.lastOrNull?.id,
              )),
              child: Text(copy ? 'Hierher kopieren' : 'Hierher verschieben'),
            ),
          ],
        ],
      ),
    ),
  );
  if (target == null || copy || target.topic == sourceTopic) return target;
  if (!context.mounted) return null;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('In ein anderes Thema verschieben?'),
      content: const Text(
        'Die ursprünglichen Telegram-Nachrichten werden erst nach Bestätigung der Übertragung entfernt.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog, false),
          child: const Text('Abbrechen'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialog, true),
          child: const Text('Verschieben'),
        ),
      ],
    ),
  );
  return confirmed == true ? target : null;
}

typedef StorageTopicChoice = ({int id, String name});
