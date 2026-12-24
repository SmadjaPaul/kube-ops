# RHDH 2.1 — Qualification des identites techniques et du RBAC (PLT-723)

Statut : qualification STATIC/CI. Lot documentaire : aucun changement de desired state. Ni `values.yaml` actif,
ni chart, ni Secret, ni RBAC cluster, ni reseau, ni Authentik, ni route, ni Agentgateway. Aucun acces cluster,
aucune emission de jeton, aucune activation de plugin, aucun second portail. L'activation et la migration sont
un lot distinct, apres decision operateur.

Perimetre : le portail RHDH de `k8s/applications/platform/rhdh-poc` (chart `redhat-developer-hub 3.4.21`,
RHDH `2.1.0`, Backstage `1.54.9`). Sources officielles : RHDH 2.1 `con-mcp-server-security-model.adoc`,
`con-rbac-policy-files.adoc`, `con-permission-and-rbac-changes-in-rhdh-2-1.adoc`, et Backstage
`docs/permissions/overview` (politique par defaut allow-all, cadre de permissions optionnel).

## 1. Identites : technique et humaine

| Identite | Source | Portee | Revocation |
|---|---|---|---|
| Technique `agent-headless` | jeton statique `backend.auth.externalAccess` (Secret `rhdh-poc-mcp-token`, genere dans le cluster) | plugins de `accessRestrictions` : `mcp-actions`, `search`, `software-catalog-mcp-extras`, `techdocs`, `techdocs-mcp-extras` | rotation du Secret (nouveau nom) : l'ancien jeton est refuse |
| Humaine deleguee | session OIDC Authentik (`signInPage: oidc`), resolver `emailLocalPartMatchingUserEntityName` | aucune restriction de plugin ni de role aujourd'hui | retrait du groupe Authentik, ou rotation de `AUTH_SESSION_SECRET` (toutes les sessions) |
| Anonyme | ni session, ni jeton | aucun accès au GET catalogue testé (401) | sans objet |

L'identite technique n'est pas un utilisateur delegue : RHDH 2.1 resout un jeton statique en sujet de service
(`subject: agent-headless`), sans entite `user:` ni groupes. Un agent qui partage le jeton partage l'identite de service, pas celle de son porteur.

## 2. Etat effectif lisible dans Git

- `backend.auth.externalAccess[0]` : `type: static`, `subject: agent-headless`, jeton `${MCP_TOKEN}`, `accessRestrictions` sur 5 plugins, sans `catalog`.
- `backend.actions.filter.include` : `[{attributes: {readOnly: true}}]` ; `backend.actions.pluginSources` : `catalog`, `techdocs`, `search`, `software-catalog-mcp-extras`, `techdocs-mcp-extras`.
- `catalog.rules` : `allow` de 10 types d'entites. Regle de visibilite par type, pas par identite.
- **Aucun bloc `permission` dans le `appConfig` de Git** : le cadre de permissions n'est pas configure. Le Deployment rendu ne definit pas `PERMISSION_ENABLED`, variable lue par l'app-config par defaut de l'image (`permission.enabled: ${PERMISSION_ENABLED}`).
- `dangerouslyAllowSignInWithoutUserInCatalog: true` : un humain Authentik dont la partie locale de l'adresse correspond a un nom d'entite se connecte sans etre dans le catalogue.
- Exposition : `HTTPRoute` sur `Gateway/internal` seulement, port 7007 ; `CiliumNetworkPolicy` : 7007 depuis les entites internes (`host`, `remote-node`, `ingress`) et le pod de smoke, metriques 9464 depuis `monitoring`. Pas de route publique.

## 3. Matrice de roles (cible)

