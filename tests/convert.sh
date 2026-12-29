#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH

# tests/convert.sh — smoke test for scripts/convert.py.
#
# The skill's value is an executable: whether the agent describes the right
# command matters less than whether the command produces a PDF. Text evals
# cannot see that, so this asserts the artefact — a file that exists, is
# non-empty, and starts with the PDF magic bytes rather than an HTML error page.
#
# It also pins the one documented failure mode that must NOT degrade quietly: a
# `--css` path that does not exist has to fail loudly instead of falling back to
# the bundled stylesheet, because a silent fallback ships unbranded output that
# looks like success.
#
# Requires uv. Skips with exit 0 when uv is absent, so a machine without it
# reports "skipped" rather than a failure it cannot diagnose.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(cd "$HERE/.." && pwd)/skills/markdown-to-pdf/scripts/convert.py"

if ! command -v uv >/dev/null 2>&1; then
    echo "SKIP: uv not installed — cannot resolve markdown/weasyprint"
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0
check() { # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: expected '$2', got '$3'"
        fail=1
    fi
}

run_convert() { # run_convert <args...>
    # Plain `uv run <script>`: the dependencies come from the inline metadata
    # block in convert.py, so a missing or wrong declaration fails here.
    (cd "$WORK" && uv run "$SCRIPT" "$@" 2>&1)
}

cat > "$WORK/sample.md" <<'EOF'
# Sample

Body text with **bold**, a list:

- one
- two

| a | b |
|---|---|
| 1 | 2 |

```php
echo 'fenced code';
```
EOF

# --- A PDF is produced -------------------------------------------------------
out=$(run_convert sample.md -o out)
rc=$?
check "conversion exits 0" 0 "$rc"
check "a PDF is written to the output directory" "yes" \
    "$([ -f "$WORK/out/sample.pdf" ] && echo yes || echo no)"
size=$(wc -c < "$WORK/out/sample.pdf" 2>/dev/null || echo 0)
check "the PDF is larger than 1 KB" "yes" \
    "$([ "${size:-0}" -gt 1024 ] && echo yes || echo no)"
check "the file really is a PDF, not an HTML error page" "%PDF" \
    "$(head -c 4 "$WORK/out/sample.pdf" 2>/dev/null)"
touch "$WORK/out/mode-reference"
check "the PDF gets the mode a plain write would (umask applied)" \
    "$(stat -c %a "$WORK/out/mode-reference")" "$(stat -c %a "$WORK/out/sample.pdf" 2>/dev/null)"
check "no temporary .partial file is left next to the PDF" "" \
    "$(find "$WORK/out" -name '*.partial')"
case "$out" in
    *"converted"*) echo "  ok   the run reports what it converted" ;;
    *) echo "  FAIL the run reports what it converted: got '$out'"; fail=1 ;;
esac

# --- A missing --css must not degrade silently -------------------------------
out=$(run_convert sample.md --css "$WORK/does-not-exist.css")
rc=$?
check "a missing --css path exits non-zero" 1 "$rc"
case "$out" in
    *"CSS file not found"*) echo "  ok   the missing stylesheet is named in the error" ;;
    *) echo "  FAIL the missing stylesheet is named in the error: got '$out'"; fail=1 ;;
esac
check "no PDF is written when the stylesheet is missing" "no" \
    "$([ -f "$WORK/sample.pdf" ] && echo yes || echo no)"

# --- No input match is an error, not an empty success ------------------------
out=$(run_convert "$WORK/nothing-here-*.md")
check "a pattern matching nothing exits non-zero" 1 "$?"
case "$out" in
    *"no input files"*) echo "  ok   the empty match is reported" ;;
    *) echo "  FAIL the empty match is reported: got '$out'"; fail=1 ;;
esac

