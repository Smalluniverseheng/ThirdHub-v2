// file: lib/core/identity/key_bridge.dart

import 'dart:collection';

import 'key_fn.dart';

/// Insertion-ordered dedup adapter. It only wraps an existing [KeyFn] and
/// never creates a second key rule.
class KeyedSet<T> {
  final KeyFn<T> keyFn;
  final LinkedHashSet<String> _keys = LinkedHashSet<String>();

  KeyedSet(this.keyFn);

  /// Returns true only when this key was not present before.
  bool add(T item) => _keys.add(keyFn(item));

  /// Returns the number of genuinely new keys in [items].
  int absorb(Iterable<T> items) {
    var added = 0;
    for (final item in items) {
      if (_keys.add(keyFn(item))) added++;
    }
    return added;
  }

  /// Insertion order is preserved by [LinkedHashSet].
  Iterable<String> get keys => _keys;
}

/// Pagination adapter. Cross-page dedup counts an item only once, even if it
/// appears on several pages.
class PaginationKeys<T> {
  final KeyFn<T> keyFn;
  final KeyedSet<T> _seen;

  PaginationKeys(this.keyFn) : _seen = KeyedSet<T>(keyFn);

  /// Direct delegation: no key logic lives here.
  String keyOf(T item) => keyFn(item);

  List<String> keyOfAll(Iterable<T> items) => items.map(keyOf).toList();

  /// Number of items on this page whose key was never seen before.
  int absorbPage(Iterable<T> page) => _seen.absorb(page);
}

/// Scroll-anchor adapter. Equality is key-based, never [Object.==].
class AnchorKeys<T> {
  final KeyFn<T> keyFn;

  AnchorKeys(this.keyFn);

  String anchorOf(T item) => keyFn(item);

  bool sameAs(T a, T b) => keyFn(a) == keyFn(b);

  /// Boundary: '' and any key containing U+0000 are invalid.
  bool isValid(String key) => key.isNotEmpty && !key.contains('\u0000');
}

/// Merge acceptance: both paths must produce the same length and the same
/// key at every position. Boundary: unequal lengths return false without throw.
bool consistent(List<String> fromPagination, List<String> fromAnchor) {
  if (fromPagination.length != fromAnchor.length) return false;
  for (var i = 0; i < fromPagination.length; i++) {
    if (fromPagination[i] != fromAnchor[i]) return false;
  }
  return true;
}

/// First mismatch as 'index: a[i] vs b[i]'; 'OK' when all positions agree.
String describeMismatch(List<String> a, List<String> b) {
  if (a.length != b.length) return 'length: ${a.length} vs ${b.length}';
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return '$i: ${a[i]} vs ${b[i]}';
  }
  return 'OK';
}
