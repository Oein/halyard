// Window chrome for the desktop builds: the app draws its own title bar
// (drag to move, double-click to maximize, window buttons), and its menus
// come from one list of commands — the macOS menu bar on a Mac, a menu
// inside the title bar on Windows and Linux, and keyboard shortcuts on all.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import 'theme.dart';
import 'widgets.dart';
import '../platform/os.dart';

const titleBarHeight = 40.0;

/// Sets up the frameless window before the first frame.
Future<void> initDesktopWindow() async {
  if (!isDesktop) return;
  await windowManager.ensureInitialized();
  const options = WindowOptions(
    size: Size(1440, 900),
    minimumSize: Size(1000, 640),
    center: true,
    title: 'Halyard',
    titleBarStyle: TitleBarStyle.hidden,
    backgroundColor: Color(0xFF0D0E10),
  );
  await windowManager.waitUntilReadyToShow(options, () async {
    await windowManager.show();
    await windowManager.focus();
  });
}

/// Linux has no native frame once the title bar is hidden: draw edges to
/// resize by.
Widget desktopFrame(Widget child) {
  if (!kIsWeb && Os.isLinux) return VirtualWindowFrame(child: child);
  return child;
}

/// Draws [child] [zoom] times its normal size, the whole UI at once, like
/// a browser's zoom: the layout sees a window 1/zoom as large.
class Zoom extends StatelessWidget {
  const Zoom({super.key, required this.zoom, required this.child});
  final double zoom;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (zoom == 1) return child;
    final mq = MediaQuery.of(context);
    return MediaQuery(
      data: mq.copyWith(
        size: mq.size / zoom,
        devicePixelRatio: mq.devicePixelRatio * zoom,
        padding: mq.padding / zoom,
        viewPadding: mq.viewPadding / zoom,
        viewInsets: mq.viewInsets / zoom,
      ),
      child: SizedBox.expand(
        child: FittedBox(
          fit: BoxFit.fill,
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: mq.size.width / zoom,
            height: mq.size.height / zoom,
            child: child,
          ),
        ),
      ),
    );
  }
}

/// Where a context menu opened at screen point [global] goes: menus live in
/// the (possibly zoomed) overlay, not in screen coordinates.
RelativeRect menuAt(BuildContext context, Offset global) {
  final box = Overlay.of(context).context.findRenderObject() as RenderBox?;
  final at = box?.globalToLocal(global) ?? global;
  return RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy);
}

/// One menu command.
class Command {
  const Command(
    this.label, {
    this.id,
    this.shortcut,
    this.onSelected,
    this.danger = false,
    this.keyOnly = false,
    this.checked,
  });
  final String label;

  /// Names the command for the keybindings the user sets ([bindKeys]).
  final String? id;
  final SingleActivator? shortcut;
  final VoidCallback? onSelected;
  final bool danger;

  /// The app handles the shortcut itself: the macOS menu bar only shows it.
  final bool keyOnly;

  /// Whether the command's choice is the current one; null when the
  /// command is not checkable.
  final bool? checked;

  Command _withShortcut(SingleActivator? s) =>
      Command(label, id: id, shortcut: s, onSelected: onSelected, danger: danger, keyOnly: keyOnly, checked: checked);
}

/// [menus] with the user's keybindings in place of the commands' own:
/// [custom] maps a command id to an encoded shortcut ([encodeShortcut]),
/// "" for none.
List<CommandMenu> bindKeys(List<CommandMenu> menus, Map<String, String> custom) {
  if (custom.isEmpty) return menus;
  List<Object?> bind(List<Object?> items) => [
    for (final it in items)
      switch (it) {
        Command(:final id?) when custom.containsKey(id) => it._withShortcut(decodeShortcut(custom[id]!)),
        CommandMenu(:final label, :final items) => CommandMenu(label, bind(items)),
        _ => it,
      },
  ];
  return [for (final m in menus) CommandMenu(m.label, bind(m.items))];
}

/// Every command with an id in [menus], in menu order, with the menu path
/// it is under ("보기 › 테마").
List<(String, Command)> commandsOf(List<CommandMenu> menus) {
  final out = <(String, Command)>[];
  void visit(String path, List<Object?> items) {
    for (final it in items) {
      switch (it) {
        case Command(id: _?):
          out.add((path, it));
        case CommandMenu(:final label, :final items):
          visit('$path › $label', items);
      }
    }
  }

  for (final m in menus) {
    visit(m.label, m.items);
  }
  return out;
}

