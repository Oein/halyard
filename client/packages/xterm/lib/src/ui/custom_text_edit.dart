import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class CustomTextEdit extends StatefulWidget {
  CustomTextEdit({
    super.key,
    required this.child,
    required this.onInsert,
    required this.onDelete,
    required this.onComposing,
    required this.onAction,
    required this.onKeyEvent,
    required this.focusNode,
    this.autofocus = false,
    this.readOnly = false,
    // this.initEditingState = TextEditingValue.empty,
    this.inputType = TextInputType.text,
    this.inputAction = TextInputAction.newline,
    this.keyboardAppearance = Brightness.light,
    this.deleteDetection = false,
  });

  final Widget child;

  final void Function(String) onInsert;

  final void Function() onDelete;

  final void Function(String?) onComposing;

  final void Function(TextInputAction) onAction;

  final KeyEventResult Function(FocusNode, KeyEvent) onKeyEvent;

  final FocusNode focusNode;

  final bool autofocus;

  final bool readOnly;

  final TextInputType inputType;

  final TextInputAction inputAction;

  final Brightness keyboardAppearance;

  final bool deleteDetection;

  @override
  CustomTextEditState createState() => CustomTextEditState();
}

class CustomTextEditState extends State<CustomTextEdit> with TextInputClient {
  TextInputConnection? _connection;

  @override
  void initState() {
    widget.focusNode.addListener(_onFocusChange);
    super.initState();
  }

