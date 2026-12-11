import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';
import 'storage_transport.dart';
import 'upload_coordinator.dart';

/// A versioned transfer-specific payload in the existing TVL backup envelope.
/// Its reserved .tvlo names are never file or fragment names. Only the target
/// topic and an opaque envelope ID are public. Paths and device-local send IDs
/// never cross the wire.
final class RemoteTransferJournal {
  RemoteTransferJournal(
    this.topic,
    this.metadataTopic,
    this._store,
    this._codec,
    this._sodium,
    this._key,
  );

  final StorageTopicRef topic;
  final StorageTopicRef metadataTopic;
  final TransferJournalStore? _store;
  final TvlCodec _codec;
  final Sodium _sodium;
  final SecureKey _key;
  final jobs = <String, RemoteTransferJob>{};
  int _cursor = 0;
  late final Uint8List _prefix = Uint8List.fromList([
    0x74,
    0x78,
    0x6a,
    0x31,
    ..._sodium.crypto
        .genericHash(
          message: utf8.encode(
            '$_domain:${topic.scope.chatId}:${topic.topicId}',
          ),
          key: _key,
          outLen: 32,
        )
        .take(4),
  ]);
  late final _namePrefix = LocalArchiveInputs.hex(_prefix);

  static const maxBytes = 4096;
  static final namePattern = RegExp(r'^74786a31[0-9a-f]{24}\.tvlo$');
  static final _idPattern = RegExp(r'^[0-9a-f]{32}$');
  static final _hashPattern = RegExp(r'^[0-9a-f]{64}$');
  static const _domain = 'tevelum-transfer-v1';
  static const _unavailable = StorageTransportException(
    StorageTransportProblem.outcomeUnknown,
  );

  Future<void> refresh({int? expect}) async {
    final entries = await _store!.read(
      metadataTopic,
      after: _cursor,
      namePrefix: _namePrefix,
    );
    if (expect != null &&
        !entries.any((entry) => entry.document.ref.messageId == expect)) {
      throw _unavailable;
    }
    for (final entry in entries) {
      final id = entry.document.ref.messageId;
      if (id <= _cursor ||
          entry.document.ref.topic.scope != metadataTopic.scope) {
        throw _unavailable;
      }
      _apply(id, await _open(entry));
      final store = _store;
      if (store is TransferJournalCheckpointSink) {
        await (store as TransferJournalCheckpointSink).record(entry);
      }
      _cursor = id;
    }
  }

  Future<RemoteTransferJob> start(
    UploadPlan plan,
    String name, {
    required bool archive,
    bool move = false,
    bool direct = false,
    String? folder,
    StorageDocumentRef? source,
    String? sourceRevision,
    bool raw = false,
    int legacyParts = 0,
  }) async {
    TvlManifest.checkName(name);
    final payload = [
      name,
      plan.sourceFingerprint,
      plan.fragmentCount,
      plan.sourceBytes,
      plan.fragmentBytes,
      plan.compressionMode.name,
      archive,
      folder,
      source?.topic.topicId,
      source?.messageId,
      move,
      direct,
      sourceRevision,
      if (raw || legacyParts != 0) ...[raw, legacyParts],
    ];
    final current = jobs[plan.fileId];
    if (current == null) await _publish(plan.fileId, 'start', payload);
    final job = jobs[plan.fileId];
    if (job == null || jsonEncode(job._identity) != jsonEncode(payload))
      throw _unavailable;
    return job;
  }

  Future<void> adopt(String id, UploadPart part) async {
    final job = jobs[id];
    if (job == null ||
        part.confirmedMessageId == null ||
        part.ordinal > job.legacyParts)
      throw _unavailable;
    if (part.ordinal == job.nextOrdinal) {
      final artifact = part.artifact;
      await _publish(id, 'adopt', [
        part.ordinal,
        artifact.storedBytes,
        artifact.containerHash,
        artifact.plaintextBytes,
        artifact.plaintextHash,
        artifact.compression.name,
        part.confirmedMessageId,
      ]);
    }
    final recorded = job.confirmed.elementAtOrNull(part.ordinal - 1);
    if (recorded?.confirmedMessageId != part.confirmedMessageId ||
        recorded?.artifact.containerHash != part.artifact.containerHash) {
      throw _unavailable;
    }
  }

  Future<int?> claim(String id, UploadPart part, {DateTime? now}) async {
    final job = jobs[id]!;
    if (job.cancelled ||
        job.nextOrdinal <= job.legacyParts ||
        job.nextOrdinal != part.ordinal ||
        job.active != null ||
        (job.retryAt?.isAfter(now ?? DateTime.now()) ?? false))
      return null;
    final artifact = part.artifact;
    final message = await _publish(id, 'claim', [
      part.ordinal,
      artifact.storedBytes,
      artifact.containerHash,
      artifact.plaintextBytes,
      artifact.plaintextHash,
      artifact.compression.name,
    ]);
    return job.active?.message == message ? message : null;
  }

