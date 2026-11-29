#!/usr/bin/env bash
# Regenerates Codex app-server's JSON schema into a scratch folder and prints the definitions
# Octopod's wire subset follows (scripts/codex-subset.txt), one sorted JSON object per name.
# Run it on two Codex versions and diff the outputs before raising CodexVersionGate.supported.
#
#   scripts/codex-schema.sh <empty scratch dir> > subset-0.172.txt
#
# Codex runs with CODEX_HOME set to an empty folder inside the scratch dir, so it never reads
# or writes the real ~/.codex. Nothing is vendored into the repository.
set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
    echo "usage: $0 <scratch dir>" >&2
    exit 2
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$1"
mkdir -p "$out/schema" "$out/codex-home"

CODEX_HOME="$out/codex-home" codex app-server generate-json-schema --experimental --out "$out/schema" >&2
CODEX_HOME="$out/codex-home" codex --version

bundle="$out/schema/codex_app_server_protocol.schemas.json"
v2="$out/schema/codex_app_server_protocol.v2.schemas.json"
grep -v '^[[:space:]]*\(#\|$\)' "$root/scripts/codex-subset.txt" | while IFS= read -r name; do
    echo "== $name"
    jq -S --arg n "$name" '(.definitions[$n] // empty)' "$v2" "$bundle" | jq -s -S '.[0] // "MISSING"'
done