/// A shortcut as text: `ctrl+alt+shift+meta+KEYID`.
String encodeShortcut(SingleActivator? a) {
  if (a == null) return '';
  return [
    if (a.control) 'ctrl',
    if (a.alt) 'alt',
    if (a.shift) 'shift',
    if (a.meta) 'meta',
    '${a.trigger.keyId}',
  ].join('+');
}

SingleActivator? decodeShortcut(String s) {
  if (s.isEmpty) return null;
  final parts = s.split('+');
  final id = int.tryParse(parts.last);
  if (id == null) return null;
  final key = LogicalKeyboardKey.findKeyByKeyId(id) ?? LogicalKeyboardKey(id);
  return SingleActivator(
    key,
    control: parts.contains('ctrl'),
    alt: parts.contains('alt'),
    shift: parts.contains('shift'),
    meta: parts.contains('meta'),
  );
}

/// Whether two shortcuts are the same keys.
bool sameShortcut(SingleActivator? a, SingleActivator? b) => encodeShortcut(a) == encodeShortcut(b);

/// A menu: commands, separators (null) and submenus.
class CommandMenu {
  const CommandMenu(this.label, this.items);
  final String label;

  /// [Command], [CommandMenu] or null for a separator.
  final List<Object?> items;
}

/// The shortcut for "Cmd" on a Mac and "Ctrl" elsewhere.
SingleActivator mod(LogicalKeyboardKey key, {bool shift = false, bool alt = false}) =>
    SingleActivator(key, meta: isMac, control: !isMac, shift: shift, alt: alt);

String shortcutLabel(SingleActivator a) {
  final parts = <String>[
    if (a.control) isMac ? '⌃' : 'Ctrl+',
    if (a.alt) isMac ? '⌥' : 'Alt+',
    if (a.shift) isMac ? '⇧' : 'Shift+',
    if (a.meta) '⌘',
  ];
  final k = a.trigger;
  final name = switch (k) {
    LogicalKeyboardKey.comma => ',',
    LogicalKeyboardKey.equal => '+',
    LogicalKeyboardKey.minus => '-',
    LogicalKeyboardKey.backquote => '`',
    LogicalKeyboardKey.enter => '⏎',
    LogicalKeyboardKey.backspace => '⌫',
    LogicalKeyboardKey.f2 => 'F2',
    LogicalKeyboardKey.tab => isMac ? '⇥' : 'Tab',
    _ => k.keyLabel.toUpperCase(),
  };
  return parts.join() + name;
}

/// Runs the command whose shortcut matches [event]. Used on Windows and
/// Linux; the macOS menu bar handles its own key equivalents.
bool dispatchShortcut(List<CommandMenu> menus, KeyEvent event) {
  if (event is! KeyDownEvent) return false;
  bool visit(List<Object?> items) {
    for (final it in items) {
      switch (it) {
        case Command(:final shortcut?, :final onSelected?):
          if (shortcut.accepts(event, HardwareKeyboard.instance)) {
            onSelected();
            return true;
          }
        case CommandMenu(:final items):
          if (visit(items)) return true;
      }
    }
    return false;
  }

  for (final m in menus) {
    if (visit(m.items)) return true;
  }
  return false;
}

/// The macOS menu bar, built from the same commands.
class MacMenuBar extends StatelessWidget {
  const MacMenuBar({
    super.key,
    required this.menus,
    required this.onAbout,
    required this.onSettings,
    required this.child,
  });
  final List<CommandMenu> menus;
  final VoidCallback onAbout;
  final VoidCallback onSettings;
  final Widget child;

