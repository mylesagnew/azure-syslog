#!/usr/bin/env bash
# Build the Custom Script Extension payload for the Bicep edition
# (ansibleMode = 'cse'). Bicep cannot zip a folder, so this does what
# Terraform's archive_file + templatefile do:
#
#   1. zips ../../ansible deterministically (fixed timestamps, sorted), so an
#      unchanged playbook gives the same bytes and the extension does not re-run
#   2. renders ../../terraform/templates/bootstrap.sh.tftpl with the bundle
#      embedded, leaving __VARS_JSON__ __REVISION__ __RECONVERGE__ for Bicep
#   3. writes bicep/.build/bootstrap.sh, which main.bicepparam loads
#
# Usage: bicep/scripts/build-bootstrap.sh [output-file]
# Re-run it whenever anything under ansible/ changes, then redeploy.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT="${1:-$ROOT/bicep/.build/bootstrap.sh}"

command -v python3 >/dev/null 2>&1 || { echo "python3 is required" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"

python3 -I - "$ROOT/ansible" "$ROOT/terraform/templates/bootstrap.sh.tftpl" "$OUT" <<'PY'
import base64, io, os, re, sys, zipfile

src, template_path, out = sys.argv[1:4]
# Same excludes as terraform/compute.tf (data.archive_file.ansible).
EXCLUDE_DIRS = {"inventory/generated", ".ansible"}
EXCLUDE_FILES = {"terraform-vars.json"}
SKIP_NAMES = {".DS_Store", "__pycache__"}

files = []
for dirpath, dirnames, filenames in os.walk(src):
    rel_dir = os.path.relpath(dirpath, src).replace(os.sep, "/")
    rel_dir = "" if rel_dir == "." else rel_dir
    dirnames[:] = sorted(
        d for d in dirnames
        if d not in SKIP_NAMES and (f"{rel_dir}/{d}" if rel_dir else d) not in EXCLUDE_DIRS
    )
    for name in sorted(filenames):
        rel = f"{rel_dir}/{name}" if rel_dir else name
        if name in SKIP_NAMES or rel in EXCLUDE_FILES or name.endswith((".pyc", ".retry")):
            continue
        files.append(rel)

buf = io.BytesIO()
with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for rel in files:
        info = zipfile.ZipInfo(rel, date_time=(1980, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        mode = 0o755 if os.access(os.path.join(src, rel), os.X_OK) else 0o644
        info.external_attr = (0o100000 | mode) << 16
        with open(os.path.join(src, rel), "rb") as fh:
            z.writestr(info, fh.read())
bundle_b64 = base64.b64encode(buf.getvalue()).decode()

with open(template_path, encoding="utf-8") as fh:
    text = fh.read()

text = text.replace("# Rendered by Terraform and executed", "# Rendered by bicep/scripts/build-bootstrap.sh and executed")
text = text.replace("${revision}", "__REVISION__")
text = text.replace("${vars_json}", "__VARS_JSON__")
text = text.replace("${bundle_b64}", bundle_b64)
# Terraform template directive -> runtime check filled in by Bicep.
text = re.sub(r"^%\{ if reconverge_timer ~\}\n", 'if [ "__RECONVERGE__" = "true" ]; then\n', text, flags=re.M)
text = re.sub(r"^%\{ endif ~\}\n", "fi\n", text, flags=re.M)

left = re.findall(r"\$\{[a-z_]+\}|%\{[^}]*\}", text)
if left:
    sys.exit(f"unrendered template directives remain: {sorted(set(left))}")

with open(out, "w", encoding="utf-8", newline="\n") as fh:
    fh.write(text)

size = len(text)
b64_size = len(base64.b64encode(text.encode()))
print(f"{len(files)} files from ansible/ -> {out}")
print(f"script {size} chars, {b64_size} bytes base64 (CSE limit 256 KB)")
if b64_size >= 240000:
    sys.exit("Bootstrap payload is near the Custom Script Extension 256 KB limit - trim the ansible/ tree.")
if size >= 131072:
    sys.exit("Over the 131072-character loadTextContent() limit of .bicepparam files: "
             "pass it on the command line instead: --parameters ansibleBootstrapTemplate=@" + out)
PY
