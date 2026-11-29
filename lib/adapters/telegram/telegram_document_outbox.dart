import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:tvl_core/tvl_core.dart';

import '../platform/document_sources.dart';
import 'tdlib_client.dart';

enum TelegramAttachmentKind {
  document(128 * 1024 * 1024),
  photo(10000000);

  const TelegramAttachmentKind(this.maxBytes);
  final int maxBytes;
}

enum TelegramDocumentSendResult { pending, delivered, uncertain }

final class TelegramDocumentSendPending implements Exception {
  const TelegramDocumentSendPending();
}

/// Holds one source in the protected TDLib profile until a terminal outcome.
/// TDLib owns all network retries after acceptance. This outbox never resends.
final class TelegramDocumentOutbox {
  TelegramDocumentOutbox(this._client, this._profileFiles) {
    _client.updates
        .where(
          (event) => switch (event['@type']) {
            'updateNewMessage' ||
            'updateMessageSendSucceeded' ||
            'updateMessageSendFailed' => _attachment(event['message']) != null,
            'updateDeleteMessages' => true,
            _ => false,
          },
        )
        .asyncMap(_observe)
        .listen(
          (_) {},
          onError: (Object error, StackTrace stack) {
            // Missing evidence never permits removal of the durable source.
          },
        );
  }

  static const _name = 'tevelum-chat-outbox';
  static const _chunkBytes = 64 * 1024;

  final TdlibClient _client;
  final Directory _profileFiles;
  late final Future<Directory> _directory = _resolveDirectory();
  Future<_OutgoingDocument?>? _saved;
  int? _pendingId;
  Future<void>? _settling;
  bool _working = false;

  Future<Directory> _resolveDirectory() async =>
      Directory('${await _profileFiles.resolveSymbolicLinks()}/$_name');

  Future<_OutgoingDocument?> _record() => _saved ??= _load();

  Future<_OutgoingDocument?> _load() async {
    final directory = await _directory;
    final kind = await FileSystemEntity.type(
      directory.path,
      followLinks: false,
    );
    if (kind == FileSystemEntityType.notFound) return null;
    if (kind != FileSystemEntityType.directory) {
      throw const FileSystemException('Invalid Telegram document outbox.');
    }
    final marker = File('${directory.path}/request.json');
    final markerKind = await FileSystemEntity.type(
      marker.path,
      followLinks: false,
    );
    if (markerKind == FileSystemEntityType.notFound &&
        !await directory
            .list(followLinks: false)
            .any((entry) => entry.path == marker.path)) {
      // Publication of request.json always precedes dispatch.
      await directory.delete(recursive: true);
      return null;
    }
    if (markerKind != FileSystemEntityType.file ||
        await marker.length() > 2048) {
      throw const FileSystemException('Invalid Telegram document marker.');
    }
    final value = jsonDecode(await marker.readAsString());
    final kindName = value is Map ? value['kind'] : null;
    final attachmentKind = switch (kindName) {
      null || 'document' => TelegramAttachmentKind.document,
      'photo' => TelegramAttachmentKind.photo,
      _ => throw const FormatException('Invalid Telegram attachment type.'),
    };
    if (value
        case {
          'chat': final int chat,
          'topic': final int? topic,
          'name': final String name,
          'payload': final String payload,
          'bytes': final int bytes,
        }
        when chat != 0 &&
            (topic == null || topic > 0) &&
            bytes > 0 &&
            bytes <= attachmentKind.maxBytes) {
      TvlManifest.checkName(name);
      if (!RegExp(r'^payload-[A-Za-z0-9]+$').hasMatch(payload)) {
        throw const FormatException('Invalid Telegram document location.');
      }
      return _OutgoingDocument(
        chat,
        topic,
        File('${directory.path}/$payload/$name'),
        bytes,
        attachmentKind,
      );
    }
    throw const FormatException('Invalid Telegram document marker.');
  }

