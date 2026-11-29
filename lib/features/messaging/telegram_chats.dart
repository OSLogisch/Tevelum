import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../adapters/platform/document_sources.dart';
import '../../adapters/telegram/tdlib_client.dart';
import '../../adapters/telegram/tdlib_text_chats.dart';
import '../../adapters/telegram/telegram_auth_controller.dart';
import '../../adapters/telegram/telegram_document_outbox.dart';
import '../../services/telegram_restore_export_stage.dart';
import '../../services/telegram_workspace.dart';

Future<void> showTelegramChats(
  BuildContext context,
  TelegramWorkspace workspace,
) async {
  final service = workspace.textChats;
  if (service == null) return;
  final authorization = workspace.auth.readyAuthorization;
  await Navigator.of(context).push<void>(
    CupertinoPageRoute<void>(
      builder: (context) => _ChatList(workspace, service, authorization),
    ),
  );
}

class _ChatList extends StatefulWidget {
  const _ChatList(this.workspace, this.service, this.authorization);

  final TelegramWorkspace workspace;
  final TdlibTextChats service;
  final Object? authorization;

  @override
  State<_ChatList> createState() => _ChatListState();
}

class _ChatListState extends State<_ChatList> {
  late Future<List<TelegramTextChat>> _chats = widget.service.list();

  Future<void> _refresh() async {
    setState(() => _chats = widget.service.list());
    try {
      await _chats;
    } on Object {
      // The list shows the error and lets the user retry.
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Telegram-Chats')),
    body: StreamBuilder<TelegramAuthState>(
      stream: widget.workspace.auth.states,
      builder: (context, _) {
        if (!identical(
          widget.workspace.auth.readyAuthorization,
          widget.authorization,
        )) {
          return const Center(
            child: Text('Deine Telegram-Sitzung ist beendet.'),
          );
        }
        return FutureBuilder<List<TelegramTextChat>>(
          future: _chats,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const Center(child: CupertinoActivityIndicator());
            }
            if (snapshot.hasError) {
              return Center(
                child: OutlinedButton(
                  onPressed: _refresh,
                  child: const Text('Chats erneut laden'),
                ),
              );
            }
            final chats = snapshot.data ?? [];
            return RefreshIndicator.adaptive(
              onRefresh: _refresh,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                    child: Text(
                      chats.isEmpty
                          ? 'Keine unterstützten Chats verfügbar.'
                          : 'Einzel- und Gruppenchats',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ),
                  for (final chat in chats)
                    ListTile(
                      leading: Icon(
                        chat.forum
                            ? CupertinoIcons.chat_bubble_2
                            : CupertinoIcons.chat_bubble,
                      ),
                      title: Text(chat.title),
                      subtitle: chat.unread > 0
                          ? Text('${chat.unread} ungelesen')
                          : null,
                      trailing: const Icon(CupertinoIcons.chevron_forward),
                      onTap: () async {
                        await Navigator.of(context).push<void>(
                          CupertinoPageRoute<void>(
                            builder: (context) => chat.forum
                                ? _ForumTopics(
                                    widget.workspace,
                                    widget.service,
                                    widget.authorization,
                                    chat,
                                  )
                                : _Conversation(
                                    widget.workspace,
                                    widget.service,
                                    widget.authorization,
                                    chat,
                                  ),
                          ),
                        );
                        if (mounted) await _refresh();
                      },
                    ),
                ],
              ),
            );
          },
        );
      },
    ),
  );
}

class _ForumTopics extends StatefulWidget {
  const _ForumTopics(
    this.workspace,
    this.service,
    this.authorization,
    this.chat,
  );

  final TelegramWorkspace workspace;
  final TdlibTextChats service;
  final Object? authorization;
  final TelegramTextChat chat;

  @override
  State<_ForumTopics> createState() => _ForumTopicsState();
}

class _ForumTopicsState extends State<_ForumTopics> {
  late Future<List<TelegramChatTopic>> _topics = _load();

  Future<List<TelegramChatTopic>> _load() =>
      widget.service.forumTopics(widget.chat.id);

