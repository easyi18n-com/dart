// `unorm.nfc` of `package:unorm_dart` 0.3.2, byte for byte, in time linear in
// the text (#2972). unorm holds a run of combining marks in a List it inserts
// into and drains with `removeAt(0)`, so a run of n marks costs n² steps:
// 320 KB of U+0301 held the backend over a minute. This orders each run with
// one stable sort and composes into a list it only appends to. It reads its
// own copy of 0.3.2's table, not the unorm_dart a package resolves: 0.3.3 is
// Unicode 18 and moves stored forms (#2989), and unorm's character classes
// are not public API (#2996).
import 'unorm_data.dart';

/// The same string `unorm.nfc(text)` returns with unorm_dart 0.3.2.
String nfc(String text) {
  final chars = <int>[];
  for (final c in text.runes) {
    _decompose(c, chars);
  }
  final classes = [for (final c in chars) _table.classes[c] ?? 0];
  var start = 0;
  for (var i = 0; i <= chars.length; i++) {
    if (i < chars.length && classes[i] != 0) continue;
    _orderRun(chars, classes, start, i);
    start = i + 1;
  }
  return _compose(chars, classes);
}

// unorm's Hangul syllables. Its range check also takes U+D7A4, one past the
// last syllable, and decomposes it to U+1113 U+1161; stored forms keep that.
const _sBase = 0xac00, _lBase = 0x1100, _vBase = 0x1161, _tBase = 0x11a7;
const _lCount = 19, _vCount = 21, _tCount = 28, _nCount = _vCount * _tCount;
const _sEnd = _sBase + _lCount * _nCount;

/// unorm's `RecursiveDecompositeIterator`, canonical: [c] with every
/// canonical decomposition applied until none is left.
void _decompose(int c, List<int> out) {
  final s = c - _sBase;
  final parts = s < 0 || c > _sEnd
      ? _table.decompositions[c]
      : s % _tCount != 0
          ? [c - s % _tCount, _tBase + s % _tCount]
          : [_lBase + s ~/ _nCount, _vBase + s % _nCount ~/ _tCount];
  if (parts == null) {
    out.add(c);
    return;
  }
  for (final p in parts) {
    _decompose(p, out);
  }
}

/// unorm's `UChar.getComposite`: the character [first] and [next] compose to.
int? _composite(int first, int next) {
  if (first >= _lBase && first < _lBase + _lCount) {
    final v = next - _vBase;
    if (v < 0 || v >= _vCount) return null;
    return _sBase + ((first - _lBase) * _vCount + v) * _tCount;
  }
  final s = first - _sBase;
  if (s >= 0 && first <= _sEnd) {
    final t = next - _tBase;
    return s % _tCount == 0 && t > 0 && t < _tCount ? first + t : null;
  }
  return _table.composites[first]?[next];
}

/// unorm's `DecompositeIterator`: the marks between two starters, sorted by
/// combining class, equal classes in text order.
void _orderRun(List<int> chars, List<int> classes, int start, int end) {
  var i = start + 1;
  while (i < end && classes[i - 1] <= classes[i]) {
    i++;
  }
  if (i >= end) return;
  final order = [for (var k = start; k < end; k++) k]
    ..sort((a, b) => classes[a] != classes[b] ? classes[a] - classes[b] : a - b);
  final runChars = [for (final k in order) chars[k]];
  final runClasses = [for (final k in order) classes[k]];
  chars.setRange(start, end, runChars);
  classes.setRange(start, end, runClasses);
}

/// unorm's `CompositeIterator`, with its own blocking rule: a character joins
/// the first one of the pending group when the last character left uncombined
/// has class 0 or a lower class than it.
String _compose(List<int> chars, List<int> classes) {
  final out = StringBuffer();
  final pending = <int>[];
  var lastClass = -1;
  for (var i = 0; i < chars.length; i++) {
    final c = chars[i];
    final cc = classes[i];
    if (pending.isEmpty) {
      lastClass = cc;
      pending.add(c);
      continue;
    }
    final composite = _composite(pending[0], c);
    if (composite != null && (lastClass < cc || lastClass == 0)) {
      pending[0] = composite;
      continue;
    }
    if (cc == 0) {
      pending.forEach(out.writeCharCode);
      pending.clear();
    }
    lastClass = cc;
    pending.add(c);
  }
  pending.forEach(out.writeCharCode);
  return out.toString();
}

final _table = _unpack(unormPacked);

/// [unormPacked] read into what NFC asks of it. A compatibility
/// decomposition is left out: unorm's canonical decomposition stops there.
({
  Map<int, List<int>> decompositions,
  Map<int, int> classes,
  Map<int, Map<int, int>> composites,
}) _unpack(String packed) {
  var position = 0;
  int read() {
    var value = 0, shift = 0, byte = 0;
    do {
      byte = packed.codeUnitAt(position++);
      value |= (byte & 0x7f) << shift;
      shift += 7;
    } while (byte >= 0x80);
    return value;
  }

  final decompositions = <int, List<int>>{};
  final classes = <int, int>{};
  final composites = <int, Map<int, int>>{};
  var c = 0;
  for (var n = read(); n > 0; n--) {
    c += read();
    final tag = read();
    final parts = tag & 1 != 0 ? [for (var k = read(); k > 0; k--) read()] : null;
    final flag = tag & 2 != 0 ? read() : 0;
    if (parts != null && flag & 0x100 == 0) decompositions[c] = parts;
    if (flag & 0xff != 0) classes[c] = flag & 0xff;
    for (var pairs = read(); pairs > 0; pairs--) {
      final following = read();
      (composites[c] ??= {})[following] = read();
    }
  }
  return (
    decompositions: decompositions,
    classes: classes,
    composites: composites,
  );
}
