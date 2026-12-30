#!/bin/sh
# Même script pour le Job gVisor et le Job témoin (sans gVisor). Ne s'arrête jamais sur une erreur.
echo "ESSAI noyau=$(uname -r) uid=$(id -u) runtime=${RUNTIME_ESSAI:-inconnu} node=$(node --version)"
NODE_PATH="${NODE_PATH:-$(npm root -g 2>/dev/null)}" timeout 120 node /essai/essai.cjs 2>&1
echo "CODE_SORTIE=$?"
echo "FIN_ESSAI"
