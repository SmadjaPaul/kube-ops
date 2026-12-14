#!/bin/sh
# PRD-196 : sonde de démarrage. Prêt seulement si le serveur répond ET refuse admin/admin.
# Le serveur ne fait qu'écrire une erreur si le script d'initialisation échoue : sans cette sonde,
# le mot de passe par défaut resterait actif sur un pod déclaré prêt.
set -eu

refused() {
    # La console envoie le MD5 majuscule du mot de passe.
    default=$(printf admin | md5sum | cut -c1-32 | tr 'a-f' 'A-F')
    out=$(curl -sS --max-time 10 -H 'Content-Type: application/json' \
        -d "{\"login\":\"admin\",\"password\":\"$default\"}" \
        http://127.0.0.1:8080/rest/public/auth/login)
    case "$out" in
        *'"status":"ERROR"'*) return 0 ;;
        *) return 1 ;;
    esac
}

# Deux essais : les tâches de démarrage amont sont asynchrones.
refused
sleep 5
refused
rm -f /tmp/init.sql
