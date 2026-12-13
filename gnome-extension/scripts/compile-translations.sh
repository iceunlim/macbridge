#!/usr/bin/env bash
# 把 po 编译成 GNOME Shell 扩展读取的 gettext 目录。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXT="$ROOT/macbridge@iceunlim.github.io"
PO="$EXT/po"
DOMAIN="macbridge"

compile() {
  local loc="$1"
  local src="$2"
  local out="$EXT/locale/${loc}/LC_MESSAGES"
  mkdir -p "$out"
  if command -v msgfmt >/dev/null 2>&1; then
    msgfmt -o "$out/${DOMAIN}.mo" "$src"
  else
    python3 - "$src" "$out/${DOMAIN}.mo" <<'PY'
import pathlib, struct, sys

def unescape(text):
    out = []
    i = 0
    while i < len(text):
        if text[i] == "\\" and i + 1 < len(text):
            out.append({"n": "\n", "t": "\t", "r": "\r", "\\": "\\", '"': '"'}.get(text[i + 1], text[i + 1]))
            i += 2
        else:
            out.append(text[i])
            i += 1
    return "".join(out)

def unquote(token):
    token = token.strip()
    if len(token) >= 2 and token[0] == '"' and token[-1] == '"':
        token = token[1:-1]
    return unescape(token)

messages = {}
msgid = None
msgstr = None
mode = None

def flush():
    if msgid is not None:
        messages[msgid] = msgstr or ""

for raw in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    if line.startswith("msgid "):
        flush()
        msgid = unquote(line[6:])
        msgstr = ""
        mode = "id"
    elif line.startswith("msgstr "):
        msgstr = unquote(line[7:])
        mode = "str"
    elif line.startswith('"') and mode == "id":
        msgid += unquote(line)
    elif line.startswith('"') and mode == "str":
        msgstr += unquote(line)
flush()

items = sorted((key.encode("utf-8"), value.encode("utf-8")) for key, value in messages.items())
n = len(items)
header = 7 * 4
key_table = header
value_table = key_table + n * 8
data_start = value_table + n * 8
blob = bytearray()
offset = data_start
key_desc = []
value_desc = []
for key, value in items:
    key_desc.append((len(key), offset))
    blob += key + b"\x00"
    offset += len(key) + 1
    value_desc.append((len(value), offset))
    blob += value + b"\x00"
    offset += len(value) + 1
out = struct.pack("<7I", 0x950412DE, 0, n, key_table, value_table, 0, 0)
for length, pos in key_desc:
    out += struct.pack("<II", length, pos)
for length, pos in value_desc:
    out += struct.pack("<II", length, pos)
pathlib.Path(sys.argv[2]).write_bytes(out + blob)
PY
  fi
}

compile en "$PO/en.po"
compile zh_CN "$PO/zh_CN.po"
compile zh_Hans "$PO/zh_CN.po"
compile zh "$PO/zh_CN.po"
