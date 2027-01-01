#!/usr/bin/env bash
# PRD-236 : fonctions pures du relais IMAP et du gouverneur d'envoi SimpleLogin. Hors ligne, sans secret ni reseau.
set -euo pipefail
cd "$(dirname "$0")/../.."
PYTHONDONTWRITEBYTECODE=1 python3 -I -c '
import sys, unittest
sys.path.insert(0, "tests/harness")
import importlib.util
spec = importlib.util.spec_from_file_location("cases", "tests/harness/simplelogin-relais-cases.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
r = unittest.TextTestRunner(verbosity=0).run(unittest.defaultTestLoader.loadTestsFromModule(mod))
sys.exit(0 if r.wasSuccessful() else 1)
'
echo "SIMPLELOGIN_RELAIS_TEST=PASS"
