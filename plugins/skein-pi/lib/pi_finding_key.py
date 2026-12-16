"""Python port of ``scripts/finding-key.sh``.

Pi has no ``scripts/`` directory to bundle ``finding-key.sh`` into, so the key
hash is ported here and a test pins byte-equality with the shell version. Both
the findings report (``pi_findings``) and the fixer-claim validator
(``review_gauntlet``) import it, as the shell mirrors share the one script.
"""

from __future__ import annotations

import hashlib
import re

# jq's Oniguruma ``\s`` is Unicode-aware (matches NBSP, U+2003, U+0085, ...)
# and Python's ``str`` ``\s`` also covers U+001C-U+001F, which jq does not.
_JQ_SPACE = re.compile(r"[\t\n\x0b\x0c\r \x85\xa0  -     　]+")
_HIGH_SURROGATES = re.compile("[\ud800-\udbff]")
_LOW_SURROGATES = re.compile("[\udc00-\udfff]")


def _ascii_lower(text: str) -> str:
    return "".join(c.lower() if "A" <= c <= "Z" else c for c in text)


def finding_key(file: object, line: object, category: object, summary: object):
    """Port of ``scripts/finding-key.sh`` for one finding.

    ``line`` is accepted and ignored, as in the shell version. Returns the
    40-hex sha1, or ``None`` where the shell emits no key: a present
    non-string ``file``/``category``/``summary`` (``None`` means absent and
    defaults to ``""``), a lone high surrogate in any of them, or all three
    empty after normalisation.
    """
    del line
    fields = (file, category, summary)
    if any(value is not None and not isinstance(value, str) for value in fields):
        return None
    # json.loads keeps a lone surrogate escape. jq 1.8 rejects a line holding
    # a lone high surrogate, so the shell emits no key, and turns a lone low
    # one into U+FFFD. A valid pair never survives json.loads as surrogates.
    if any(value and _HIGH_SURROGATES.search(value) for value in fields):
        return None
    file_text = file or ""
    category_text = _ascii_lower(category or "")
    summary_text = _JQ_SPACE.sub(" ", _ascii_lower(summary or ""))
    summary_text = summary_text.removeprefix(" ").removesuffix(" ")
    if not (file_text or category_text or summary_text):
        return None
    parts = [
        _LOW_SURROGATES.sub("\ufffd", text).encode("utf-8")
        for text in (file_text, category_text, summary_text)
    ]
    pre_image = b"\x1f".join(str(len(part)).encode() + b":" + part for part in parts)
    return hashlib.sha1(pre_image, usedforsecurity=False).hexdigest()


def _holds_lone_high_surrogate(value: object) -> bool:
    """Whether any string in ``value``, key or value at any depth, holds a
    lone high surrogate. Iterative, so a deeply nested row cannot exhaust
    the recursion limit."""
    stack = [value]
    while stack:
        item = stack.pop()
        if isinstance(item, str):
            if _HIGH_SURROGATES.search(item):
                return True
        elif isinstance(item, dict):
            stack.extend(item.keys())
            stack.extend(item.values())
        elif isinstance(item, list):
            stack.extend(item)
    return False


def row_key(row: object):
    """``finding_key`` for one finding row, read as ``finding-key.sh`` reads
    its JSONL line. jq rejects the whole line when any string in it holds a
    lone high surrogate, ``line`` and ``evidence`` included, so such a row,
    like a non-object, gets ``None``."""
    if not isinstance(row, dict) or _holds_lone_high_surrogate(row):
        return None
    return finding_key(
        row.get("file"), row.get("line"), row.get("category"), row.get("summary")
    )
