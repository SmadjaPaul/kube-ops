# Espace Fichiers (OpenCloud, PLT-1110)

Dossiers de chacun (150 Go par personne), partages et Espaces communs : `https://fichiers.smadja.dev`.
Code : `k8s/optional/opencloud/`, Application Argo `opencloud` (synchro manuelle), contrat
`tests/harness/opencloud-contract-test.sh`. L'essai (`opencloud-essai`) reste séparé, jusqu'à son retrait.

**Aucun fichier réel avant un `restauration=PASS` (étape 6).**

## Choix

| Sujet | Choix |
|---|---|
| Accès | Authentik : `family`, `professional`, `authentik-admins`. PKCE exigé. Compte créé à la première connexion et lié à `sub` : changer de nom ou de courriel garde le même espace |
| Quota | 150 000 000 000 octets par personne (`proxy.yaml`), posés à la création du compte ; même plafond pour un Espace (20 Go par défaut). Les anciennes versions et la corbeille comptent |
| Volume | `longhorn-bulk`, 400 Gio au départ, agrandi de 200 Gio à 70 %. Longhorn n'occupe que ce qui est écrit, mais réserve la taille nominale |
| Sauvegarde | restic chiffré, chaque nuit à 23:15 : copie service ouvert, puis arrêt, copie du reste et relance. Longhorn hors site en double au début ; pas de Velero |
| Clients | web, bureau et mobiles, même adresse, langue française par défaut |

## Mise en service

Une étape ne commence qu'après la preuve de la précédente.

| # | Geste | Preuve |
|---|---|---|
| 1 | Drive arrêté, sa route `fichiers.smadja.dev` retirée (une seule route par nom) | `just kubectl get httproute -A` : aucun autre `fichiers.smadja.dev` |
| 2 | Place : `sum(kubelet_running_pods)` à 181 au plus ; mémoire du nœud sous 84 % sur 1 h | Deux mesures |
| 3 | Fusion, puis 12 min : client Authentik présent | `bash scripts/route-proof.sh oidc opencloud https://fichiers.smadja.dev/oidc-callback.html` |
| 4 | Synchroniser l'Application `opencloud` | Pod `Ready`, PVC `Bound`, ExternalSecret `Ready`, `/status.php` en 200 |
| 5 | Deux comptes de test : connexion, quota affiché 150 Go, un dossier partagé de l'un à l'autre. Un compte hors des trois groupes est refusé ; une demande sans PKCE aussi | Écran ou code HTTP |
| 6 | Sauvegarde puis restauration (ci-dessous) | `sauvegarde=PASS`, `restauration=PASS`, 0 écart |
| 7 | Premiers fichiers réels, moins de 20 Go | Accord de Paul |
| 8 | Avant une grosse importation : sortir le volume de la copie Longhorn hors site, par une PR qui fait accepter restic à `scripts/backup-offsite-contract.py` | Revue de cette PR ; `restauration=PASS` de moins d'une semaine |

## Ouvrir à Internet

Sans Access : l'application de bureau et les mobiles ne passent pas sa page (D-2026-12-26-08).
La route a sa propre Application, `opencloud-acces-exterieur` : synchroniser `opencloud` ne l'ouvre jamais.

1. `restauration=PASS` de l'étape 6, écrit dans la PR d'ouverture. Avant, cette PR reste en brouillon.
2. Inventaire public, avant la fusion : dans un worktree homelab-infra, ajouter l'adresse à
   `docs/operations/public-routes-decisions.json`, puis, avec le worktree de la PR d'ouverture :

   ```bash
   KUBE_OPS_DIR=<worktree> mise run public-routes
   KUBE_OPS_DIR=<worktree> mise run public-routes-check   # doit passer
   ```

3. Fusionner la PR d'ouverture, puis aussitôt celle de l'inventaire. La tuile « Fichiers » apparaît alors, une seule fois.
4. Synchroniser `opencloud-acces-exterieur`. Depuis un réseau extérieur, sans NetBird :

   ```bash
   u=https://fichiers.smadja.dev
   curl -s -o /dev/null -w '%{http_code}\n' $u/status.php                                    # 200
   curl -s -o /dev/null -w '%{http_code}\n' $u/graph/v1.0/me                                 # 401
   curl -s -o /dev/null -w '%{http_code}\n' -H 'Authorization: Basic eDp4' $u/graph/v1.0/me  # 503
   curl -s -o /dev/null -w '%{http_code}\n' $u/auth-app/tokens                               # 503
   # Refus plus stricts : --path-as-is envoie le chemin tel quel.
   curl -s --path-as-is -o /dev/null -w '%{http_code}\n' $u//auth-app/tokens                 # 503
   curl -s --path-as-is -o /dev/null -w '%{http_code}\n' $u///auth-app//tokens               # 503
   curl -s -o /dev/null -w '%{http_code}\n' -H 'Authorization: Basic eDp4' -H 'Authorization: Bearer x' $u/graph/v1.0/me  # 400
   curl -s -o /dev/null -w '%{http_code}\n' -H 'Authorization: Bearer x' -H 'Authorization: Basic eDp4' $u/graph/v1.0/me  # 400
   curl -s -o /dev/null -w '%{http_code}\n' -H 'Authorization: Digest x' $u/graph/v1.0/me    # 401
   ```

   Le 400 des deux lignes à double `Authorization` vient de Cloudflare : la demande n'atteint pas la Gateway.
   Sans passer par Cloudflare, la Gateway doit rendre 503 : NOT_TESTED.
   Résultat du 26/12/2026, depuis Internet : les neuf codes ci-dessus.

