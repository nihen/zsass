#!/usr/bin/env python3
"""Probe the official `sass` CLI for the declaration it shows beside an
error in the arguments of a built-in function, from its error output alone.

    scripts/probe_builtin_declarations.py SASS WORKDIR [VALUE] < names > table
    scripts/probe_builtin_declarations.py --zig < table > src/builtin/declarations.zig

Each input line is `module name` (`-` for a global function). Each output
line is `module name positional url declaration`: the declaration shown when
the call passes `positional` arguments by position (-1 for too many), and
the URL its excerpt is headed by (`-` for none). Each argument passed is
VALUE (default `1`; `a` reaches the arguments of selector functions).
"""
import re
import subprocess
import sys


def write_zig():
    print("//! The declaration the official `sass` CLI shows beside an error in the")
    print("//! arguments of a built-in function, by how many arguments the call")
    print("//! passes by position (-1 for too many). Generated from that CLI's output")
    print("//! by `scripts/probe_builtin_declarations.py`; regenerate rather than edit.")
    print("//! `module` is empty for a global function; `url` is empty for none.")
    print()
    print("pub const Row = struct { module: []const u8, name: []const u8, positional: i8, url: []const u8, text: []const u8 };")
    print()
    print("// zig fmt: off")
    print("pub const rows = [_]Row{")
    for raw in sys.stdin:
        module, name, k, url, text = raw.rstrip("\n").split(" ", 4)
        module = "" if module == "-" else module
        url = "" if url == "-" else url
        esc = text.replace("\\", "\\\\").replace('"', '\\"')
        print(f'    .{{ .module = "{module}", .name = "{name}", .positional = {k}, .url = "{url}", .text = "{esc}" }},')
    print("};")
    print("// zig fmt: on")


if sys.argv[1] == "--zig":
    write_zig()
    sys.exit(0)

sass, work = sys.argv[1], sys.argv[2]
value = sys.argv[3] if len(sys.argv) > 3 else "1"


def run(module, name, args):
    if module == "-":
        src = f"a {{ b: {name}({args}); }}\n"
    else:
        src = f'@use "sass:{module}";\na {{ b: {module}.{name}({args}); }}\n'
    path = f"{work}/probe.scss"
    with open(path, "w") as f:
        f.write(src)
    out = subprocess.run([sass, "--no-source-map", "--no-color", path], capture_output=True, text=True).stderr
    lines = out.splitlines()
    for i, line in enumerate(lines):
        m = re.fullmatch(r"\d+ │ (@function .*)", line)
        if not m or "declaration" not in (lines[i + 1] if i + 1 < len(lines) else ""):
            continue
        header = lines[i - 1] if i > 0 else ""
        h = re.fullmatch(r"\s*┌──> (.*)", header)
        return (h.group(1) if h else "-"), m.group(1)
    return None


for raw in sys.stdin:
    parts = raw.split()
    if len(parts) < 2:
        continue
    module, name = parts[0], parts[1]
    seen = set()
    for k in range(0, 8):
        args = ", ".join([value] * k + ["$zzzz: 1"])
        found = run(module, name, args)
        if found and (k, found) not in seen:
            seen.add((k, found))
            print(module, name, k, found[0], found[1], flush=True)
    found = run(module, name, ", ".join([value] * 12))
    if found:
        print(module, name, -1, found[0], found[1], flush=True)
