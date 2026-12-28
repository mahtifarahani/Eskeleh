#!/bin/bash
# macOS, Swift 6, Python 3 (Pillow with WebP support, NumPy).
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swift run --scratch-path .build-film Eskeleh --film "$work"
python3 scripts/film/film.py "$work"
python3 scripts/film/social.py "$work"
