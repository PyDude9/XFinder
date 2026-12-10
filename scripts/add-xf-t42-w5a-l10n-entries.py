#!/usr/bin/env python3
"""XF-T42-W5a: Archives-as-Folders context menu & Quick Look copy. ADD-ONLY.

Idempotent, ADD-ONLY: an existing key is never rewritten; a key that exists with different English/scope stops
the script and writes nothing. Appends at the end of `entries` without re-sorting existing keys.
"""
from __future__ import annotations
import json
import sys
from pathlib import Path

STORE = Path(__file__).resolve().parent.parent / "XFinder/Resources/L10n.strings.json"
S, F = "sentence", "fragment"

ENTRIES: dict[str, tuple[str, str]] = {
    "Duyệt nội dung tệp nén": ("Browse Archive Contents", S),
    "Mở bằng ứng dụng mặc định": ("Open with Default App", S),
    "Chọn một tệp trong tệp nén để xem nhanh": ("Select a file inside the archive to Quick Look", S),
    "Không xem trước được mục trong tệp nén": ("Could not preview this archive item", S),
    "Không giải nén được mục đã chọn": ("Could not extract the selected item", S),
}


def main() -> int:
    data = json.loads(STORE.read_text(encoding="utf-8"))
    entries = data["entries"]
    conflicts = [
        (k, entries[k], en, scope)
        for k, (en, scope) in ENTRIES.items()
        if k in entries and entries[k] != {"en": en, "scope": scope}
    ]
    if conflicts:
        for key, current, en, scope in conflicts:
            print(f"CONFLICT {key!r}: {current!r}, wanted en={en!r} scope={scope!r}")
        return 1

    added = 0
    for key, (en, scope) in ENTRIES.items():
        if key not in entries:
            entries[key] = {"en": en, "scope": scope}
            added += 1

    if added > 0:
        STORE.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"added {added}, already present {len(ENTRIES) - added}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