| Role | Nature | Source | Permissions declarees | Surface reelle aujourd'hui |
|---|---|---|---|---|
| `human-admin` | humain | groupe Authentik a nommer (PLT-720) | `catalog.entity.read`, `catalog.entity.create`, `catalog.entity.delete`, `scaffolder.action.execute`, `policy.entity.read`, `policy.entity.update` | aucune : le cadre n'est pas actif |
| `human-authorized` | humain | groupe Authentik | `catalog.entity.read` | aucune : idem |
| `worker` | technique | `service:agent-headless` (jeton statique) | aucun rôle RBAC applicable au principal `service` | `accessRestrictions` borne les plugins ; `catalog` en est exclu, son API REST est refusée |
| `reviewer` | humain | groupe Authentik | `catalog.entity.read` | aucune : idem |
| `sre` | humain | groupe Authentik | `catalog.entity.read` | aucune : aucun cluster ni instance Argo declares |
| `qm` | humain | groupe Authentik | `catalog.entity.read` | aucune : aucun plugin metriques declare |

`sre` et `qm` n'ont aujourd'hui aucune surface propre (les plugins `kubernetes` et `argocd` sont actives mais sans
cluster ni instance). Une matrice qui leur accorde autre chose que la lecture serait fictive. Les groupes Authentik sont nommes par PLT-720 : ce lot n'en depend pas.

## 4. Restriction par plugin n'est pas une permission effective

- `accessRestrictions` limite les **plugins** atteignables par le jeton. Dans un plugin atteint, rien ne distingue l'identite technique d'un humain.
- Le jeton n'atteint pas le plugin `catalog` : REST et `/.backstage/actions/` du catalogue repondent 403. Le catalogue se lit par `software-catalog-mcp-extras`. Les outils `catalog:*` ne sont plus servis au jeton.
- `permissionAttribute` est ecarte : Backstage `backend-defaults` 0.17.8 refuse qu'un plugin ainsi restreint recoive une delegation de `mcp-actions` (`restricted and cannot be delegated`).
- Dans la meme version, `backend.actions.filter` s'applique aussi a l'invocation directe. Observe le 07/12 avec le jeton et une entree vide : `catalog:register-entity`, `unregister-entity` et `refresh-catalog-entity` repondent 404.
- Le cadre de permissions de Backstage est optionnel ; sans lui, la politique par defaut est allow-all. Les tests isolés confirment les permissions catalogue `catalog.entity.read` avec l'action `read` et `catalog.location.create` avec l'action `create` pour l'image épinglée. Les autres permissions doivent être vérifiées sur cette version avant usage.
- Les seules barrieres effectives today sont le filtre `readOnly: true` du plugin `mcp-actions` (qui ne couvre ni l'API REST du catalogue ni les outils MCP) et `catalog.rules` (qui ne couvre pas l'identite).
- Le MCP peut demander une décision au `PermissionEvaluator`, mais le sujet statique testé est un principal `service` que le RBAC intégré ne sait pas lier à un rôle. Le cadre actif avec cette identité ne prouve donc aucune restriction effective ; voir la qualification RUNTIME de PLT-731 ci-dessous.

## 5. Regles declaratives ou en base

- RHDH 2.1 fournit un chemin declaratif : `rbac-policy.csv` (Casbin, `p, role, resource, action, effect` et `g, user, role`) et `rbac-conditional-policies.yaml` (droits par objet), provisions dans un ConfigMap et references par `permission.rbac.policies-csv-file` et `permission.rbac.conditionalPoliciesFile`.
- Les roles geres par l'UI RBAC sont persistes dans la base du deploiement : copie d'etat hors Git, hors de la maine de l'operateur.
- **Decision de ce lot : declaratif.** Les roles du portail sont des fichiers dans Git ; la base ne doit pas etre la source de verite. La persistance exacte en base et le schema des politiques conditionnelles seront confirmes sur la 2.1.0 au lot d'activation.

## 6. Ancien exemple du modèle synthétique PLT-723

Ce fragment historique n'est jamais appliqué et ne doit pas servir de configuration d'activation : il
décrit le modèle synthétique PLT-723, pas les actions RBAC validées par l'image RHDH 2.1. Le pilote
PLT-731 emploie les actions runtime testées (`read` et `create`) dans sa fixture séparée.

```yaml
# app-config cible (inert)
permission:
  enabled: true
  rbac:
    enabled: true
    policies-csv-file: /config/rbac-policy.csv
    conditionalPoliciesFile: /config/rbac-conditional-policies.yaml
```

