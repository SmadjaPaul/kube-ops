# Personal Analytics : portail quotidien et qualification BI (PLT-824)

Resultat vise : un dashboard unique, plusieurs lecteurs, chacun avec les seules donnees
autorisees ; Glance comme portail quotidien, la BI comme analyse, les applications metier
pour les actions. Pas de micro web app Life generaliste, pas d'achat.

Etat au 2026-12-09 : Glance et ses widgets non sensibles sont deployes ; la BI n'est
**pas** deployee et aucun candidat n'est retenu. Le test
`tests/harness/personal-analytics-contract-test.sh` controle les manifests suivis sous
`k8s/applications` ; il ne constitue ni un inventaire du cluster ni une garde generale
de deploiement.

## 1. Glance : portail non sensible livre

`k8s/applications/tools/glance` : Glance v0.8.8, configuration versionnee dans Git
(ConfigMap `glance-config`, montee en lecture seule sur `/app/config`), route unique sur
`Gateway/internal` (LAN, aucune exposition publique), CiliumNetworkPolicy portee par l'app.

Trois proprietes du produit, verifiees sur le code upstream v0.8.8, commandent le contrat :

- `auth` = `secret-key` + `users` : pas d'identity de cluster, un compte global ouvrirait tout a tous.
- OIDC / SAML absent : l'identite reelle vient du cluster (Authentik) ou d'une vue separee.
- `private` inexistant, `yaml.Unmarshal` non strict : `private: true` ne cacherait rien ; le contrat refuse la cle.

PR kube-ops#2583 (`1da0e318c`) est mergee. La verification post-merge a observe
`app-glance` Synced/Healthy et `APP_TEST=PASS` ; le test contractuel rapporte
`widgets=5 bi=0`. Le `bi=0` est le compte statique des repertoires candidats examines,
pas une observation du cluster. Cela prouve le portail non sensible au niveau RUNTIME,
pas une recette utilisateur ni l'isolation d'une BI. Les widgets prives restent refuses
tant que l'identite effective et les ACL ne sont pas prouvees.

## 2. Candidats BI et chemin d'identite lecteur

Hypotheses issues du mandat et de la documentation upstream ; rien n'est verifie en cluster.

| Candidat | Point fort | Point a prouver | Cout / licence |
|---|---|---|---|
| Superset OSS | OAuth, RBAC/RLS, export YAML des dashboards | RLS reellement appliquee a un acces direct ; SQL Lab, liens publics et rapports planifies desactives pour les lecteurs | OSS, cout = RAM/CPU |
| Shaper (SQL-first) | le SQL comme contrat, pas de couche de mesures | UX d'exploration et de drill-down face a Superset | OSS |
| Cube Core | couche semantique, API REST et SQL | **propagation de l'OIDC vers Cube** (JWT security context) : a prouver, pas a presumer | OSS ; complexite et licence a evaluer |

Controle documentaire amont (09/12, pas une preuve de notre configuration) :

- Superset documente des controles RLS applicatifs, mais precise que Superset n'est pas
  un pare-feu de base de donnees. En SQL Lab, les filtres RLS ne s'appliquent que si
  `RLS_IN_SQLLAB` est active. La version candidate devra etre >= 6.0.0 : l'avis officiel
  CVE-2026-23984 indique un contournement read-only SQL Lab avant 6.0.0.
- La documentation Superset indique que les cles de cache peuvent inclure RLS et macros ;
  le POC doit quand meme prouver l'isolation du cache avec deux identites.
- Shaper annonce un controle des lignes par jeton JWT. L'emission du jeton et sa
  correspondance avec `issuer + subject` Authentik restent a qualifier.
- Cube Core peut verifier un JWT via JWKS et exposer ses claims verifies dans le
  `securityContext`. La propagation effective des claims Authentik jusqu'aux policies
  doit etre executee ; la presence d'OIDC seule ne la prouve pas.

