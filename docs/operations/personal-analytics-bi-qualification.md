# Personal Analytics : portail quotidien et qualification BI (PLT-824)

Resultat vise : un dashboard unique, plusieurs lecteurs, chacun avec les seules donnees
autorisees ; Glance comme portail quotidien, la BI comme analyse, les applications metier
pour les actions. Pas de micro web app Life generaliste, pas d'achat.

Etat au 2026-12-08 : le portail Glance (widgets non sensibles) est declare et contractuelise (pas encore deploye)
par `tests/harness/personal-analytics-contract-test.sh`. La BI n'est **pas** deployee : sa
selection et sa preuve d'autorisation end-to-end restent ouvertes (STATIC et CI, RUNTIME a
venir apres merge).

## 1. Glance : livre dans cette PR

`k8s/applications/tools/glance` : Glance v0.8.8, configuration versionnee dans Git
(ConfigMap `glance-config`, montee en lecture seule sur `/app/config`), route unique sur
`Gateway/internal` (LAN, aucune exposition publique), CiliumNetworkPolicy portee par l'app.

Trois proprietes du produit, verifiees sur le code upstream v0.8.8, commandent le contrat :

- `auth` = `secret-key` + `users` : pas d'identity de cluster, un compte global ouvrirait tout a tous.
- OIDC / SAML absent : l'identite reelle vient du cluster (Authentik) ou d'une vue separee.
- `private` inexistant, `yaml.Unmarshal` non strict : `private: true` ne cacherait rien ; le contrat refuse la cle.

Les widgets prives n'ouvriront qu'apres preuve d'identite effective (vues separees et ACL
prouvees) ; jusque-la, le contrat les refuse.

## 2. Candidats BI et chemin d'identite lecteur

Hypotheses issues du mandat et de la documentation upstream ; rien n'est verifie en cluster.

| Candidat | Point fort | Point a prouver | Cout / licence |
|---|---|---|---|
| Superset OSS | OAuth, RBAC/RLS, export YAML des dashboards | RLS reellement appliquee a un acces direct ; SQL Lab, liens publics et rapports planifies desactives pour les lecteurs | OSS, cout = RAM/CPU |
| Shaper (SQL-first) | le SQL comme contrat, pas de couche de mesures | UX d'exploration et de drill-down face a Superset | OSS |
| Cube Core | couche semantique, API REST et SQL | **propagation de l'OIDC vers Cube** (JWT security context) : a prouver, pas a presumer | OSS ; complexite et licence a evaluer |

Evidence n'est pas retenue comme BI privee multi-utilisateur : l'identite lecteur n'y est
pas propagee. La duplication d'un dashboard par utilisateur n'est pas une cible.

Chemin d'identite a prouver de bout en bout : `Authentik (OIDC)` -> `BI` -> `moteur
semantique` -> `PostgreSQL`. Tant que le lien BI -> Cube n'est pas prouve, la cible de
repli est `BI -> PostgreSQL securise`, ou une autre solution OSS. Point structurant : une
RLS applicative ne suffit pas si un acces direct contourne les regles ; le role de la BI
ne doit donc etre ni superuser ni `BYPASSRLS`, et l'acces direct au cluster doit etre
refuse ou filtre.

## 3. POC : deux identites synthetiques

Sur fixtures (donnees reelles seulement apres PLT-822/823), avec le lot identite Orilue :
deux identites synthetiques, le meme dashboard, les memes requetes ; exports, API
directe, caches, drill-down, filtres forges et acces anonyme appliquent tous la meme regle
d'autorisation ; pour un lecteur, SQL Lab et SQL arbitraire, liens publics et rapports
planifies desactives ; l'acces direct a la base doit tenir la regle, pas seulement l'IHM ;
puis rapport activite / lecture / objectifs et usage supervise.

Criteres de choix, a mesurer sur le POC : securite, UX, cout, simplicite ; RAM/CPU, cold
start, accessibilite mobile, backup/restore. Preference de marque exclue. Si Cube ajoute
trop de complexite ou de licence, il est differe.

## 4. Decision

```yaml
end_to_end_proof: not_proven
```

Le contrat refuse toute application BI (superset, shaper, cube) tant que ce statut n'est
pas `proven` et que l'app BI ne declare pas un OIDC natif (`auth: oidc` dans son `app-test.yaml`).

Reste ouvert : la creation des identites synthetiques et des groupes Authentik (action de
Paul), la preuve RUNTIME de l'isolation des donnees, et la mesure du cout en ressources.
