import 'dart:convert';

import 'format.dart';

const _invalidJson = TvlException(
  TvlErrorCode.invalidFormat,
  'Invalid TVL JSON',
);

/// Decodes TVL JSON while rejecting duplicate keys and invalid scalar strings.
Object? decodeTvlJson(
  String text, {
  Map<String, int> maxRootArrayLengths = const {},
}) => _TvlJson(text, maxRootArrayLengths).read();

bool isTvlScalarText(String value) {
  for (var index = 0; index < value.length; index++) {
    final unit = value.codeUnitAt(index);
    if (unit < 0xd800 || unit > 0xdfff) continue;
    if (unit > 0xdbff || ++index == value.length) return false;
    final low = value.codeUnitAt(index);
    if (low < 0xdc00 || low > 0xdfff) return false;
  }
  return true;
}

/// Uses the standard decoder for individual JSON tokens while checking all
/// object keys before insertion. The recursive depth limit bounds stack use.
final class _TvlJson {
  _TvlJson(this.text, this.maxRootArrayLengths);

  final String text;
  final Map<String, int> maxRootArrayLengths;
  int offset = 0;

  Object? read() {
    final result = _value(0);
    _space();
    if (offset != text.length) throw _invalidJson;
    return result;
  }

  Object? _value(int depth, {int? arrayLimit}) {
    if (depth > 256) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'JSON nesting limit',
      );
    }
    _space();
    if (offset >= text.length) throw _invalidJson;
    return switch (text.codeUnitAt(offset)) {
      0x7b => _map(depth),
      0x5b => _list(depth, arrayLimit),
      0x22 => _string(),
      _ => _primitive(),
    };
  }

  Map<String, Object?> _map(int depth) {
    offset++;
    final result = <String, Object?>{};
    if (_take(0x7d)) return result;
    do {
      _space();
      if (offset >= text.length || text.codeUnitAt(offset) != 0x22) {
        throw _invalidJson;
      }
      final key = _string();
      if (result.containsKey(key) || !_take(0x3a)) throw _invalidJson;
      result[key] = _value(
        depth + 1,
        arrayLimit: depth == 0 ? maxRootArrayLengths[key] : null,
      );
      if (_take(0x7d)) return result;
    } while (_take(0x2c));
    throw _invalidJson;
  }

  List<Object?> _list(int depth, int? limit) {
    offset++;
    final result = <Object?>[];
    if (_take(0x5d)) return result;
    do {
      if (limit != null && result.length >= limit) {
        throw const TvlException(
          TvlErrorCode.limitExceeded,
          'JSON array limit',
        );
      }
      result.add(_value(depth + 1));
      if (_take(0x5d)) return result;
    } while (_take(0x2c));
    throw _invalidJson;
  }

  String _string() {
    final start = offset++;
    while (offset < text.length) {
      final unit = text.codeUnitAt(offset++);
      if (unit == 0x5c) {
        offset++;
      } else if (unit == 0x22) {
        final value = jsonDecode(text.substring(start, offset)) as String;
        if (!isTvlScalarText(value)) {
          throw _invalidJson;
        }
        return value;
      }
    }
    throw _invalidJson;
  }

  Object? _primitive() {
    final start = offset;
    while (offset < text.length) {
      final unit = text.codeUnitAt(offset);
      if (unit <= 0x20 || unit == 0x2c || unit == 0x7d || unit == 0x5d) break;
      offset++;
    }
    if (start == offset) throw _invalidJson;
    final value = jsonDecode(text.substring(start, offset));
    if (value is num && !value.isFinite) throw _invalidJson;
    return value;
  }

  bool _take(int unit) {
    _space();
    if (offset >= text.length || text.codeUnitAt(offset) != unit) return false;
    offset++;
    return true;
  }

  void _space() {
    while (offset < text.length) {
      final unit = text.codeUnitAt(offset);
      if (unit != 0x20 && unit != 0x09 && unit != 0x0a && unit != 0x0d) break;
      offset++;
    }
  }
}