  Future<TelegramDocumentSendResult> send({
    required int chat,
    required int? topic,
    required DocumentSource source,
    required bool Function() active,
    required Future<void> Function() verifyTarget,
    required Future<int> Function() availableBytes,
    TelegramAttachmentKind attachmentKind = TelegramAttachmentKind.document,
  }) async {
    if (_working) throw const TelegramDocumentSendPending();
    _working = true;
    try {
      await _settling;
      if (await _record() != null) throw const TelegramDocumentSendPending();
      final name = source.name;
      final size = source.size;
      TvlManifest.checkName(name);
      if (size < 1 ||
          size > attachmentKind.maxBytes ||
          await availableBytes() < size) {
        throw const FileSystemException(
          'Unsupported Telegram attachment size.',
        );
      }
      if (attachmentKind == TelegramAttachmentKind.photo &&
          !name.toLowerCase().endsWith('.jpg') &&
          !name.toLowerCase().endsWith('.jpeg')) {
        throw const FormatException('Select a JPEG photo.');
      }
      if (!active()) throw StateError('The send was cancelled.');
      final directory = await _directory;
      await directory.create();
      final File target;
      final _OutgoingDocument record;
      final ({int width, int height})? photo;
      try {
        final payload = await directory.createTemp('payload-');
        target = File('${payload.path}/$name');
        record = _OutgoingDocument(chat, topic, target, size, attachmentKind);
        await target.create(exclusive: true);
        final output = await target.open(mode: FileMode.writeOnly);
        try {
          for (var remaining = size; remaining > 0;) {
            if (!active()) throw StateError('The send was cancelled.');
            final count = remaining > _chunkBytes ? _chunkBytes : remaining;
            final bytes = await source.read(count);
            try {
              if (bytes.isEmpty || bytes.length > count) {
                throw const FileSystemException('Document size changed.');
              }
              await output.writeFrom(bytes);
              remaining -= bytes.length;
            } finally {
              bytes.fillRange(0, bytes.length, 0);
            }
          }
          final extra = await source.read(1);
          final grew = extra.isNotEmpty;
          extra.fillRange(0, extra.length, 0);
          if (grew) throw const FileSystemException('Document size changed.');
          await output.flush();
        } finally {
          await output.close();
        }
        photo = attachmentKind == TelegramAttachmentKind.photo
            ? await _jpegDimensions(target, size)
            : null;
        await verifyTarget();
        final marker = File('${directory.path}/request.tmp');
        await marker.writeAsString(
          jsonEncode({
            'chat': chat,
            'topic': topic,
            'name': name,
            'payload': payload.path.split(Platform.pathSeparator).last,
            'bytes': size,
            'kind': attachmentKind.name,
          }),
          flush: true,
        );
        await marker.rename('${directory.path}/request.json');
        if (!active()) throw StateError('The send was cancelled.');
        _saved = Future.value(record);
      } on Object {
        await directory.delete(recursive: true);
        rethrow;
      }

      // From this point, an exception is not evidence that TDLib released the
      // file. Keep the slot unless a definitive reply or update settles it.
      try {
        final reply = await _client.request({
          '@type': 'sendMessage',
          'chat_id': chat,
          if (topic != null)
            'topic_id': {'@type': 'messageTopicForum', 'forum_topic_id': topic},
          'input_message_content': _inputAttachment(target, photo),
        });
        if (!record.matches(reply)) return TelegramDocumentSendResult.uncertain;
        final state = reply['sending_state'];
        if (state == null) {
          await _settle(record);
          return TelegramDocumentSendResult.delivered;
        }
        if (state is TdlibJson &&
            state['@type'] == 'messageSendingStatePending' &&
            reply['id'] is int) {
          if (identical(await _record(), record)) {
            _pendingId = reply['id'] as int;
          }
          return TelegramDocumentSendResult.pending;
        }
        return TelegramDocumentSendResult.uncertain;
      } on TdlibRequestError catch (error) {
        if (_pendingId == null &&
            (error.code == 400 ||
                error.code == 403 ||
                error.code == 404 ||
                error.code == 429)) {
          // This response rejected the sendMessage request itself.
          await _settle(record);
          rethrow;
        }
        return TelegramDocumentSendResult.uncertain;
      } on Object {
        return TelegramDocumentSendResult.uncertain;
      }
    } finally {
      _working = false;
    }
  }

  static TdlibJson _inputAttachment(
    File file,
    ({int width, int height})? photo,
  ) {
    final input = {'@type': 'inputFileLocal', 'path': file.path};
    final caption = {'@type': 'formattedText', 'text': '', 'entities': []};
    return photo == null
        ? {
            '@type': 'inputMessageDocument',
            'document': {
              '@type': 'inputDocument',
              'document': input,
              'disable_content_type_detection': true,
            },
            'caption': caption,
          }
        : {
            '@type': 'inputMessagePhoto',
            'photo': {
              '@type': 'inputPhoto',
              'photo': input,
              'width': photo.width,
              'height': photo.height,
              'added_sticker_file_ids': [],
            },
            'caption': caption,
            'show_caption_above_media': false,
            'has_spoiler': false,
          };
  }

