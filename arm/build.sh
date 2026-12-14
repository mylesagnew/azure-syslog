#!/usr/bin/env bash
# Generate the portal edition: arm/azuredeploy.json.
#
#   1. packages ansible/ with bicep/scripts/build-bootstrap.sh
#   2. compiles bicep/main.bicep to ARM JSON
#   3. turns the ansibleBootstrapTemplate parameter into a variable holding
#      that script, so a portal user needs nothing but the template
#   4. checks arm/createUiDefinition.json against the template's parameters
#
# Usage: arm/build.sh          regenerate arm/azuredeploy.json
#        arm/build.sh --check  fail if it is out of date (for CI)
# Re-run after any change under bicep/, ansible/ or terraform/templates/.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
MODE="${1:-build}"

if command -v bicep >/dev/null 2>&1; then
  BICEP=(bicep build)
elif command -v az >/dev/null 2>&1; then
  BICEP=(az bicep build --file)
else
  echo "Need the Bicep CLI (bicep) or Azure CLI (az bicep)" >&2; exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"$ROOT/bicep/scripts/build-bootstrap.sh" "$WORK/bootstrap.sh" >/dev/null
"${BICEP[@]}" "$ROOT/bicep/main.bicep" --outfile "$WORK/main.json"

python3 -I - "$WORK/main.json" "$WORK/bootstrap.sh" "$WORK/azuredeploy.json" "$HERE/createUiDefinition.json" <<'PY'
import json, sys

src, bootstrap, out, uidef = sys.argv[1:5]
t = json.load(open(src, encoding="utf-8"))
if t.get("languageVersion"):
    sys.exit("main.bicep compiled to languageVersion %s; keep it classic (no typed "
             "arrays like string[] or user-defined types) so the portal form works"
             % t["languageVersion"])

name = "ansibleBootstrapTemplate"
del t["parameters"][name]
t.setdefault("variables", {})[name] = open(bootstrap, encoding="utf-8").read()

text = json.dumps(t, indent=2, ensure_ascii=False)
needle = "parameters('%s')" % name
if needle not in text:
    sys.exit("expected references to %s in the compiled template" % needle)
text = text.replace(needle, "variables('%s')" % name)
t = json.loads(text)

# Mark the generated file so nobody edits it by hand.
t["metadata"]["azureSyslog"] = {
    "generatedBy": "arm/build.sh from bicep/main.bicep - do not edit by hand",
    "edition": "portal",
}
# The template hash Bicep wrote no longer matches after the edit above.
t["metadata"].get("_generator", {}).pop("templateHash", None)

with open(out, "w", encoding="utf-8", newline="\n") as fh:
    json.dump(t, fh, indent=2, ensure_ascii=False)
    fh.write("\n")

# createUiDefinition outputs must be template parameters, and every parameter
# without a default must be supplied by the wizard.
try:
    ui = json.load(open(uidef, encoding="utf-8"))
except FileNotFoundError:
    sys.exit(0)
outputs = set(ui["parameters"]["outputs"])
params = t["parameters"]
unknown = sorted(outputs - set(params))
missing = sorted(p for p, d in params.items() if "defaultValue" not in d and p not in outputs)
if unknown or missing:
    sys.exit("createUiDefinition.json out of step with the template:\n"
             "  outputs that are not parameters: %s\n"
             "  required parameters with no output: %s" % (unknown, missing))
print("createUiDefinition.json: %d outputs, all match template parameters" % len(outputs))
PY

if [ "$MODE" = "--check" ]; then
  if ! cmp -s "$WORK/azuredeploy.json" "$HERE/azuredeploy.json"; then
    echo "arm/azuredeploy.json is out of date: run arm/build.sh and commit the result" >&2
    exit 1
  fi
  echo "arm/azuredeploy.json is up to date"
else
  cp "$WORK/azuredeploy.json" "$HERE/azuredeploy.json"
  echo "wrote arm/azuredeploy.json ($(wc -c < "$HERE/azuredeploy.json" | tr -d ' ') bytes)"
fi
