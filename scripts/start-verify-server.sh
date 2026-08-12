#!/usr/bin/env bash
#
# start-verify-server.sh
# ---------------------------------------------------------------------------
# Local, self-hosted subscription verification server for CrewDeck.
#
# Use this to test the activation-code flow end-to-end BEFORE going live:
#   1. Run this script to start the FastAPI receiver at http://127.0.0.1:8000
#   2. In the CrewDeck app, open Settings -> Subscription -> Advanced
#      and set the "Verify service URL" to:  http://127.0.0.1:8000
#   3. Issue a trial code with the example curl below, then activate it in-app.
#
# When you are ready to ship, set the app's verify URL back to the empty
# (official) value. The local server is for testing only.
# ---------------------------------------------------------------------------
set -euo pipefail

# Resolve project root regardless of where the script is invoked from.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SERVER_DIR="$ROOT_DIR/server"
VENV_DIR="$SERVER_DIR/.venv"

# Configuration (override via environment if desired).
PORT="${CREWDECK_VERIFY_PORT:-8000}"
HOST="${CREWDECK_VERIFY_HOST:-127.0.0.1}"
# IMPORTANT: the admin token guards /admin/* endpoints. Use a strong value.
export ADMIN_TOKEN="${ADMIN_TOKEN:-change-me-admin-token}"
# Where the SQLite store lives (persists issued codes + activations).
export STORE_PATH="${STORE_PATH:-$SERVER_DIR/store.db}"
# Default issued-code TTL (days) when not specified per-code.
export ISSUED_CODE_TTL_DAYS="${ISSUED_CODE_TTL_DAYS:-365}"
# Forward HOST/PORT to the python main.py entry point.
export HOST="$HOST"
export PORT="$PORT"

echo "==> CrewDeck local verify server"
echo "    host : $HOST"
echo "    port : $PORT"
echo "    store: $STORE_PATH"

# Create the venv and install dependencies on first run.
if [ ! -d "$VENV_DIR" ]; then
    echo "==> Creating venv at $VENV_DIR"
    python3 -m venv "$VENV_DIR"
fi

# shellcheck disable=SC1091
source "$VENV_DIR/bin/activate"
echo "==> Installing dependencies (fastapi, uvicorn)"
pip install -q -r "$SERVER_DIR/requirements.txt"

echo "==> Starting server at http://$HOST:$PORT  (Ctrl-C to stop)"
echo "    Admin console: http://$HOST:$PORT/   (use X-Admin-Token: $ADMIN_TOKEN)"
echo "    Health check:  curl http://$HOST:$PORT/healthz"
echo
echo "    Issue a 7-day single-device trial code with:"
echo "      curl -X POST http://$HOST:$PORT/admin/issue \\"
echo "        -H 'Content-Type: application/json' \\"
echo "        -H 'X-Admin-Token: $ADMIN_TOKEN' \\"
echo "        -d '{\"plan\":\"trial\",\"durationDays\":7,\"maxActivations\":1}'"
echo

# Run from the server dir so the module name 'main' resolves, then launch
# via the python entry point (which calls init_db and uvicorn.run internally).
cd "$SERVER_DIR"
exec python main.py
