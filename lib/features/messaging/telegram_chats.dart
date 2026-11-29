import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../adapters/platform/document_sources.dart';
import '../../adapters/telegram/tdlib_client.dart';
import '../../adapters/telegram/tdlib_text_chats.dart';
import '../../adapters/telegram/telegram_auth_controller.dart';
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
                      leading: const Icon(CupertinoIcons.chat_bubble),
                      title: Text(chat.title),
                      subtitle: chat.unread > 0
                          ? Text('${chat.unread} ungelesen')
                          : null,
                      trailing: const Icon(CupertinoIcons.chevron_forward),
                      onTap: () async {
                        await Navigator.of(context).push<void>(
                          CupertinoPageRoute<void>(
                            builder: (context) => _Conversation(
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

class _Conversation extends StatefulWidget {
  const _Conversation(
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
  State<_Conversation> createState() => _ConversationState();
}

class _ConversationState extends State<_Conversation> {
  final _draft = TextEditingController();
  final _messageList = <TelegramChatMessage>[];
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
  String? _error;

  int get _chatId => widget.chat.id;

  @override
  void initState() {
    super.initState();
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

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _historyFailed = false;
    });
    try {
      final messages = await widget.service.history(_chatId);
      if (mounted) {
        setState(() {
          final combined = {
            for (final message in messages) message.id: message,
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
      if (mounted) setState(() => _historyFailed = true);
    } finally {
      if (mounted) {
        setState(() => _loading = false);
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
        final message = TdlibTextChats.readMessage(rawMessage);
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
          setState(
            () => _messageList.removeWhere((item) => ids.contains(item.id)),
          );
        }
      case 'updateMessageContent':
        final index = _messageList.indexWhere(
          (item) => item.id == update['message_id'],
        );
        if (index < 0) return;
        final previous = _messageList[index];
        final edited = TdlibTextChats.readMessage({
          'id': previous.id,
          'is_outgoing': previous.outgoing,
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
      await widget.service.send(_chatId, text);
      if (mounted) _draft.clear();
    } on Object {
      if (mounted) {
        setState(() => _error = 'Telegram hat die Nachricht nicht bestätigt.');
      }
    } finally {
      _lastTyping = null;
      unawaited(_signalTyping(false));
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

  Future<void> _markRead(TelegramChatMessage message) async {
    try {
      await widget.service.markRead(_chatId, message.id);
    } on Object {
      if (mounted) {
        setState(
          () => _error = 'Der Lesestatus konnte nicht aktualisiert werden.',
        );
      }
    }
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
    _draft.dispose();
    _typingExpiry?.cancel();
    _clearMedia();
    unawaited(_sessionUpdates.cancel());
    unawaited(_updates.cancel());
    if (_opened) unawaited(_finish());
    super.dispose();
  }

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
        final colors = Theme.of(context).colorScheme;
        return SafeArea(
          child: Column(
            children: [
              if (_loading) const LinearProgressIndicator(),
              if (_historyFailed)
                OutlinedButton(
                  onPressed: _opened ? _load : _open,
                  child: const Text('Nachrichten erneut laden'),
                ),
              Expanded(
                child: ListView.builder(
                  reverse: true,
                  padding: const EdgeInsets.all(16),
                  itemCount: _messageList.length,
                  itemBuilder: (context, index) {
                    final message = _messageList[index];
                    return Align(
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
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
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
                                          child: const Text('Foto schließen'),
                                        ),
                                      ] else
                                        TextButton.icon(
                                          onPressed: _mediaLoading
                                              ? null
                                              : () => _showPhoto(message.id),
                                          icon:
                                              _mediaLoading &&
                                                  _mediaMessageId == message.id
                                              ? const CupertinoActivityIndicator()
                                              : const Icon(
                                                  CupertinoIcons.photo,
                                                ),
                                          label: const Text('Foto anzeigen'),
                                        ),
                                    if (message.documentName case final name?
                                        when !widget.chat.protected)
                                      TextButton.icon(
                                        onPressed: _mediaLoading
                                            ? null
                                            : () => _exportDocument(message.id),
                                        icon:
                                            _mediaLoading &&
                                                _mediaMessageId == message.id
                                            ? const CupertinoActivityIndicator()
                                            : const Icon(CupertinoIcons.doc),
                                        label: Text(
                                          'In Dateien sichern · $name',
                                        ),
                                      ),
                                    if (message.text.isNotEmpty)
                                      Text(message.text),
                                  ],
                                ),
                              ),
                              if (!message.outgoing)
                                IconButton(
                                  tooltip: 'Bis hier als gelesen markieren',
                                  onPressed: () => _markRead(message),
                                  icon: const Icon(CupertinoIcons.check_mark),
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (_viewing)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: Text('Schreibt …'),
                ),
              if (_error case final error?)
                Semantics(liveRegion: true, child: Text(error)),
              if (_opened)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 12, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _draft,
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
