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
| Technique `agent-headless` | jeton statique `backend.auth.externalAccess` (Secret `rhdh-poc-mcp-token`, genere dans le cluster) | plugins de `accessRestrictions` : `catalog`, `mcp-actions`, `search`, `software-catalog-mcp-extras`, `techdocs`, `techdocs-mcp-extras` | rotation du Secret (nouveau nom) : l'ancien jeton est refuse |
| Humaine deleguee | session OIDC Authentik (`signInPage: oidc`), resolver `emailLocalPartMatchingUserEntityName` | aucune restriction de plugin ni de role aujourd'hui | retrait du groupe Authentik, ou rotation de `AUTH_SESSION_SECRET` (toutes les sessions) |
| Anonyme | ni session, ni jeton | lecture presumee (H3), ecriture refusee | sans objet |

L'identite technique n'est pas un utilisateur delegue : RHDH 2.1 resout un jeton statique en sujet de service
(`subject: agent-headless`), sans entite `user:` ni groupes. Un agent qui partage le jeton partage l'identite de service, pas celle de son porteur.

## 2. Etat effectif lisible dans Git

- `backend.auth.externalAccess[0]` : `type: static`, `subject: agent-headless`, jeton `${MCP_TOKEN}`, `accessRestrictions` sur 6 plugins.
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
| `worker` | technique | `service:agent-headless` (jeton statique) | `catalog.entity.read` | plugins de `accessRestrictions`, filtre lecture seule |
| `reviewer` | humain | groupe Authentik | `catalog.entity.read` | aucune : idem |
| `sre` | humain | groupe Authentik | `catalog.entity.read` | aucune : aucun cluster ni instance Argo declares |
| `qm` | humain | groupe Authentik | `catalog.entity.read` | aucune : aucun plugin metriques declare |

`sre` et `qm` n'ont aujourd'hui aucune surface propre (les plugins `kubernetes` et `argocd` sont actives mais sans
cluster ni instance). Une matrice qui leur accorde autre chose que la lecture serait fictive. Les groupes Authentik sont nommes par PLT-720 : ce lot n'en depend pas.

## 4. Restriction par plugin n'est pas une permission effective

- `accessRestrictions` limite les **plugins** atteignables par le jeton. Dans un plugin atteint, rien ne distingue l'identite technique d'un humain.
- Le cadre de permissions de Backstage est optionnel ; sans lui, la politique par defaut est allow-all. Aucune regle par role n'existe donc dans le depot, et toute regle future doit employer l'identifiant exact de RHDH 2.1 (`use` par fonction) : un identifiant inconnu est ignore silencieusement et l'acces disparait sans erreur.
- Les seules barrieres effectives today sont le filtre `readOnly: true` du plugin `mcp-actions` (qui ne couvre ni l'API REST du catalogue ni les outils MCP) et `catalog.rules` (qui ne couvre pas l'identite).
- Le MCP n'echappe pas au cadre : RHDH 2.1 verifie chaque outil avec le `PermissionEvaluator` (`catalog.entity.read`, `catalog.entity.create`, `catalog.entity.delete`, `scaffolder.action.execute`) et renvoie `Unauthorized` sur `DENY`. Cadre desactive : aucune verification de role, la liste de plugins reste la seule barriere.

## 5. Regles declaratives ou en base

- RHDH 2.1 fournit un chemin declaratif : `rbac-policy.csv` (Casbin, `p, role, resource, action, effect` et `g, user, role`) et `rbac-conditional-policies.yaml` (droits par objet), provisions dans un ConfigMap et references par `permission.rbac.policies-csv-file` et `permission.rbac.conditionalPoliciesFile`.
- Les roles geres par l'UI RBAC sont persistes dans la base du deploiement : copie d'etat hors Git, hors de la maine de l'operateur.
- **Decision de ce lot : declaratif.** Les roles du portail sont des fichiers dans Git ; la base ne doit pas etre la source de verite. La persistance exacte en base et le schema des politiques conditionnelles seront confirmes sur la 2.1.0 au lot d'activation.

## 6. Exemple de configuration inerte

Jamais applique par ce lot : ce fragment vit dans les fixtures, hors chemins surveilles par Argo.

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
| `current-worker-catalog-write` | actuel | technique `agent-headless` | API catalogue, ecriture `Component` | allow (H1) |
| `current-worker-mcp-register` | actuel | technique `agent-headless` | outil `catalog-register-tool` | allow (H1) |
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

Mutations (preuve que chaque regle porte la decision) : `M1-filter-write-exposed` et `M2-filter-absent` ouvrent l'action d'ecriture ; `M3-plugin-allowed` ouvre `scaffolder` au jeton ; `M4-framework-off` et `M5-framework-off-worker` desactivent le cadre et rendent l'ecriture possible ; `M6-catalog-kind-removed` retire `Component` de `catalog.rules` et bloque l'ecriture. Le contrat echoue si une mutation n'inverse plus la decision attendue.

Hypotheses a mesurer au runtime : **H1** le jeton technique ecrit dans le catalogue (aucun cadre configure, politique allow-all) ; **H2** tout humain signe dans Authentik ecrit dans le catalogue (aucun modele de roles) ; **H3** la lecture anonyme du catalogue est possible.

## 8. Migration et retour arriere

- Ordre d'activation propose : ConfigMap des politiques (CSV) -> app-config `permission.enabled` -> sync Argo -> verification d'un humain signe et du jeton technique -> retrait des allowances historiques.
- Retour arriere : revert du commit Git Argo. Le cadre desactive restaure le comportement anterieur, qui autorisait tout humain authentifie : **aucun acces humain n'est perdu** par le retour, et aucune donnee n'est touchee (les regles vivent dans Git, la base est une copie re-provisionnee).
- Risque principal : RHDH 2.1 ignore silencieusement un identifiant de permission inconnu, donc une politique incomplete retire l'acces sans erreur. Prevention : garder une porte de secours (groupe operateur couvert par `human-admin`) et verifier un humain signe avant de conclure.

## 9. Ce qui n'est pas prouve et criteres d'activation

**NOT_TESTED** (aucun acces cluster dans ce lot) : resolution d'identite effective, autorisations reelles par role, acceptation du jeton par le serveur MCP, portee de la lecture anonyme, revocation effective d'une session ou d'un jeton, persistance des politiques RBAC en base. Les hypotheses H1, H2 et H3 sont des predictions du modele, pas des faits.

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
