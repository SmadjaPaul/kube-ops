#!/bin/sh
# Page fictive en data: URL, aucune donnée réelle, aucun réseau.
# PASS si Chrome démarre sous gVisor, exécute le script de la page et rend le DOM.
set -eu
CHROME=$(ls /ms-playwright/chromium-*/chrome-linux*/chrome | head -n 1)
PAGE='data:text/html,<input id=i><script>document.getElementById("i").value="essai-fictif";document.title="rendu-ok"</script>'
SORTIE=$("$CHROME" --headless --no-sandbox --disable-gpu --disable-dev-shm-usage \
  --user-data-dir=/tmp/profil --dump-dom "$PAGE" 2>/tmp/erreurs.txt) || {
  echo "CHROME_GVISOR=FAIL"; head -n 20 /tmp/erreurs.txt; exit 1; }
case "$SORTIE" in *rendu-ok*) echo "CHROME_GVISOR=PASS";; *) echo "CHROME_GVISOR=FAIL (rendu absent)"; exit 1;; esac
