// file: lib/core/identity/key_fn.dart

/// The one and only source of truth for "which item is this".
/// Pagination dedup, anchor restoration and disk-cache naming must all adapt
/// this function instead of inventing their own rule.
///
/// Only `dart:core` is used. Every factory returns a total function: bad item
/// data degrades to a documented fixed value instead of throwing, and calling
/// it twice on the same object always returns exactly the same string.
typedef KeyFn<T> = String Function(T);

/// First pair of equal keys found in a key sequence; indices are 0-based.
class KeyCollision {
  final String key;
  final int firstIndex;
  final int secondIndex;

  const KeyCollision(this.key, this.firstIndex, this.secondIndex);

  @override
  String toString() => 'KeyCollision($key, $firstIndex, $secondIndex)';
}

/// Documented fallback when a caller-supplied extractor fails.
const String _kInvalid = '#error';

/// Sentinel for an empty key body, so '' never collides with a prefix.
const String _kEmpty = '#empty';

String _effectiveSep(String sep) {
  // Boundary: an empty sep would make escaping ambiguous, and a sep containing
  // a backslash collides with the escape character. Both degrade to '|'.
  return (sep.isEmpty || sep.contains('\\')) ? '|' : sep;
}

String _withNamespace(String ns, String body) {
  // Format: '<ns>:<body>'. Boundary: body == '' -> '<ns>:#empty';
  // ns == '' -> bare body with no leading colon.
  // Documented ambiguity: a genuine body '#empty' shares the sentinel.
  final safeBody = body.isEmpty ? _kEmpty : body;
  return ns.isEmpty ? safeBody : '$ns:$safeBody';
}

String _escapeSegment(String raw, String sep) {
  // Standard library has no generic string-escape member; here two existing
  // String.replaceAll calls are combined, backslash first, separator second.
  return raw.replaceAll('\\', '\\\\').replaceAll(sep, '\\$sep');
}

/// Builds one key from a single field, e.g. `field((x) => x.id, ns: 'img')`
/// maps id '7' to 'img:7'.
KeyFn<T> field<T>(String Function(T) pick, {String ns = ''}) {
  return (T item) {
    String picked;
    try {
      picked = pick(item);
    } catch (_) {
      // A throwing extractor degrades to a fixed value, never throws outward.
      picked = _kInvalid;
    }
    return _withNamespace(ns, picked);
  };
}

/// Builds one key from several fields joined by [sep].
/// Inside each segment a backslash becomes '\\' and [sep] becomes '\<sep>',
/// so ('a|b','c') and ('a','b|c') cannot collide.
KeyFn<T> composite<T>(
  List<String Function(T)> parts, {
  String sep = '|',
  String ns = '',
}) {
  final effectiveSep = _effectiveSep(sep);
  return (T item) {
    try {
      final segments = <String>[];
      for (final part in parts) {
        segments.add(_escapeSegment(part(item), effectiveSep));
      }
      // Rule: all empty segments (also an empty parts list) -> body '' -> '#empty'.
      final body = segments.every((s) => s.isEmpty)
          ? ''
          : segments.join(effectiveSep);
      return _withNamespace(ns, body);
    } catch (_) {
      return _withNamespace(ns, _kInvalid);
    }
  };
}

/// Inverse of [composite] for the escaping and joining step.
/// Pass the same [ns] used when composing for an exact inverse; with the
/// default `ns: ''` a leading '<token>:' is stripped only when that token
/// cannot itself be a segment (contains neither the separator nor '\').
/// Boundary: the '#empty' body decodes to a single empty segment.
List<String> splitComposite(String key, {String sep = '|', String ns = ''}) {
  final effectiveSep = _effectiveSep(sep);
  var body = key;

  if (ns.isNotEmpty) {
    final prefix = '$ns:';
    if (body.startsWith(prefix)) body = body.substring(prefix.length);
  } else {
    // Standard library has no regex-prefix helper; indexOf + substring replace it.
    final colon = body.indexOf(':');
    if (colon > 0) {
      final token = body.substring(0, colon);
      if (!token.contains(effectiveSep) && !token.contains('\\')) {
        body = body.substring(colon + 1);
      }
    }
  }

  if (body.isEmpty || body == _kEmpty) return const <String>[''];

  // Scan once: unescaped separator splits, '\\' decodes to '\', '\<sep>' to sep.
  final result = <String>[];
  var current = '';
  var i = 0;
  while (i < body.length) {
    if (body[i] == '\\' && i + 1 < body.length) {
      if (body[i + 1] == '\\') {
        current += '\\';
        i += 2;
        continue;
      }
      if (body.startsWith(effectiveSep, i + 1)) {
        current += effectiveSep;
        i += 1 + effectiveSep.length;
        continue;
      }
    }
    if (body.startsWith(effectiveSep, i)) {
      result.add(current);
      current = '';
      i += effectiveSep.length;
      continue;
    }
    current += body[i];
    i += 1;
  }
  result.add(current);
  return result;
}

/// Key based on [Object.toString].
/// `toString` is unstable (the default implementation embeds an instance
/// hash), so this is only for short-lived keys of the same object in one
/// session. Boundary: empty [typeTag] omits its segment instead of '::'.
KeyFn<T> fromToString<T>({String ns = '', String typeTag = ''}) {
  return (T item) {
    String text;
    try {
      text = item.toString();
    } catch (_) {
      text = _kInvalid;
    }
    final body = typeTag.isEmpty ? text : '$typeTag:$text';
    return _withNamespace(ns, body);
  };
}

/// Last-resort key. Cross-process unstable: [identityHashCode] is not
/// persisted and may differ between runs.
final KeyFn<Object?> identityKey = (Object? item) {
  return '#id:${identityHashCode(item)}';
};

/// The first repeated key, or null. Equivalent to `firstCollision(keys)?.key`.
String? firstDuplicate(Iterable<String> keys) => firstCollision(keys)?.key;

/// One O(n) pass. `Set<String>` records what was seen, a parallel map keeps
/// the first index. Boundary: an empty iterable returns null.
KeyCollision? firstCollision(Iterable<String> keys) {
  final seen = <String>{};
  final firstIndex = <String, int>{};
  var index = 0;
  for (final key in keys) {
    if (seen.contains(key)) {
      return KeyCollision(key, firstIndex[key] ?? 0, index);
    }
    seen.add(key);
    firstIndex[key] = index;
    index++;
  }
  return null;
}
