#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/demo.sh
python3 -m unittest discover -s tests -v
python3 tests/roundtrip.py