  void _refresh() => setState(() => _topics = _load());

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.chat.title)),
    body: StreamBuilder<TelegramAuthState>(
      stream: widget.workspace.auth.states,
      builder: (context, _) {
        if (!identical(
          widget.workspace.auth.readyAuthorization,
          widget.authorization,
        )) {
          return const Center(
            child: Text('Deine Telegram-Sitzung ist beendet.'),
          );
        }
        return FutureBuilder<List<TelegramChatTopic>>(
          future: _topics,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const Center(child: CupertinoActivityIndicator());
            }
            if (snapshot.hasError) {
              return Center(
                child: OutlinedButton(
                  onPressed: _refresh,
                  child: const Text('Themen erneut laden'),
                ),
              );
            }
            final topics = snapshot.data ?? [];
            if (topics.isEmpty) {
              return const Center(child: Text('Keine Themen verfügbar.'));
            }
            return ListView(
              children: [
                for (final topic in topics)
                  ListTile(
                    leading: Icon(
                      topic.closed
                          ? CupertinoIcons.lock
                          : CupertinoIcons.number,
                    ),
                    title: Text(topic.title),
                    subtitle: topic.unread == 0
                        ? null
                        : Text('${topic.unread} ungelesen'),
                    trailing: const Icon(CupertinoIcons.chevron_forward),
                    onTap: () async {
                      await Navigator.of(context).push<void>(
                        CupertinoPageRoute<void>(
                          builder: (context) => _Conversation(
                            widget.workspace,
                            widget.service.forTopic(topic),
                            widget.authorization,
                            widget.chat,
                            topic: topic,
                          ),
                        ),
                      );
                      if (mounted) _refresh();
                    },
                  ),
              ],
            );
          },
        );
      },
    ),
  );
}

class _Conversation extends StatefulWidget {
  const _Conversation(
    this.workspace,
    this.service,
    this.authorization,
    this.chat, {
    this.topic,
  });

  final TelegramWorkspace workspace;
  final TdlibTextChats service;
  final Object? authorization;
  final TelegramTextChat chat;
  final TelegramChatTopic? topic;

  @override
  State<_Conversation> createState() => _ConversationState();
}

enum _MessageAction { reply, edit, delete }

