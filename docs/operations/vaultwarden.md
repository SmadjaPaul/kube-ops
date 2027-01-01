# Coffre de mots de passe (Vaultwarden)

Statut au 2026-12-26 : en service sur OKE, ouvert à <https://coffre.smadja.dev>. Base restaurée une fois hors Oracle. Aucun vrai
mot de passe avant toute la liste « Avant de vraies données » et l'accord de Paul. Décision : D-2026-12-25-06 ; personnes
admises : demande de Paul du 26/12/2026. Suivi : PRD-231.

- Manifestes : `k8s/applications/tools/vaultwarden`. `base` et `database` ne dépendent d'aucun cluster ; `oke` porte le
  volume, le dossier de l'archive, le mandataire de confiance et la source des secrets.
- État : tout est dans PostgreSQL (`vaultwarden-db`). Pièces jointes et envois sont fermés, `/data` est temporaire.
- Entrée : première connexion par Authentik, ouverte à toute personne des groupes `family`, `friends`, `professional` et
  administrateurs (`authentik-admins`), avec ou sans agent (`apps-vaultwarden.yaml`). Rien à faire par personne ; la
  tuile « Mots de passe » paraît seule. Ni inscription directe, ni page d'administration. Le mot de passe maître marche sans Authentik.
- Ouvert à tous ne veut pas dire prêt : la tuile dit « en essai ». Retirer cette phrase avec la dernière ligne de la liste
  « Avant de vraies données », et dans la fiche du guide des applications (`accueil.json` et sa copie), qui le dit aussi.
- Réseau : seul le tunnel Cloudflare d'OKE atteint le pod (`oke/networkpolicy.yaml`). Nom public, refus de `/admin` et
  exception au blocage par pays : homelab-infra, `terraform/cloudflare/oracle-a1.tf`.
- Santé : `/alive` prend une connexion à la base ; base perdue = pod non prêt = alerte.

Contrôles du 2026-12-26, depuis Internet (RUNTIME, PASS) : `/alive` répond 200 ; `/admin` et ses variantes d'écriture sont
refusés (404 ou 422) ; l'inscription directe est refusée (400) ; les autres noms publics gardent leur contrôle d'accès.

## Changer d'emplacement

Écrire un composant `homelab/` à côté de `oke/` (classe `longhorn-fast`, dossier d'archive `homelab`, magasin de secrets,
CIDR du mandataire), le citer dans `kustomization.yaml`, puis remplacer `argocd-app.oracle-a1.yaml` par `argocd-app.yaml`
sans bloc `placement`. Le reste ne change pas.

## Ordre de mise en service

1. Secrets Doppler présents (noms : `oke/external-secrets.yaml`), bucket et client Authentik créés.
2. Fusion : essai sans route (`restoreTrial`). `ContinuousArchiving=True`, une sauvegarde de base réussie.
3. Restauration prouvée hors Oracle, puis `restoreProof`. La route et l'entrée du tunnel ont leur propre PR.
4. Deux comptes de test par le SSO, seconde restauration, puis la liste ci-dessous.

## Avant de vraies données

Chaque ligne est notée ici avec sa date ; une seule absente = pas de vraie donnée.

- [x] `RESTORE_PROOF=PASS` (2026-12-26) : la base revient entière. Cela ne prouve pas qu'un coffre s'ouvre.
- [ ] `COFFRE_RELU=PASS cluster=vaultwarden/vaultwarden-db date=AAAA-MM-JJ` : un élément chiffré, écrit avant la sauvegarde, est
  relu en clair sur la copie restaurée avec le mot de passe maître du compte de test.
- [ ] Lecture hors ligne : sur un vrai téléphone, application ouverte une fois, puis serveur arrêté (`replicas: 0` par une PR)
  et téléphone en ligne : un élément est relu. Le mode avion ne suffit pas : ici l'application joint le réseau, pas le coffre.