  Future<void> confirm(String id, int claim, int message) async {
    final job = jobs[id]!;
    final ordinal = job.active?.part.ordinal;
    if (ordinal == null || job.active?.message != claim) throw _unavailable;
    await _publish(id, 'confirm', [claim, message]);
    if (job.confirmed.length < ordinal ||
        job.confirmed[ordinal - 1].confirmedMessageId != message)
      throw _unavailable;
  }

  Future<void> reject(String id, int claim, DateTime retryAt) async {
    await _publish(id, 'reject', [claim, retryAt.millisecondsSinceEpoch]);
  }

  Future<bool> cancel(String id) async {
    final job = jobs[id];
    if (job == null ||
        job.done ||
        job.active != null ||
        job.raw ||
        job.nextOrdinal <= job.legacyParts)
      return false;
    if (job.cancelled) return true;
    await _publish(id, 'cancel', const []);
    return jobs[id]?.cancelled == true;
  }

  Future<void> finishCleanup(String id) async {
    await _publish(id, 'cleaned', const []);
  }

  Future<int> _publish(String id, String action, List<Object?> payload) async {
    final object = _sodium.randombytes.buf(16)..setAll(0, _prefix);
    final name = '${LocalArchiveInputs.hex(object)}.tvlo';
    final clear = utf8.encode(
      jsonEncode([
        _domain,
        topic.scope.chatId,
        topic.topicId,
        id,
        action,
        payload,
      ]),
    );
    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in _codec.encode(
        Stream.value(clear),
        masterKey: _key,
        kind: TvlKind.backup,
        objectId: object,
        plaintextLimit: maxBytes,
      )) {
        bytes.add(chunk);
      }
    } finally {
      clear.fillRange(0, clear.length, 0);
    }
    final confirmed = await _store!.write(
      metadataTopic,
      name,
      bytes.takeBytes(),
    );
    await refresh(expect: confirmed);
    return confirmed;
  }

  Future<List<Object?>> _open(TransferJournalEntry entry) async {
    try {
      final (target, body) = await _decode(entry, topic.scope, _codec, _key);
      if (target != topic.topicId) throw _unavailable;
      return body;
    } on TvlException catch (error) {
      if (error.code == TvlErrorCode.ioFailure) rethrow;
      throw _unavailable;
    } on FormatException {
      throw _unavailable;
    }
  }

  static Future<List<TransferJournalEntry>> validateCheckpoint(
    StorageTopicRef metadataTopic,
    Iterable<int> knownTopics,
    Iterable<TransferJournalEntry> entries,
    TvlCodec codec,
    Sodium sodium,
    SecureKey key,
  ) async {
    final scope = metadataTopic.scope;
    final journals = <int, RemoteTransferJournal>{};
    RemoteTransferJournal journal(int id) => journals.putIfAbsent(
      id,
      () => RemoteTransferJournal(
        (scope: scope, topicId: id),
        metadataTopic,
        null,
        codec,
        sodium,
        key,
      ),
    );
    final prefixes = {for (final id in knownTopics) journal(id)._namePrefix};
    final confirmed = <TransferJournalEntry>[];
    var last = 0;
    for (final entry in entries) {
      final doc = entry.document;
      if (doc.ref.topic.scope != scope ||
          doc.ref.messageId <= last ||
          !namePattern.hasMatch(doc.name) ||
          entry.bytes.length > maxBytes) {
        throw const FormatException('Invalid journal checkpoint entry');
      }
      last = doc.ref.messageId;
      final (int, List<Object?>) decoded;
      try {
        decoded = await _decode(entry, scope, codec, key);
      } on TvlException catch (error) {
        if (error.code == TvlErrorCode.ioFailure ||
            prefixes.any(doc.name.startsWith))
          rethrow;
        continue;
      } on FormatException {
        if (prefixes.any(doc.name.startsWith)) rethrow;
        continue;
      }
      final (target, body) = decoded;
      final receiver = journal(target);
      if (!doc.name.startsWith(receiver._namePrefix)) {
        throw const FormatException('Invalid journal checkpoint target');
      }
      receiver._apply(last, body);
      confirmed.add(entry);
    }
    return confirmed;
  }

  static Future<(int, List<Object?>)> _decode(
    TransferJournalEntry entry,
    StorageScope scope,
    TvlCodec codec,
    SecureKey key,
  ) async {
    final clear = BytesBuilder();
    try {
      await for (final chunk in codec.decode(
        Stream.value(entry.bytes),
        masterKey: key,
        expectedKind: TvlKind.backup,
        plaintextLimit: maxBytes,
        onAuthenticatedHeader: (header) {
          if ('${LocalArchiveInputs.hex(header.objectId)}.tvlo' !=
              entry.document.name) {
            throw const FormatException('Transfer journal identity');
          }
        },
      )) {
        clear.add(chunk);
      }
      final bytes = clear.takeBytes();
      try {
        final body = jsonDecode(utf8.decode(bytes));
        if (body
            case [
              _domain,
              int chat,
              int target,
              String id,
              String action,
              List<Object?> payload,
            ]
            when chat == scope.chatId &&
                target > 0 &&
                target <= 0x7fffffff &&
                _idPattern.stringMatch(id) == id) {
          return (target, [id, action, payload]);
        }
        throw const FormatException('Invalid transfer journal payload');
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    } finally {
      final partial = clear.takeBytes();
      partial.fillRange(0, partial.length, 0);
    }
  }

  void _apply(int message, List<Object?> body) {
    final id = body[0] as String;
    final action = body[1] as String;
    final payload = body[2] as List<Object?>;
    if (action == 'start') {
      final fields = payload.length == 13 ? [...payload, false, 0] : payload;
      if (fields
          case [
            String name,
            String fingerprint,
            int count,
            int size,
            int capacity,
            String mode,
            bool archive,
            String? folder,
            int? sourceTopic,
            int? sourceMessage,
            bool move,
            bool direct,
            String? sourceRevision,
            bool raw,
            int legacyParts,
          ]
          when legacyParts >= 0 &&
              legacyParts <= count + 1 &&
              (!raw ||
                  archive &&
                      move &&
                      direct &&
                      count == 1 &&
                      legacyParts == 0) &&
              _hashPattern.stringMatch(fingerprint) == fingerprint &&
              count > 0 &&
              count <= TvlHeader.maxFragments &&
              size >= 0 &&
              capacity > TvlHeader.length + 26 &&
              capacity <= TvlHeader.maxFragmentBytes &&
              (folder == null || _idPattern.stringMatch(folder) == folder) &&
              (!direct ||
                  sourceTopic != null &&
                      sourceMessage != null &&
                      sourceRevision != null) &&
              (sourceTopic == null
                  ? sourceMessage == null
                  : sourceTopic > 0 &&
                        sourceMessage != null &&
                        sourceMessage > 0)) {
        final compression = TvlCompressionMode.values
            .where((value) => value.name == mode)
            .firstOrNull;
        if (compression == null) return;
        final bytes = TvlArchive.fragmentCapacity(capacity);
        if (!move && count != (size == 0 ? 1 : (size - 1) ~/ bytes + 1)) return;
        try {
          TvlManifest.checkName(name);
        } on TvlException {
          return;
        }
        jobs.putIfAbsent(
          id,
          () => RemoteTransferJob._(
            UploadPlan(
              fileId: id,
              sourceRef: archive ? 'document:archive:$name' : 'document:$name',
              sourceFingerprint: fingerprint,
              target: topic,
              fragmentCount: count,
              sourceBytes: size,
              modifiedEpochMs: 0,
              fragmentBytes: capacity,
              compressionMode: compression,
              remoteJournal: true,
            ),
            archive,
            folder,
            direct
                ? (
                    topic: (scope: topic.scope, topicId: sourceTopic!),
                    messageId: sourceMessage!,
                  )
                : null,
            sourceRevision,
            raw,
            legacyParts,
            payload,
          ),
        );
      }
      return;
    }
    final job = jobs[id];
    if (job == null || job.done) return;
    if (job.cancelled) {
      if (action == 'cleaned' && payload.isEmpty) job.cleaned = true;
      return;
    }
    final active = job.active;
    switch (action) {
      case 'adopt':
        if (active != null || job.nextOrdinal > job.legacyParts) return;
        if (payload
            case [
              int ordinal,
              int stored,
              String hash,
              int plain,
              String plainHash,
              String compression,
              int document,
            ]
            when ordinal == job.nextOrdinal &&
                document > 0 &&
                stored >= TvlHeader.length + 26 &&
                stored <= TvlHeader.maxFragmentBytes &&
                plain >= 0 &&
                _hashPattern.stringMatch(hash) == hash &&
                _hashPattern.stringMatch(plainHash) == plainHash) {
          final codec = TvlCompression.values
              .where((value) => value.name == compression)
              .firstOrNull;
          if (codec == null) return;
          job.confirmed.add(
            UploadPart(ordinal, (
              path: remoteArtifactPath,
              storedBytes: stored,
              containerHash: hash,
              plaintextBytes: plain,
              plaintextHash: plainHash,
              compression: codec,
            ), confirmedMessageId: document),
          );
        }
      case 'claim':
        if (active != null || job.nextOrdinal <= job.legacyParts) return;
        if (payload
            case [
              int ordinal,
              int stored,
              String hash,
              int plain,
              String plainHash,
              String compression,
            ]
            when ordinal == job.nextOrdinal &&
                stored >= TvlHeader.length + 26 &&
                stored <= TvlHeader.maxFragmentBytes &&
                plain >= 0 &&
                _hashPattern.stringMatch(hash) == hash &&
                _hashPattern.stringMatch(plainHash) == plainHash) {
          final codec = TvlCompression.values
              .where((value) => value.name == compression)
              .firstOrNull;
          if (codec == null) return;
          job.active = (
            message: message,
            part: UploadPart(ordinal, (
              path: remoteArtifactPath,
              storedBytes: stored,
              containerHash: hash,
              plaintextBytes: plain,
              plaintextHash: plainHash,
              compression: codec,
            )),
          );
          job.retryAt = null;
        }
      case 'confirm':
        if (payload case [
          int claim,
          int document,
        ] when active != null && claim == active.message && document > 0) {
          job.confirmed.add(
            UploadPart(
              active.part.ordinal,
              active.part.artifact,
              confirmedMessageId: document,
            ),
          );
          job.active = null;
        }
      case 'reject':
        if (payload case [int claim, int deadline]
            when active != null &&
                claim == active.message &&
                deadline > 0 &&
                deadline <= 8640000000000000) {
          job.active = null;
          job.retryAt = DateTime.fromMillisecondsSinceEpoch(
            deadline,
            isUtc: true,
          );
        }
      case 'cancel':
        if (payload.isEmpty &&
            active == null &&
            job.nextOrdinal > job.legacyParts &&
            !job.raw)
          job.cancelled = true;
    }
  }
}

