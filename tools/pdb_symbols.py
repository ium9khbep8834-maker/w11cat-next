"""Fetch PDB from Microsoft symbol server for a PE file and dump symbols via dbghelp.

Usage:
  python pdb_symbols.py fetch <pe_path> <symbols_dir>
  python pdb_symbols.py dump  <pe_path> <pdb_path> <out_txt> [filter_substr]
  python pdb_symbols.py all   <pe_path> <symbols_dir> <out_txt> [filter_substr]

For 'dump', the PDB is copied next to the PE into a temporary flat folder so that
dbghelp (which has no symsrv here) can find it.
"""
import ctypes
import ctypes.wintypes as wt
import os
import shutil
import struct
import sys
import tempfile
import urllib.request
import uuid

SYMBOL_SERVER = "https://msdl.microsoft.com/download/symbols"


def read_debug_info(pe_path):
    data = open(pe_path, "rb").read()
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    assert data[pe:pe + 4] == b"PE\0\0"
    num_sec = struct.unpack_from("<H", data, pe + 6)[0]
    opt_size = struct.unpack_from("<H", data, pe + 20)[0]
    opt = pe + 24
    assert struct.unpack_from("<H", data, opt)[0] == 0x20B, "only PE32+ supported"
    dd = opt + 112
    debug_rva, debug_size = struct.unpack_from("<II", data, dd + 6 * 8)
    sections = []
    sec_off = opt + opt_size
    for i in range(num_sec):
        o = sec_off + i * 40
        name = data[o:o + 8].rstrip(b"\0").decode("ascii", "replace")
        vsize, vaddr, rsize, rptr = struct.unpack_from("<IIII", data, o + 8)
        sections.append((name, vaddr, vsize, rptr, rsize))

    def rva_to_off(rva):
        for name, vaddr, vsize, rptr, rsize in sections:
            if vaddr <= rva < vaddr + max(vsize, rsize):
                return rptr + (rva - vaddr)
        return None

    off = rva_to_off(debug_rva)
    res = []
    if off is None:
        return res
    for i in range(debug_size // 28):
        o = off + i * 28
        (chars, ts, major, minor, typ, size, addr_raw, ptr_raw) = struct.unpack_from("<IIHHIIII", data, o)
        if typ != 2 or size < 24:
            continue
        cv = data[ptr_raw:ptr_raw + size]
        if cv[:4] != b"RSDS":
            continue
        guid_bytes = cv[4:20]
        age = struct.unpack_from("<I", cv, 20)[0]
        pdb_name = cv[24:].split(b"\0")[0].decode("ascii", "replace")
        g = uuid.UUID(bytes_le=guid_bytes)
        res.append({"pdb_name": pdb_name, "guid": g.hex.upper(), "age": age,
                    "key": f"{g.hex.upper()}{age:X}", "path": pdb_name})
    return res


def fetch(pe_path, symbols_dir):
    infos = read_debug_info(pe_path)
    if not infos:
        print("no RSDS debug info")
        return None
    for info in infos:
        name = info["pdb_name"]
        dest = os.path.join(symbols_dir, name, info["key"], name)
        if os.path.exists(dest) and os.path.getsize(dest) > 0:
            print("cached:", dest)
            return dest
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        url = f"{SYMBOL_SERVER}/{name}/{info['key']}/{name}"
        print("downloading:", url)
        os.system(f'"{sys.executable}" "{os.path.join(os.path.dirname(os.path.abspath(__file__)), "pdb_dl.py")}" "{url}" "{dest}" 12')
        if os.path.exists(dest) and os.path.getsize(dest) > 0:
            return dest
    return None


# ---- dbghelp ----
dbghelp = ctypes.WinDLL("dbghelp.dll")
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
kernel32.LoadLibraryExW.argtypes = [wt.LPCWSTR, wt.HANDLE, wt.DWORD]
kernel32.LoadLibraryExW.restype = wt.HMODULE
kernel32.GetCurrentProcess.restype = wt.HANDLE

SYMOPT_UNDNAME = 0x2
SYMOPT_DEBUG = 0x80000000
SYMOPT_LOAD_LINES = 0x10
SYMOPT_FAIL_CRITICAL_ERRORS = 0x200


class SYMBOL_INFOW(ctypes.Structure):
    _fields_ = [
        ("SizeOfStruct", wt.ULONG),
        ("TypeIndex", wt.ULONG),
        ("Reserved", ctypes.c_ulonglong * 2),
        ("Index", wt.ULONG),
        ("Size", wt.ULONG),
        ("ModBase", ctypes.c_ulonglong),
        ("Flags", wt.ULONG),
        ("Value", ctypes.c_ulonglong),
        ("Address", ctypes.c_ulonglong),
        ("Register", wt.ULONG),
        ("Scope", wt.ULONG),
        ("Tag", wt.ULONG),
        ("NameLen", wt.ULONG),
        ("MaxNameLen", wt.ULONG),
        ("Name", ctypes.c_wchar * 1),
    ]


ENUMSYMSPROC = ctypes.WINFUNCTYPE(wt.BOOL, ctypes.POINTER(SYMBOL_INFOW), wt.ULONG, ctypes.c_void_p)
NAME_OFFSET = SYMBOL_INFOW.Name.offset

dbghelp.SymInitializeW.argtypes = [wt.HANDLE, wt.LPCWSTR, wt.BOOL]
dbghelp.SymInitializeW.restype = wt.BOOL
dbghelp.SymLoadModuleExW.argtypes = [wt.HANDLE, wt.HANDLE, wt.LPCWSTR, wt.LPCWSTR, ctypes.c_ulonglong, wt.DWORD, ctypes.c_void_p, wt.DWORD]
dbghelp.SymLoadModuleExW.restype = ctypes.c_ulonglong
dbghelp.SymEnumSymbolsW.argtypes = [wt.HANDLE, ctypes.c_ulonglong, wt.LPCWSTR, ENUMSYMSPROC, ctypes.c_void_p]
dbghelp.SymEnumSymbolsW.restype = wt.BOOL
dbghelp.SymSetOptions.argtypes = [wt.DWORD]
dbghelp.SymSetOptions.restype = wt.DWORD
dbghelp.UnDecorateSymbolName.argtypes = [wt.LPCSTR, wt.LPSTR, wt.DWORD, wt.DWORD]
dbghelp.UnDecorateSymbolName.restype = wt.DWORD


def undname(name):
    if not name.startswith("?"):
        return name
    buf = ctypes.create_string_buffer(8192)
    n = dbghelp.UnDecorateSymbolName(name.encode("ascii", "replace"), buf, 8192, 0)
    if n:
        return buf.value.decode("ascii", "replace")
    return name


def dump(pe_path, pdb_path, out_txt, filt=None):
    tmp = tempfile.mkdtemp(prefix="pdbflat_")
    dll_copy = os.path.join(tmp, os.path.basename(pe_path))
    shutil.copyfile(pe_path, dll_copy)
    shutil.copyfile(pdb_path, os.path.join(tmp, os.path.basename(pdb_path)))
    hmod = kernel32.LoadLibraryExW(dll_copy, None, 1)  # DONT_RESOLVE_DLL_REFERENCES
    if not hmod:
        print("LoadLibraryEx failed", ctypes.get_last_error())
        return
    dbghelp.SymSetOptions(SYMOPT_UNDNAME | SYMOPT_DEBUG | SYMOPT_FAIL_CRITICAL_ERRORS)
    hproc = kernel32.GetCurrentProcess()
    if not dbghelp.SymInitializeW(hproc, tmp, False):
        print("SymInitialize failed", ctypes.get_last_error())
        return
    mod = dbghelp.SymLoadModuleExW(hproc, None, dll_copy, None, hmod, 0, None, 0)
    if not mod:
        print("SymLoadModuleEx failed", ctypes.get_last_error())
        return
    rows = []

    def cb(psym, size, ctx):
        try:
            base = ctypes.addressof(psym.contents)
            name = ctypes.wstring_at(base + NAME_OFFSET, psym.contents.NameLen)
            addr = psym.contents.Address
            rows.append((addr - mod if addr >= mod else addr, psym.contents.Size, psym.contents.Tag, name))
        except Exception:
            pass
        return True

    ok = dbghelp.SymEnumSymbolsW(hproc, mod, "*", ENUMSYMSPROC(cb), None)
    print("SymEnumSymbols ok:", bool(ok), "count:", len(rows), "err:", ctypes.get_last_error())
    with open(out_txt, "w", encoding="utf-8") as f:
        for rva, sz, tag, name in sorted(rows):
            if filt and filt.lower() not in name.lower():
                continue
            f.write(f"0x{rva:08X} size=0x{sz:X} tag={tag} {name}\n")
            if name.startswith("?"):
                f.write(f"    UND: {undname(name)}\n")
    print("wrote", out_txt)
    shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "fetch":
        fetch(sys.argv[2], sys.argv[3])
    elif cmd == "dump":
        dump(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] if len(sys.argv) > 5 else None)
    elif cmd == "all":
        pe = sys.argv[2]
        pdb = fetch(pe, sys.argv[3])
        if pdb:
            dump(pe, pdb, sys.argv[4], sys.argv[5] if len(sys.argv) > 5 else None)