  static Future<({int width, int height})> _jpegDimensions(
    File file,
    int size,
  ) async {
    final input = await file.open();
    try {
      final header = await input.read(3);
      if (size < 5 ||
          header.length != 3 ||
          header[0] != 0xff ||
          header[1] != 0xd8 ||
          header[2] != 0xff) {
        throw const FormatException('Select a valid JPEG photo.');
      }
      await input.setPosition(size - 2);
      final end = await input.read(2);
      if (end.length != 2 || end[0] != 0xff || end[1] != 0xd9) {
        throw const FormatException('Select a complete JPEG photo.');
      }
    } finally {
      await input.close();
    }
    final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final width = descriptor.width;
        final height = descriptor.height;
        if (width < 1 ||
            height < 1 ||
            width + height > 10000 ||
            width > height * 20 ||
            height > width * 20) {
          throw const FormatException(
            'The JPEG photo dimensions are unsupported.',
          );
        }
        return (width: width, height: height);
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  Future<void> _observe(TdlibJson event) async {
    final record = await _record();
    if (record == null) return;
    final message = event['message'];
    switch (event['@type']) {
      case 'updateNewMessage':
        if (message is TdlibJson &&
            record.matches(message) &&
            await record.matchesSource(message)) {
          final state = message['sending_state'];
          final id = message['id'];
          if (state is TdlibJson &&
              state['@type'] == 'messageSendingStatePending' &&
              id is int &&
              identical(await _record(), record)) {
            _pendingId = id;
          }
        }
      case 'updateMessageSendSucceeded':
      case 'updateMessageSendFailed':
        if (message is TdlibJson &&
            record.matches(message) &&
            ((_pendingId != null && event['old_message_id'] == _pendingId) ||
                await record.matchesSource(message))) {
          await _settle(record);
        }
      case 'updateDeleteMessages':
        final ids = event['message_ids'];
        if (_pendingId != null &&
            event['chat_id'] == record.chat &&
            event['is_permanent'] == true &&
            event['from_cache'] != true &&
            ids is List &&
            ids.contains(_pendingId)) {
          await _settle(record);
        }
    }
  }

  Future<void> _settle(_OutgoingDocument record) =>
      _settling ??= _remove(record).whenComplete(() => _settling = null);

  Future<void> _remove(_OutgoingDocument record) async {
    if (!identical(await _record(), record)) return;
    final directory = await _directory;
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
      _saved = Future.value();
      _pendingId = null;
    } on FileSystemException {
      // The protected slot can be inaccessible while the device is locked.
    }
  }

  static TdlibJson? _attachment(Object? message) {
    if (message is! TdlibJson || message['is_outgoing'] != true) return null;
    final content = message['content'];
    if (content is! TdlibJson) return null;
    final candidate = switch (content['@type']) {
      'messageDocument' => content['document'],
      'messagePhoto'
          when content['is_secret'] == false &&
              content['has_spoiler'] == false &&
              content['video'] == null =>
        content['photo'],
      _ => null,
    };
    return candidate is TdlibJson ? candidate : null;
  }
}

final class _OutgoingDocument {
  const _OutgoingDocument(
    this.chat,
    this.topic,
    this.source,
    this.bytes,
    this.kind,
  );

  final int chat;
  final int? topic;
  final File source;
  final int bytes;
  final TelegramAttachmentKind kind;

  bool matches(TdlibJson message) {
    final attachment = TelegramDocumentOutbox._attachment(message);
    final content = message['content'];
    final target = message['topic_id'];
    if (attachment == null ||
        message['chat_id'] != chat ||
        (topic == null
            ? target != null
            : target is! TdlibJson ||
                  target['@type'] != 'messageTopicForum' ||
                  target['forum_topic_id'] != topic)) {
      return false;
    }
    if (kind == TelegramAttachmentKind.photo) {
      // Confirmed Telegram photos may have new dimensions and byte sizes.
      return content is TdlibJson && content['@type'] == 'messagePhoto';
    }
    final file = attachment['document'];
    return content is TdlibJson &&
        content['@type'] == 'messageDocument' &&
        attachment['file_name'] == source.uri.pathSegments.last &&
        file is TdlibJson &&
        file['size'] == bytes;
  }

  Future<bool> matchesSource(TdlibJson message) async {
    final attachment = TelegramDocumentOutbox._attachment(message);
    if (attachment == null) return false;
    if (kind == TelegramAttachmentKind.document) {
      return _isSource(attachment['document']);
    }
    final sizes = attachment['sizes'];
    if (sizes is! List) return false;
    for (final size in sizes.whereType<TdlibJson>()) {
      if (await _isSource(size['photo'])) return true;
    }
    return false;
  }

  Future<bool> _isSource(Object? file) async {
    if (file is! TdlibJson || file['size'] != bytes) return false;
    final local = file['local'];
    final path = local is TdlibJson ? local['path'] : null;
    if (path is! String || path.isEmpty) return false;
    if (path == source.path) return true;
    try {
      return await File(path).resolveSymbolicLinks() == source.path;
    } on FileSystemException {
      return false;
    }
  }
}
