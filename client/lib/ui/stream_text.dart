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
      final rows = <List<String>>[];
      for (; i < lines.length && _drawn(lines[i]); i++) {
        final t = lines[i].trim();
        if (!t.startsWith('│')) continue; // a rule: ┌─┬─┐, ├─┼─┤, └─┴─┘
        var inner = t.substring(1);
        if (inner.endsWith('│')) inner = inner.substring(0, inner.length - 1);
        rows.add([for (final c in inner.split('│')) c.trim()]);
      }
      if (rows.isNotEmpty) {
        final n = rows.map((r) => r.length).reduce(max);
        String row(List<String> r) =>
            '| ${[for (var c = 0; c < n; c++) c < r.length ? _literal(r[c]) : ''].join(' | ')} |';
        out
          ..add('')
          ..add(row(rows.first))
          ..add('|${List.filled(n, ' --- ').join('|')}|')
          ..addAll(rows.skip(1).map(row))
          ..add('');
      }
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

final _item = RegExp(r'^( *)([-*•]|\d{1,3}\.) +(.*)$');

/// Box-drawing: a table Claude Code drew.
bool _drawn(String l) {
  final t = l.trimLeft();
  return t.isNotEmpty && '┌├└│'.contains(t[0]);
}

/// [s] shown as it is, not read as Markdown.
String _literal(String s) => s.replaceAllMapped(RegExp(r'[\\`*_\[\]<>#|~]'), (m) => '\\${m[0]}');
