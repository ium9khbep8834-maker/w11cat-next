"""Query all StartMenu symbols (tag 5 functions + tag 10 public) with RVAs.

Usage: python symdb.py <regex> [--tag N] [--all] [--file path]
"""
import os
import re
import sys

# Symbol dump produced by tools/pdb_symbols.py; override with --file or W11CAT_SYMBOLS.
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT = os.environ.get("W11CAT_SYMBOLS", os.path.join(REPO_ROOT, "research", "symbols", "StartMenu.symbols.txt"))


def load(path):
    rows = []
    cur = None
    for line in open(path, encoding="utf-8"):
        if line.startswith("0x"):
            m = re.match(r"0x([0-9A-F]+) size=0x([0-9A-F]+) tag=(\d+) (.*)", line.rstrip("\n"))
            if m:
                cur = [int(m.group(1), 16), int(m.group(2), 16), int(m.group(3)), m.group(4), ""]
                rows.append(cur)
        elif line.startswith("    UND:") and cur is not None:
            cur[4] = line.strip()[5:]
    return rows


if __name__ == "__main__":
    args = sys.argv[1:]
    pat = re.compile(args[0])
    tag = None
    show_all = False
    path = DEFAULT
    i = 1
    while i < len(args):
        if args[i] == "--tag":
            tag = int(args[i + 1]); i += 2
        elif args[i] == "--all":
            show_all = True; i += 1
        elif args[i] == "--file":
            path = args[i + 1]; i += 2
        else:
            i += 1
    rows = load(path)
    out = []
    for rva, sz, t, name, und in rows:
        if not pat.search(name):
            continue
        if tag is not None and t != tag:
            continue
        if not show_all and ("`" in name or "dtor$" in name or "catch$" in name or "vftable" in name):
            continue
        out.append((rva, sz, t, name, und))
    out.sort()
    seen = set()
    for rva, sz, t, name, und in out:
        key = (rva, name)
        if key in seen:
            continue
        seen.add(key)
        print(f"0x{rva:06X} sz=0x{sz:X} tag={t} {name[:230]}")