const remoteArtifactPath = 'remote:verified-transfer';

final class RemoteTransferJob {
  RemoteTransferJob._(
    this.plan,
    this.archive,
    this.folder,
    this.directSource,
    this.sourceRevision,
    this.raw,
    this.legacyParts,
    this._identity,
  );
  final UploadPlan plan;
  final bool archive;
  final String? folder;
  final StorageDocumentRef? directSource;
  final String? sourceRevision;
  final bool raw;
  final int legacyParts;
  final List<Object?> _identity;
  final confirmed = <UploadPart>[];
  ({int message, UploadPart part})? active;
  DateTime? retryAt;
  bool cancelled = false;
  bool cleaned = false;
  String get name => _identity[0] as String;
  int get nextOrdinal => confirmed.length + 1;
  bool get done => nextOrdinal > (raw ? 1 : plan.manifestOrdinal);
}

typedef TransferJournalEntry = ({StorageDocument document, Uint8List bytes});

abstract interface class TransferJournalStore {
  /// Returns all available matching records in ascending server message order.
  /// Incomplete ranges must fail instead of permitting a competing dispatch.
  Future<List<TransferJournalEntry>> read(
    StorageTopicRef topic, {
    required int after,
    required String namePrefix,
  });
  Future<int> write(StorageTopicRef topic, String name, Uint8List ciphertext);
}

