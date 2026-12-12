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


_CLASS_START_RE = re.compile(r"^([ \t]*)class\s+\S+\s*<\s*Formula\b")
_SKIP_BLOCK_RE = re.compile(
    r"^[ \t]*(?:def\s+|(?:head|livecheck|resource|fails_with|patch|test|caveats|service)\b"
    r".*\bdo(?:\s*\|[^|]*\|)?\s*(?:#.*)?$)"
)
_BOTTLE_BLOCK_RE = re.compile(r"^([ \t]*)bottle\s+do(?:\s*\|[^|]*\|)?(?:\s|$)")
_NO_AUTOBUMP_RE = re.compile(r"^[ \t]*no_autobump!(?:\s|\(|$)")


_ENDLESS_DEF_RE = re.compile(
    r"^[ \t]*def\s+(?:self\.)?[A-Za-z_]\w*[!?=]?"
    r"(?:\([^)]*\)\s*|\s+)=\s*(?!=)(?:\S|$)"
)
_HEREDOC_AT_POS_RE = re.compile(r"<<[~-]?(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1(?![A-Za-z0-9_])")
_CLASS_INNER_OPEN_RE = re.compile(
    r"^(?:[ \t]*|[ \t]*\S+\s*=\s*)(?:if|unless|case|begin|while|until|for|class|module)\b"
)
_DO_BLOCK_OPEN_RE = re.compile(r"(?:^|[\s;])do(?:\s*\|[^|]*\|)?(?=\s|$)")
_INLINE_END_RE = re.compile(r"(?<![:.@])\bend\b")


def find_heredoc_delimiter(line_text):
    """Return the heredoc delimiter opened on line_text outside quotes/comments, or None."""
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
            i += 1
            continue
        if ch == "<" and i + 1 < n and line_text[i + 1] == "<":
            if i == 0 or line_text[i - 1] in " \t(=,[+":
                m = _HEREDOC_AT_POS_RE.match(line_text, i)
                if m:
                    return m.group(2)
        i += 1
    return None


def _block_has_root_url_prefix(block_lines, prefix):
    pat = re.compile(r'\broot_url\s+["\']' + re.escape(prefix))
    for raw_line in block_lines:
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        code = re.sub(r"\s+#.*$", "", raw_line)
        if pat.search(code):
            return True
    return False


