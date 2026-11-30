import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:xterm/src/core/mouse/button.dart';
import 'package:xterm/src/core/mouse/button_state.dart';
import 'package:xterm/src/core/mouse/mode.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/terminal_view.dart';
import 'package:xterm/src/ui/controller.dart';
import 'package:xterm/src/ui/gesture/gesture_detector.dart';
import 'package:xterm/src/ui/pointer_input.dart';
import 'package:xterm/src/ui/render.dart';

class TerminalGestureHandler extends StatefulWidget {
  const TerminalGestureHandler({
    super.key,
    required this.terminalView,
    required this.terminalController,
    this.child,
    this.onTapUp,
    this.onSingleTapUp,
    this.onTapDown,
    this.onSecondaryTapDown,
    this.onSecondaryTapUp,
    this.onTertiaryTapDown,
    this.onTertiaryTapUp,
    this.readOnly = false,
  });

  final TerminalViewState terminalView;

  final TerminalController terminalController;

  final Widget? child;

  final GestureTapUpCallback? onTapUp;

  final GestureTapUpCallback? onSingleTapUp;

  final GestureTapDownCallback? onTapDown;

  final GestureTapDownCallback? onSecondaryTapDown;

  final GestureTapUpCallback? onSecondaryTapUp;

  final GestureTapDownCallback? onTertiaryTapDown;

  final GestureTapUpCallback? onTertiaryTapUp;

  final bool readOnly;

  @override
  State<TerminalGestureHandler> createState() => _TerminalGestureHandlerState();
}

class _TerminalGestureHandlerState extends State<TerminalGestureHandler> {
  TerminalViewState get terminalView => widget.terminalView;

  RenderTerminal get renderTerminal => terminalView.renderTerminal;

  DragStartDetails? _lastDragStartDetails;

  LongPressStartDetails? _lastLongPressStartDetails;

  @override
  Widget build(BuildContext context) {
    return TerminalGestureDetector(
      child: widget.child,
      onTapUp: widget.onTapUp,
      onSingleTapUp: onSingleTapUp,
      onTapDown: onTapDown,
      onSecondaryTapDown: onSecondaryTapDown,
      onSecondaryTapUp: onSecondaryTapUp,
      onTertiaryTapDown: onTertiaryTapDown,
      onTertiaryTapUp: onTertiaryTapUp,
      onLongPressStart: onLongPressStart,
      onLongPressMoveUpdate: onLongPressMoveUpdate,
      // onLongPressUp: onLongPressUp,
      onDragStart: onDragStart,
      onDragUpdate: onDragUpdate,
      onDragEnd: onDragEnd,
      onDoubleTapDown: onDoubleTapDown,
    );
  }

  // remote-cl patch: Shift (or Option/Alt) keeps the mouse to the terminal
  // when the program tracks it, for selecting, as xterm and iTerm do.
  bool get _forceLocal => HardwareKeyboard.instance.isShiftPressed || HardwareKeyboard.instance.isAltPressed;

  bool get _shouldSendTapEvent =>
      !widget.readOnly &&
      !_forceLocal &&
      widget.terminalController.shouldSendPointerInput(PointerInput.tap);

  /// The program takes drags, and this one is its.
  bool _reportingDrag = false;
  Offset? _dragAt;
  CellOffset? _lastMotion;

  // Triple clicks: when and where the last clicks were.
  DateTime? _lastTap;
  Offset? _lastTapAt;
  int _taps = 0;

  bool _tapDown(
    GestureTapDownCallback? callback,
    TapDownDetails details,
    TerminalMouseButton button, {
    bool forceCallback = false,
  }) {
    // Check if the terminal should and can handle the tap down event.
    var handled = false;
    if (_shouldSendTapEvent) {
      handled = renderTerminal.mouseEvent(
        button,
        TerminalMouseButtonState.down,
        details.localPosition,
      );
    }
    // If the event was not handled by the terminal, use the supplied callback.
    if (!handled || forceCallback) {
      callback?.call(details);
    }
    return handled;
  }

  void _tapUp(
    GestureTapUpCallback? callback,
    TapUpDetails details,
    TerminalMouseButton button, {
    bool forceCallback = false,
  }) {
    // Check if the terminal should and can handle the tap up event.
    var handled = false;
    if (_shouldSendTapEvent) {
      handled = renderTerminal.mouseEvent(
        button,
        TerminalMouseButtonState.up,
        details.localPosition,
      );
    }
    // If the event was not handled by the terminal, use the supplied callback.
    if (!handled || forceCallback) {
      callback?.call(details);
    }
  }