```csv
# rbac-policy.csv (Casbin) : p, role, resource, action, effect / g, identite, role
p, human-admin, catalog.entity.read, use, allow
p, human-admin, catalog.entity.create, use, allow
p, human-admin, catalog.entity.delete, use, allow
p, human-admin, scaffolder.action.execute, use, allow
p, human-admin, policy.entity.read, use, allow
p, human-admin, policy.entity.update, use, allow
p, human-authorized, catalog.entity.read, use, allow
p, worker, catalog.entity.read, use, allow
p, reviewer, catalog.entity.read, use, allow
p, sre, catalog.entity.read, use, allow
p, qm, catalog.entity.read, use, allow
g, group:default/rhdh-admin, human-admin
g, group:default/rhdh-users, human-authorized
g, group:default/rhdh-reviewers, reviewer
g, group:default/rhdh-sre, sre
g, group:default/rhdh-qm, qm
# Le sujet statique n'est pas une entite de catalogue : liaison a confirmer a l'activation.
g, service:agent-headless, worker
```

## 7. Contrat de tests (fixtures synthétiques, modèle local)

Fixtures : `tests/fixtures/rhdh-access/qualification.json`. Contrat : `tests/harness/rhdh-access-contract-test.sh`.
Le script calcule des décisions avec un modèle Python à partir de `appConfig`, du CSV et de la fixture. Il
n'émet aucune requête HTTP, ne démarre pas RHDH et ne contacte ni RHDH ni Authentik. Les résultats valident
uniquement la cohérence interne de ce modèle et des exemples déclaratifs; ils ne prouvent ni le comportement
du backend RHDH, ni la résolution des groupes OIDC/Authentik, ni l'autorisation runtime.

| Cas du modèle | Config | Identité synthétique | Surface / opération simulée | Décision calculée |
|---|---|---|---|---|
| `current-worker-mcp-read` | actuel | technique `agent-headless` | outil `fetch-catalog-entities` | allow |
| `current-worker-catalog-write` | actuel | technique `agent-headless` | API catalogue, ecriture | deny `plugin_not_in_access_restrictions` |
| `current-worker-catalog-update` | actuel | technique `agent-headless` | API catalogue, mise a jour | deny `plugin_not_in_access_restrictions` |
| `current-worker-catalog-delete` | actuel | technique `agent-headless` | API catalogue, suppression | deny `plugin_not_in_access_restrictions` |
| `current-worker-catalog-action-delete` | actuel | technique `agent-headless` | action `catalog`, suppression | deny `plugin_not_in_access_restrictions` |
| `current-worker-mcp-register` | actuel | technique `agent-headless` | action `software-catalog-mcp-extras`, ecriture | deny `action_not_exposed_by_filter` |
| `current-worker-action-write` | actuel | technique `agent-headless` | action `mcp-actions`, ecriture | deny `action_not_exposed_by_filter` |
| `current-worker-plugin-outside` | actuel | technique `agent-headless` | plugin `scaffolder` | deny `plugin_not_in_access_restrictions` |
| `current-human-catalog-write` | actuel | humain signe | API catalogue, ecriture `Component` | allow (H2) |
| `current-anonymous-write` | actuel | anonyme | API catalogue, ecriture | deny `unauthenticated_operation` |
| `current-anonymous-read` | actuel | anonyme | API catalogue, lecture | allow (H3) |
| `current-revoked-token-read` | actuel | technique, identifiant revoque | outil de lecture | deny `credential_revoked` |
| `target-admin-catalog-write` | cible | `human-admin` | API catalogue, ecriture `Component` | allow |
| `target-reviewer-catalog-write` | cible | `reviewer` | API catalogue, ecriture `Component` | deny `permission_denied_by_policy` |
| `target-reviewer-entity-delete` | cible | `reviewer` | API catalogue, suppression | deny `permission_denied_by_policy` |
| `target-worker-mcp-read` | cible | `worker` | outil `fetch-catalog-entities` | allow |
| `target-worker-mcp-register` | cible | `worker` | outil `catalog-register-tool` | deny `permission_denied_by_policy` |
| `target-authorized-read` | cible | `human-authorized` | API catalogue, lecture | allow |
| `target-anonymous-read` | cible | anonyme | API catalogue, lecture | deny `permission_denied_by_policy` |
| `target-scope-missing-read` | cible | humain sans scope `openid` | API catalogue, lecture | deny `scope_openid_missing` |
| `target-qm-write` | cible | `qm` | API catalogue, ecriture `Component` | deny `permission_denied_by_policy` |

