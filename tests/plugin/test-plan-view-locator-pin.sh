#!/usr/bin/env bash
# Pin plan-view's permissive Status reader (both mirrors) against the marker.py
# lifecycle locator: agree on the plain header case, with the known divergences
# listed as expected-different rows. The cases live in plan_view_locator_pin_check.py.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$SCRIPT_DIR/plan_view_locator_pin_check.py"