- [ ] Double authentification : contrôlée compte par compte avec chaque personne, le serveur ne peut pas l'imposer à tous.
- [x] Limite d'essais (2026-12-26) : par la route publique, un client est refusé (429) après 10 essais faux, et un autre client
  passe encore (IPv4 et IPv6 d'un même poste). La limite suit la vraie adresse ; un en-tête ajouté ne la change pas.
- [ ] Les lignes d'essai de la base sont retirées (schéma `essai`).
- [ ] Accord de Paul, écrit avec sa date.

### Ouvrir l'import à la famille

L'assistant installe et règle Bitwarden, mais ne donne les gestes d'export et d'import qu'à Paul (son agent). Quand toute la
liste ci-dessus est cochée : dans `k8s/applications/platform/mcp-gateway/config.yaml`, ligne `"import": (false || ...`,
écrire `true`. Le contrôle des contrats refuse `true` tant qu'une ligne manque. Dans la même PR, retirer les phrases « en
essai » (tuile, `accueil.json` et sa copie).

## Prouver la restauration

Rejouable. Racine `k8s/optional/vaultwarden-restore-drill`, hors Argo CD, namespace jetable du homelab. Elle demande une
identité d'écriture (Paul, ou un agent mandaté). À jouer en bash depuis la racine de kube-ops ; `hl` passe par la recette
`just kubectl` de homelab-infra, d'où le chemin absolu dans `D`.

```bash
HOMELAB_INFRA=../homelab-infra                                       # clone de homelab-infra, à adapter
D=$PWD/k8s/optional/vaultwarden-restore-drill
oke() { bash scripts/oke-admin.sh kubectl -n vaultwarden "$@"; }
hl() { (cd "$HOMELAB_INFRA" && just kubectl "$@"); }
base() { oke exec -i vaultwarden-db-1 -c postgres -- psql -X -q -d vaultwarden "$@"; }
oke get cluster vaultwarden-db -o jsonpath='{.status.conditions}'     # ContinuousArchiving=True
base -v lot=A -f - < "$D"/seed.sql
oke create -f - <<'YAML'                                             # attendre `completed`
{apiVersion: postgresql.cnpg.io/v1, kind: Backup, metadata: {generateName: essai-, namespace: vaultwarden},
 spec: {cluster: {name: vaultwarden-db}, method: plugin, pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}}}
YAML
base -v lot=B -f - < "$D"/seed.sql
base -f - < "$D"/fingerprint.sql > service.txt                         # attendre 6 min : archive_timeout + 1 min
bash scripts/restore-drill-readonly-contract.sh k8s/optional/vaultwarden-restore-drill
hl apply -k "$D"
hl -n vaultwarden-restore-drill wait --for=condition=complete job/fingerprint --timeout=60m
hl -n vaultwarden-restore-drill logs job/fingerprint > copie.txt
diff service.txt copie.txt && grep '^essai.lot|1000|' copie.txt
hl -n vaultwarden-restore-drill scale deployment/vaultwarden --replicas=1
hl -n vaultwarden-restore-drill rollout status deployment/vaultwarden   # prêt = /alive répond sur la copie
```

Premier passage, `RESTORE_PROOF=PASS` : empreintes égales, 1000 lignes d'essai (B vient des WAL seuls), application prête.
Il prouve la base, pas l'ouverture d'un coffre. Relever le RTO (`apply` jusqu'à prêt). Rejouer `seed.sql` ajoute un lot :
prendre un autre nom et adapter le compte.

Résultat du 2026-12-26, sauvegarde `essai-20261226`, copie sur le homelab : 33 tables aux empreintes égales, `essai.lot` à
1000 lignes, application prête 162 s après `apply`. Données d'essai seules. La ligne suivante est lue par le contrôle des descripteurs :

RESTORE_PROOF=PASS cluster=vaultwarden/vaultwarden-db date=2026-12-26

Second passage, après la route, `COFFRE_RELU=PASS` : deux comptes de test (code TOTP), un élément privé chacun et un élément
partagé, écrits avant la sauvegarde. Sur la copie, avec la même fonction `hl` :
`hl -n vaultwarden-restore-drill port-forward service/vaultwarden 8080:80`, puis `http://localhost:8080` avec le mot de
passe maître. Attendu : chacun relit en clair le sien et le partagé, aucun ne voit l'élément privé de l'autre. Le SSO est éteint sur la copie.

Noter chaque ligne ici (`RESTORE_PROOF=` : contrat `docs/operations/argo-app-descriptor.md`). Puis supprimer le namespace
d'essai (accord de Paul) : `longhorn-drill` supprime le volume avec lui.

Avant de vraies données, retirer les lignes d'essai du service, puis refaire une sauvegarde de base :
`base -c 'DROP SCHEMA essai CASCADE'`. Ensuite, ne plus jouer `seed.sql` : l'empreinte seule suffit pour rejouer l'essai.

## Reprendre la base sur OKE après une perte

Statut : `NOT_TESTED` en entier. Seule l'étape 2 est prouvée (voir « Prouver la restauration »).

Le quota gratuit de volumes d'Oracle est plein : 200 Go sur 200 le 2027-01-01, sans volume orphelin. Un volume fait 50 Go au
minimum. Une copie restaurée ne tient donc pas sur OKE à côté de l'ancienne base. Ne pas relever le quota : au-delà, c'est payant.

L'archive R2 est la seule copie une fois le volume perdu. La classe `oci-bv` efface le volume avec son PVC. D'où cet ordre :

1. **Arrêter l'application, puis la base**, en deux PR. Noter l'heure de la dernière donnée saine : l'archive ne garde que 14 jours.
   - Première PR : `replicas: 0` au Deployment. Vérifier qu'il ne reste aucun pod de l'application.
   - Base encore lisible : prendre son empreinte et prouver que son dernier journal est archivé, avec les fonctions `oke` et
     `base` de « Prouver la restauration » :

     ```bash
     base -f - < "$D"/fingerprint.sql > service.txt
     base -At -c "SELECT pg_create_restore_point('arret')"              # force un journal à archiver
     base -At -c 'SELECT pg_walfile_name(pg_current_wal_lsn())'         # segment S, à noter
     base -At -c 'SELECT pg_switch_wal()'
     base -At -c 'SELECT last_archived_wal, last_archived_time, last_failed_time FROM pg_stat_archiver'
     ```

     Attendu : `last_archived_wal` égal ou postérieur à S, à une heure postérieure à l'arrêt, sans échec depuis ;
     `ContinuousArchiving=True`. Sinon ne pas continuer : les dernières données ne sont que sur le volume.
   - Seconde PR : `cnpg.io/hibernation: "on"` au Cluster.
   - Base illisible ou volume perdu : noter que ces deux preuves manquent. La perte peut atteindre les 5 dernières minutes, ou
     plus si l'archivage était en échec.
2. **Vérifier la copie sur le homelab** : appliquer `k8s/optional/vaultwarden-restore-drill`, sans jouer `seed.sql`. Attendre le
   Job `fingerprint`, écrire son journal dans `copie.txt`, puis `diff service.txt copie.txt` : aucune différence attendue. C'est
   aussi la preuve que le dernier journal est lisible dans R2. Démarrer ensuite l'application et faire relire un élément à une
   personne (`COFFRE_RELU`). Base abîmée et non perdue : ajouter à l'essai un `recoveryTarget.targetTime` antérieur au dégât ;
   les empreintes diffèrent alors, et chaque écart doit s'expliquer par le dégât ou par les écritures postérieures à cette
   heure. Copie non relue ou écart inexpliqué : s'arrêter ici.
3. **Préparer la reprise**, par une PR qui garde l'hibernation. Dans le Cluster `vaultwarden-db` :
   - remplacer `bootstrap.initdb` par `bootstrap.recovery`, comme dans `cluster.yaml` de l'essai, avec la même cible de temps ;
   - `externalClusters` : `barmanObjectName: vaultwarden-archive`, `serverName: vaultwarden-db` ;
   - greffon d'archive : ajouter un `serverName` neuf, par exemple `vaultwarden-db-AAAAMMJJ`. CNPG refuse d'archiver dans un
     dossier non vide.

   Fusionner avant l'étape 4 : sinon Argo CD recrée une base vide, qui reprend les 50 Go.
4. **Libérer l'ancien volume**, s'il existe encore : supprimer le Cluster et son PVC. Irréversible. Exigé ce jour-là : les deux
   preuves de l'étape 1 si la base était lisible, l'étape 2 réussie et l'accord nommé de Paul. Argo CD recrée le Cluster depuis l'archive. Un refus `LimitExceeded` bref est attendu tant
   qu'Oracle n'a pas rendu la place.
5. **Rouvrir**, par une PR : retirer l'hibernation, `replicas: 1`. Vérifier : Cluster sain, même nombre de comptes que la copie,
   `/alive` répond 200, `ContinuousArchiving=True`, une nouvelle sauvegarde `completed`.
6. **Aligner** `serverName` dans l'essai de restauration sur le nouveau dossier, puis supprimer le namespace d'essai (accord de Paul).
   La rétention ne purge plus l'ancien dossier d'archive : le retirer plus tard, avec accord.

Si OKE ne revient pas, suivre « Changer d'emplacement » : la base passe sur le homelab.

## Retour arrière

Refuser une population : `state: absent` sur sa liaison dans `apps-vaultwarden.yaml` (retirer l'entrée ne suffit pas), et la
liste de `authentik-populations-contract-test.sh`, dans la même PR. Garder toujours au moins la liaison `authentik-admins`.
Cela vaut pour les nouveaux comptes. Pour tout fermer, couper la route :

Fermer l'accès seul, données gardées : `enable_oracle_a1_vaultwarden = false` (homelab-infra), puis revert de l'ouverture réseau.
Le revert de l'ouverture réseau seul (`oke/networkpolicy.yaml`) ferme aussi l'accès : le tunnel n'atteint plus le pod.

Un revert seul laisse l'application et la base en marche : Argo CD n'efface rien (`preserveResourcesOnDeletion`), les deux
places de pods et les 50 Go restent pris. Dans l'ordre :

1. Arrêter, par une PR : `replicas: 0` au Deployment, `cnpg.io/hibernation: "on"` au Cluster, `requests` du descripteur à
   70m/352Mi/1. Vérifier qu'il ne reste aucun pod : places libérées, données et archive gardées.
2. Retirer : revert de la PR d'origine. Rien ne redémarre, les objets arrêtés restent.
3. Rendre les 50 Go : supprimer le Cluster et son PVC. Irréversible, accord de Paul exigé. L'archive R2 ne se purge plus seule.

Reprise après l'étape 1 : revert de la PR d'arrêt.