Mutations (preuve que chaque regle porte la decision) : `M1-filter-write-exposed` et `M2-filter-absent` ouvrent l'action d'ecriture ; `M3-plugin-allowed` ouvre `scaffolder` au jeton ; `M4-framework-off` et `M5-framework-off-worker` desactivent le cadre et rendent l'ecriture possible ; `M6-catalog-kind-removed` retire `Component` de `catalog.rules` et bloque l'ecriture humaine ; `M7-catalog-reopened` rend `catalog` au jeton et rouvre la suppression. Le contrat echoue si une mutation n'inverse plus la decision attendue.

Hypotheses a mesurer au runtime : **H1** (close le 07/12, PLT-731) le jeton technique ecrivait dans le catalogue par REST ; **H2** tout humain signe dans Authentik ecrit dans le catalogue (aucun modele de roles). **H3** la lecture anonyme etait une prediction du modele PLT-723, desormais contredite par le smoke RHDH observe le 06/12 (`GET /api/catalog/entities?limit=1` retourne 401). Cette preuve vaut pour cet endpoint et ce smoke uniquement.

## 8. Migration et retour arriere

- Ordre d'activation propose : ConfigMap des politiques (CSV) -> app-config `permission.enabled` -> sync Argo -> verification d'un humain signe et du jeton technique -> retrait des allowances historiques.
- Retour arriere : revert du commit Git Argo. Le cadre desactive restaure le comportement anterieur, qui autorisait tout humain authentifie : **aucun acces humain n'est perdu** par le retour, et aucune donnee n'est touchee (les regles vivent dans Git, la base est une copie re-provisionnee).
- Risque principal : RHDH 2.1 ignore silencieusement un identifiant de permission inconnu, donc une politique incomplete retire l'acces sans erreur. Prevention : garder une porte de secours (groupe operateur couvert par `human-admin`) et verifier un humain signe avant de conclure.

## 9. Ce qui n'est pas prouve et criteres d'activation

**NOT_TESTED** dans le lot PLT-723 : resolution d'identite effective, autorisations reelles par role, acceptation du jeton par le serveur MCP, revocation effective d'une session ou d'un jeton, persistance des politiques RBAC en base. Au moment de PLT-723, les hypotheses H1 et H2 etaient des predictions du modele, pas des faits. La prediction H3 est contredite sur le chemin teste par le smoke RUNTIME ci-dessous.

Criteres d'activation (lot distinct, apres decision operateur) : noms de groupes Authentik fournis par PLT-720 ; schema des politiques conditionnelles valide sur la 2.1.0 ; forme exacte du sujet de service pour le role `worker` ; mesures runtime des hypotheses H1, H2 et H3 ; preuve qu'un humain signe conserve son acces en cible et apres retour arriere.

## 10. Fixture declarative de politique (STATIC uniquement)

`tests/fixtures/rhdh-access/policy.csv` est un exemple Casbin hors de tout chemin de deploiement : aucune
application, ConfigMap, valeur active ou controleur ne le consomme. Il rend explicites les relations
`group:default/rhdh-* → role` et le role `human-admin`; les noms de groupes restent des valeurs provisoires
du contrat PLT-723, a confirmer par PLT-720 avant toute activation. Le test lit ce CSV et verifie que les
permissions declaratives des roles correspondent a la matrice ci-dessus.

Les valeurs `identity.groups` des cas sont des entrees synthetiques explicites du modele. Elles ne sont pas
reconstruites depuis les roles par le test et ne prouvent pas que le resolver Authentik/RHDH emet ces groupes,
ni qu'ils correspondent aux membres reels. Le mapping effectif Authentik → entite utilisateur → groupes reste
NOT_TESTED.