  List<PlatformMenuItem> _items(List<Object?> items) {
    final groups = <List<PlatformMenuItem>>[[]];
    for (final it in items) {
      switch (it) {
        case null:
          groups.add([]);
        case Command c:
          final label = c.checked == true ? '✓ ${c.label}' : c.label;
          groups.last.add(
            PlatformMenuItem(
              label: c.keyOnly && c.shortcut != null ? '$label  ${shortcutLabel(c.shortcut!)}' : label,
              shortcut: c.keyOnly ? null : c.shortcut,
              onSelected: c.onSelected,
            ),
          );
        case CommandMenu m:
          groups.last.add(PlatformMenu(label: m.label, menus: _items(m.items)));
      }
    }
    return [for (final g in groups.where((g) => g.isNotEmpty)) PlatformMenuItemGroup(members: g)];
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || !Os.isMacOS) return child;
    return PlatformMenuBar(
      menus: [
        PlatformMenu(
          label: 'Halyard',
          menus: [
            PlatformMenuItemGroup(
              members: [PlatformMenuItem(label: 'Halyard 정보', onSelected: onAbout)],
            ),
            PlatformMenuItemGroup(
              members: [
                PlatformMenuItem(
                  label: '설정…',
                  shortcut: const SingleActivator(LogicalKeyboardKey.comma, meta: true),
                  onSelected: onSettings,
                ),
              ],
            ),
            const PlatformMenuItemGroup(
              members: [PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.servicesSubmenu)],
            ),
            const PlatformMenuItemGroup(
              members: [
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hideOtherApplications),
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.showAllApplications),
              ],
            ),
            const PlatformMenuItemGroup(members: [PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit)]),
          ],
        ),
        for (final m in menus) PlatformMenu(label: m.label, menus: _items(m.items)),
        const PlatformMenu(
          label: '창',
          menus: [
            PlatformMenuItemGroup(
              members: [
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.minimizeWindow),
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.zoomWindow),
                PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.toggleFullScreen),
              ],
            ),
            PlatformMenuItemGroup(
              members: [PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.arrangeWindowsInFront)],
            ),
          ],
        ),
      ],
      child: child,
    );
  }
}

/// The menu inside the title bar on Windows and Linux.
class InBarMenu extends StatelessWidget {
  const InBarMenu({super.key, required this.menus});
  final List<CommandMenu> menus;

  List<Widget> _children(BuildContext context, List<Object?> items) {
    final p = Palette.of(context);
    return [
      for (final it in items)
        switch (it) {
          null => const Divider(height: 9),
          Command c => MenuItemButton(
            onPressed: c.onSelected,
            shortcut: c.shortcut,
            leadingIcon: c.checked == null
                ? null
                : c.checked!
                ? const Icon(Icons.check, size: 14)
                : const SizedBox(width: 14),
            child: Text(c.label, style: TextStyle(color: c.danger ? p.red : null)),
          ),
          CommandMenu m => SubmenuButton(menuChildren: _children(context, m.items), child: Text(m.label)),
          _ => const SizedBox.shrink(),
        },
    ];
  }

  @override
  Widget build(BuildContext context) {
    return MenuBar(
      style: const MenuStyle(
        backgroundColor: WidgetStatePropertyAll(Colors.transparent),
        elevation: WidgetStatePropertyAll(0),
        padding: WidgetStatePropertyAll(EdgeInsets.zero),
        shadowColor: WidgetStatePropertyAll(Colors.transparent),
      ),
      children: [
        for (final m in menus)
          SubmenuButton(
            style: const ButtonStyle(
              padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
              minimumSize: WidgetStatePropertyAll(Size(0, 28)),
            ),
            menuChildren: _children(context, m.items),
            child: Text(m.label, style: const TextStyle(fontSize: 13)),
          ),
      ],
    );
  }
}

/// A double click on the title bar's empty part. On a Mac it does what
/// System Settings says (zoom, minimize or nothing: MainFlutterWindow.swift);
/// elsewhere it maximizes the window or restores it.
@visibleForTesting
Future<void> Function() titleBarDoubleClick = _titleBarDoubleClick;

Future<void> _titleBarDoubleClick() async {
  if (!kIsWeb && Os.isMacOS) {
    try {
      await const MethodChannel('remote_cl/window').invokeMethod('titleBarDoubleClick');
      return;
    } on MissingPluginException {
      // An older runner: fall through.
    }
  }
  if (await windowManager.isMaximized()) {
    await windowManager.unmaximize();
  } else {
    await windowManager.maximize();
  }
}

/// The app's title bar: drag to move, double-click to maximize, window
/// buttons on Windows and Linux, room for the traffic lights on a Mac.
class TitleBar extends StatefulWidget {
  const TitleBar({super.key, this.menus = const [], this.center, this.leading = const [], this.trailing = const []});
  final List<CommandMenu> menus;
  final Widget? center;

