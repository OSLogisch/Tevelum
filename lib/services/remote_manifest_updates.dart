import 'dart:async';

import 'storage_transport.dart';

/// A hint to recheck references through the authenticated manifest index.
final class RemoteManifestInvalidation {
  RemoteManifestInvalidation._messages(Set<int> ids)
    : messageIds = Set.unmodifiable(ids),
      reloadRequired = false;

  const RemoteManifestInvalidation._reload()
    : messageIds = const {},
      reloadRequired = true;

  final Set<int> messageIds;
  final bool reloadRequired;
}

/// Coalesces document hints for one active online topic. The caller owns
/// rechecking and disposes the subscription when that view is closed.
final class RemoteManifestUpdates {
  RemoteManifestUpdates(
    StorageTransport transport,
    this._topic, {
    required bool Function(int messageId) isVisible,
    required void Function(RemoteManifestInvalidation update) onInvalidated,
    Duration batchWindow = const Duration(milliseconds: 250),
    int maxMessageIds = 64,
  }) : _isVisible = isVisible,
       _onInvalidated = onInvalidated,
       _batchWindow = batchWindow,
       _maxMessageIds = maxMessageIds {
    if (maxMessageIds < 1) {
      throw RangeError.range(maxMessageIds, 1, null, 'maxMessageIds');
    }
    if (batchWindow.isNegative) {
      throw ArgumentError.value(batchWindow, 'batchWindow');
    }
    _subscription = transport
        .changes(_topic.scope)
        .listen(
          _record,
          // Changes are opportunistic. A disconnected stream leaves the existing
          // view and its manual refresh available.
          onError: (Object _, StackTrace _) {},
        );
  }

  final StorageTopicRef _topic;
  final bool Function(int messageId) _isVisible;
  final void Function(RemoteManifestInvalidation update) _onInvalidated;
  final Duration _batchWindow;
  final int _maxMessageIds;

  final Set<int> _pending = {};
  late final StreamSubscription<StorageChange> _subscription;
  Future<void>? _cancellation;
  Timer? _timer;
  bool _reloadRequired = false;

  void _record(StorageChange change) {
    final id = change.messageId;
    if (change.scope != _topic.scope ||
        (change.kind != StorageChangeKind.document &&
            change.kind != StorageChangeKind.removed) ||
        id == null ||
        id <= 0 ||
        _reloadRequired) {
      return;
    }
    final topicId = change.topicId;
    // TDLib omits topic IDs on edits and removals. The visible references
    // give those hints a topic without an additional lookup.
    if (topicId == null ? !_isVisible(id) : topicId != _topic.topicId) return;

    if (_pending.length == _maxMessageIds && !_pending.contains(id)) {
      _pending.clear();
      _reloadRequired = true;
    } else {
      _pending.add(id);
    }
    _timer ??= Timer(_batchWindow, _flush);
  }

  void _flush() {
    _timer = null;
    final update = _reloadRequired
        ? const RemoteManifestInvalidation._reload()
        : RemoteManifestInvalidation._messages(_pending);
    _pending.clear();
    _reloadRequired = false;
    _onInvalidated(update);
  }

  Future<void> dispose() {
    _timer?.cancel();
    _timer = null;
    _pending.clear();
    return _cancellation ??= _subscription.cancel();
  }
}