5. Connexion web, client de bureau et mobile en 4G ; un fichier de plus de 100 Mo dans chaque sens.

Un autre code, ou pour fermer Internet : `just kubectl -n opencloud delete httproute opencloud-external`, puis annuler la PR
et l'inventaire. L'adresse locale reste.

## Sauvegarder et prouver la restauration

```bash
# depuis homelab-infra
fin() { # attend la fin d'un Job ; s'arrête dès l'échec
  local etat
  for _ in $(seq 720); do
    etat=$(just kubectl -n opencloud get job "$1" -o 'jsonpath={.status.conditions[*].type}') || return 1
    case " $etat " in *" Failed "*) echo "$1 FAIL"; return 1 ;; *" Complete "*) return 0 ;; esac
    sleep 10
  done
  echo "$1 trop long"; return 1
}
j=$(date +%H%M%S)
just kubectl -n opencloud create job "sauvegarde-$j" --from=cronjob/opencloud-restic-backup
fin "sauvegarde-$j" &&
  just kubectl -n opencloud logs "job/sauvegarde-$j" -c sauvegarde | grep -E 'coupure_secondes|sauvegarde=' &&
  just kubectl -n opencloud create job "restauration-$j" --from=cronjob/opencloud-restauration &&
  fin "restauration-$j"
just kubectl -n opencloud logs "job/restauration-$j" | grep restauration=
```

- Sans `sauvegarde=PASS`, l'essai ne part pas. Sans `restauration=PASS`, rien d'autre ne commence.
- L'essai restaure la dernière copie dans un volume jetable et compare **chaque** contenu et **chaque** attribut
  étendu (partages, identifiants de fichiers). Les comptes sont un fichier de la même copie. La production n'est pas touchée.
- Le refaire après chaque changement de version d'OpenCloud ou de restic, et après chaque agrandissement du volume.
  Le volume jetable (50 Gio) doit dépasser la taille utilisée : l'agrandir dans `cronjob-restauration.yaml`.
- Chaque dimanche, la maintenance relit aussi 20 fichiers au hasard.
- Grosse importation : la faire en plusieurs jours. L'envoi est limité à 4 Mio/s, soit environ 110 Go en 8 h.
  Une copie à chaud inachevée échoue sans couper le service ; restic reprend la nuit suivante.

## Relancer

Chaque sauvegarde commence par relancer le service, même sans R2. Pour ne pas attendre la suivante :
`just kubectl -n opencloud scale deploy/opencloud --replicas=1`.

Limite : la relance attend l'API Kubernetes 30 minutes, sauf si le Job est interrompu. Le Job est coupé au bout de
12 heures, reprise comprise (`activeDeadlineSeconds`) ; le pod a alors 120 secondes, dont 30 pour restic. Si l'API ne
répond pas dans ce délai, le service reste à 0 jusqu'à la sauvegarde suivante ; `OpencloudArrete` sonne après 90 minutes.

Un arrêt volontaire demande aussi `suspend: true` sur `opencloud-restic-backup`, sinon la nuit suivante relance le service.

## Restaurer la production

1. Arrêter : `suspend: true` sur la sauvegarde (PR), puis `scale deploy/opencloud --replicas=0`. Garder le volume.
2. Restaurer dans un **nouveau** PVC avec un Job tiré de `cronjob-restauration.yaml` ; `restauration=PASS` exigé.
   Le contenu à monter est `source/opencloud/`.
3. PR : `claimName` vers le nouveau PVC. Synchroniser, vérifier un compte, un partage et un fichier.
4. Reconstruire la recherche si elle est vide : `opencloud search index --all-spaces`.

## Revenir en arrière

- Avant les premiers fichiers : `scale --replicas=0`, puis annuler la PR. Namespace et volume restent (`Prune=false`).
- Après : même arrêt ; exporter les fichiers avant de changer d'outil. Une version plus récente ne se rétrograde pas
  sans restaurer la copie d'avant : prouver une sauvegarde avant chaque montée.
- Authentik : annuler le blueprint ne supprime rien ; déclarer l'application puis le provider dans `apps-retired.yaml`.
