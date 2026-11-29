import 'dart:math';

/// The reply Claude is writing, as read off its screen, as Markdown to show
/// it with.
///
/// Claude Code draws a reply already rendered: no `**` or backticks, a code
/// block as plain lines, a table in box-drawing characters. Read as
/// Markdown as it is, the lines would run together into paragraphs and
/// the table into a jumble. So each line stays a line (with its indent),
/// lists stay lists, a drawn table becomes a table, and everything else is
/// taken literally.
String screenToMarkdown(String screen) {
  final lines = screen.split('\n');
  final out = <String>[];
  for (var i = 0; i < lines.length;) {
    final l = lines[i];
    if (_drawn(l)) {
      // Rows run between the rules (├─┼─┤); a cell wrapped over several
      // lines is one cell.
      final rows = <List<String>>[];
      List<List<String>>? row;
      for (; i < lines.length && _drawn(lines[i]); i++) {
        final t = lines[i].trim();
        if (!t.startsWith('│')) {
          if (row != null) rows.add(_cells(row));
          row = null;
          continue;
        }
        var inner = t.substring(1);
        if (inner.endsWith('│')) inner = inner.substring(0, inner.length - 1);
        (row ??= []).add([for (final c in inner.split('│')) c.trim()]);
      }
      if (row != null) rows.add(_cells(row));
      out.addAll(_table(rows));
      continue;
    }
    // A table drawn as records on a narrow screen: "Name: value" lines,
    // a long value going on indented, records apart by rules.
    if (_records(lines, i) case (final rows, final next)) {
      out.addAll(_table(rows));
      i = next;
      continue;
    }
    i++;
    if (l.trim().isEmpty) {
      out.add('');
      continue;
    }
    final item = _item.firstMatch(l);
    if (item != null) {
      final mark = item[2] == '•' ? '-' : item[2]!;
      out.add('${item[1]}$mark ${_literal(item[3]!)}');
      continue;
    }
    // A line of its own, indent and all (code keeps its shape), not run
    // into the next one.
    final lead = l.length - l.trimLeft().length;
    out.add('${' ' * lead}${_literal(l.substring(lead))}  ');
  }
  return out.join('\n').trim();
}

/// The lines of one row, cell by cell, as the cells.
List<String> _cells(List<List<String>> lines) {
  final n = lines.map((l) => l.length).reduce(max);
  return [
    for (var c = 0; c < n; c++)
      [
        for (final l in lines)
          if (c < l.length && l[c].isNotEmpty) l[c],
      ].join(' '),
  ];
}

/// [rows] (the first the header) as a Markdown table.
List<String> _table(List<List<String>> rows) {
  if (rows.isEmpty) return const [];
  final n = rows.map((r) => r.length).reduce(max);
  String row(List<String> r) => '| ${[for (var c = 0; c < n; c++) c < r.length ? _literal(r[c]) : ''].join(' | ')} |';
  return ['', row(rows.first), '|${List.filled(n, ' --- ').join('|')}|', ...rows.skip(1).map(row), ''];
}

final _field = RegExp(r'^([^\s:][^:]{0,40}): (.*)$');
final _rule = RegExp(r'^─{8,}$');

/// The records from [from] on, if a table drawn as records starts there:
/// its rows (a header of the names first) and the line after it.
(List<List<String>>, int)? _records(List<String> lines, int from) {
  final records = <List<(String, String)>>[];
  var rec = <(String, String)>[];
  var rules = 0;
  var i = from;
  for (; i < lines.length; i++) {
    final l = lines[i];
    if (_rule.hasMatch(l.trim())) {
      if (rec.isEmpty) break;
      records.add(rec);
      rec = [];
      rules++;
      continue;
    }
    if (l.startsWith('  ') && rec.isNotEmpty && l.trim().isNotEmpty) {
      final (k, v) = rec.last;
      rec[rec.length - 1] = (k, '$v ${l.trim()}');
      continue;
    }
    final m = _field.firstMatch(l);
    if (m == null) break;
    // After the first record, a name it does not have is no field: the
    // table has ended ("Note: …").
    if (records.isNotEmpty && !records.first.any((f) => f.$1 == m[1])) break;
    // A record starts again with the first name: the one before ends
    // (the last has no rule after it).
    if (rec.isNotEmpty && records.isNotEmpty && m[1] == records.first.first.$1) {
      records.add(rec);
      rec = [];
    }
    rec.add((m[1]!, m[2]!));
  }
  if (rec.isNotEmpty) records.add(rec);
  // Only with a rule between records, and each led by the same name: a
  // list of "Name: value" lines alone stays as it is.
  if (rules == 0 || records.length < 2 || records.any((r) => r.first.$1 != records.first.first.$1)) return null;
  final names = [for (final (k, _) in records.first) k];
  return (
    [
      names,
      for (final r in records) [for (final k in names) r.firstWhere((f) => f.$1 == k, orElse: () => (k, '')).$2],
    ],
    i,
  );
}

final _item = RegExp(r'^( *)([-*•]|\d{1,3}\.) +(.*)$');

/// Box-drawing: a table Claude Code drew.
bool _drawn(String l) {
  final t = l.trimLeft();
  return t.isNotEmpty && '┌├└│'.contains(t[0]);
}

/// [s] shown as it is, not read as Markdown.
String _literal(String s) => s.replaceAllMapped(RegExp(r'[\\`*_\[\]<>#|~]'), (m) => '\\${m[0]}');
