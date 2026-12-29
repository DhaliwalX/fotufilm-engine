// Finding a name by roughly what it is called: the words typed in any order, with a slip or a
// near spelling allowed (Nikon's Micro for macro), and numbers taken as they are.

/// `text` as the words it is matched by: lower case, with numbers parted from the letters beside
/// them, so "60 mm f/2.8G" and "60mm f2.8 g" are the same words.
List<String> fuzzyWords(String text) => [
      for (final m in RegExp(r'\d+(?:\.\d+)?|\p{L}+', unicode: true).allMatches(text.toLowerCase()))
        m[0]!.replaceFirst(RegExp(r'\.0+$'), ''),
    ];

/// The names closest to what is typed.
class FuzzyNames {
  FuzzyNames(Iterable<String> names)
      : _names = [
          for (final name in names)
            if (fuzzyWords(name) case final words) (words, words.join()),
        ];

  /// Each name's words, and all of them run together.
  final List<(List<String>, String)> _names;

  /// Which names match `query`, the best first and otherwise in their own order: those holding
  /// every word of it, or where none does, those missing the fewest, up to half of them. A number
  /// is never missed: a 60mm lens is not a 50mm one.
  List<int> matching(String query) {
    final words = fuzzyWords(query);
    if (words.isEmpty) return [for (var i = 0; i < _names.length; i++) i];
    var fewest = words.length ~/ 2;
    final found = <(int, double)>[];
    for (final (i, (name, joined)) in _names.indexed) {
      var missed = 0;
      var score = 0.0;
      for (final word in words) {
        final likeness = _likeness(word, name, joined);
        score += likeness;
        if (likeness > 0) continue;
        missed += _isNumber(word) ? words.length : 1;
        if (missed > fewest) break;
      }
      if (missed > fewest) continue;
      if (missed < fewest) found.clear();
      fewest = missed;
      found.add((i, score));
    }
    found.sort((a, b) => a.$2 == b.$2 ? a.$1.compareTo(b.$1) : b.$2.compareTo(a.$2));
    return [for (final (i, _) in found) i];
  }
}

bool _isNumber(String word) => word.codeUnitAt(0) >= 0x30 && word.codeUnitAt(0) <= 0x39;

/// How like one of `name`'s words `word` is, 0 for not at all to 1 for the same.
double _likeness(String word, List<String> name, String joined) {
  if (name.contains(word)) return 1;
  if (name.any((w) => w.startsWith(word))) return .8;
  if (_isNumber(word)) return 0;
  // Words written together or apart: "afs" for AF-S.
  if (word.length > 2 && joined.contains(word)) return .7;
  final slips = word.length < 4 ? 0 : (word.length < 8 ? 1 : 2);
  return slips > 0 && name.any((w) => !_isNumber(w) && _within(slips, word, w)) ? .5 : 0;
}

/// Whether `a` becomes `b` in at most `most` slips: a letter wrong, missing, added, or two swapped.
bool _within(int most, String a, String b) {
  if ((a.length - b.length).abs() > most) return false;
  var before = <int>[], last = [for (var j = 0; j <= b.length; j++) j];
  for (var i = 1; i <= a.length; i++) {
    final row = [i];
    for (var j = 1; j <= b.length; j++) {
      var least = last[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1);
      if (last[j] + 1 < least) least = last[j] + 1;
      if (row[j - 1] + 1 < least) least = row[j - 1] + 1;
      if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] && before[j - 2] + 1 < least) {
        least = before[j - 2] + 1;
      }
      row.add(least);
    }
    before = last;
    last = row;
  }
  return last.last <= most;
}