Sources upstream :
[Superset security](https://superset.apache.org/admin-docs/security/),
[Superset CVEs](https://superset.apache.org/docs/security/cves/),
[Superset caching](https://superset.apache.org/admin-docs/configuration/cache/),
[Shaper](https://github.com/taleshape-com/shaper),
[Cube data access control](https://cube.dev/product/data-access-control).

Evidence n'est pas retenue comme BI privee multi-utilisateur : l'identite lecteur n'y est
pas propagee. La duplication d'un dashboard par utilisateur n'est pas une cible.

### Cube Core OSS : qualification documentaire du 09-12

| Capacité | Disponibilité OSS documentée | Limite pour notre contrat |
|---|---|---|
| JWT/JWKS Authentik | Les API Core peuvent vérifier un JWT via JWKS URL et contrôler `iss`/`aud`; Authentik publie discovery et JWKS pour son provider OAuth2. | La configuration de notre issuer, audience et `sub` n'a pas été exécutée. |
| Contexte et politiques | Les claims vérifiés alimentent le `securityContext`; `queryRewrite` et les politiques de lignes/colonnes peuvent appliquer des filtres depuis ce contexte. | Le mapping Authentik → groupes/policies et le refus lorsque le principal manque restent à tester. |
| REST et SQL | L'API REST accepte l'authentification JWT. La SQL API utilise `checkSqlAuth(username, password)` et associe le contexte à cette authentification. | La doc ne montre pas de passage automatique du JWT REST à une connexion SQL de Superset ou Shaper. Garder la SQL API fermée aux lecteurs jusqu'à preuve d'une identité effective. |
| PostgreSQL direct / RLS | Cube peut contraindre les requêtes de son modèle sémantique. | Aucune propagation automatique du principal vérifié vers une GUC ou un rôle PostgreSQL n'est établie. La source doit refuser les clients directs ; une RLS par utilisateur n'est pas prouvée par Cube seul. |
| Cache / pré-agrégations | La clé de cache dérive de la requête SQL générée ; les contextes de compilation/refresh permettent de modéliser plusieurs tenants. | L'isolation des caches/rollups et leur invalidation après révocation ne sont pas garanties automatiquement par ces mécanismes ; test requis avec cache préchauffé. |
| Révocation | Expiration et mise à jour des JWKS sont documentées. | La révocation immédiate d'un JWT ou d'un partage avec un cache chaud n'est pas démontrée. |
| Superset / Shaper | La SQL API offre un protocole compatible PostgreSQL, utilisable par des clients SQL compatibles. | La compatibilité de transport ne prouve pas l'identité. Superset doit mapper chaque lecteur à `checkSqlAuth`; aucune intégration Shaper → Cube ni propagation OIDC n'est documentée dans ce contrôle. |

Sources Cube/Authentik/Shaper : [JWT et JWKS](https://docs.cube.dev/embedding/authentication/jwt),
[security context](https://docs.cube.dev/docs/data-modeling/access-control/context),
[access policies](https://docs.cube.dev/docs/data-modeling/data-access-policies),
[SQL API security](https://docs.cube.dev/reference/core-data-apis/sql-api/security),
[SQL API](https://docs.cube.dev/reference/core-data-apis/sql-api),
[pre-aggregations](https://docs.cube.dev/docs/pre-aggregations),
[Authentik OAuth2 provider](https://docs.goauthentik.io/add-secure-apps/providers/oauth2),
[Shaper security](https://taleshape.com/shaper/docs/security/).

Conclusion documentaire : Cube Core reste candidat pour une frontière REST validant Authentik
et appliquant les policies côté serveur ; ce contrôle ne sélectionne pas Cube et ne prouve
aucun runtime. Ne pas développer de passerelle d'identité secondaire. Les accès SQL BI,
Hermes via Agentgateway, la révocation et les caches restent à qualifier sur des fixtures.

Chemin d'identite a prouver de bout en bout : `Authentik (OIDC)` -> `BI` -> `moteur
semantique` -> `PostgreSQL`. Tant que le lien BI -> Cube n'est pas prouve, la cible de
repli est `BI -> PostgreSQL securise`, ou une autre solution OSS. Point structurant : une
RLS applicative ne suffit pas si un acces direct contourne les regles ; le role de la BI
ne doit donc etre ni superuser ni `BYPASSRLS`, et l'acces direct au cluster doit etre
refuse ou filtre.

## 3. Etat du POC : deux identites synthetiques non qualifiees

Sur fixtures (donnees reelles seulement apres PLT-822/823), avec le lot identite Orilue :
deux identites synthetiques, le meme dashboard, les memes requetes ; exports, API
directe, caches, drill-down, filtres forges et acces anonyme appliquent tous la meme regle
d'autorisation ; pour un lecteur, SQL Lab et SQL arbitraire, liens publics et rapports
planifies desactives ; l'acces direct a la base doit tenir la regle, pas seulement l'IHM ;
puis rapport activite / lecture / objectifs et usage supervise.

Criteres de choix a mesurer sur le POC : securite, UX, cout, simplicite ; RAM/CPU, cold
start, accessibilite mobile, backup/restore. Preference de marque exclue. Si Cube ajoute
trop de complexite ou de licence, il est differe.

Etat des preuves au 2026-12-09 :

| Controle | Etat | Preuve / limite |
|---|---|---|
| Glance non sensible | RUNTIME PASS | Merge `1da0e318c`, revision Synced/Healthy. |
| Inventaire statique BI | STATIC PASS | `bi=0` dans `personal-analytics-contract-test.sh` compte les repertoires candidats sous `k8s/applications` ; ce n'est pas un inventaire runtime. |
| Superset et Shaper sur deux identites, memes requetes et dashboard | NOT_TESTED | Aucun POC avec un serveur BI et des fixtures n'a ete execute. |
| Runtime local isole deja disponible | BLOCKED | Inventaire verifie le 2026-12-09 : `colima list` retourne `No instance found`, `podman machine list` ne montre aucune machine et Superset n'est pas installe. Cet inventaire ne couvre pas toutes les options de runtime. Aucun runtime n'a ete demarre ni contacte via socket. |
| API directe, filtres forges, export, cache et acces anonyme | NOT_TESTED | Pas de service BI ni d'identite de serving qualifiee. |
| SQL Lab, SQL arbitraire, liens publics et rapports planifies | NOT_TESTED | Aucun candidat n'a ete configure pour des lecteurs. |
| Isolation PostgreSQL directe apres reconstruction | NOT_PROVEN | PLT-822 n'a pas encore prouve la frontiere RLS effective. |
| CPU/RAM, cold start, UX desktop/mobile, backup/restore | NOT_TESTED | A mesurer sur le POC, sans deploiement durable. |

Decision de tranche : aucun candidat BI n'est selectionne pour le moment. La garde de
deploiement reste fermee ; des hypotheses documentaires sur OAuth, RLS ou SQL-first ne
remplacent pas les tests du candidat reel.

## 4. Decision

```yaml
end_to_end_proof: not_proven
```

Le contrat statique echoue si un repertoire candidat BI suivi sous `k8s/applications`
est declare sans `end_to_end_proof: proven` et sans `auth: oidc` dans son `app-test.yaml`.
Il ne voit pas les charges non suivies par ce scan et ne prouve pas l'absence de BI en
runtime. Le choix de la frontiere d'identite reste ouvert a PLT-822 ; une voie API validee
par JWT/JWKS devra etre representee et testee explicitement avant d'assouplir ou d'etendre
ce contrat OIDC.

Reste ouvert : la preuve de serving de PLT-822, la creation des identites synthetiques et
des groupes Authentik (action de Paul), puis le POC BI avec fixtures. Il devra tester les
chemins de refus et d'autorisation avant toute promotion ; aucun cout de ressource ou
usage utilisateur n'est declare `PASS` ici.
