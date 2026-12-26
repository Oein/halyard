#!/usr/bin/env python3
import json
import sys
from pathlib import Path

query = str(json.load(sys.stdin).get("query", "")).casefold()
root = Path.home() / "Pjs"
items = []
for category in sorted(root.glob("*")):
    if category.is_symlink() or not category.is_dir() or category.name.startswith("."):
        continue
    for project in sorted(category.glob("*")):
        title = str(project.relative_to(root))
        if project.name.startswith(".") or project.is_symlink() or not project.is_dir():
            continue
        if query in title.casefold():
            items.append({"type": "project", "title": title, "path": str(project)})
            if len(items) == 50:
                break
    if len(items) == 50:
        break
print(json.dumps({"children": items or [{"type": "text", "text": "검색 결과 없음"}]}))