# --- Resource URLs: only https and data unless --allow-scheme ----------------
# A local HTTP server records every request, so "refused" is measured as "no
# request arrived", not inferred from the exit code alone. /redirect answers
# with a redirect to ftp: to check that a redirect cannot leave the allowlist.
cat > "$WORK/server.py" <<'EOF'
import base64, http.server, sys
PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(sys.argv[2], "a") as log:
            log.write(self.path + "\n")
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "ftp://127.0.0.1/pixel.png")
            self.end_headers()
            return
        if self.path.startswith("/redirect-to/"):
            self.send_response(302)
            self.send_header("Location", self.path[len("/redirect-to/"):])
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "image/png")
        self.end_headers()
        self.wfile.write(PNG)
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
EOF
: > "$WORK/requests.log"
python3 "$WORK/server.py" "$WORK/port" "$WORK/requests.log" &
SRV=$!
trap 'kill "$SRV" 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT="$(cat "$WORK/port")"
BASE="http://127.0.0.1:$PORT"
PIXEL="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
base64 -d <<< "${PIXEL#data:image/png;base64,}" > "$WORK/pixel.png"

refused() { # refused <name> <markdown file> <url> [extra args...]
    local name="$1" md="$2" url="$3"
    shift 3
    : > "$WORK/requests.log"
    rm -f "$WORK/${md%.md}.pdf"
    out=$(run_convert "$md" "$@")
    check "$name: exits non-zero" 1 "$?"
    case "$out" in
        *"refused to load $url"*) echo "  ok   $name: the refused URL is named" ;;
        *) echo "  FAIL $name: the refused URL is named: got '$out'"; fail=1 ;;
    esac
    check "$name: no PDF is written" "no" \
        "$([ -f "$WORK/${md%.md}.pdf" ] && echo yes || echo no)"
}

printf '# Remote\n\n<img src="%s/plain.png">\n' "$BASE" > "$WORK/http-img.md"
refused "an http image" http-img.md "$BASE/plain.png"
check "an http image: no request reaches the server" "" "$(cat "$WORK/requests.log")"

printf '# Local\n\n<img src="file://%s/pixel.png">\n' "$WORK" > "$WORK/file-img.md"
refused "a file: image" file-img.md "file://$WORK/pixel.png"

printf '@import url("%s/imported.css");\n' "$BASE" > "$WORK/import.css"
printf '# Styled\n' > "$WORK/styled.md"
refused "an http @import in --css" styled.md "$BASE/imported.css" --css "$WORK/import.css"
check "an http @import in --css: no request reaches the server" "" "$(cat "$WORK/requests.log")"

printf '# Inline\n\n<img src="%s">\n' "$PIXEL" > "$WORK/data-img.md"
out=$(run_convert data-img.md)
check "a data: image is allowed by default" 0 "$?"

# A font from --css. The font is made here, so its name can come from nowhere else.
cat > "$WORK/font.py" <<'EOF'
import base64, sys
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
pen = TTGlyphPen(None)
pen.moveTo((100, 0)); pen.lineTo((100, 700)); pen.lineTo((500, 700)); pen.lineTo((500, 0)); pen.closePath()
box = pen.glyph()
order = [".notdef", "space", "A"]
font = FontBuilder(1000, isTTF=True)
font.setupGlyphOrder(order)
font.setupCharacterMap({32: "space", 65: "A"})
font.setupGlyf({".notdef": box, "space": TTGlyphPen(None).glyph(), "A": box})
font.setupHorizontalMetrics({name: (600, 0) for name in order})
font.setupHorizontalHeader(ascent=800, descent=-200)
font.setupNameTable({"familyName": "Smoketest", "styleName": "Regular"})
font.setupOS2(sTypoAscender=800, usWinAscent=800, usWinDescent=200)
font.setupPost()
font.save(sys.argv[1])
data = base64.b64encode(open(sys.argv[1], "rb").read()).decode()
rule = '@font-face { font-family: "Smoketest"; src: url("%s"); }\nbody { font-family: "Smoketest"; }\n'
open(sys.argv[2], "w").write(rule % ("data:font/ttf;base64," + data))
open(sys.argv[3], "w").write(rule % sys.argv[4])
EOF
cat > "$WORK/fonts-in-pdf.py" <<'EOF'
import re, sys, zlib
pdf = open(sys.argv[1], "rb").read()
parts = [pdf]
for match in re.finditer(rb"stream\r?\n(.*?)\r?\nendstream", pdf, re.S):
    try:
        parts.append(zlib.decompress(match.group(1)))
    except zlib.error:
        pass