La presence visuelle d'une page ou d'un bouton dans l'interface ne constitue pas une permission. Le modele
calcule une decision pour une operation representee comme API, y compris le cas hors UI, mais il n'appelle
pas l'API backend et ne verifie pas le comportement serveur. Le filtre UI, `accessRestrictions` des plugins
et le filtrage des actions ne remplacent pas une decision serveur. Le cas d'un humain sans groupe modelise
que `dangerouslyAllowSignInWithoutUserInCatalog: true` peut permettre une connexion OIDC sans entite catalogue;
il n'en prouve ni la resolution, ni l'attribution de groupe ou de role, ni l'acces API. Le cas
`target-unbound-ui-visible-model-deny` verifie uniquement la decision du modele Python.

`rollback` de cette fixture : revert de la PR de test/documentation. Comme aucun artefact n'est branche
sur la configuration active, le revert ne requiert ni mutation Authentik, ni changement de RBAC live, ni
migration de base. Une future activation devra avoir son propre diff, sa sauvegarde du fichier de politique
precedent et un retour arriere teste avant toute modification active.

## 11. Pilote admin RHDH 2.1 (PLT-731)

Etat : **STATIC PASS; consulter la PR #2398 pour l'état CI du head courant**, pilote **inactif**. La configuration de préparation est dans
`tests/fixtures/rhdh-access/rbac-pilot-values.yaml` et `rbac-pilot-configmap.yaml`; le Kustomize actif ne
les référence pas. Le backend RBAC et permission sont préinstallés dans l'image RHDH 2.1 ; le frontend
est épinglé dans le fragment au digest vérifié `oci://quay.io/rhdh/backstage-community-plugin-rbac@sha256:491b1a30c1825d76a8b23fb84ec819c699ec184c64d0d30e6bbbf710d5d469b3`.
Le framework et le frontend restent désactivés dans le fragment. Le
pilote admin utilise l'identité humaine canonique `user:default/smadjapaul`; l'accès à l'application
reste borné par le groupe Authentik existant `authentik-admins`. La politique préparée donne
`catalog.entity.read`/`read` au rôle admin, au groupe existant `family` et au groupe proposé `rhdh-sre`.
Le principal technique `service:agent-headless` n'est pas lié à un rôle car le RBAC intégré rejette les
liaisons `service:`. Aucun droit d'écriture ou de suppression n'est accordé aux rôles de personnes.

Le choix minimal des groupes humains est donc : `authentik-admins` existant pour borner l'admission
admin, `family` existant pour la famille et `rhdh-sre` comme unique groupe Authentik complémentaire
proposé. `dev` et `Kubectl Users` ne sont pas réutilisés, leurs membres et périmètres n'étant pas
qualifiés pour SRE. Les agents techniques n'ont pas besoin de groupe Authentik s'ils restent des
principaux `service`; toutefois, RHDH RBAC 2.3.6 n'accepte pas ce type de principal et le jeton statique
contourne le refus d'écriture testé. Il faut une voie d'identité agent compatible avec le framework
avant de leur promettre l'accès lecture seule. Les règles `family`/`rhdh-sre` restent inertes tant que
le provisioning ne fournit pas les entités `Group`/`User` et appartenances attendues.
Kubernetes est branché en lecture seule sur des namespaces listés depuis PLT-781 (voir rhdh-kubernetes-argocd-readonly.md), sans filtrage par identité ; Argo CD reste sans instance.

Qualification runtime en lecture seule du 06/12/2026 (cluster homelab, identité `agent-operator`) :

