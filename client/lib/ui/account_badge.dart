// The badge that tells Claude accounts apart on their icon: a number, a
// couple of letters or an emoji, or one of a fixed set of icons.
import 'package:flutter/material.dart';

import '../core/accounts.dart';
import 'agent_icon.dart';
import 'theme.dart';
import 'theme_editor.dart';
import 'themes.dart';
import 'widgets.dart';

/// The icons a badge can be (`icon:<name>`), with what the chooser calls
/// them. The names are what the server keeps, so they stay as they are.
const accountBadgeIcons = <String, (IconData, String)>{
  'work': (Icons.work, '업무'),
  'home': (Icons.home, '집'),
  'school': (Icons.school, '학교'),
  'star': (Icons.star, '별'),
  'favorite': (Icons.favorite, '하트'),
  'bolt': (Icons.bolt, '번개'),
  'rocket': (Icons.rocket_launch, '로켓'),
  'code': (Icons.code, '코드'),
  'science': (Icons.science, '실험'),
  'cloud': (Icons.cloud, '구름'),
  'pets': (Icons.pets, '동물'),
  'music': (Icons.music_note, '음악'),
  'game': (Icons.sports_esports, '게임'),
  'coffee': (Icons.coffee, '커피'),
  'cart': (Icons.shopping_cart, '쇼핑'),
  'flight': (Icons.flight, '비행기'),
};

const _iconPrefix = 'icon:';

/// The name in an `icon:<name>` badge; null for a text one.
String? badgeIconName(String badge) => badge.startsWith(_iconPrefix) ? badge.substring(_iconPrefix.length) : null;

/// What a badge draws: its text, or its icon (null for an icon this app
/// does not know: a plain dot is drawn then), and the background its user
/// gave it ([badgeMark]).
({String text, IconData? icon, Color? color}) badgeShape(String mark) {
  final parts = mark.split('\n');
  final badge = parts.first;
  final color = parts.length > 1 ? parseHex(parts[1]) : null;
  final name = badgeIconName(badge);
  if (name == null) return (text: badge.characters.take(2).toString(), icon: null, color: color);
  return (text: '', icon: accountBadgeIcons[name]?.$1, color: color);
}

/// Black or white, whichever reads on [background].
Color _onColor(Color background) =>
    ThemeData.estimateBrightnessForColor(background) == Brightness.dark ? Colors.white : Colors.black;

/// The backgrounds offered at a tap.
const _badgeColors = ['#e5534b', '#e8863a', '#d9a60e', '#3fa45b', '#1f9e9a', '#3b82f6', '#8b5cf6', '#d6589f', '#6b7280'];

/// The badge on an icon [size] px square: a pill with a ring in the colour
/// of the surface around, drawn by AgentIcon past the icon's top right.
/// [full]: in the icon's place instead, a rounded square that size.
class AccountBadgeMark extends StatelessWidget {
  const AccountBadgeMark(this.badge, {super.key, required this.size, this.ring, this.full = false});
  final String badge;
  final bool full;

  /// The size of the icon it belongs to.
  final double size;

  /// The surface around the icon; the page's by default.
  final Color? ring;

  /// How tall a badge on an icon [size] px is.
  static double heightFor(double size) => size * 0.6 < 9 ? 9 : size * 0.6;

  /// How wide: one character or icon makes a circle, two a pill.
  static double widthFor(String badge, double size) {
    final h = heightFor(size);
    return badge.isEmpty || badgeShape(badge).text.characters.length < 2 ? h : h * 1.6;
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final h = full ? size : heightFor(size);
    final shape = badgeShape(badge);
    // Two characters have to share the square's width.
    final textScale = !full ? 0.68 : (shape.text.characters.length < 2 ? 0.74 : 0.64);
    final background = shape.color ?? p.accent;
    final foreground = shape.color == null ? p.onAccent : _onColor(background);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(full ? h / 4 : h / 2),
        // The ring sets it off an icon under it; in that place there is none.
        border: full ? null : Border.all(color: ring ?? p.bg, width: 1),
      ),
      child: Center(
        child: shape.icon != null
            ? Icon(shape.icon, size: h * (full ? 0.72 : 0.62), color: foreground)
            : shape.text.isEmpty
            ? null
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: 1),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    shape.text,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: h * textScale,
                      height: 1,
                      fontWeight: FontWeight.w700,
                      color: foreground,
                      leadingDistribution: TextLeadingDistribution.even,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

/// Asks what should mark account [a] and on what background ('' for no
/// badge, and for the default color); null when nothing was chosen. [colors]:
/// the server keeps a color.
Future<({String badge, String color})?> chooseAccountBadge(
  BuildContext context,
  ClaudeAccount a, {
  bool colors = false,
}) => showAppDialog<({String badge, String color})>(
  context: context,
  builder: (context) => _BadgeChooser(account: a, colors: colors),
);

class _BadgeChooser extends StatefulWidget {
  const _BadgeChooser({required this.account, required this.colors});
  final ClaudeAccount account;
  final bool colors;