print(*sorted({n.decode() for p in parts for n in re.findall(rb"/BaseFont\s*/(?:[A-Z]{6}\+)?([^\s/>]+)", p)}))
EOF
(cd "$WORK" && uv run --no-project --with fonttools python font.py font.ttf font.css http-font.css "$BASE/font.ttf")
check "the test font is made" 0 "$?"
printf 'A A A\n' > "$WORK/font.md"
out=$(run_convert font.md --css "$WORK/font.css")
check "a font from --css: exits 0" 0 "$?"
check "a font from --css is the only font in the PDF" "Smoketest" \
    "$(python3 "$WORK/fonts-in-pdf.py" "$WORK/font.pdf")"
: > "$WORK/requests.log"
refused "an http font in --css" font.md "$BASE/font.ttf" --css "$WORK/http-font.css"
check "an http font in --css: no request reaches the server" "" "$(cat "$WORK/requests.log")"

: > "$WORK/requests.log"
out=$(run_convert http-img.md --allow-scheme http)
check "--allow-scheme http permits the http image" 0 "$?"
check "--allow-scheme http: the request reaches the server" "/plain.png" "$(cat "$WORK/requests.log")"

printf '# Redirect\n\n<img src="%s/redirect">\n' "$BASE" > "$WORK/redirect.md"
refused "a redirect to ftp" redirect.md "ftp://127.0.0.1/pixel.png" --allow-scheme http

# WeasyPrint catches errors while it draws an SVG, so a refused resource
# inside an SVG must still fail the conversion rather than vanish.
printf '# SVG\n\n<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="10" height="10"><image href="%s/svg.png" width="10" height="10"/></svg>\n' "$BASE" > "$WORK/svg-img.md"
refused "an http image inside an inline SVG" svg-img.md "$BASE/svg.png"
check "an http image inside an inline SVG: no request reaches the server" "" "$(cat "$WORK/requests.log")"

# A refused redirect target must not be sent by the next fetch. Inside an SVG
# WeasyPrint swallows the refusal and goes on to the next image; a listener on
# the refused target's port records any connection.
cat > "$WORK/listener.py" <<'EOF'
import socket, sys
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(5)
with open(sys.argv[1], "w") as f:
    f.write(str(s.getsockname()[1]))
while True:
    conn, _ = s.accept()
    with open(sys.argv[2], "a") as log:
        log.write("connect\n")
    conn.close()
EOF
: > "$WORK/listener.log"
python3 "$WORK/listener.py" "$WORK/lport" "$WORK/listener.log" &
LSN=$!
trap 'kill "$SRV" "$LSN" 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 50); do [ -s "$WORK/lport" ] && break; sleep 0.1; done
FTP_URL="ftp://127.0.0.1:$(cat "$WORK/lport")/pixel.png"
printf '# SVG redirect\n\n<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><image href="%s/redirect-to/%s" width="10" height="10"/></svg>\n\n<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><image href="%s" width="10" height="10"/></svg>\n' "$BASE" "$FTP_URL" "$PIXEL" > "$WORK/svg-redirect.md"
refused "a redirect to ftp inside an SVG" svg-redirect.md "$FTP_URL" --allow-scheme http
check "a redirect to ftp inside an SVG: the refused target is never contacted" "" "$(cat "$WORK/listener.log")"

echo ""
if [ "$fail" -eq 0 ]; then
    echo "All convert.py smoke tests passed"
else
    echo "convert.py smoke tests FAILED"
fi
exit "$fail"
