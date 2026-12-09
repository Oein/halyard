import 'dart:math';

/// Converts a live terminal reply to Markdown for display.
///
/// Claude Code draws a reply already rendered: no `**` or backticks, a code
/// block as plain lines, a table in box-drawing characters. Read as
/// Markdown as it is, the lines would run together into paragraphs and
/// the table into a jumble. Keep line breaks and lists, and restore tables
/// from box drawing, records, or Markdown pipe syntax.
String screenToMarkdown(String screen, {bool repairTables = true}) {
  final lines = screen.replaceAll('\r\n', '\n').split('\n');
  final out = <String>[];
  // Without a later rule, a run of field-like lines cannot be a table.
  final lastRule = screen.contains('────────') ? lines.lastIndexWhere((l) => _rule.hasMatch(l.trim())) : -1;
  for (var i = 0; i < lines.length;) {
    final l = lines[i];
    if ((repairTables ? _pipeTable(lines, i) : null) case (final rows, final next)) {
      out.addAll(rows);
      i = next;
      continue;
    }
    if (_drawn(l)) {
      // Rows run between the rules (├─┼─┤); a cell wrapped over several
      // lines is one cell.
      final rows = <List<String>>[];
      final top = l.trim();
      final columns = repairTables && top.startsWith('┌') && top.endsWith('┐')
          ? top.split('┬').length
          : null;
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
      out.addAll(_table(rows, columns: columns));
      continue;
    }
    // A table drawn as records on a narrow screen: "Name: value" lines,
    // a long value going on indented, records apart by rules.
    if ((i < lastRule ? _records(lines, i) : null) case (final rows, final next)) {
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
List<String> _table(List<List<String>> rows, {int? columns}) {
  if (rows.isEmpty) return const [];
  final n = columns ?? rows.map((r) => r.length).reduce(max);
  String row(List<String> r) =>
      '| ${[for (var c = 0; c < n; c++) c < r.length ? _literal(r[c]) : ''].join(' | ')} |';
  return ['', row(rows.first), '|${List.filled(n, ' --- ').join('|')}|', ...rows.skip(1).map(row), ''];
}

// A backslash and its next character are one token, so an escaped pipe
// inside a cell doesn't count as a column boundary.
final _pipeToken = RegExp(r'\\.|\||[^\\|]+|\\');
final _pipeDivider = RegExp(r'^:?-+:?$');

List<String> _pipeCells(String line) {
  final cells = <String>[];
  var cell = StringBuffer();
  for (final token in _pipeToken.allMatches(line)) {
    if (token[0] == '|') {
      cells.add(cell.toString().trim());
      cell = StringBuffer();
    } else {
      cell.write(token[0]);
    }
  }
  cells.add(cell.toString().trim());
  if (line.startsWith('|')) cells.removeAt(0);
  if (cells.length > 1 && cells.last.isEmpty) cells.removeLast();
  return cells;
}

/// Pipe tables can arrive with half a divider or half a body row. The header
/// fixes the column count as soon as there is evidence of a divider.
(List<String>, int)? _pipeTable(List<String> lines, int from) {
  final head = lines[from].trim();
  if (!head.contains('|') || from + 1 >= lines.length) return null;
  final headers = _pipeCells(head);
  if (headers.every((s) => s.isEmpty) || (headers.length < 2 && !head.startsWith('|'))) return null;
  final divider = lines[from + 1].trim();
  if (headers.length > 1 && !divider.contains('|')) return null;
  if (!divider.contains('-') && !divider.contains(':')) return null;
  final marks = _pipeCells(divider);
  final partial = from + 2 == lines.length;
  if (marks.length > headers.length || (!partial && marks.length != headers.length)) return null;
  for (var i = 0; i < marks.length; i++) {
    if (!_pipeDivider.hasMatch(marks[i]) && !(partial && i == marks.length - 1 && marks[i] == ':')) return null;
  }
  final separators = [
    for (var i = 0; i < headers.length; i++)
      if (i >= marks.length)
        '---'
      else
        '${marks[i].startsWith(':') ? ':' : ''}---${marks[i].endsWith('-:') ? ':' : ''}',
  ];
  String row(List<String> cells) =>
      '| ${[for (var i = 0; i < headers.length; i++) i < cells.length ? cells[i] : ''].join(' | ')} |';
  final out = ['', row(headers), row(separators)];
  var next = from + 2;
  for (; next < lines.length; next++) {
    final line = lines[next].trim();
    if (!line.contains('|')) break;
    final cells = _pipeCells(line);
    if (!line.startsWith('|') && cells.length < 2) break;
    if (cells.length > headers.length) break;
    if (cells.every((s) => s.isEmpty)) continue;
    out.add(row(cells));
  }
  out.add('');
  return (out, next);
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
String _literal(String s) => s.replaceAllMapped(_markdownPunctuation, (m) => '\\${m[0]}');

final _markdownPunctuation = RegExp(r'[\\`*_\[\]<>#|~]');
