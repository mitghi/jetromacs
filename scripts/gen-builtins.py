#!/usr/bin/env python3
"""Regenerate jetromacs-builtins.el from jetrocli/src/completion.rs.

Parses the `method_doc` match table (signature, summary, example) and
the `all_names()` catalog, emitting an elisp `defconst` consumed by
`jetromacs-completion-at-point` for popup signatures + `eldoc`.

Usage:
    scripts/gen-builtins.py [path/to/completion.rs] > jetromacs-builtins.el

Default source path is the sibling `../jetrocli/src/completion.rs`.
"""

import os
import re
import sys

DEFAULT_SRC = os.path.normpath(
    os.path.join(os.path.dirname(__file__), "..", "..", "jetrocli", "src", "completion.rs")
)

RUST_STR = r'"((?:\\.|[^"\\])*)"'

PATTERN = re.compile(
    r'^\s*' + RUST_STR + r'\s*=>\s*Some\(\(\s*'
    + RUST_STR + r'\s*,\s*'
    + RUST_STR + r'\s*,\s*'
    + RUST_STR + r'\s*,?\s*\)\)\s*,',
    re.M | re.S,
)


def unescape(s: str) -> str:
    return (
        s.replace(r'\"', '"')
         .replace(r'\\', '\\')
         .replace(r'\n', '\n')
         .replace(r'\t', '\t')
    )


def el_string(s: str) -> str:
    return '"' + (
        s.replace('\\', '\\\\')
         .replace('"', '\\"')
         .replace('\n', '\\n')
    ) + '"'


def main() -> int:
    src_path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_SRC
    src = open(src_path).read()

    m_start = src.index("fn method_doc")
    m_end   = src.index("_ => None,", m_start)
    table   = src[m_start:m_end]

    docs = {}
    for m in PATTERN.finditer(table):
        name, sig, summary, example = (unescape(g) for g in m.groups())
        docs[name] = (sig, summary, example)

    names_block = re.search(r'fn all_names\(\).*?&\[\s*(.*?)\s*\]', src, re.S)
    if not names_block:
        print("error: could not find all_names() in completion.rs", file=sys.stderr)
        return 1
    names = re.findall(r'"([A-Za-z_][A-Za-z0-9_]*)"', names_block.group(1))

    out = []
    out.append(';;; jetromacs-builtins.el --- Auto-generated builtin catalog -*- lexical-binding: t; -*-')
    out.append(';;')
    out.append(';; Generated from jetrocli/src/completion.rs.  Do not edit by hand.')
    out.append(';; Re-run `scripts/gen-builtins.py` after upstream changes.')
    out.append(';;; Code:')
    out.append('')
    out.append('(defconst jetromacs-builtins')
    out.append("  '(")
    for n in names:
        if n in docs:
            sig, summary, example = docs[n]
        else:
            sig, summary, example = (n + "(...)", "jetro builtin.", "")
        out.append(f"    ({el_string(n)} {el_string(sig)} {el_string(summary)} {el_string(example)})")
    out.append('   )')
    out.append('  "Catalog of jetro builtins: each entry is (NAME SIGNATURE SUMMARY EXAMPLE).")')
    out.append('')
    out.append("(defconst jetromacs-builtin-names")
    out.append("  (mapcar #'car jetromacs-builtins)")
    out.append('  "Bare list of builtin names extracted from `jetromacs-builtins`.")')
    out.append('')
    out.append("(provide 'jetromacs-builtins)")
    out.append(';;; jetromacs-builtins.el ends here')

    print('\n'.join(out))
    print(f"; Counted: {len(names)} names, {len(docs)} with docs", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
