#!/usr/bin/env bash
set -euo pipefail
# Mints pairing links with the server's own code (src/mobile-relay/pairing.ts) at a commit of
# fakechris/lumenbox, and reads each with the server's own parser, into
# Tests/LumenBoxKitTests/Fixtures/pairing-offer-vectors.json for PairingOfferVectorTests.
#
#   Scripts/sync-pairing-vectors.sh <tag-or-commit> [path-to-lumenbox-checkout]
#
# Needs Node 22.18 or later and Git. Node runs the server's TypeScript as it is; the two files use
# only Node's built-ins, so the server is neither built nor installed. The Mac's randomness is a fixed
# stream, so the same commit gives the same file: `serverCommit` in it is the pin, and moving to a
# newer server is a pull request that rewrites the file. When the server changes the link, the diff
# in the file is what ParsedPairingOffer.parse has to follow.
REF="${1:?usage: Scripts/sync-pairing-vectors.sh <tag-or-commit> [path-to-lumenbox-checkout]}"
LUMENBOX_ROOT="${2:-../lumenbox}"
FILES=(src/mobile-relay/pairing.ts src/mobile-relay/noise.ts)
DEST="Tests/LumenBoxKitTests/Fixtures/pairing-offer-vectors.json"

if ! node -e 'const [major, minor] = process.versions.node.split(".").map(Number); process.exit(major > 22 || (major === 22 && minor >= 18) ? 0 : 1)'; then
  echo "Node 22.18 or later is needed (it runs the server's TypeScript as it is)" >&2
  exit 1
fi
if ! git -C "${LUMENBOX_ROOT}" rev-parse --git-dir > /dev/null 2>&1; then
  echo "Not a git checkout: ${LUMENBOX_ROOT}" >&2
  exit 1
fi
for file in "${FILES[@]}"; do
  if ! git -C "${LUMENBOX_ROOT}" cat-file -e "${REF}:${file}" 2>/dev/null; then
    echo "${REF} has no ${file}" >&2
    exit 1
  fi
done
COMMIT="$(git -C "${LUMENBOX_ROOT}" rev-parse "${REF}^{commit}")"

EXPORT="$(mktemp -d)"
trap 'rm -rf "${EXPORT}"' EXIT
git -C "${LUMENBOX_ROOT}" archive "${COMMIT}" "${FILES[@]}" | tar -x -C "${EXPORT}"

# The flag is on by default from 22.18 and 23.6; 23.0 to 23.5 take it only when asked.
node --no-warnings --experimental-strip-types "$(dirname "$0")/pairing-vectors.mjs" "${EXPORT}/src/mobile-relay" "${COMMIT}" > "${DEST}.tmp"
mv "${DEST}.tmp" "${DEST}"
echo "Minted $(node -p 'JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")).vectors.length' "${DEST}") pairing links with fakechris/lumenbox ${COMMIT:0:7} into ${DEST}"
