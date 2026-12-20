/// [items] with those named in [order] first, in that order; the rest follow
/// as they were.
List<T> orderedBy<T>(Iterable<T> items, List<String> order, String Function(T item) id) {
  final left = items.toList();
  final first = <T>[];
  for (final want in order) {
    final i = left.indexWhere((x) => id(x) == want);
    if (i >= 0) first.add(left.removeAt(i));
  }
  return [...first, ...left];
}

/// The order to keep once the ids of [ids] were put in that order: those of
/// [saved] not among them (an account turned off, an agent not installed)
/// keep their place.
List<String> reordered(List<String> saved, List<String> ids) {
  final moved = ids.toSet();
  final queue = [...ids];
  return [
    for (final id in saved)
      if (!moved.contains(id)) id else queue.removeAt(0),
    ...queue,
  ];
}
