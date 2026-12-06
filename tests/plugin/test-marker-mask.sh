#!/usr/bin/env bash
# Acceptance tables A to E for the review-marker lifecycle mask, the frozen-plan
# golden (real plans classify identically under the vendored 0.14.0 marker.py and
# the current one) and the caller checks. The cases live in marker_mask_check.py.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$SCRIPT_DIR/marker_mask_check.py"
