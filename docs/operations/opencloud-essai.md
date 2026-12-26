# Essai OpenCloud (PLT-1110)

Essai de 5 jours, données jetables, fin au plus tard le 2027-01-15. Code : `k8s/optional/opencloud-essai/`,
Application `opencloud-essai` (synchro manuelle), contrat `tests/harness/opencloud-essai-contract-test.sh`.
Ne mettre aucune vraie donnée.

## Ce que la fusion crée, avant toute synchro

| Créé à la fusion | Non créé avant la synchro |
|---|---|
| Objet Application `opencloud-essai` dans Argo CD (créé par `root`, synchro manuelle) | Namespace, quota, PVC, ConfigMap |
| Client Authentik `opencloud-essai` (provider, application, 4 liaisons : `authentik-admins` et 3 comptes de test) | Deployment, pod, Service, CiliumNetworkPolicy de l'essai |
| Ligne NetBird : le routeur peut joindre le namespace `opencloud-essai` | HTTPRoute, enregistrements DNS |

L'alerte `ArgoCDApplicationOutOfSync` (warning) se déclenche 15 min après la fusion et dure jusqu'à la synchro.
Fusionner le jour de la synchro.

## Accès

- LAN, ou NetBird hors de chez soi (réseau `gateway-internal` sélectionné ;
  [netbird-homelab-router.md](netbird-homelab-router.md)). Gateway `internal` seule, jamais `external`.
- Comptes admis : `authentik-admins`, `test-userready`, `e2e-user-secondary`, `e2e-user`. Tout autre compte est refusé par Authentik.
- Web, client de bureau et applications mobiles : `https://opencloud-essai.smadja.dev`. MCP : `https://opencloud-essai-mcp.smadja.dev/mcp`.
- Langue par défaut : français. Versions de fichiers : la 9.1.2 ne les nettoie pas ; elles comptent dans le quota.

## Première synchro : ordre exact

| # | Qui | Geste | Preuve attendue |
|---|---|---|---|
| 1 | Paul | Accord sur la PR (chemins réservés) et sur la synchro | Accord écrit |
| 2 | Agent | Avant fusion : `sum(kubelet_running_pods)` à 184 au plus ; mémoire du nœud homelab sous 84 % en moyenne sur 1 h, aucune CI homelab-infra en cours. Sinon libérer des pods d'abord | Trois mesures |
| 3 | Agent | Fusion, après l'accord | CI verte |
| 4 | Agent | Application présente, `OutOfSync` ; aucun namespace `opencloud-essai` ; `infra-netbird-router` `Synced` | Lecture Argo |
| 5 | Agent | `https://auth.smadja.dev/application/o/opencloud-essai/.well-known/openid-configuration` répond 200 | Code HTTP. Si 404 : arrêt, corriger en Git |
| 6 | Paul (ou agent avec son accord écrit) | Synchroniser l'Application `opencloud-essai` dans Argo CD | `Synced` |
| 7 | Agent | Pod `Ready`, PVC `Bound`, 2 routes acceptées, `/status.php` en 200 | Lecture seule |

Si l'étape 7 échoue (droits du volume, attributs étendus) : arrêt, corriger par PR, ne rien changer à la main.

DNS : ajouter les deux noms au résolveur exact (kube-ops), le prouver, puis à `split_dns_forward` (homelab-infra).
Sinon le routeur rend aussi l'adresse IPv6 publique et le navigateur reçoit un 404.

## Préparation du jour 1

Comptes existants seulement ([agent-e2e-accounts.md](agent-e2e-accounts.md)) : `test-userready` (A),
`e2e-user-secondary` (B), `e2e-user` (agent). Mots de passe injectés par `scripts/doppler-safe.sh run --only …`,
jamais saisis ni lus par un agent. Un compte naît dans OpenCloud à sa première connexion.

1. Agent : connecter A, B et `e2e-user` une fois.
2. Paul (membre de `authentik-admins`) : créer l'Espace « Agent », y ajouter `e2e-user` en « Can view » ;
   y déposer un fichier `.md` ; créer un Espace témoin « Privé » sans lui. Un utilisateur simple ne peut pas créer d'Espace.
3. Agent, avec un accord explicite de Paul pour ce seul `exec` : créer le jeton d'application de `e2e-user`
   (120 h), écrit directement dans un fichier en mode 600 hors du dépôt, jamais affiché :

```bash
# depuis homelab-infra
umask 077
just kubectl -n opencloud-essai exec deploy/opencloud -c opencloud -- \
  opencloud auth-app create --user-name=e2e-user --expiration=120h 2>/dev/null \
  | sed -n 's/^ *token: //p' > "$HOME/.opencloud-essai-token"
test -s "$HOME/.opencloud-essai-token" || echo "ECHEC : aucun jeton créé"
```

Les erreurs de la commande sont masquées : un échec laisse un fichier vide. Si `test -s` échoue, arrêt.

Le MCP et WebDAV reçoivent l'identité à chaque requête (`e2e-user` + jeton). Ne pas mettre le jeton en
argument de commande (`-u`, `-H`) : le passer à `curl` par un fichier netrc en mode 600, hors du dépôt.
Garder les guillemets autour du mot de passe : le jeton contient des espaces.

