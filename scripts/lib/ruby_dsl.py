"""Shared lightweight Ruby DSL line scanning utilities for Formula and Cask files."""

import re


def strip_quotes_and_comments(line_text):
    """Strip quoted string literals and trailing Ruby comments from a line."""
    out = []
    i = 0
    n = len(line_text)
    in_quote = None
    while i < n:
        ch = line_text[i]
        if in_quote:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_quote:
                in_quote = None
            i += 1
            continue
        if ch == "#":
            break
        if ch in ('"', "'"):
            in_quote = ch
            out.append(" ")
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def iter_active_lines(lines, skip_blocks=("on_linux", "on_arm", "head", "test")):
    """Yield non-empty, non-comment lines outside indentation-matched skipped Ruby blocks."""
    block_pat = re.compile(
        r"^[ \t]*(?:" + "|".join(re.escape(b) for b in skip_blocks) + r")\s+do\b"
    )
    skip_indent = None
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent_m = re.match(r"^([ \t]*)", line)
        indent = indent_m.group(1) if indent_m else ""
        if skip_indent is not None:
            if indent == skip_indent and re.match(r"^[ \t]*end\b", line):
                skip_indent = None
            continue
        if block_pat.match(line) and not re.search(r"\bend\s*$", stripped):
            skip_indent = indent
            continue
        yield line