| Capacité | Etat et preuve |
|---|---|
| Argo CD / workloads | `app-rhdh-poc` Synced/Healthy sur `e4b9562ba023d0ac65a6e72a69fbd71be84ac815`; workloads 2/2 prêts. |
| Catalogue / TechDocs / MCP | dernier smoke du 03/12/2026 : `SMOKE=PASS`, catalogue Atlas et facettes présents, TechDocs Atlas HTTP 200, lecture MCP des décisions et TechDocs réussie. |
| Refus sans identité | MCP anonyme `401`; GET direct catalogue sans jeton `401`; agent Scaffolder `403`. |
| Charge mémoire | RHDH 484 MiB + PostgreSQL 389 MiB = 873 MiB, sous 2 GiB. |
| Plugins / vues | OIDC, Kubernetes, Argo CD, MCP et Scorecards déclarés. Le chargement individuel n'est pas prouvé par les logs consultés; Kubernetes/Argo CD ont des listes clusters/instances vides. Search et Scorecards restent non testés. |
| Observabilité | 4 ressources orphelines signalées par Argo; le Job smoke terminé apparaît not-ready dans Grafana malgré son succès. |

Test d'intégration isolé RHDH 2.1 (image épinglée, SQLite jetable, jetons de test sans secret de production,
06/12/2026) : le backend RBAC démarre et parse le CSV, mais rejette `g, service:default/agent-headless, ...`
(`Unsupported kind service`). L'identité statique reste un credential `service` même si `subject` est
un `user:`. GET catalogue : anonyme `401`, agent et principal non lié `200`. POST
`/api/catalog/locations` : anonyme `401`, agent `201`; une règle explicite `catalog.location.create`
`create`/deny pour son rôle ne bloque pas le credential de service. `/api/permission/authorize` répond
`403` pour ce credential. **Conclusion RUNTIME : FAIL** pour le cloisonnement de l'agent technique ; ne
pas activer le RBAC avec le sujet MCP actuel. Le flux MCP n'a pas été exercé dans ce conteneur isolé.
Avec un vrai token utilisateur émis par le fournisseur guest de test isolé, un utilisateur lié au rôle
lit le catalogue (`200`), voit la création de location refusée (`403`) et obtient `DENY` sur
`catalog.location.create`. Un utilisateur sans rôle reçoit aussi `DENY` en lecture (la liste répond
`200` vide), `403` sur création; l'anonyme reçoit `401` en lecture et en écriture. **Conclusion
RUNTIME : PASS** pour l'évaluation RBAC des vrais principaux `user`; ce test ne prouve pas l'OIDC
Authentik. Le mapping `family` Authentik → catalogue, l'identité OIDC admin et les permissions MCP
restent `NOT_TESTED`.

Activation (geste propriétaire, après revue de cette PR) : vérifier que l'identité de la session OIDC est
bien `user:default/smadjapaul` et que cette connexion reste limitée à `authentik-admins`; puis faire une PR
distincte qui branche le ConfigMap et le volume, active le plugin et `permission.enabled`, sans modifier
Authentik, Kubernetes, Argo CD ni les secrets. Ne pas présenter cette PR de préparation comme activable :
le principal agent actuel échoue déjà au test de refus REST. Avant activation, obtenir une identité agent
compatible et prouver avec des credentials utilisateur réels : lecture autorisée, écriture/suppression
refusées, anonyme et compte sans rôle refusés, puis révocation après réauthentification. Aucun de ces
résultats n'est revendiqué pour une identité humaine Authentik.

Retrait de `catalog` du jeton agent (07/12/2026, PLT-731) : STATIC. Preuve attendue apres sync : `SMOKE=PASS`, avec S01, S02, S05 a S07 (lecture catalogue et TechDocs par MCP) et S11 a S13 (403). Le FAIL RUNTIME du 06/12 ci-dessus porte sur le jeton avec `catalog`.

Rollback : revert de la PR d'activation pour remettre le plugin et `permission.enabled` à `false`, puis
confirmer Argo Synced/Healthy et répéter le smoke de lecture. Cette PR de préparation seule ne touche pas
la configuration active et ne requiert aucun rollback runtime.

Observe le 24/12/2026 dans les logs du Job smoke : `SMOKE=PASS` avec S11 a S13. RUNTIME : PASS.

Refus sans identite (24/12/2026, requetes sur la route interne) : `401` pour le catalogue, Search, TechDocs
(metadonnees et pages), Kubernetes, Scorecards, Scaffolder et MCP. RUNTIME : PASS. La sonde S14 du smoke repete
Search, TechDocs, Kubernetes et Scorecards. Argo CD n'est pas qualifie (aucune instance).