  /// At the left edge, right after the macOS window buttons: what acts on
  /// the left of the window (the sidebar).
  final List<Widget> leading;
  final List<Widget> trailing;

  @override
  State<TitleBar> createState() => _TitleBarState();
}

class _TitleBarState extends State<TitleBar> with WindowListener {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    if (isDesktop) {
      windowManager.addListener(this);
      windowManager.isMaximized().then((m) {
        if (mounted) setState(() => _maximized = m);
      });
    }
  }

  @override
  void dispose() {
    if (isDesktop) windowManager.removeListener(this);
    super.dispose();
  }

  // The bar's last press, to tell a double click: two presses of the
  // primary button close in time and on (nearly) the same spot. Flutter's
  // double tap lets the second land 100 px away, so quick presses on the
  // gaps between the bar's buttons resized the window.
  Duration? _lastDownAt;
  Offset? _lastDownPos;

  void _barPointerDown(PointerDownEvent e) {
    if (e.buttons != kPrimaryButton) return;
    final at = _lastDownAt, pos = _lastDownPos;
    if (at != null && pos != null && e.timeStamp - at <= kDoubleTapTimeout && (e.position - pos).distance <= 4) {
      _lastDownAt = _lastDownPos = null;
      unawaited(titleBarDoubleClick());
      return;
    }
    _lastDownAt = e.timeStamp;
    _lastDownPos = e.position;
  }

  @override
  void onWindowMaximize() => setState(() => _maximized = true);
  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final mac = !kIsWeb && Os.isMacOS;
    final desktop = isDesktop;
    final brightness = Theme.of(context).brightness;
    final row = Row(
      children: [
        // macOS draws the traffic lights over this space.
        SizedBox(width: mac ? 84 : 8),
        ...widget.leading,
        const SizedBox(width: 4),
        Icon(Icons.terminal_rounded, size: 15, color: p.accent),
        const SizedBox(width: 6),
        if (!mac && desktop && widget.menus.isNotEmpty) InBarMenu(menus: widget.menus),
        const SizedBox(width: 10),
        Expanded(child: widget.center ?? const SizedBox()),
        ...widget.trailing,
        if (!mac && desktop) ...[
          const SizedBox(width: 6),
          SizedBox(
            width: 46 * 3,
            height: titleBarHeight,
            child: Row(
              children: [
                Expanded(
                  child: WindowCaptionButton.minimize(brightness: brightness, onPressed: windowManager.minimize),
                ),
                Expanded(
                  child: _maximized
                      ? WindowCaptionButton.unmaximize(brightness: brightness, onPressed: windowManager.unmaximize)
                      : WindowCaptionButton.maximize(brightness: brightness, onPressed: windowManager.maximize),
                ),
                Expanded(
                  child: WindowCaptionButton.close(brightness: brightness, onPressed: windowManager.close),
                ),
              ],
            ),
          ),
        ] else
          const SizedBox(width: 10),
      ],
    );
    // A Material, not a coloured box, so the ink of the buttons on the
    // bar shows over its fill.
    return Material(
      color: p.panel,
      child: Container(
        height: titleBarHeight,
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: p.border)),
        ),
        // Only a real desktop window can be dragged; a tablet just shows the
        // bar. The drag and double-click area lies under the bar's controls,
        // not around them: wrapped around them (DragToMoveArea), its
        // double-click recognizer made every button wait to see whether a
        // second click came.
        child: desktop
            ? Stack(
                fit: StackFit.expand,
                children: [
                  Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: _barPointerDown,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (_) => windowManager.startDragging(),
                    ),
                  ),
                  row,
                ],
              )
            : row,
      ),
    );
  }
}

/// [bar] for a page that covers the whole window: on a desktop the window has
/// no system title bar, so the app's goes above it, keeping [bar]'s buttons
/// clear of the macOS window buttons.
PreferredSizeWidget belowTitleBar(PreferredSizeWidget bar) {
  if (!isDesktop) return bar;
  return PreferredSize(
    preferredSize: Size.fromHeight(titleBarHeight + bar.preferredSize.height),
    child: Column(
      children: [
        const TitleBar(),
        Expanded(child: bar),
      ],
    ),
  );
}

