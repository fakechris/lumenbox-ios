#!/usr/bin/env bash
set -euo pipefail
# Takes the server's contract package (`clients/contract/`, docs/110 §6.1) into `Contracts/lumenbox-contract/`
# at a release tag of fakechris/lumenbox, and checks it against its own manifest.
#
#   Scripts/sync-contract.sh <tag-or-commit> [path-to-lumenbox-checkout]
#
# The manifest's `version` is the pin (`VendoredContract.packageVersion` in Sources/LumenBoxContract):
# moving to a newer server is a pull request that replaces the directory.
REF="${1:?usage: Scripts/sync-contract.sh <tag-or-commit> [path-to-lumenbox-checkout]}"
LUMENBOX_ROOT="${2:-../lumenbox}"
PACKAGE="clients/contract"
DEST="Contracts/lumenbox-contract"

if [[ ! -d "${LUMENBOX_ROOT}/.git" ]]; then
  echo "Not a git checkout: ${LUMENBOX_ROOT}" >&2
  exit 1
fi
if ! git -C "${LUMENBOX_ROOT}" cat-file -e "${REF}:${PACKAGE}/manifest.json" 2>/dev/null; then
  echo "${REF} has no ${PACKAGE}/ (the package arrived with INV-2217)" >&2
  exit 1
fi

rm -rf "${DEST}"
mkdir -p "${DEST}"
git -C "${LUMENBOX_ROOT}" archive "${REF}" "${PACKAGE}" | tar -x --strip-components=2 -C "${DEST}"

python3 - "$DEST" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
manifest = json.loads((root / "manifest.json").read_text())
bad = [f["path"] for f in manifest["files"] if hashlib.sha256((root / f["path"]).read_bytes()).hexdigest() != f["sha256"]]
listed = {f["path"] for f in manifest["files"]} | {"manifest.json"}
extra = sorted(str(p.relative_to(root)) for p in root.rglob("*") if p.is_file() and str(p.relative_to(root)) not in listed)
if bad or extra:
    sys.exit(f"the package does not match its manifest: wrong digests {bad}, unlisted {extra}")
print(f"Vendored {manifest['name']} {manifest['version']} (api {manifest['api']}), {len(manifest['files'])} files, digests verified")
PY