  @override
  State<_BadgeChooser> createState() => _BadgeChooserState();
}

class _BadgeChooserState extends State<_BadgeChooser> {
  late String _badge = widget.account.badge;
  late String _color = widget.account.badgeColor;
  late final _text = TextEditingController(text: badgeIconName(_badge) == null ? _badge : '');

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _pick(String badge) => setState(() {
    _badge = badge;
    _text.text = badgeIconName(badge) == null ? badge : '';
  });

  Widget _choice(String label, bool selected, VoidCallback onTap, {String? tooltip}) {
    final chip = ChoiceChip(
      label: Text(label),
      selected: selected,
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      onSelected: (_) => onTap(),
    );
    return tooltip == null ? chip : Tooltip(message: tooltip, child: chip);
  }

  Widget _swatch(Color color, bool selected, VoidCallback onTap, {required String tooltip, IconData? icon}) {
    final p = Palette.of(context);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: color,
        shape: CircleBorder(side: BorderSide(color: selected ? p.text : p.border, width: selected ? 2 : 1)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox.square(
            dimension: 28,
            child: icon == null ? null : Icon(icon, size: 16, color: _onColor(color)),
          ),
        ),
      ),
    );
  }

  Future<void> _pickColor() async {
    final c = await pickColor(context, parseHex(_color) ?? Palette.of(context).accent, title: '배경색');
    if (c != null && mounted) setState(() => _color = colorHex(c.withValues(alpha: 1)));
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return AlertDialog(
      scrollable: true,
      titlePadding: dialogTitlePadding(context),
      contentPadding: dialogContentPadding(context),
      title: const DialogTitle('아이콘 표시'),
      content: SizedBox(
        width: 380,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: AgentIcon('claude', size: 32, badge: badgeMark(_badge, _color)),
                ),
                const SizedBox(width: 10),
                Expanded(child: Text(widget.account.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
              ],
            ),
            const SizedBox(height: 4),
            Text('계정이 여럿일 때 Claude 아이콘에 붙어 계정을 구별해 줍니다.', style: TextStyle(fontSize: 12, color: p.muted)),
            const SizedBox(height: 16),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _choice('없음', _badge.isEmpty, () => _pick('')),
                for (var i = 1; i <= 9; i++) _choice('$i', _badge == '$i', () => _pick('$i')),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _text,
              maxLength: 2,
              decoration: const InputDecoration(labelText: '직접 입력 (두 글자까지)', hintText: 'A, 개인, 🏠', counterText: ''),
              onChanged: (v) => setState(() => _badge = v.trim()),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (final e in accountBadgeIcons.entries)
                  Tooltip(
                    message: e.value.$2,
                    child: Material(
                      color: _badge == '$_iconPrefix${e.key}' ? p.accentSoft : Colors.transparent,
                      shape: RoundedRectangleBorder(
                        side: BorderSide(color: _badge == '$_iconPrefix${e.key}' ? p.accentLine : p.border),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () => _pick('$_iconPrefix${e.key}'),
                        child: SizedBox(width: 38, height: 34, child: Icon(e.value.$1, size: 18)),
                      ),
                    ),
                  ),
              ],
            ),
            if (widget.colors) ...[
              const SizedBox(height: 16),
              Text('배경색', style: TextStyle(fontSize: 12, color: p.muted)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _swatch(p.accent, _color.isEmpty, () => setState(() => _color = ''), tooltip: '기본색', icon: Icons.refresh),
                  for (final hex in _badgeColors)
                    _swatch(parseHex(hex)!, _color == hex, () => setState(() => _color = hex), tooltip: hex),
                  _swatch(
                    _color.isEmpty || _badgeColors.contains(_color) ? p.panel2 : parseHex(_color) ?? p.panel2,
                    _color.isNotEmpty && !_badgeColors.contains(_color),
                    _pickColor,
                    tooltip: '직접 고르기',
                    icon: Icons.colorize,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
        FilledButton(onPressed: () => Navigator.pop(context, (badge: _badge, color: _color)), child: const Text('적용')),
      ],
    );
  }
}
