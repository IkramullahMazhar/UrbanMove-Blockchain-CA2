#!/usr/bin/env bash
# UrbanMove Taxi Services - one-command test runner (DDT CA2)
# Author: Ikramullah Mazhar
#
# Installs the Python dependencies (first run only), then deploys the
# TaxiBooking contract to Ganache and runs every test scenario.
#
# Usage (Git Bash on Windows, or Terminal on Mac/Linux), from the repo folder:
#   bash scripts/run_tests.sh                      # Ganache app on port 7545
#   bash scripts/run_tests.sh http://127.0.0.1:8545  # Ganache CLI on port 8545

set -e

GANACHE_URL="${1:-http://127.0.0.1:7545}"
PYTHON=$(command -v python3 || command -v python)

echo "== UrbanMove TaxiBooking test run =="
echo "Ganache: $GANACHE_URL"

if ! "$PYTHON" -c "import web3" 2>/dev/null; then
    echo "Installing Python packages (web3, py-solc-x)..."
    "$PYTHON" -m pip install --quiet web3 py-solc-x
fi

"$PYTHON" scripts/deploy_and_test.py "$GANACHE_URL" | tee scripts/test_output.txt
echo "Results saved to scripts/test_output.txt"
