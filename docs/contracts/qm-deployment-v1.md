# QM — qualification d'un déploiement privé et d'un backend sandbox isolé (PLT-714)

Statut : **qualification STATIC**. Aucun déploiement n'a été exécuté, aucune preuve runtime
n'est revendiquée. Les faits amont sont figés dans [`qm-upstream-0.1.20.json`](qm-upstream-0.1.20.json)
et verrouillés par `tests/harness/qm-deployment-contract-test.sh`.

## 1. Objet

Qualifier [yc-software/qm](https://github.com/yc-software/qm) pour un déploiement privé chez nous : cible
supportée en amont, compatibilité avec nos clusters, backend sandbox isolé qui respecte nos garde-fous (pas
de socket Docker de l'hôte Kubernetes, pas de pod privilégié, pas de nouveau fournisseur payant). Cette PR
qualifie et planifie ; elle ne déploie rien.

## 2. Révision amont épinglée

| Élément | Valeur |
|---|---|
| Tag git | `v0.1.20` |
| Commit | `ff2f9054af2c72d5f391960db9346dc6bf683f63` |
| Paquet CLI | `@yc-software/qm@0.1.20` (dist-tag npm `next` ; `latest` = `0.1.18`) |
| Chart Helm | `deploy/helm`, version `0.4.0` (core + egress proxy seulement) |
| Image core | `ghcr.io/yc-software/qm/core@sha256:a64d18cc72fa8d0f7af295e5e502a62e5ed5a406f2deee59351b4a51f76ac75b` |
| Image egress-proxy | `ghcr.io/yc-software/qm/egress-proxy@sha256:75dd5cd275129ea49685060e4c528fd0eea2a1af5d27532b9ee13b88136823a1` |
| Image sandbox-base | `ghcr.io/yc-software/qm/sandbox-base:ff2f9054af2c72d5f391960db9346dc6bf683f63@sha256:7c5d764fbfb36b702184c79103de3e0e45f0c15005ea29b2ba2c60fd2fedb80b` |

Les trois digests sont ceux du manifeste de release publié par le paquet npm de la révision épinglée ; ils
ont été résolus en lecture seule sur `ghcr.io` et rapprochés du tag git.

**Contrainte d'architecture** : l'image core est un manifeste unique `linux/amd64`, pas un index
multi-architecture. Elle tourne sur `homelab` (amd64) mais pas sur `oracle-a1` (arm64) — notre propre
garde `scripts/check-oke-images-arm64.sh` refuse une image à manifeste unique.

## 3. Cibles natives supportées

`qm init --target` accepte `docker`, `fly`, `aws`, `render` (`cli/src/providers.ts`). Il n'existe
**aucune cible Kubernetes** dans la CLI : le seul artefact Kubernetes amont est le chart Helm `deploy/helm`,
qui ne déploie que le core et le proxy d'egress, sans provisionner ni sandbox ni application hébergée.

| Cible | Substrat | Adapté à nos clusters | Verdict |
|---|---|---|---|
| `docker` | Conteneurs Docker pilotés par la CLI Docker (`docker run`, `docker network`, `docker volume`), sandbox `local` | Non dans Kubernetes (socket Docker de l'hôte) ; oui sur VM isolée | **Retenu pour la VM isolée** |
| `fly` | Fly.io | Non | Hors périmètre (nouveau fournisseur payant) |
| `aws` | ECS + Lambda MicroVM | Non | Hors périmètre (nouveau fournisseur payant) |
| `render` | Render + Render Sandboxes | Non | Hors périmètre (nouveau fournisseur payant) |
| Chart Helm `deploy/helm` | Kubernetes, mais sandbox **distante** obligatoire | Core compatible homelab ; sandbox bloquée (§4) | **Candidat cluster, bloqué** |

## 4. Backends sandbox supportés en amont

Liste exhaustive (core, `src/sandbox/sandbox-settings.ts`) : `local`, `sprites`, `aws`, `smolmachines`, `e2b`, `modal`, `agent37`, `superserve`, `do-managed-agents`, `porter`, `render`.

- **Auto-hébergé : `local` seul.** Il provisionne des conteneurs Docker sur l'hôte de
  déploiement (`src/sandbox/local-sandbox.ts`, `cli/src/backends/docker.ts`). Dans Kubernetes, cela
  impose soit de monter `/var/run/docker.sock` du nœud, soit un pod DinD privilégié : les deux sont
  exclus par la demande ; `k8s/CLAUDE.md` exige de son côté un pod non privilégié.
- **Tous les autres sont hébergés chez un tiers** (Sprites/Fly, AWS Lambda MicroVM, smolmachines,
  E2B, Modal, Agent37, Superserve, DigitalOcean Managed Agents, Porter, Render) et exigent un
  compte et une clé de ce fournisseur : c'est un **nouveau fournisseur payant**, exclu par la demande.

Il n'existe donc **aucun backend sandbox auto-hébergé et supporté en amont qui tourne dans
Kubernetes sans socket Docker ni pod privilégié**. Le chart Helm le dit lui-même : « Kubernetes hosting
does not configure sandbox provisioning or app hosting automatically ».

## 5. Compatibilité avec nos clusters (cœur applicatif)

| Exigence | homelab | oracle-a1 |
|---|---|---|
| Image core amd64 | Compatible | **Incompatible** (nœuds arm64) |
| Postgres | `pg-shared` (CNPG) via `DATABASE_URL` : compatible, mais image CNPG `standard` **sans pgvector** — la mémoire vectorielle exige l'extension `vector` et se désactive sans erreur si elle manque | idem |
| Secrets | Compatible pour les secrets fournis par l'opérateur (External Secrets / Doppler) ; le CLI calcule le jeu de secrets **et en mint 9 localement** dans le `.env` du dépôt de déploiement | idem |
| Authentik | OIDC externe compatible : en retirant le service `auth`, le CLI impose `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET` et l'un de `OIDC_ALLOWED_EMAILS` / `OIDC_ALLOWED_EMAIL_DOMAIN` / `PORTAL_EXPECTED_TEAM_ID` ; le core lit `OIDC_ISSUER`, `OIDC_AUTH_ENDPOINT`, `OIDC_TOKEN_ENDPOINT`, `OIDC_USERINFO_ENDPOINT`, `OIDC_JWKS_URI`, `OIDC_SCOPES`, `OIDC_PRINCIPAL_CLAIM` | idem |
| Objet (fichiers) | R2 via `AWS_ENDPOINT_URL_S3` + `S3_REGION=auto` : documenté en amont | idem |
| Réseau privé | HTTPRoute sur `Gateway/internal` : le chart upstream ne produit qu'un Ingress nginx, à convertir | idem |
| Durcissement pod | Le chart ne pose que `fsGroup` : `runAsNonRoot`, `runAsUser`/`runAsGroup`, `drop: [ALL]`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem`, `hostNetwork`/`hostPID`/`hostIPC: false` et les requêtes/limites sont à poser selon `k8s/CLAUDE.md` | idem |
| Egress proxy | L'image upstream demande `NET_ADMIN` : capacité à arbitrer contre notre politique | idem |

## 6. Décision

- **VM isolée (recommandée, qualifiée)** : cible `docker` d'amont sur une VM dédiée qui possède son
  propre démon Docker. Backend sandbox `local` supporté en amont, aucun socket Docker de l'hôte
  Kubernetes, aucun pod privilégié, aucun fournisseur payant. Le substrat VM (Proxmox) appartient à
  `homelab-infra` : cette PR ne contient donc **aucun** manifeste de VM, et le répertoire de déploiement
  lui-même est, par contrat amont, un dépôt dédié (`qm init` matérialise un dépôt de déploiement autonome).
- **Déploiement dans le cluster (bloqué)** : le cœur applicatif est compatible (Postgres, ESO,
  OIDC, objet, réseau), mais le backend sandbox ne peut l'être sans l'une des deux options
  exclues par la demande. Le blocage exact est `no-self-hosted-sandbox-backend`.
- **Ni fork ni adaptateur maison** à ce stade : le backend sandbox de type `agents.x-k8s.io`
  (contrôleur déjà présent dans le cluster) n'est **pas** supporté par QM ; l'utiliser reviendrait
  à écrire l'adaptateur que la demande exclut.

### Ce qui débloque la piste cluster

Décision de Paul, avec le coût correspondant : (a) accepter un fournisseur de sandbox hébergé parmi
ceux de la liste ci-dessus (le plus simple : E2B ou Render Sandboxes, sandbox à la demande, aucun accès
au cluster), ou (b) autoriser une frontière Docker explicite sur une VM dédiée, ce qui est la piste retenue.

## 7. Contrat de configuration

Le répertoire de déploiement est validé par la CLI d'amont (`qm check --json`), pas par nous. Validation exécutée sur le squelette `qm init --target docker` de la révision épinglée :

- `config.v1` : **pass** (champs requis : `contract: 1`, `orgId`, `publicUrl`, `target`,
  `services` dont `core`) ;
- `sandbox.descriptors` : **pass** ;
- `secrets.computed-set` : **pass**, 24 noms de secrets calculés (aucune valeur lue ni affichée) :
  `ADMIN_GRANTS`, `ANTHROPIC_API_KEY`, `AUTH_ALLOWED_EMAILS`, `AUTH_CLIENT_SECRET`, `AUTH_EMAIL_FROM`,
  `AUTH_PASSWORD_USERS`, `AUTH_SIGNING_JWK`, `AUTH_TOKEN_SECRET`, `CAPABILITY_SECRET`, `CONNECTOR_SECRET_KEY`,
  `CORE_SIGNING_SECRET`, `DATABASE_CA_CERT`, `DATABASE_POOL_CA_CERT`, `DATABASE_POOL_URL`, `OPENAI_API_KEY`,
  `OPENROUTER_API_KEY`, `PORTAL_IDENTITY_SECRET`, `PORTAL_SESSION_SECRET`, `PUBLIC_API_URL`, `RESEND_API_KEY`,
  `SKILL_SIGNING_SECRET`, `SMTP_HOST`, `SMTP_PASSWORD`, `SMTP_USERNAME` ;
- `qm plan` (rendu, sans démarrage) : Postgres `pgvector/pgvector:0.8.1-pg16`, réseau `qm-<org>`,
  core sur l'image épinglée par digest (§2), ports hôte `8080` / public `8082`. Un `DATABASE_URL`
  externe remplace le Postgres embarqué (compatible CNPG, sans pgvector : §5) ; il signale les
  secrets manquants `ADMIN_GRANTS`, `ANTHROPIC_API_KEY`, `AUTH_ALLOWED_EMAILS`, `PUBLIC_API_URL`.

Les 15 secrets fournis par l'opérateur viendraient de Doppler (jamais versionnés) ; les 9 autres sont mintés
par le CLI dans le `.env` du dépôt de déploiement (hors Git) ; `DATABASE_POOL_URL` (PgBouncer en mode
transaction) s'appuie sur `DATABASE_URL` et partage sa base et ses identifiants.

## 8. Modèle de menace (résumé)

D'après `SECURITY.md` d'amont (v0.1.20) et nos hypothèses d'opérateur :

- QM est un logiciel jeune et expérimental : l'isolation par périmètre est un objectif de conception, pas une garantie, et QM n'est pas une frontière multi-locataire durcie.
- Le modèle d'autorisation est celui d'un agent local : l'agent agit avec les identifiants et les permissions de la personne, chaque action est journalisée (audit ≠ prevention).
- Postures de sécurité : `strict` (approbation humaine de chaque appel d'outil), `auto` (défaut,
  bloque l'accès aux réseaux privés via le proxy d'egress), `dangerous` (aucune validation). Le
  filtrage de contenu (`securityScreen.mode`) est `off` par défaut.
- Frontières de confiance : l'opérateur possède le compte cloud, le réseau, l'identité, la base,
  le magasin d'objets et les clés ; un opérateur malveillant ou compromis n'est pas contenu.
  Les fournisseurs de modèles reçoivent les prompts et les données de requête.
- Nos hypothèses supplémentaires : l'agent dispose des accès de l'opérateur ; sur la VM isolée,
  l'isolation repose sur l'hyperviseur et non sur le noyau ; les sessions et la mémoire sont en base
  (sauvegardée), mais l'état durable de l'agent vit aussi dans `/data` (volume `coredata`), et aucune
  restauration n'est prouvée à ce jour.

## 9. Procédure de rollback

- **VM isolée** : `qm down --purge` arrête la pile ; `--purge` supprime **deux** volumes Docker :
  `qm-<org>-pgdata` (Postgres) et `qm-<org>-coredata` (`/data` : état durable de l'agent, `app.db`,
  snapshots, transferts) — ne l'utiliser qu'après une sauvegarde vérifiée qui couvre `/data`, pas
  seulement Postgres. Repli antérieur : `qm rollback --to <cible>` (cible AWS/Render) n'a pas
  d'équivalent Docker ; le retour arrière réel est donc la version de l'image (core est épinglé par
  digest, on rebascule le digest) puis `qm up`.
- **Piste cluster (si débloquée)**: le chart Helm est réversible par `helm rollback` vers la révision précédente ; la base CNPG suit la procédure de restauration CNPG habituelle (`docs/operations/cnpg-cluster-inventory.md`) ; les secrets ESO suivent la rotation Doppler.
- Dans les deux cas, aucune bascule DNS ni exposition publique n'est ouverte par cette PR.

## 10. Statuts

| Contrôle | Statut | Preuve |
|---|---|---|
| Révision et images amont épinglées | PASS | `docs/contracts/qm-upstream-0.1.20.json`, digests résolus sur `ghcr.io` |
| Contrat de configuration | PASS | `qm check --json` (CLI 0.1.20) : `config.v1` pass |
| Rendu des manifests (piste VM) | PASS | `qm plan` : Postgres, réseau, core épinglé |
| Contrat de dépôt (garde-fous) | PASS | `tests/harness/qm-deployment-contract-test.sh` |
| Déploiement dans le cluster | BLOCKED | `no-self-hosted-sandbox-backend` (§4) |
| VM isolée provisionnée | NOT_TESTED | substrat `homelab-infra`, hors de ce dépôt |
| Preuve runtime | NOT_TESTED | aucun déploiement exécuté |

## 11. Reproductibilité

```bash
git clone --branch v0.1.20 --depth 1 https://github.com/yc-software/qm.git qm
mkdir deploy && cd deploy && npm init -y && npm install @yc-software/qm@0.1.20
npx qm init . --org <slug> --target docker --model-provider anthropic --email-transport smtp
npx qm check --json     # contrat de configuration
npx qm plan             # rendu, ne démarre rien
```

## 12. Suite

1. Décision de Paul sur le point 6 (fournisseur de sandbox hébergé, ou frontière Docker sur VM).
2. Si VM : demande de VM à `homelab-infra`, puis dépôt de déploiement dédié (`qm init`) et approvisionnement des secrets de l'opérateur via Doppler.
3. Si cluster : après décision, manifests de POC non activés (`k8s/optional/qm/`) avec le contrat
   de dépôt (CNPG `pg-shared` — ou une image pgvector si la mémoire vectorielle est requise —,
   ExternalSecret, CiliumNetworkPolicy, HTTPRoute interne), test de rendu et preuve runtime séparée.