/// Accept only records authenticated by [RemoteTransferJournal].
abstract interface class TransferJournalCheckpointSink {
  Future<void> record(TransferJournalEntry entry);
}

/// The journal's ciphertext remains authenticated independently of the snapshot.
final class TransferJournalCheckpoint {
  TransferJournalCheckpoint(this.entries);

  final List<TransferJournalEntry> entries;
  int get cursor => entries.lastOrNull?.document.ref.messageId ?? 0;

  List<Object?> encode() => [
    for (final entry in entries)
      [
        entry.document.ref.messageId,
        entry.document.name,
        base64.encode(entry.bytes),
      ],
  ];

  static TransferJournalCheckpoint parse(
    StorageTopicRef metadataTopic,
    Object? data,
  ) {
    if (data is! List)
      throw const FormatException('Invalid transfer checkpoint');
    final result = <TransferJournalEntry>[];
    var last = 0;
    for (final item in data) {
      if (item case [int id, String name, String payload]
          when id > last &&
              RemoteTransferJournal.namePattern.hasMatch(name) &&
              payload.length <=
                  ((RemoteTransferJournal.maxBytes + 2) ~/ 3) * 4) {
        final bytes = base64.decode(payload);
        if (bytes.length > RemoteTransferJournal.maxBytes ||
            bytes.length < 82) {
          throw const FormatException('Invalid transfer checkpoint payload');
        }
        result.add((
          document: StorageDocument(
            ref: (topic: metadataTopic, messageId: id),
            name: name,
            size: bytes.length,
            sentAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          ),
          bytes: bytes,
        ));
        last = id;
      } else {
        throw const FormatException('Invalid transfer checkpoint record');
      }
    }
    return TransferJournalCheckpoint(result);
  }
}
