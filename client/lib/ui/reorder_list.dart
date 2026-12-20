// A short list inside a settings card whose rows are dragged by a handle.
import 'package:flutter/material.dart';

import 'theme.dart';

class ReorderList extends StatelessWidget {
  const ReorderList({super.key, required this.ids, required this.onOrder, required this.itemBuilder});

  /// What the rows are, in the order shown.
  final List<String> ids;

  /// The ids in their new order, once a row is dropped elsewhere.
  final ValueChanged<List<String>> onOrder;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) => ReorderableListView.builder(
    shrinkWrap: true,
    physics: const NeverScrollableScrollPhysics(),
    buildDefaultDragHandles: false,
    itemCount: ids.length,
    itemBuilder: (context, i) => KeyedSubtree(key: ValueKey(ids[i]), child: itemBuilder(context, i)),
    onReorderItem: (from, to) {
      final next = [...ids];
      next.insert(to, next.removeAt(from));
      onOrder(next);
    },
  );
}

/// What a row of a [ReorderList] is dragged by.
class DragHandle extends StatelessWidget {
  const DragHandle({super.key, required this.index, required this.name});
  final int index;
  final String name;

  @override
  Widget build(BuildContext context) => ReorderableDragStartListener(
    index: index,
    child: MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Icon(Icons.drag_handle, size: 18, color: Palette.of(context).muted, semanticLabel: '$name 순서 바꾸기'),
      ),
    ),
  );
}
