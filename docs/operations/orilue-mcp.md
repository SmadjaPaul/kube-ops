# Outils d'Orilue pour l'agent personnel (PLT-1185)

Statut : **serveur et clients Authentik déclarés, sans route** : aucun assistant ne peut encore s'en servir. De
`k8s/optional/orilue-mcp`, `gateway/` n'est pas importé. Décisions et conditions : ADR 0015 du dépôt Orilue.

Chaîne : Rakazo → `/orilue/mcp` (connexion Authentik, aucune clé) → échange du jeton chez Authentik → Orilue, qui relit la
délégation à chaque appel.

| Élément | Fichier de `k8s/optional/orilue-mcp` |
|---|---|
| Trois clients, Paul seul | `auth/authentik-blueprint.staged.yaml`, chargé par sa copie `apps-orilue-agent.yaml` |
| Secret d'échange, créé dans le cluster | `auth/oidc-mcp-gateway--orilue.yaml`, `gateway/externalsecret.yaml` |
| Route, outils et gardes | `gateway/route.staged.yaml` |
| Serveur, un seul processus | `deployment.yaml`, `service.yaml`, `externalsecret.yaml` |
| Mots de passe des deux comptes PostgreSQL | `database/` |
| Réseau | `networkpolicy.yaml`, `gateway/networkpolicy.yaml`, `database-network/` |
| Contrat | `tests/harness/orilue-mcp-route-test.sh` |

## Ce que l'échange sait faire (Authentik 2026.11.1, agentgateway 1.8.1)

