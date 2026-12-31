"""Disassemble a function in a PE file with symbol and string annotations.

Usage:
  python disasm.py <dll> <rva_hex> [length_hex] [--no-strings] [--symfile path]
Examples:
  python disasm.py StartMenu.dll 11DDC0
"""
import bisect
import os
import re
import struct
import sys

import capstone
import pefile

# Symbol dump produced by tools/pdb_symbols.py; override with --symfile or W11CAT_SYMBOLS.
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SYMFILE = os.environ.get("W11CAT_SYMBOLS", os.path.join(REPO_ROOT, "research", "symbols", "StartMenu.symbols.txt"))


def load_pe(path):
    pe = pefile.PE(path, fast_load=True)
    data = open(path, "rb").read()
    secs = []
    for s in pe.sections:
        secs.append((s.VirtualAddress, s.Misc_VirtualSize, s.PointerToRawData, s.SizeOfRawData, s.Name.rstrip(b"\0").decode("ascii", "replace")))
    return pe, data, secs


def rva_to_off(secs, rva):
    for va, vs, ptr, rs, name in secs:
        if va <= rva < va + max(vs, rs):
            return ptr + (rva - va)
    return None


def load_syms(path):
    syms = {}
    cur = None
    for line in open(path, encoding="utf-8"):
        if line.startswith("0x"):
            m = re.match(r"0x([0-9A-F]+) size=0x([0-9A-F]+) tag=(\d+) (.*)", line.rstrip("\n"))
            if m:
                rva = int(m.group(1), 16)
                sz = int(m.group(2), 16)
                tag = int(m.group(3))
                name = m.group(4)
                if rva == 0:
                    continue
                prev = syms.get(rva)
                # prefer function symbols (tag 5) and shorter/simpler names
                if prev is None or (tag == 5 and prev[1] != 5) or (tag == prev[1] and len(name) < len(prev[0])):
                    syms[rva] = (name, tag, sz)
    return syms


def load_strings(data, secs):
    strs = {}
    # ASCII
    for m in re.finditer(rb"[\x20-\x7E]{4,}", data):
        off = m.start()
        for va, vs, ptr, rs, name in secs:
            if ptr <= off < ptr + rs:
                rva = va + (off - ptr)
                s = m.group(0).decode("ascii", "replace")
                strs.setdefault(rva, s)
                break
    # UTF-16LE
    for m in re.finditer(rb"(?:[\x20-\x7E]\x00){4,}", data):
        off = m.start()
        for va, vs, ptr, rs, name in secs:
            if ptr <= off < ptr + rs:
                rva = va + (off - ptr)
                s = m.group(0).decode("utf-16le", "replace")
                strs.setdefault(rva, s)
                break
    return strs


def find_str(strs, rva, max_back=0):
    for d in range(0, max_back + 1, 2):
        if rva - d in strs:
            return strs[rva - d]
    return None


def main():
    dll = sys.argv[1]
    rva = int(sys.argv[2], 16)
    length = None
    no_strings = "--no-strings" in sys.argv
    symfile = SYMFILE
    args = sys.argv[3:]
    i = 0
    while i < len(args):
        if args[i] == "--symfile":
            symfile = args[i + 1]; i += 2
        elif args[i] == "--no-strings":
            i += 1
        else:
            length = int(args[i], 16); i += 1
    pe, data, secs = load_pe(dll)
    syms = load_syms(symfile)
    strs = {} if no_strings else load_strings(data, secs)
    image_base = pe.OPTIONAL_HEADER.ImageBase
    base = image_base  # RVAs in PE; capstone addresses we set to image_base + rva

    off = rva_to_off(secs, rva)
    if off is None:
        print("bad rva")
        return
    if length is None:
        if rva in syms and syms[rva][2] > 0:
            length = syms[rva][2]
        else:
            nxt = [r for r in syms if r > rva]
            length = (min(nxt) - rva) if nxt else 0x200
            length = min(length, 0x2000)
    code = data[off:off + length]

    md = capstone.Cs(capstone.CS_ARCH_X86, capstone.CS_MODE_64)
    md.detail = True
    addr = image_base + rva
    sym_rvas = sorted(syms.keys())

    def sym_at(t):
        r = t - image_base
        if r in syms:
            return syms[r][0]
        idx = bisect.bisect_right(sym_rvas, r) - 1
        if idx >= 0:
            sr = sym_rvas[idx]
            if r - sr < 8:
                return syms[sr][0] + "+0x%X" % (r - sr)
        return None

    for ins in md.disasm(code, addr):
        cur_rva = ins.address - image_base
        note = ""
        for op in ins.operands:
            if op.type == capstone.x86.X86_OP_IMM:
                s = sym_at(op.imm)
                if s:
                    note += f"  ; -> {s[:150]}"
            elif op.type == capstone.x86.X86_OP_MEM and op.mem.base == capstone.x86.X86_REG_RIP:
                t = ins.address + ins.size + op.mem.disp
                tr = t - image_base
                s = sym_at(t)
                if s:
                    note += f"  ; -> {s[:150]}"
                elif not no_strings:
                    st = find_str(strs, tr)
                    if st:
                        note += f'  ; "{st[:120]}"'
                elif tr in syms:
                    note += f"  ; -> {syms[tr][0][:120]}"
        line = f"{cur_rva:06X}: {ins.mnemonic:<8} {ins.op_str}{note}"
        print(line)


if __name__ == "__main__":
    main()
