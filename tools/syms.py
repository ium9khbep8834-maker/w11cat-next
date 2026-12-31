"""Query dumped symbols. Usage: python syms.py <regex> [file] [--all]"""
import os
import re
import sys

# Function dump produced by tools/pdb_symbols.py; override with positional file or W11CAT_FUNCS.
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT = os.environ.get("W11CAT_FUNCS", os.path.join(REPO_ROOT, "research", "symbols", "StartMenu.functions.txt"))


def load(path):
    rows = []
    for line in open(path, encoding="utf-8"):
        m = re.match(r"0x([0-9A-F]+) 0x([0-9A-F]+) (.*)", line.rstrip("\n"))
        if m:
            rows.append((int(m.group(1), 16), int(m.group(2), 16), m.group(3)))
    return rows


if __name__ == "__main__":
    pat = re.compile(sys.argv[1])
    path = DEFAULT
    show_all = False
    for a in sys.argv[2:]:
        if a == "--all":
            show_all = True
        else:
            path = a
    rows = load(path)
    for rva, sz, name in rows:
        if not pat.search(name):
            continue
        if not show_all and ("`" in name or name.startswith("dynamic initializer")):
            continue
        print(f"0x{rva:06X} 0x{sz:05X} {name}")