- Authentik écrit `act` quand la requête porte un
  [`actor_token`](https://github.com/goauthentik/authentik/blob/version/2026.11.1/authentik/providers/oauth2/token/token_exchange.py).
  La passerelle ne peut pas fournir ce jeton seule : elle exige une
  [adresse absolue](https://github.com/agentgateway/agentgateway/blob/v1.8.1/crates/agentgateway/src/http/auth/oauth/mod.rs)
  comme type, et celui d'Authentik n'en est pas une.
- Voie retenue : le client `orilue-agent` écrit lui-même `act`, une constante. Elle veut dire « venu par cette route », pas
  « tel assistant ».
- Joué sur la plateforme le 02/01/2027 : `ORILUE_AGENT_ESSAI=PASS`, RUNTIME (relevé ci-dessous).

## Essai sur la plateforme

| Relevé | |
|---|---|
| Quand, par qui | 02/01/2027 vers 11:00 UTC, agent du Mac sous mandat, avec la commande ci-dessous |
| Versions | Authentik 2026.11.1 en service, script et blueprint de kube-ops `main` `c31d3162` |
| Résultat | `ORILUE_AGENT_ESSAI=PASS`, code 0 |
| Prouve (RUNTIME) | le vrai Authentik accepte le blueprint, échange le jeton, écrit `act` et refuse les cas interdits |
| Ne couvre pas | le blueprint chargé pour de bon, la page de connexion, la passerelle réelle, Orilue, Rakazo |

À refaire après une montée d'Authentik ou un changement du blueprint, par un agent admin sous mandat, depuis un
clone de homelab-infra voisin de kube-ops. L'essai charge le blueprint, crée deux personnes fictives et joue l'échange et les refus, dans une
transaction toujours annulée : rien ne reste, même après une coupure. Il dure quelques secondes et n'affiche ni jeton ni secret.

```bash
cd homelab-infra
K=../kube-ops
just kubectl -n auth exec -i deploy/authentik-worker -- \
  ak shell -c "$(cat $K/scripts/orilue-agent-essai.py)" \
  < $K/k8s/optional/orilue-mcp/auth/authentik-blueprint.staged.yaml
```

Attendu : `ORILUE_AGENT_ESSAI=PASS`, code 0. Un `FAIL` arrête la mise en service.

## Exposition

La route vit sur `mcp.smadja.dev` (Gateway interne). Mais les pods `cloudflared` atteignent déjà le port 3000 de la passerelle :
le réseau ne suffit donc pas à fermer la route. La barrière est le jeton Authentik, exigé en mode `strict` pour la seule audience
`mcp-orilue`, puis la délégation dans Orilue. Le serveur lui-même n'est joignable que par la passerelle et le nœud.

## Mise en service

Accord de Paul avant l'étape 2. Le contrat a un verrou par étape, `OPEN` dans `tests/harness/orilue-mcp-route-test.sh` : la PR de
l'étape met le sien à `True`, dans l'ordre. Le contrat refuse un fichier importé trop tôt, et un verrou ouvert sans import.

### 0. Comptes (`comptes`) : finie le 02/01/2027

- Les deux comptes de `cluster.yaml` ont un rôle chacun (#3558). Les migrations `0010` et `0011` sont passées.
- Preuve d'isolation refaite avec ces comptes : `ISOLATION_PASS`, 47 `PASS`, puis `TEARDOWN_DONE`. Outil : Orilue `f1f3f4f9` (Orilue#31).
- Réglages de la preuve retirés (#3559), puis `proof_day.py check` : `GONE`.

Refaire la preuve seulement après une migration ou un changement de droits.

### 1. Serveur (`serveur`, verrou ouvert)

Un pod, sans SQL. Image : Orilue `f1f3f4f9` ; `orilue-api` garde `81596a5`. Après la synchronisation, `orilue-mcp` doit être `Ready`, sans
redémarrage en boucle. Au premier passage, il peut attendre son Secret ou PostgreSQL : les droits et la règle réseau viennent d'une autre Application.

Il démarre sans les clients de l'étape 2 : il lit les clés de `orilue-agent` au premier appel qui porte un jeton, pas au démarrage. D'ici là,
un appel sans jeton rend 401, et un jeton bien formé rend 503.

dbt n'est pas nécessaire ici : sans `health_summary` ni `tasks`, l'outil répond qu'il n'a pas de source. Ces tables, et leur lecture par
`orilue_agent_reader`, viennent avec les vraies mesures.

`PGSERVICEFILE` nomme un fichier de deux services, `orilue_mcp_reader` et `orilue_mcp_writer` : chacun donne son compte et son mot de
passe. Au démarrage, le processus refuse un compte qui a une autre appartenance que la sienne. Garder **un seul replica** : les limites
d'appels (60 par minute, dont 20 écritures) sont en mémoire, et deux processus les doubleraient.

### 2. Identités (`identites`, verrou ouvert)

Trois clients, leur secret d'échange (créé dans le cluster, aucune clé à coller) et sa lecture par Authentik et par la passerelle.

**Avant la fusion**, vérifier que le groupe du propriétaire ne contient que Paul. Ses membres sont gérés dans Authentik, pas dans Git :

```bash
cd homelab-infra && bash ../kube-ops/scripts/orilue-essai.sh membres
```

Attendu : une seule ligne `MEMBRE`, le compte de Paul, puis `MEMBRES=1`. Autre résultat : ne pas fusionner. La commande lit seulement ;
elle compte aussi les groupes enfants. Relevé par l'agent du Mac le 02/01/2027 vers 13:05 UTC : `MEMBRES=1`, compte `paul` (RUNTIME). Ce
relevé vaut pour cette heure : un membre peut être ajouté après.

**Après la fusion** : Authentik redémarre (serveur et worker), comme à chaque changement de blueprint. Attendu, sans connexion :

```bash
for c in mcp-orilue mcp-orilue-echange orilue-agent; do
  curl -sS -o /dev/null -w "$c %{http_code}\n" "https://auth.smadja.dev/application/o/$c/jwks/"
done
```

`200` trois fois. Un `404` : le blueprint n'est pas appliqué ; **ne pas fusionner l'étape 3**. Jouer ensuite 4a.

### 3. Route (`route`)

**Jamais dans la même PR que l'étape 2.** La passerelle charge au démarrage les clés de toutes ses routes et s'arrête s'il en manque une :
constaté en local avec agentgateway 1.8.1, la version déployée (`failed to load JWKS`, code 1, plus aucune route). Authentik et la passerelle
sont deux Applications Argo CD, sans ordre entre elles. Le nouveau pod échouerait pendant que l'ancien sert, mais toute éviction ou tout
redémarrage du nœud fermerait alors **toutes** les routes.

Importer `k8s/optional/orilue-mcp/gateway` dans `mcp-gateway/kustomization.yaml`. Lire `MCP_ORILUE_CLIENT_SECRET` dans `deployment.yaml`
(`optional: true`) et ajouter son Secret au rechargement. Copier la route telle quelle dans `config.yaml`, et l'ajouter à
`mcp-gateway-contract-test.sh`.

### 4. Ouvrir l'espace et prouver

Par un agent admin sous mandat, sur le Mac, depuis homelab-infra. `ORILUE` est le chemin d'un clone d'Orilue au commit `a061600` ou après, `PYTHON` celui d'un
Python avec son paquet installé ([préparation](https://github.com/SmadjaPaul/Orilue/blob/main/docs/runbooks/isolation-proof-day.md)).

```bash
cd homelab-infra && export ORILUE=<clone Orilue> PYTHON=<python>
E=../kube-ops/scripts/orilue-essai.sh
```

#### 4a. Personne fictive, avant l'étape 3

**Une personne fictive ne peut pas aller jusqu'au bout dans Rakazo.** Un compte de test du groupe `family` entre dans Rakazo, mais
`/orilue/mcp` n'admet que le groupe de Paul. L'y ajouter lui ouvrirait aussi les autres routes de ce groupe (courriels, maison) : interdit.

Preuve équivalente, sans navigateur ni donnée réelle : Authentik échange un vrai jeton pour une personne qui n'existe que dans une
transaction annulée. Le jeton sert ensuite dans le pod `orilue-mcp`, contre la vraie base. Aucun compte n'est créé, aucun membre ajouté.

| # | Commande | Attendu |
|---|---|---|
| 1 | `bash $E fictive` (une minute environ) | les lignes ci-dessous, dans cet ordre, code 0 |
| 2 | `bash $E nettoyer`, seulement si `ORILUE_NETTOYAGE=FAIL` ou après une coupure | `ORILUE_NETTOYAGE=PASS` |

1. `space: created`, deux `linked`, `delegation: created`, puis `SHOWN nothing was written` ; les mêmes, puis `APPLIED`.
2. Dix `PASS` : 401 sans jeton et avec un jeton modifié, cinq outils dont deux écritures, création, modification, version dépassée, annulation.
   Puis `ORILUE_MCP_ESSAI=PASS`.
3. `delegations revoked: 1`, `PASS la delegation coupe la session : 403`, les heures `DERNIER_ACCEPTE`, `PREMIER_REFUS` et `REVOQUE` (UTC),
   puis `DELAI=…`, deux `PASS` et `ORILUE_COUPURE=PASS`. `DELAI` = `PREMIER_REFUS` − `REVOQUE`, un majorant. Limite : 5 secondes, plus
   1,2 seconde d'incertitude (un appel toutes les 1,2 s). Au-delà, ou si un appel envoyé plus de 5 secondes après la révocation est accepté :
   `FAIL`, code 1. Les deux heures viennent du même nœud ; un refus daté d'avant la révocation est aussi un `FAIL`.
4. Nettoyage, joué aussi après une erreur : `DRY_RUN nothing was erased`, `ERASED`, `ORILUE_NETTOYAGE=PASS`. Espace, identités, délégation et
   versions sont effacés, et l'absence d'identité fictive est relue en base avant ce `PASS`. Restent les
   lignes du journal d'accès (identifiant sans contenu) et les sauvegardes, jusqu'à leur rotation.

`ARRET : … est actif` : une extension garde le texte SQL ; rien n'est écrit, régler d'abord qui la lit.

Répété en entier le 02/01/2027, en local : code d'Authentik 2026.11.1, `orilue-mcp` et PostgreSQL 18 réels, `PASS`. Sur la plateforme : `NOT_TESTED`.
Non couverts : la connexion de Paul, la passerelle entre Rakazo et Orilue. C'est l'objet de 4b.

#### 4a bis. Deux personnes fictives (PLT-1207)

Après la migration `0013` et sa preuve d'isolation ([orilue-api](orilue-api.md)), serveur à l'image `a061600`. Même principe que 4a : deux
personnes dans une transaction annulée, deux vrais jetons, la vraie base. Sans route, aucun proche ne peut s'en servir pendant l'essai.

| # | Commande | Attendu |
|---|---|---|
| 1 | `bash $E deux` (deux minutes environ) | les lignes ci-dessous, `ORILUE_DEUX=PASS`, `first calls: forbidden`, `ORILUE_NETTOYAGE=PASS`, code 0 |
| 2 | `bash $E proches-fermer`, puis `bash $E nettoyer`, seulement après une coupure ou un `ORILUE_NETTOYAGE=FAIL` | `first calls: forbidden`, `ORILUE_NETTOYAGE=PASS` |

1. Deux `PASS` : chacune est refusée tant que rien n'est permis. Puis `first calls: allowed, N people of N+2` : deux places, pas plus.
2. Quinze `PASS` : le premier appel ouvre un espace vide à chacune ; chacune écrit sous le même code et ne voit que son texte (cap, export,
   détail) ; modifier ou annuler avec la version de l'autre est refusé.
3. `delegations revoked: 1`, puis trois `PASS` : la personne 1 reçoit 403 et rien ne se rouvre, la personne 2 lit et écrit toujours.

L'essai permet les premiers appels une minute environ, puis les referme, même après une erreur. Il refuse de démarrer
(`ARRET`) s'ils sont déjà permis. `bash $E deux family` joue le même essai avec deux membres de `family` : sans la liaison de ce groupe,
Authentik refuse l'échange.

Répété en entier le 02/01/2027, en local : code d'Authentik 2026.11.1, serveur d'Orilue `a061600`, PostgreSQL 18, à côté de l'espace d'une autre
personne : `PASS`, et cet espace ne change pas. Sur la plateforme : `NOT_TESTED`.

#### 4b. Paul, après l'étape 3

| # | Qui | Geste | Attendu |
|---|---|---|---|
| 1 | agent | `curl -sS -o /dev/null -w '%{http_code}\n' -X POST https://mcp.smadja.dev/orilue/mcp` | `401` |
| 2 | agent | `bash $E paul-lecture` | `space: created`, `delegation: context.read`, `APPLIED`. Lecture seule, 24 heures : aucune écriture n'est encore possible |
| 3 | Paul | Rakazo, https://ai.smadja.dev/app?mcp, « Ajouter un serveur » : nom « Mon cap », « Moi uniquement », `https://mcp.smadja.dev/orilue/mcp`, puis « Connecter OAuth » et accepter | connecté, cinq outils. Aucune clé à coller |
| 4 | Paul | « Autorisations des outils » du serveur : **mettre** `modifier` et `annuler` sur **« Demander »**, avant toute demande | réglage gardé après rechargement de la page |
| 5 | Paul | « Lis mon cap. » | réponse, cap vide au premier essai |
| 6 | Paul | « Crée un objectif : essai. » | **une carte s'affiche** ; la **refuser** |
| 7 | agent | `just kubectl -n orilue logs deploy/orilue-mcp --since=15m \| grep -c 'operation=modifier'` | `0` : la carte a arrêté la demande. Autre nombre : l'appel est parti sans carte, Orilue l'a refusé (`status=403`). **Ne pas passer au geste 8** ; revoir le 4 |
| 8 | agent | `bash $E paul-montrer`, puis `bash $E paul-ouvrir` | `delegation: previous one revoked`, `created`, `APPLIED`. Lecture et écriture, 90 jours |
| 9 | Paul | la même demande, accepter ; puis faire changer le texte, puis « Annule » | une carte par écriture ; le premier texte revient |
| 10 | agent | `just kubectl -n orilue logs deploy/orilue-mcp --since=15m \| grep orilue.access` | `operation=mon_cap`, `modifier`, `annuler`, avec `actor=agent:<délégation>` |
| 11 | agent | `bash $E paul-couper`, conversation ouverte ; Paul redemande « Lis mon cap » | `delegations revoked: 1` ; l'outil refuse, `status=403` au journal |
| 12 | agent | `bash $E paul-ouvrir` | `delegation: created`, l'outil répond de nouveau |

**Sans le geste 4, rien ne promet une carte.** Rakazo v0.43.0 (code lu) : un outil sans règle suit le mode du compte, « Auto » par défaut, où un
modèle peut laisser passer une écriture sans carte ([détail](modifier-assistant.md#demande-daccord-dans-lassistant)). Ni la passerelle ni Orilue
ne peuvent l'imposer. Ne choisir ni « Toujours autoriser » sur une carte, ni le mode « Ne jamais demander » sur ce compte.

L'objectif d'essai de Paul reste dans son historique : Orilue n'efface pas une ligne seule. Tout effacer, avec son accord écrit :
[erase-person.md](https://github.com/SmadjaPaul/Orilue/blob/main/docs/runbooks/erase-person.md). Renouveler avant 90 jours : `bash $E paul-ouvrir`.

## Couper

| Geste | Effet |
|---|---|
| `orilue-essai.sh paul-couper` : révoquer la délégation dans Orilue | prochain appel refusé ; un appel déjà admis vit 5 secondes au plus. Coupe tous les assistants de la route |
| `orilue-essai.sh personne-couper COMPTE` (compte Authentik) | la même chose pour une autre personne, elle seule. `personne-rouvrir COMPTE` rend l'accès, avec son accord |
| `orilue-essai.sh proches-fermer` | aucun nouvel espace ne s'ouvre et aucune délégation ne se renouvelle ; personne n'est coupé |
| Sortir la personne du groupe du propriétaire | plus d'échange ; la passerelle réutilise le jeton gardé 5 minutes au plus, et il expire en 10. Coupe aussi ses autres routes |
| Retirer la route de `config.yaml` | tout le monde, après synchronisation |

**Couper d'abord, sortir du groupe ensuite.** `personne-couper` ne trouve qu'un membre d'un des deux groupes. Sortie avant la coupure, la personne
n'obtient plus de jeton, mais sa délégation reste : remise dans le groupe avant l'échéance, elle retrouverait l'accès.

Retour arrière des étapes : **la route d'abord, les identités ensuite**. Annuler les identités pendant que la route existe ne supprime rien dans
Authentik (un blueprint retiré laisse ses objets), mais la passerelle dépendrait de clients que Git ne décrit plus. Pour les supprimer :
`state: absent` dans `apps-retired.yaml`, une fois la route partie.