  @override
  void didUpdateWidget(CustomTextEdit oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.focusNode != oldWidget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChange);
      widget.focusNode.addListener(_onFocusChange);
    }

    if (!_shouldCreateInputConnection) {
      _closeInputConnectionIfNeeded();
    } else {
      if (oldWidget.readOnly && widget.focusNode.hasFocus) {
        _openInputConnection();
      }
    }
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_onFocusChange);
    _closeInputConnectionIfNeeded();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onKeyEvent: _onKeyEvent,
      child: widget.child,
    );
  }

  bool get hasInputConnection => _connection != null && _connection!.attached;

  void requestKeyboard() {
    if (widget.focusNode.hasFocus) {
      _openInputConnection();
    } else {
      widget.focusNode.requestFocus();
    }
  }

  void closeKeyboard() {
    if (hasInputConnection) {
      _connection?.close();
    }
  }

  // remote-cl patch: keys the terminal takes itself (Backspace, arrows,
  // Enter, Ctrl-C) never reach the platform's field, which so kept text
  // the terminal had already deleted; a later edit diffed against it sent
  // a deleted character again (type, delete it all, type: the last
  // character came back). The field starts over whenever the terminal
  // takes a key. An update still on its way from before that, carrying
  // the old text, is not taken as typing.
  String? _resetFrom;
  DateTime? _resetAt;

  /// Empties the field after the terminal took a key itself; nothing while
  /// a composition is under way (the IME has that key).
  void resetEditing() {
    if (!_currentEditingState.composing.isCollapsed) return;
    final init = _initEditingState;
    if (_seen == init.text) return;
    _resetFrom = _seen;
    _resetAt = DateTime.now();
    _seen = init.text;
    _currentEditingState = init;
    _connection?.setEditingState(init);
  }

  void setEditingState(TextEditingValue value) {
    _currentEditingState = value;
    _seen = value.text;
    _connection?.setEditingState(value);
  }

  void setEditableRect(Rect rect, Rect caretRect) {
    if (!hasInputConnection) {
      return;
    }

    _connection?.setEditableSizeAndTransform(
      rect.size,
      Matrix4.translationValues(0, 0, 0),
    );

    _connection?.setCaretRect(caretRect);
  }

  void _onFocusChange() {
    _openOrCloseInputConnectionIfNeeded();
  }

  KeyEventResult _onKeyEvent(FocusNode focusNode, KeyEvent event) {
    if (_currentEditingState.composing.isCollapsed) {
      return widget.onKeyEvent(focusNode, event);
    }

    return KeyEventResult.skipRemainingHandlers;
  }

  void _openOrCloseInputConnectionIfNeeded() {
    if (widget.focusNode.hasFocus && widget.focusNode.consumeKeyboardToken()) {
      _openInputConnection();
    } else if (!widget.focusNode.hasFocus) {
      _closeInputConnectionIfNeeded();
    }
  }

  bool get _shouldCreateInputConnection => kIsWeb || !widget.readOnly;

  void _openInputConnection() {
    if (!_shouldCreateInputConnection) {
      return;
    }

    if (hasInputConnection) {
      _connection!.show();
    } else {
      final config = TextInputConfiguration(
        inputType: widget.inputType,
        inputAction: widget.inputAction,
        keyboardAppearance: widget.keyboardAppearance,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        // iOS would turn quotes curly and "--" into a dash.
        smartQuotesType: SmartQuotesType.disabled,
        smartDashesType: SmartDashesType.disabled,
      );

      _connection = TextInput.attach(this, config);

      _connection!.show();

      // setEditableRect(Rect.zero, Rect.zero);

      _seen = _initEditingState.text;
      _connection!.setEditingState(_initEditingState);
    }
  }

  void _closeInputConnectionIfNeeded() {
    if (_connection != null && _connection!.attached) {
      _connection!.close();
      _connection = null;
    }
  }

  TextEditingValue get _initEditingState => widget.deleteDetection
      ? const TextEditingValue(
          text: '  ',
          selection: TextSelection.collapsed(offset: 2),
        )
      : const TextEditingValue(
          text: '',
          selection: TextSelection.collapsed(offset: 0),
        );

  late var _currentEditingState = _initEditingState.copyWith();

  // remote-cl patch: the text the platform has reported so far. Upstream
  // diffed every update against the initial value and reset the field after
  // each character; an update that arrived before the reset took effect still
  // held the previous characters and sent them again (fast typing doubled
  // letters, so IME input such as Korean had to be turned off). Diffing
  // against the last update and resetting only occasionally avoids that.
  late String _seen = _initEditingState.text;

  @override
  TextEditingValue? get currentTextEditingValue {
    return _currentEditingState;
  }

  @override
  AutofillScope? get currentAutofillScope {
    return null;
  }

  @override
  void updateEditingValue(TextEditingValue value) {
    if (_resetFrom != null) {
      final stale =
          value.text == _resetFrom && DateTime.now().difference(_resetAt!) < const Duration(milliseconds: 150);
      _resetFrom = null;
      if (stale) {
        _connection?.setEditingState(_initEditingState);
        return;
      }
    }
    _currentEditingState = value;

    // While a syllable is being composed, what comes before it is done:
    // that goes out now, the syllable when it is finished. iOS keeps the
    // last syllable marked until the next one starts (or longer), so
    // waiting for no composition at all held Korean back.
    if (!value.composing.isCollapsed && value.composing.isValid) {
      widget.onComposing(value.composing.textInside(value.text));
      _sendChange(value.text.substring(0, value.composing.start));
      return;
    }

    widget.onComposing(null);
    _sendChange(value.text);

    // Start over only when the field has grown long, or when deletions have
    // used up the placeholder that makes the next backspace detectable.
    final text = value.text;
    final init = _initEditingState;
    if (text.length > 256 || (widget.deleteDetection && text.length < init.text.length)) {
      _seen = init.text;
      _connection?.setEditingState(init);
    }
  }

  /// Sends what changed from the text seen last to [text]: what was added,
  /// or a backspace for each character taken away.
  void _sendChange(String text) {
    if (text.startsWith(_seen)) {
      final delta = text.substring(_seen.length);
      if (delta.isNotEmpty) widget.onInsert(delta);
    } else if (_seen.startsWith(text)) {
      for (var i = text.length; i < _seen.length; i++) {
        widget.onDelete();
      }
    } else {
      // Replaced text: delete back to the common prefix, then type the rest.
      var common = 0;
      while (common < text.length && common < _seen.length && text[common] == _seen[common]) {
        common++;
      }
      for (var i = common; i < _seen.length; i++) {
        widget.onDelete();
      }
      if (common < text.length) widget.onInsert(text.substring(common));
    }
    _seen = text;
  }

  @override
  void performAction(TextInputAction action) {
    // print('performAction $action');
    widget.onAction(action);
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {
    // print('updateFloatingCursor $point');
  }

  @override
  void showAutocorrectionPromptRect(int start, int end) {
    // print('showAutocorrectionPromptRect');
  }

  @override
  void connectionClosed() {
    // print('connectionClosed');
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {
    // print('performPrivateCommand $action');
  }

  @override
  void insertTextPlaceholder(Size size) {
    // print('insertTextPlaceholder');
  }

  @override
  void removeTextPlaceholder() {
    // print('removeTextPlaceholder');
  }

  @override
  void showToolbar() {
    // print('showToolbar');
  }
}