/// Opens [child] as an in-window panel, the desktop way to show what a
/// phone shows as a full-screen page.
Future<T?> showPanel<T>(BuildContext context, Widget child, {double width = 760, double height = 640}) {
  if (!isDesktop) {
    return Navigator.push<T>(context, MaterialPageRoute(builder: (_) => child));
  }
  return showAppDialog<T>(
    context: context,
    builder: (context) {
      final size = MediaQuery.sizeOf(context);
      return Dialog(
        insetPadding: const EdgeInsets.all(24),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(width: width, height: height > size.height - 48 ? size.height - 48 : height, child: child),
      );
    },
  );
}

/// Header for a panel opened with [showPanel] (or the app bar on a phone).
class PanelHeader extends StatelessWidget implements PreferredSizeWidget {
  const PanelHeader({super.key, required this.title, this.actions = const [], this.onBack});
  final String title;
  final List<Widget> actions;

  /// What the app bar's back button does on a phone, for a panel whose
  /// system back does something else first (goes up a folder).
  final VoidCallback? onBack;

  @override
  Size get preferredSize => const Size.fromHeight(52);

  @override
  Widget build(BuildContext context) {
    if (!isDesktop) {
      final route = ModalRoute.of(context);
      return AppBar(
        title: Text(title),
        actions: actions,
        // Only where the app bar would have had a back button anyway.
        leading: onBack != null && (route?.impliesAppBarDismissal ?? false)
            ? (route is PageRoute && route.fullscreenDialog
                  ? CloseButton(onPressed: onBack)
                  : BackButton(onPressed: onBack))
            : null,
      );
    }
    final p = Palette.of(context);
    return Container(
      height: 52,
      padding: const EdgeInsets.only(left: 20, right: 10),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Tooltip(
              message: title,
              waitDuration: rowTooltipWait,
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
            ),
          ),
          ...actions,
          IconBtn(icon: Icons.close, tooltip: '닫기 (Esc)', onPressed: () => Navigator.maybePop(context)),
        ],
      ),
    );
  }
}

/// The edge between two panes: drag it to resize one, double-click to put
/// it back. A thin line in a wider grip.
class PaneResizer extends StatefulWidget {
  const PaneResizer({
    super.key,
    required this.onDrag,
    required this.onEnd,
    required this.onReset,
    this.axis = Axis.horizontal,
    this.onDragTo,
  });

  /// How far the pointer moved right (down, for [Axis.vertical]) since the
  /// last call.
  final ValueChanged<double> onDrag;

  /// Where the pointer is now, in global coordinates; called along with
  /// [onDrag], for panes that follow the pointer rather than its moves.
  final ValueChanged<Offset>? onDragTo;
  final VoidCallback onEnd;
  final VoidCallback onReset;

  /// The direction the panes on either side lie in.
  final Axis axis;

  @override
  State<PaneResizer> createState() => _PaneResizerState();
}

class _PaneResizerState extends State<PaneResizer> {
  bool _hover = false, _dragging = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final active = _hover || _dragging;
    final h = widget.axis == Axis.horizontal;
    void start(DragStartDetails _) => setState(() => _dragging = true);
    void end(DragEndDetails _) {
      setState(() => _dragging = false);
      widget.onEnd();
    }

    return MouseRegion(
      cursor: h ? SystemMouseCursors.resizeColumn : SystemMouseCursors.resizeRow,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: h ? start : null,
        onHorizontalDragUpdate: h
            ? (d) {
                widget.onDrag(d.delta.dx);
                widget.onDragTo?.call(d.globalPosition);
              }
            : null,
        onHorizontalDragEnd: h ? end : null,
        onVerticalDragStart: h ? null : start,
        onVerticalDragUpdate: h ? null : (d) => widget.onDrag(d.delta.dy),
        onVerticalDragEnd: h ? null : end,
        onDoubleTap: widget.onReset,
        child: SizedBox(
          width: h ? 5 : null,
          height: h ? null : 5,
          child: Center(
            child: Container(
              width: h ? (active ? 2 : 1) : null,
              height: h ? null : (active ? 2 : 1),
              color: active ? p.accent : p.border,
            ),
          ),
        ),
      ),
    );
  }
}