```bash
umask 077
for h in opencloud-essai.smadja.dev opencloud-essai-mcp.smadja.dev; do
  printf 'machine %s login e2e-user password "%s"\n' "$h" "$(cat "$HOME/.opencloud-essai-token")"
done > "$HOME/.opencloud-essai-netrc"
curl --netrc-file "$HOME/.opencloud-essai-netrc" https://opencloud-essai.smadja.dev/graph/v1.0/me
```

## Les sept critères, sur 5 jours

| # | Critère | Qui | Réussite | Échec |
|---|---|---|---|---|
| 1 | Connexion Authentik | Agent ; Paul avec son compte, à distance | A et B entrent sans autre mot de passe ; un autre compte, même membre de `family`, est refusé ; la session tient plus d'une heure | Connexion impossible après 1 jour de réglage |
| 2 | Partage | Agent | B ne voit pas le fichier de A (404), le voit et le modifie après partage, le perd après retrait | Un fichier non partagé est visible |
| 3 | Agent par MCP | Agent ; Paul retire l'Espace à la fin | Lit dans « Agent », écriture et suppression refusées (403) ; « Privé » et le dossier de A refusés par MCP et en WebDAV direct avec le même jeton ; accès perdu après retrait de l'Espace | Une lecture ou écriture hors périmètre réussit |
| 4 | Mémoire | Agent, chaque jour | Moyenne sur 5 jours sous 1 Gi, aucun OOM | OOM répété à 1,5 Gi |
| 5 | Markdown | Agent et Paul | Créer, modifier, rouvrir un `.md` dans le navigateur ; le fichier relu par MCP garde titres, listes, cases, tableaux, liens | L'éditeur altère le contenu |
| 6 | Ordinateur | Paul installe et connecte le client de bureau (5.0.0) sur un dossier vide | Un fichier créé d'un côté arrive de l'autre, dans les deux sens ; une modification hors ligne remonte au retour ; la session tient un jour | Connexion refusée, ou fichier perdu ou écrasé sans copie de conflit |
| 7 | Copie et reprise | Agent, par une PR à part | Pod arrêté, volume cloné, pod relancé sur le clone : mêmes comptes, Espaces, partages et empreintes SHA-256 ; puis retour au volume d'origine | Un fichier, un compte ou un partage manque |

- Critère 1, compte refusé : compte temporaire `agent-e2e-*` placé dans `family`, supprimé par le script qui le crée.
- Critère 3 : la recherche peut tarder ; attendre une minute avant de conclure.
- Critère 4 : pic et moyenne de `sum(container_memory_working_set_bytes{namespace="opencloud-essai",container!=""})`,
  par `max_over_time(…[5d:5m])` et `avg_over_time(…[5d:5m])`.

- Critère 6 : ne jamais choisir un dossier qui contient de vrais fichiers.
- Critère 7 : la PR porte le quota à 2 PVC et 10 Gi et ajoute un PVC cloné (`dataSource` : `opencloud-data`, même classe).
  Elle prouve la reprise dans le cluster, pas une sauvegarde hors site : l'essai n'en a pas.

Noter chaque critère dans PLT-1110 : `PASS`, `FAIL` ou `NOT_TESTED`, avec sa preuve.

## Arrêt immédiat

Un seul de ces faits arrête l'essai : accès hors périmètre ; mémoire du nœud au-dessus de 92 % pendant 10 min ;
plus de 3 redémarrages en 1 h ; un hôte de l'essai joignable depuis Internet.

Arrêt, dans cet ordre :

1. Avec l'accord de Paul : `just kubectl -n opencloud-essai scale deploy/opencloud --replicas=0`
   (depuis homelab-infra ; synchro manuelle, Argo ne le relance pas).
2. PR `replicas: 0`, pour que Git dise la même chose.

Pour couper l'accès de l'agent : retirer `e2e-user` de l'Espace, ou arrêter le pod. Fin d'essai ou échec : retrait complet.

## Retrait complet

Agent, une PR :

1. Supprimer `k8s/optional/opencloud-essai/`, l'Application et sa ligne dans `argocd-root/kustomization.yaml`,
   le contrat et ses deux inscriptions, la ligne de `backup-coverage-classes.tsv`, `opencloud-essai` dans la
   politique du routeur NetBird ; régénérer `backup-coverage-static.md` ; supprimer ce document.
2. Authentik : supprimer le blueprint ne supprime pas les objets. Déclarer l'application puis le provider dans
   `apps-retired.yaml` (`state: absent`), retirer `apps-opencloud-essai.yaml`, **garder** les 2 lignes d'inventaire.
3. DNS, ordre inverse de l'ajout : retirer les deux noms de `split_dns_forward` et appliquer, puis les retirer du résolveur.

L'Application n'a pas de finalizer : son retrait laisse ses ressources en place.

Paul :

4. `just kubectl delete namespace opencloud-essai` (geste destructif). Le volume part avec (classe `Delete`).
5. Supprimer les fichiers de jeton et netrc locaux s'ils ont été créés sur son poste ; déconnecter le client de bureau.

Ce qui reste après : les 2 lignes d'inventaire Authentik et les 2 entrées `state: absent` ; les comptes de test
Authentik, inchangés ; les métriques et journaux jusqu'à leur rétention. Vérifier (agent) : plus d'Application,
de namespace, de volume, d'enregistrement DNS `opencloud-essai*` ni de client Authentik.
