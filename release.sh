#!/bin/bash
# Publie une nouvelle version sur GitHub Releases (SARx613/LLM-Helper).
# Tous les utilisateurs ayant LLM Helper installé verront le bandeau "Mise à jour disponible".
# Usage : ./release.sh <version> ["Notes de version"]
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

VER="${1:-}"
NOTES="${2:-Mise à jour de LLM Helper v${VER}}"
if [[ -z "$VER" ]]; then
  echo "Usage : ./release.sh <version> [\"Notes de version\"]"
  echo "Exemple : ./release.sh 1.2.0 \"Nouvelles améliorations\""
  exit 1
fi
VER="${VER#v}"

echo "$VER" > VERSION
./build.sh --zip --install

git add -A
git commit -m "Release v${VER}: ${NOTES}" || true
git push origin main

gh release create "v${VER}" dist/LLM-Helper.zip dist/LLM-Helper-Extension.zip \
  --title "LLM Helper v${VER}" \
  --notes "${NOTES}"

echo "✓ Release v${VER} publiée ! Les utilisateurs verront le bandeau de mise à jour."
