#!/bin/sh
# Page fictive en data: URL, aucune donnée réelle, aucun réseau.
# Ne s'arrête jamais sur une erreur : chaque variante affiche code de sortie, sortie et erreurs.
# Même script pour le Job gVisor et le Job témoin (sans gVisor).
PAGE='data:text/html,<input id=i><script>document.getElementById("i").value="essai-fictif";document.title="rendu-ok"</script>'
COMMUN="--no-sandbox --disable-gpu --disable-dev-shm-usage --user-data-dir=/tmp/profil"
echo "ESSAI noyau=$(uname -r) uid=$(id -u) runtime=${RUNTIME_ESSAI:-inconnu}"

essai() { # nom binaire arguments...
  nom=$1; bin=$2; shift 2
  if [ ! -x "$bin" ]; then echo "VARIANTE=$nom BINAIRE_ABSENT=$bin"; return; fi
  rm -rf /tmp/profil /tmp/sortie.png
  timeout 60 "$bin" $COMMUN "$@" >/tmp/sortie.txt 2>/tmp/erreurs.txt
  code=$?
  taille=$(wc -c </tmp/sortie.txt | tr -d ' ')
  if grep -q rendu-ok /tmp/sortie.txt || [ -s /tmp/sortie.png ] || { [ "$nom" = V0-version ] && [ "$code" = 0 ]; }; then verdict=PASS; else verdict=FAIL; fi
  echo "VARIANTE=$nom CODE=$code SORTIE_OCTETS=$taille VERDICT=$verdict"
  echo "--- sortie ($nom, 20 lignes)"; head -n 20 /tmp/sortie.txt
  echo "--- erreurs ($nom, 30 lignes)"; head -n 30 /tmp/erreurs.txt
}

SHELL_BIN=$(ls /ms-playwright/chromium_headless_shell-*/chrome-linux*/headless_shell 2>/dev/null | head -n 1)
FULL_BIN=$(ls /ms-playwright/chromium-*/chrome-linux*/chrome 2>/dev/null | head -n 1)
echo "BINAIRES shell=${SHELL_BIN:-absent} complet=${FULL_BIN:-absent}"
[ -n "$FULL_BIN" ] && { timeout 20 "$FULL_BIN" --version 2>&1 | head -n 2; }

# V0 : le binaire démarre-t-il seulement ? V1 : dump-dom avec headless_shell (ancien mode, prévu pour --dump-dom).
# V2 : Chrome complet, nouveau mode headless, capture d'écran (--dump-dom n'y est pas fiable).
[ -n "$FULL_BIN" ] && essai V0-version "$FULL_BIN" --version
[ -n "$SHELL_BIN" ] && essai V1-shell-dump-dom "$SHELL_BIN" --headless --dump-dom "$PAGE"
[ -n "$FULL_BIN" ] && essai V2-complet-capture "$FULL_BIN" --headless=new --screenshot=/tmp/sortie.png "$PAGE"
echo "FIN_ESSAI"
exit 0
