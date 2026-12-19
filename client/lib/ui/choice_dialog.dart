import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';
import 'widgets.dart';

/// A dialog that picks one of a few rows: a title with a close button, an
/// optional [header] (a notice) above the rows, the rows scrolling when
/// there are many, and a [footer] set apart below them. Arrows move between
/// the rows, Enter picks, Esc closes. Rows are [ChoiceRow]s (or anything
/// else in [children]); a row pops the dialog with its value itself.
class ChoiceDialog extends StatelessWidget {
  const ChoiceDialog({
    super.key,
    required this.title,
    required this.children,
    this.header,
    this.footer = const [],
    this.minBodyHeight = 0,
  });

  final String title;
  final List<Widget> children;
  final Widget? header;
  final List<Widget> footer;

  /// Room the rows keep while there are few (or none yet), so the dialog
  /// does not jump when more come.
  final double minBodyHeight;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final phone = isPhoneWidth(context);
    return Dialog(
      insetPadding: EdgeInsets.symmetric(horizontal: phone ? 16 : 40, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: FocusTraversalGroup(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 4, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Semantics(header: true, child: DialogTitle(title)),
                    ),
                    IconBtn(
                      icon: Icons.close,
                      tooltip: '닫기',
                      boxSize: 40,
                      onPressed: () => Navigator.maybePop(context),
                    ),
                  ],
                ),
              ),
              if (header != null) Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 8), child: header),
              Flexible(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: minBodyHeight),
                  child: Scrollbar(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
                    ),
                  ),
                ),
              ),
              if (footer.isNotEmpty) ...[
                Divider(height: 1, color: p.border),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: footer),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// One row of a [ChoiceDialog]: a [title] with an optional [subtitle], at
/// least 48 high. [current] set (true or false) reserves a column for the
/// check that marks the row now in effect, which also reads "현재" and is
/// bold, so it does not rest on colour alone.
class ChoiceRow extends StatefulWidget {
  const ChoiceRow({
    super.key,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.leading,
    this.trailing,
    this.current,
    this.autofocus = false,
    this.selectedLabel = '현재',
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final Widget? trailing;
  final bool? current;
  final bool autofocus;
  final String selectedLabel;

  /// Null: the row is shown dimmed and cannot be picked.
  final VoidCallback? onTap;

  @override
  State<ChoiceRow> createState() => _ChoiceRowState();
}

class _ChoiceRowState extends State<ChoiceRow> {
  /// Focused by a key: opened by a click or a tap, the row in effect is
  /// marked enough without an outline.
  bool _keyed = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final theme = Theme.of(context);
    final current = widget.current ?? false;
    final enabled = widget.onTap != null;
    final label = widget.subtitle == null || widget.subtitle!.isEmpty
        ? widget.title
        : '${widget.title}, ${widget.subtitle}';
    return Semantics(
      button: true,
      enabled: enabled,
      selected: current,
      label: current ? '$label, ${widget.selectedLabel}' : label,
      excludeSemantics: true,
      onTap: widget.onTap,
      child: Opacity(
        opacity: enabled ? 1 : 0.5,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
          child: Material(
            color: current ? p.select : Colors.transparent,
            borderRadius: rowRadius,
            child: InkWell(
              autofocus: widget.autofocus,
              onTap: widget.onTap,
              borderRadius: rowRadius,
              hoverColor: p.hover,
              focusColor: p.hover,
              onFocusChange: (f) => setState(() => _keyed = f && HardwareKeyboard.instance.logicalKeysPressed.isNotEmpty),
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
                // A row focused from the keyboard has an outline, not only a tint.
                foregroundDecoration: BoxDecoration(
                  borderRadius: rowRadius,
                  border: Border.all(color: _keyed ? p.accent : Colors.transparent, width: 1.5),
                ),
                child: Row(
                  children: [
                    if (widget.current != null)
                      SizedBox(
                        width: 28,
                        child: current ? Icon(Icons.check, size: 18, color: p.accent) : null,
                      ),
                    if (widget.leading != null) Padding(padding: const EdgeInsets.only(right: 10), child: widget.leading),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            widget.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: current ? FontWeight.w700 : FontWeight.w500,
                            ),
                          ),
                          if (widget.subtitle != null && widget.subtitle!.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                widget.subtitle!,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(color: p.muted),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (current)
                      Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: Text(
                          widget.selectedLabel,
                          style: theme.textTheme.bodySmall?.copyWith(color: p.accent, fontWeight: FontWeight.w600),
                        ),
                      ),
                    if (widget.trailing != null)
                      Padding(padding: const EdgeInsets.only(left: 8), child: widget.trailing),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