  void onTapDown(TapDownDetails details) {
    final before = widget.terminalController.selection;
    final now = DateTime.now();
    final near = _lastTapAt != null && (details.localPosition - _lastTapAt!).distance < 8;
    _taps = (_lastTap != null && now.difference(_lastTap!) < const Duration(milliseconds: 500) && near) ? _taps + 1 : 1;
    _lastTap = now;
    _lastTapAt = details.localPosition;
    final programHasClicks = _shouldSendTapEvent && widget.terminalView.widget.terminal.mouseMode != MouseMode.none;
    // onTapDown is special, as it will always call the supplied callback.
    // The TerminalView depends on it to bring the terminal into focus (and
    // it clears the selection).
    _pressed = _tapDown(
      widget.onTapDown,
      details,
      TerminalMouseButton.left,
      forceCallback: true,
    );
    // Then: a third click close in time and place selects the line;
    // Shift-click extends the selection there was.
    if (_taps >= 3 && !programHasClicks) {
      renderTerminal.selectLine(details.localPosition);
    } else if (HardwareKeyboard.instance.isShiftPressed && details.kind == PointerDeviceKind.mouse) {
      renderTerminal.extendSelection(details.localPosition, from: before);
    }
  }

  /// A press was reported to the program, its release not yet.
  bool _pressed = false;

  void onSingleTapUp(TapUpDetails details) {
    _pressed = false;
    _tapUp(widget.onSingleTapUp, details, TerminalMouseButton.left);
  }

  void onSecondaryTapDown(TapDownDetails details) {
    _tapDown(widget.onSecondaryTapDown, details, TerminalMouseButton.right);
  }

  void onSecondaryTapUp(TapUpDetails details) {
    _tapUp(widget.onSecondaryTapUp, details, TerminalMouseButton.right);
  }

  void onTertiaryTapDown(TapDownDetails details) {
    _tapDown(widget.onTertiaryTapDown, details, TerminalMouseButton.middle);
  }

  void onTertiaryTapUp(TapUpDetails details) {
    _tapUp(widget.onTertiaryTapUp, details, TerminalMouseButton.middle);
  }

  void onDoubleTapDown(TapDownDetails details) {
    // A program tracking the mouse has the clicks.
    if (_shouldSendTapEvent && widget.terminalView.widget.terminal.mouseMode != MouseMode.none) return;
    renderTerminal.selectWord(details.localPosition);
  }

  void onLongPressStart(LongPressStartDetails details) {
    _lastLongPressStartDetails = details;
    renderTerminal.selectWord(details.localPosition);
  }

  void onLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    renderTerminal.selectWord(
      _lastLongPressStartDetails!.localPosition,
      details.localPosition,
    );
  }

  // void onLongPressUp() {}

  void onDragStart(DragStartDetails details) {
    _lastDragStartDetails = details;
    // A program that takes drags gets this one (its own selection, say),
    // unless Shift or Option keeps it to the terminal.
    final terminal = widget.terminalView.widget.terminal;
    if (details.kind == PointerDeviceKind.mouse && !widget.readOnly && !_forceLocal && terminal.reportsDrags) {
      _reportingDrag = true;
      _dragAt = details.localPosition;
      _lastMotion = renderTerminal.viewportCell(details.localPosition);
      // A drag quick off the mark cancels the tap before its press went out.
      if (!_pressed) {
        renderTerminal.mouseEvent(TerminalMouseButton.left, TerminalMouseButtonState.down, details.localPosition);
        _pressed = true;
      }
      return;
    }
    _reportingDrag = false;

    details.kind == PointerDeviceKind.mouse
        ? renderTerminal.selectCharacters(details.localPosition)
        : renderTerminal.selectWord(details.localPosition);
  }

  void onDragUpdate(DragUpdateDetails details) {
    if (_reportingDrag) {
      _dragAt = details.localPosition;
      final cell = renderTerminal.viewportCell(details.localPosition);
      if (cell != _lastMotion) {
        _lastMotion = cell;
        renderTerminal.mouseMotion(details.localPosition, button: TerminalMouseButton.left);
      }
      return;
    }
    renderTerminal.selectCharacters(
      _lastDragStartDetails!.localPosition,
      details.localPosition,
    );
  }

  void onDragEnd(DragEndDetails details) {
    if (!_reportingDrag) return;
    _reportingDrag = false;
    _pressed = false;
    // The tap that began it was cancelled by the drag: its release is
    // reported here.
    renderTerminal.mouseEvent(TerminalMouseButton.left, TerminalMouseButtonState.up, _dragAt ?? Offset.zero);
  }
}