class _ConversationState extends State<_Conversation>
    with WidgetsBindingObserver {
  final _draft = TextEditingController();
  final _composerFocus = FocusNode();
  int? _replyTo;
  final _messageList = <TelegramChatMessage>[];
  final _historyViewport = GlobalKey();
  final _readRows = <int, GlobalKey>{};
  final _acknowledged = <int>{};
  ModalRoute<dynamic>? _route;
  bool _readScanScheduled = false;
  bool _readInProgress = false;
  bool _readScanPending = false;
  final _historyUpdates = <TdlibJson>[];
  late final StreamSubscription<TdlibJson> _updates;
  late final StreamSubscription<TelegramAuthState> _sessionUpdates;
  ui.Image? _photo;
  TelegramRestoreExportStage? _documentStage;
  int? _mediaMessageId;
  bool _mediaLoading = false;
  int _mediaRequest = 0;
  Timer? _typingExpiry;
  DateTime? _lastTyping;
  bool _opened = false;
  bool _loading = true;
  bool _viewing = false;
  bool _sending = false;
  bool _historyFailed = false;
  bool _olderHistoryFailed = false;
  bool _loadingOlder = false;
  int? _olderCursor;
  String? _error;
  String? _attachmentStatus;

  int get _chatId => widget.chat.id;
  bool get _readOnly => widget.topic?.closed == true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _updates = widget.service.updates.listen(_update);
    _sessionUpdates = widget.workspace.auth.states.listen((_) {
      if (mounted &&
          !identical(
            widget.workspace.auth.readyAuthorization,
            widget.authorization,
          )) {
        setState(_clearMedia);
      }
    });
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      await widget.service.open(_chatId);
      if (!mounted) {
        await widget.service.close(_chatId);
        return;
      }
      setState(() => _opened = true);
      await _load();
    } on Object {
      if (mounted) {
        setState(() {
          _loading = false;
          _historyFailed = true;
        });
      }
    }
  }

  Future<void> _load({bool older = false}) async {
    if (older && (_loading || _olderCursor == null)) return;
    final before = older ? _olderCursor : null;
    setState(() {
      _loading = true;
      _loadingOlder = older;
      _historyFailed = false;
      _olderHistoryFailed = false;
    });
    try {
      final page = await widget.service.history(_chatId, before: before);
      if (mounted) {
        setState(() {
          _olderCursor = page.next;
          final combined = {
            for (final message in page.messages) message.id: message,
            for (final message in _messageList) message.id: message,
          };
          _messageList
            ..clear()
            ..addAll(
              combined.values.toList()..sort((a, b) => b.id.compareTo(a.id)),
            );
        });
      }
    } on Object {
      if (mounted) {
        setState(() {
          _historyFailed = !older;
          _olderHistoryFailed = older;
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadingOlder = false;
        });
        for (final update in _historyUpdates) {
          _update(update);
        }
        _historyUpdates.clear();
      }
    }
  }

  void _update(TdlibJson update) {
    if (!mounted || !_opened) return;
    final rawMessage = update['message'];
    final chatId = rawMessage is TdlibJson
        ? rawMessage['chat_id']
        : update['chat_id'];
    if (chatId != _chatId) return;
    final ids = update['message_ids'];
    if (_mediaMessageId case final id?) {
      switch (update['@type']) {
        case 'updateDeleteMessages' when ids is List && ids.contains(id):
        case 'updateMessageContent' when update['message_id'] == id:
        case 'updateChatHasProtectedContent'
            when update['has_protected_content'] == true:
          setState(_clearMedia);
      }
    }
    if (_loading && update['@type'] != 'updateChatAction') {
      _historyUpdates.add(update);
      return;
    }
    switch (update['@type']) {
      case 'updateNewMessage':
      case 'updateMessageSendSucceeded':
        final message = widget.service.decodeMessage(rawMessage);
        if (message == null) return;
        setState(() {
          _messageList.removeWhere(
            (item) =>
                item.id == message.id || item.id == update['old_message_id'],
          );
          _messageList.insert(0, message);
        });
      case 'updateMessageSendFailed':
        setState(() {
          _messageList.removeWhere(
            (item) => item.id == update['old_message_id'],
          );
          _error = 'Telegram konnte die Nachricht nicht zustellen.';
        });
      case 'updateDeleteMessages':
        if (ids is List && update['from_cache'] != true) {
          setState(() {
            _messageList.removeWhere((item) => ids.contains(item.id));
            if (ids.contains(_replyTo)) _replyTo = null;
          });
        }
      case 'updateMessageContent':
        final index = _messageList.indexWhere(
          (item) => item.id == update['message_id'],
        );
        if (index < 0) return;
        final previous = _messageList[index];
        final edited = widget.service.decodeMessage({
          'id': previous.id,
          'is_outgoing': previous.outgoing,
          'chat_id': _chatId,
          if (widget.topic case final topic?)
            'topic_id': {
              '@type': 'messageTopicForum',
              'forum_topic_id': topic.id,
            },
          if (previous.replyTo case final reply?)
            'reply_to': {
              '@type': 'messageReplyToMessage',
              'chat_id': _chatId,
              'message_id': reply,
            },
          'content': update['new_content'],
        });
        setState(() {
          if (edited == null) {
            _messageList.removeAt(index);
          } else {
            _messageList[index] = edited;
          }
        });
      case 'updateChatAction':
        final action = update['action'];
        _typingExpiry?.cancel();
        setState(() {
          _viewing =
              action is TdlibJson && action['@type'] == 'chatActionTyping';
        });
        if (_viewing) {
          _typingExpiry = Timer(const Duration(seconds: 6), () {
            if (mounted) setState(() => _viewing = false);
          });
        }
    }
  }

  Future<void> _signalTyping(bool active) async {
    try {
      await widget.service.typing(_chatId, active);
    } on Object {
      // A transient typing signal does not affect the draft.
    }
  }

  void _changed(String text) {
    setState(() {});
    final previous = _lastTyping;
    if (text.trim().isEmpty) {
      _lastTyping = null;
      if (previous != null) unawaited(_signalTyping(false));
      return;
    }
    final now = DateTime.now();
    if (previous == null || now.difference(previous).inSeconds >= 4) {
      _lastTyping = now;
      unawaited(_signalTyping(true));
    }
  }

  Future<void> _send() async {
    final text = _draft.text.trim();
    if (_sending || text.isEmpty) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.service.send(_chatId, text, replyTo: _replyTo);
      if (mounted) {
        _draft.clear();
        _replyTo = null;
      }
    } on Object {
      if (mounted) {
        setState(() {
          _error =
              'Telegram hat den Versand nicht bestätigt. '
              'Prüfe den Chat vor dem erneuten Senden.';
        });
      }
    } finally {
      _lastTyping = null;
      unawaited(_signalTyping(false));
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _pickAttachment() async {
    if (_sending || _readOnly) return;
    final kind = await showCupertinoModalPopup<TelegramAttachmentKind>(
      context: context,
      builder: (sheet) => CupertinoActionSheet(
        title: const Text('Anhang senden'),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () =>
                Navigator.pop(sheet, TelegramAttachmentKind.document),
            child: const Text('Datei aus „Dateien“'),
          ),
          CupertinoActionSheetAction(
            onPressed: () => Navigator.pop(sheet, TelegramAttachmentKind.photo),
            child: const Text('JPEG-Foto aus „Dateien“'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(sheet),
          child: const Text('Abbrechen'),
        ),
      ),
    );
    if (!mounted || kind == null || _sending || _readOnly) return;
    final isPhoto = kind == TelegramAttachmentKind.photo;
    setState(() {
      _sending = true;
      _error = null;
      _attachmentStatus = null;
    });
    const picker = NativeDocumentSources();
    List<DocumentSource> sources = const [];
    try {
      sources = await picker.pick(multiple: false);
      if (!mounted || sources.length != 1) return;
      final source = sources.single;
      final confirm = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => CupertinoAlertDialog(
          title: Text(
            isPhoto ? 'Foto an Telegram senden?' : 'Datei an Telegram senden?',
          ),
          content: Text(
            source.name,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Abbrechen'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Senden'),
            ),
          ],
        ),
      );
      if (confirm != true || !mounted) return;
      final result = await widget.service.sendAttachment(
        _chatId,
        source,
        kind: kind,
        isActive: () => mounted,
        availableBytes: picker.availableCacheBytes,
      );
      if (mounted) {
        setState(() {
          _attachmentStatus = switch (result) {
            TelegramDocumentSendResult.pending =>
              'Anhang an Telegram übergeben.',
            TelegramDocumentSendResult.delivered => 'Anhang gesendet.',
            TelegramDocumentSendResult.uncertain =>
              'Telegram hat den Versand noch nicht bestätigt. Prüfe den Chat.',
          };
        });
      }
    } on TelegramDocumentSendPending {
      if (mounted) {
        setState(() {
          _error = 'Der Status eines früheren Anhangs ist noch offen.';
        });
      }
    } on FormatException {
      if (mounted) {
        setState(
          () => _error = isPhoto
              ? 'Wähle ein gültiges JPEG-Foto.'
              : 'Wähle eine Datei mit einem gültigen Namen.',
        );
      }
    } on Object {
      if (mounted) {
        setState(() => _error = 'Der Anhang konnte nicht gesendet werden.');
      }
    } finally {
      for (final source in sources) {
        try {
          await source.close();
        } on Object {
          // The provider may already have invalidated its selection.
        }
      }
      if (mounted) setState(() => _sending = false);
    }
  }

  void _clearMedia() {
    if (_mediaLoading) unawaited(widget.service.cancelMediaDownload());
    if (_documentStage case final stage?) {
      _documentStage = null;
      unawaited(stage.discard());
    }
    _mediaRequest++;
    _photo?.dispose();
    _photo = null;
    _mediaLoading = false;
    _mediaMessageId = null;
  }

  Future<void> _showPhoto(int messageId) async {
    if (_mediaLoading) return;
    setState(() {
      _clearMedia();
      _mediaLoading = true;
      _mediaMessageId = messageId;
      _error = null;
    });
    final request = _mediaRequest;
    bool active() =>
        mounted &&
        _mediaRequest == request &&
        identical(
          widget.workspace.auth.readyAuthorization,
          widget.authorization,
        );
    try {
      final bytes = await widget.service.previewPhoto(
        _chatId,
        messageId,
        isViewing: active,
      );
      final ui.ImmutableBuffer buffer;
      try {
        if (!active()) return;
        buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
      try {
        final descriptor = await ui.ImageDescriptor.encoded(buffer);
        try {
          if (descriptor.width > TdlibTextChats.maxPhotoSide ||
              descriptor.height > TdlibTextChats.maxPhotoSide) {
            throw StateError('Photo dimensions exceed the preview limit.');
          }
          final codec = await descriptor.instantiateCodec();
          try {
            if (codec.frameCount != 1) {
              throw StateError('The preview requires a static photo.');
            }
            final frame = await codec.getNextFrame();
            if (!active()) {
              frame.image.dispose();
              return;
            }
            setState(() {
              _photo = frame.image;
              _mediaLoading = false;
            });
          } finally {
            codec.dispose();
          }
        } finally {
          descriptor.dispose();
        }
      } finally {
        buffer.dispose();
      }
      if (active()) await widget.service.mediaOpened(_chatId, messageId);
    } on Object {
      if (active()) {
        setState(() {
          if (_photo == null) {
            _clearMedia();
            _error = 'Das Foto kann gerade nicht angezeigt werden.';
          }
        });
      }
    }
  }

  Future<void> _exportDocument(int messageId) async {
    if (_mediaLoading) return;
    setState(() {
      _clearMedia();
      _mediaLoading = true;
      _mediaMessageId = messageId;
      _error = null;
    });
    final request = _mediaRequest;
    bool active() =>
        mounted &&
        _mediaRequest == request &&
        identical(
          widget.workspace.auth.readyAuthorization,
          widget.authorization,
        );
    TelegramRestoreExportStage? stage;
    try {
      final cache = await getApplicationCacheDirectory();
      stage = await TelegramRestoreExportStage.create(cache);
      if (!active()) return;
      _documentStage = stage;
      const provider = NativeDocumentSources();
      final file = await widget.service.stageDocument(
        _chatId,
        messageId,
        stage.directory,
        isActive: active,
        availableBytes: provider.availableCacheBytes,
      );
      if (!active()) return;
      final exported = await provider.export([file.path]);
      if (exported && active()) {
        try {
          await widget.service.mediaOpened(_chatId, messageId);
        } on Object {
          // The explicit local export already completed.
        }
      }
    } on Object {
      if (active()) {
        setState(() => _error = 'Die Datei konnte nicht gesichert werden.');
      }
    } finally {
      await stage?.discard();
      if (active()) setState(_clearMedia);
    }
  }

  String _replyLabel(int id) {
    for (final message in _messageList) {
      if (message.id != id) continue;
      if (message.text.isNotEmpty) return message.text;
      if (message.documentName case final name?) return name;
      if (message.hasPhoto) return 'Foto';
    }
    return 'Nachricht';
  }

  void _messageAction(_MessageAction action, TelegramChatMessage message) {
    switch (action) {
      case _MessageAction.reply:
        setState(() => _replyTo = message.id);
        _composerFocus.requestFocus();
      case _MessageAction.edit:
        unawaited(_edit(message));
      case _MessageAction.delete:
        unawaited(_delete(message));
    }
  }

  Future<void> _edit(TelegramChatMessage message) async {
    var draft = message.text;
    final text = await showDialog<String>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Nachricht bearbeiten'),
          content: TextFormField(
            autofocus: true,
            initialValue: draft,
            minLines: 1,
            maxLines: 4,
            maxLength: 4096,
            onChanged: (value) => setDialogState(() => draft = value),
            decoration: const InputDecoration(labelText: 'Nachricht'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: draft.trim().isEmpty || draft.trim() == message.text
                  ? null
                  : () => Navigator.pop(dialog, draft.trim()),
              child: const Text('Speichern'),
            ),
          ],
        ),
      ),
    );
    if (text == null || !mounted) return;
    await _mutateMessage(() async {
      final changed = await widget.service.editText(_chatId, message.id, text);
      if (!mounted) return;
      final index = _messageList.indexWhere((item) => item.id == message.id);
      if (index >= 0) setState(() => _messageList[index] = changed);
    }, 'Die Nachricht konnte nicht bearbeitet werden.');
  }

  Future<void> _delete(TelegramChatMessage message) async {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => CupertinoAlertDialog(
        title: const Text('Für mich löschen?'),
        content: const Text(
          'Andere Chatmitglieder sehen die Nachricht weiterhin.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Abbrechen'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Löschen'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _mutateMessage(() async {
      await widget.service.deleteForSelf(_chatId, message.id);
      if (!mounted) return;
      setState(() {
        _messageList.removeWhere((item) => item.id == message.id);
        if (_replyTo == message.id) _replyTo = null;
        if (_mediaMessageId == message.id) _clearMedia();
      });
    }, 'Die Nachricht konnte nicht gelöscht werden.');
  }

  Future<void> _mutateMessage(
    Future<void> Function() action,
    String error,
  ) async {
    if (_sending) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await action();
    } on Object {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  bool get _canAcknowledge =>
      mounted &&
      _opened &&
      _route?.isCurrent == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      !_sending &&
      !_mediaLoading &&
      identical(widget.workspace.auth.readyAuthorization, widget.authorization);

  bool _isVisibleIncoming(int id) {
    if (!_canAcknowledge || _acknowledged.contains(id)) return false;
    final row = _readRows[id]?.currentContext?.findRenderObject();
    final viewport = _historyViewport.currentContext?.findRenderObject();
    if (row is! RenderBox ||
        viewport is! RenderBox ||
        !row.attached ||
        !viewport.attached ||
        !row.hasSize ||
        !viewport.hasSize) {
      return false;
    }
    final bounds = viewport.localToGlobal(Offset.zero) & viewport.size;
    final message = row.localToGlobal(Offset.zero) & row.size;
    final visible = bounds.intersect(message);
    return visible.width > 0 &&
        visible.height >=
            math.min(row.size.height, viewport.size.height) * .6 &&
        visible.height > 0;
  }

  void _scheduleVisibleReads() {
    if (!_canAcknowledge || _readScanScheduled) return;
    if (_readInProgress) {
      _readScanPending = true;
      return;
    }
    _readScanScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readScanScheduled = false;
      if (_canAcknowledge) unawaited(_readVisibleMessages());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _readVisibleMessages() async {
    _readRows.removeWhere((_, key) => key.currentContext == null);
    final visible = _readRows.keys.where(_isVisibleIncoming).toList();
    if (visible.isEmpty) return;
    _readInProgress = true;
    try {
      _acknowledged.addAll(
        await widget.service.markVisibleIncoming(
          _chatId,
          visible,
          isVisible: _isVisibleIncoming,
        ),
      );
    } on Object {
      // Retry only after a later visibility or lifecycle change.
    } finally {
      _readInProgress = false;
      if (_readScanPending) {
        _readScanPending = false;
        _scheduleVisibleReads();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _scheduleVisibleReads();
  }

  Future<void> _finish() async {
    if (_lastTyping != null) await _signalTyping(false);
    try {
      await widget.service.close(_chatId);
    } on Object {
      // The account can be disconnected while leaving the chat.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _draft.dispose();
    _composerFocus.dispose();
    _typingExpiry?.cancel();
    _clearMedia();
    unawaited(_sessionUpdates.cancel());
    unawaited(_updates.cancel());
    if (_opened) unawaited(_finish());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _route = ModalRoute.of(context);
    _scheduleVisibleReads();
    return Scaffold(
      appBar: AppBar(title: Text(widget.topic?.title ?? widget.chat.title)),
      body: StreamBuilder<TelegramAuthState>(
        stream: widget.workspace.auth.states,
        builder: (context, _) {
          if (!identical(
            widget.workspace.auth.readyAuthorization,
            widget.authorization,
          )) {
            return const Center(
              child: Text('Deine Telegram-Sitzung ist beendet.'),
            );
          }
          final colors = Theme.of(context).colorScheme;
          return SafeArea(
            child: Column(
              children: [
                if (_loading && !_loadingOlder) const LinearProgressIndicator(),
                if (_historyFailed)
                  OutlinedButton(
                    onPressed: _opened ? _load : _open,
                    child: const Text('Nachrichten erneut laden'),
                  ),
                Expanded(
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (_) {
                      _scheduleVisibleReads();
                      return false;
                    },
                    child: ListView.builder(
                      key: _historyViewport,
                      reverse: true,
                      padding: const EdgeInsets.all(16),
                      itemCount:
                          _messageList.length + (_olderCursor == null ? 0 : 1),
                      itemBuilder: (context, index) {
                        if (index == _messageList.length) {
                          return Center(
                            child: _loadingOlder
                                ? const Padding(
                                    padding: EdgeInsets.all(12),
                                    child: CupertinoActivityIndicator(),
                                  )
                                : TextButton(
                                    onPressed: _loading
                                        ? null
                                        : () => _load(older: true),
                                    child: Text(
                                      _olderHistoryFailed
                                          ? 'Ältere Nachrichten erneut laden'
                                          : 'Ältere Nachrichten laden',
                                    ),
                                  ),
                          );
                        }
                        final message = _messageList[index];
                        return Align(
                          key: message.outgoing
                              ? ValueKey(message.id)
                              : _readRows.putIfAbsent(
                                  message.id,
                                  GlobalKey.new,
                                ),
                          alignment: message.outgoing
                              ? Alignment.centerRight
                              : Alignment.centerLeft,
                          child: Card(
                            color: message.outgoing
                                ? colors.primaryContainer
                                : colors.surfaceContainerHighest,
                            elevation: 0,
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        if (message.replyTo case final reply?)
                                          Text(
                                            _replyLabel(reply),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(
                                              context,
                                            ).textTheme.labelSmall,
                                          ),
                                        if (message.hasPhoto &&
                                            !widget.chat.protected)
                                          if (_mediaMessageId == message.id &&
                                              _photo != null) ...[
                                            RawImage(
                                              image: _photo,
                                              fit: BoxFit.contain,
                                              height: 240,
                                            ),
                                            TextButton(
                                              onPressed: () =>
                                                  setState(_clearMedia),
                                              child: const Text(
                                                'Foto schließen',
                                              ),
                                            ),
                                          ] else
                                            TextButton.icon(
                                              onPressed: _mediaLoading
                                                  ? null
                                                  : () =>
                                                        _showPhoto(message.id),
                                              icon:
                                                  _mediaLoading &&
                                                      _mediaMessageId ==
                                                          message.id
                                                  ? const CupertinoActivityIndicator()
                                                  : const Icon(
                                                      CupertinoIcons.photo,
                                                    ),
                                              label: const Text(
                                                'Foto anzeigen',
                                              ),
                                            ),
                                        if (message.documentName
                                            case final name?
                                            when !widget.chat.protected)
                                          TextButton.icon(
                                            onPressed: _mediaLoading
                                                ? null
                                                : () => _exportDocument(
                                                    message.id,
                                                  ),
                                            icon:
                                                _mediaLoading &&
                                                    _mediaMessageId ==
                                                        message.id
                                                ? const CupertinoActivityIndicator()
                                                : const Icon(
                                                    CupertinoIcons.doc,
                                                  ),
                                            label: Text(
                                              'In Dateien sichern · $name',
                                            ),
                                          ),
                                        if (message.text.isNotEmpty)
                                          Text(message.text),
                                      ],
                                    ),
                                  ),
                                  PopupMenuButton<_MessageAction>(
                                    tooltip: 'Nachrichtenaktionen',
                                    enabled: !_sending,
                                    icon: const Icon(CupertinoIcons.ellipsis),
                                    onSelected: (action) =>
                                        _messageAction(action, message),
                                    itemBuilder: (context) => [
                                      if (!_readOnly)
                                        const PopupMenuItem(
                                          value: _MessageAction.reply,
                                          child: Text('Antworten'),
                                        ),
                                      if (message.outgoing &&
                                          !message.hasPhoto &&
                                          message.documentName == null)
                                        const PopupMenuItem(
                                          value: _MessageAction.edit,
                                          child: Text('Bearbeiten'),
                                        ),
                                      const PopupMenuItem(
                                        value: _MessageAction.delete,
                                        child: Text('Für mich löschen'),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                if (_viewing)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: Text('Schreibt …'),
                  ),
                if (_error case final error?)
                  Semantics(liveRegion: true, child: Text(error)),
                if (_attachmentStatus case final status?)
                  Semantics(liveRegion: true, child: Text(status)),
                if (_readOnly)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text('Das Thema ist geschlossen.'),
                  ),
                if (_replyTo case final reply?)
                  ListTile(
                    dense: true,
                    title: const Text('Antwort auf'),
                    subtitle: Text(
                      _replyLabel(reply),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: IconButton(
                      tooltip: 'Antwort verwerfen',
                      onPressed: _sending
                          ? null
                          : () => setState(() => _replyTo = null),
                      icon: const Icon(CupertinoIcons.xmark),
                    ),
                  ),
                if (_opened && !_readOnly)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 12, 10),
                    child: Row(
                      children: [
                        if (widget.service.canSendAttachments)
                          IconButton(
                            tooltip: 'Anhang auswählen',
                            onPressed: _sending || _replyTo != null
                                ? null
                                : _pickAttachment,
                            icon: const Icon(CupertinoIcons.paperclip),
                          ),
                        Expanded(
                          child: TextField(
                            controller: _draft,
                            focusNode: _composerFocus,
                            enabled: !_sending,
                            minLines: 1,
                            maxLines: 4,
                            maxLength: 4096,
                            decoration: const InputDecoration(
                              labelText: 'Nachricht',
                              counterText: '',
                            ),
                            onChanged: _changed,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Senden',
                          icon: const Icon(CupertinoIcons.arrow_up_circle_fill),
                          onPressed: _sending || _draft.text.trim().isEmpty
                              ? null
                              : _send,
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}