def strip_bottle_blocks(content, preserve_root_url_prefix=None, strip_no_autobump=False):
    """Strip class-level `bottle do ... end` blocks (and optionally `no_autobump!`) from a Formula."""
    lines = content.splitlines(keepends=True)
    out = []
    in_class = False
    class_indent = ""
    class_block_depth = 0
    skip_indent = None
    heredoc_end = None
    collapse_blank = False
    i = 0
    n = len(lines)

    while i < n:
        line = lines[i]
        stripped = line.strip()
        indent_m = re.match(r"^([ \t]*)", line)
        indent = indent_m.group(1) if indent_m else ""

        if not in_class:
            out.append(line)
            m_cls = _CLASS_START_RE.match(line)
            if m_cls:
                in_class = True
                class_indent = m_cls.group(1)
                class_block_depth = 0
            i += 1
            continue

        if heredoc_end is not None:
            out.append(line)
            if stripped == heredoc_end:
                heredoc_end = None
            i += 1
            continue

        if skip_indent is not None:
            out.append(line)
            if stripped and not stripped.startswith("#"):
                hd = find_heredoc_delimiter(line)
                if hd is not None:
                    heredoc_end = hd
                elif indent == skip_indent and re.match(r"^[ \t]*end\b", line):
                    skip_indent = None
            i += 1
            continue

        if collapse_blank and stripped == "":
            if not out or out[-1].strip() == "":
                i += 1
                continue

        if stripped and not stripped.startswith("#") and re.match(r"^[ \t]*end\b", line):
            if class_block_depth > 0:
                class_block_depth -= 1
                collapse_blank = False
                out.append(line)
                i += 1
                continue
            if indent == class_indent:
                if collapse_blank:
                    while out and out[-1].strip() == "":
                        out.pop()
                    collapse_blank = False
                in_class = False
                out.append(line)
                i += 1
                continue

        if strip_no_autobump and _NO_AUTOBUMP_RE.match(line):
            collapse_blank = True
            i += 1
            continue

        if stripped and not stripped.startswith("#"):
            if _SKIP_BLOCK_RE.match(line):
                collapse_blank = False
                out.append(line)
                cleaned = strip_quotes_and_comments(line).strip()
                if not re.search(r"\bend$", cleaned) and not _ENDLESS_DEF_RE.match(line):
                    skip_indent = indent
                i += 1
                continue

            m_bottle = _BOTTLE_BLOCK_RE.match(line)
            if m_bottle:
                bottle_indent = m_bottle.group(1)
                block_lines = [line]
                cleaned = strip_quotes_and_comments(line).strip()
                if re.search(r"\bend$", cleaned):
                    closed = True
                    next_i = i + 1
                else:
                    closed = False
                    next_i = i + 1
                    while next_i < n:
                        cur = lines[next_i]
                        block_lines.append(cur)
                        cur_stripped = cur.strip()
                        cur_ind_m = re.match(r"^([ \t]*)", cur)
                        cur_ind = cur_ind_m.group(1) if cur_ind_m else ""
                        next_i += 1
                        if (
                            cur_stripped
                            and not cur_stripped.startswith("#")
                            and cur_ind == bottle_indent
                            and re.match(r"^[ \t]*end\b", cur)
                        ):
                            closed = True
                            break

                if not closed or (
                    preserve_root_url_prefix
                    and _block_has_root_url_prefix(block_lines, preserve_root_url_prefix)
                ):
                    collapse_blank = False
                    out.extend(block_lines)
                else:
                    collapse_blank = True
                i = next_i
                continue

        if stripped != "":
            collapse_blank = False
            if not stripped.startswith("#"):
                hd = find_heredoc_delimiter(line)
                if hd is not None:
                    heredoc_end = hd
                cleaned = strip_quotes_and_comments(line).strip()
                opens = 0
                if _CLASS_INNER_OPEN_RE.match(cleaned):
                    opens += 1
                opens += len(_DO_BLOCK_OPEN_RE.findall(cleaned))
                closes = len(_INLINE_END_RE.findall(cleaned))
                class_block_depth = max(0, class_block_depth + opens - closes)
        out.append(line)
        i += 1

    return "".join(out)


def sanitize_upstream_formula(content, name=None):
    """Remove upstream packaging metadata and apply Intel-specific adjustments."""
    content = strip_bottle_blocks(content, preserve_root_url_prefix=None, strip_no_autobump=True)

    # Apply Intel adjustments before extracting dependencies and qualifying tap names.
    if name == "python@3.15" and not re.search(r'^  depends_on "(?:[^"]*/)?gettext"', content, re.M):
        content = content.replace('  depends_on "mpdecimal"', '  depends_on "gettext"\n  depends_on "mpdecimal"', 1)
    if name == "simdutf" and "-DICU_UC_LIBRARY_RELEASE=" not in content:
        # The benchmark adds /opt/homebrew to CMAKE_LIBRARY_PATH even on Intel.
        content = content.replace(
            "      -DSIMDUTF_BENCHMARKS=ON\n",
            '      -DICU_INCLUDE_DIR=#{dep("icu4c").opt_include}\n'
            '      -DICU_UC_LIBRARY_RELEASE=#{dep("icu4c").opt_lib}/libicuuc.dylib\n'
            "      -DSIMDUTF_BENCHMARKS=ON\n", 1,
        )
    if name == "rust" and 'ENV["PKG_CONFIG"]' not in content:
        anchor = '    ENV["LIBGIT2_NO_VENDOR"] = "1"\n'
        content = content.replace(
            anchor,
            anchor + '    ENV["PKG_CONFIG"] = dep("pkgconf").opt_bin/"pkg-config"\n'
            '    %w[libgit2 libssh2 openssl].each do |name|\n'
            '      ENV.prepend_path "PKG_CONFIG_PATH", dep(name).opt_lib/"pkgconfig"\n'
            '    end\n'
            '    ENV.append_path "PKG_CONFIG_PATH", ENV["PKG_CONFIG_LIBDIR"] if ENV["PKG_CONFIG_LIBDIR"]\n'
            '    system ENV["PKG_CONFIG"], "--print-errors", "--cflags", "--libs", "libgit2"\n', 1,
        )
    return content
