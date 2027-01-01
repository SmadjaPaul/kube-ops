# Accès IA par personne

PLT-1115. Une personne a une clé d'IA, un quota quotidien commun à ses services et une mesure de sa consommation.
Version 1 : l'espace Postmill d'une première personne.

```text
compte Authentik ── sub ──> identifiant neutre p-… (empreinte, 12 caractères)
                                   │
resources.yaml (agentgateway) : la déclaration : clé, modèles, plafond du jour
                                   │ clé générée dans le cluster
            llm-postmill--p-… ─────┼──> passerelle : quota, plafond d'images, mesure api_key="p-…"
                                   └──> register-ai.cjs ──> l'espace Postmill de ce compte
```

## Choix

- **La personne est la clé.** Dans Agentgateway v1.7.0, un budget appartient à une clé : son compteur est rangé sous
  l'empreinte de la clé et le nom du budget (`crates/agentgateway/src/http/budget/mod.rs`, `budget_id`). Deux clés ne
  partagent donc jamais un budget, même avec le même nom ou le même `owner`. Le quota commun s'obtient en donnant **la
  même clé** à tous les services d'une personne. Le compteur est dans SQLite, écrit toutes les 5 secondes et à l'arrêt.
- **Pas de second registre.** Authentik reste la liste des personnes. `identifiant = "p-" + sha256("ia-personne:" +
  sub)`, 12 premiers caractères. Le `sub` est le même pour toutes les applications (`oauth-scopes.yaml`). Il n'est
  jamais dans Git, comme le nom, l'e-mail et l'organisation.
- **Lien vérifié avec Postmill.** Postmill garde le `sub` reçu d'Authentik à la connexion (`User.providerId`,
  fournisseur `GENERIC`). `register-ai.cjs` cherche ce compte, puis son espace.
- **Le script suit la ligne qu'il a posée.** Il pose la clé dans l'espace où la personne est seule membre. À chaque
  passage, il vide et désactive d'abord sa ligne si la personne a quitté l'espace, si l'espace est partagé, si elle a
  plusieurs espaces, si son compte n'est plus actif ou si elle n'est plus déclarée. Si le retrait échoue, il ne pose
  rien. Les choix de la personne (modèles, ligne désactivée) sont gardés. Une clé saisie à la main et la ligne du
  homelab ne sont jamais touchées.
- **La vraie barrière est à la passerelle** : le quota de la personne, et la révocation, qui coupe la clé partout. Une
  clé copiée ailleurs par la personne ne s'arrête que par révocation ; elle consomme toujours ce seul quota.
- **`uid` = `sub` = `providerId`.** L'identifiant se calcule sur le `uid` du compte Authentik. `uid` = `sub` tant que le
  fournisseur de Postmill est en `sub_mode: hashed_user_id` et que le scope `openid` rend `request.user.uid`. `sub` =
  `providerId` : Postmill v2.0.0 lit `data.sub`
  ([auth.adapter.ts:227](https://github.com/postmill-ai/postmill-app/blob/28dbf3bccfe7448d74ab8904d038b664fdd67379/libraries/providers/generic/src/v1/auth.adapter.ts#L227)) et l'enregistre tel quel
  ([auth.service.ts:760](https://github.com/postmill-ai/postmill-app/blob/28dbf3bccfe7448d74ab8904d038b664fdd67379/apps/backend/src/services/auth/auth.service.ts#L760)). Le test échoue si l'un des deux
  réglages Authentik change, ou si le fournisseur n'utilise plus ce scope. Après un changement, une nouvelle connexion donne un autre `providerId` : aucune
  correspondance, aucune clé posée. Un compte déjà enregistré garde sa valeur et sa clé.
- **La source porte le nom du seul service qui la lit**, `llm-postmill--<id>` : un namespace ne lit que
  `llm-<namespace>--…`. Aucune règle de sécurité ne change. Un second service demandera une copie, donc une évolution
  relue de `eso-generated-secrets-contract-test.sh`, qui refuse aujourd'hui une clé sans générateur direct.

D-2026-12-25-02 demande une clé par service pour les **données** d'une personne. Ici, il s'agit de sa clé de **modèles**.

## Niveaux

| Niveau | Jetons par jour | Part du plafond `postmill` |
|---|---|---|
| découverte | 200 000 | 10 % |
| normal | 500 000 | 25 % |
| élevé | 1 000 000 | 50 % |

Un appel d'agent prend environ 17 400 jetons ([mesure Rakazo](../operations/agentgateway-rakazo.md)) : « découverte »
en permet une dizaine. Un texte Postmill est en principe plus court ; sa taille n'est pas mesurée. À ajuster après une
semaine d'usage. Chaque personne a aussi 20 demandes d'images par 24 heures, quel que soit son niveau.

Plus tard, Paul pourra choisir le niveau selon une contribution. Rien ici ne paie, ne facture ni ne lit un montant.

## Gestes

Chaque geste est une PR. `tests/harness/agentgateway-personne-test.sh` refuse une déclaration incomplète.

- **Vérifier l'identité, avant d'ajouter.** Dans Authentik, ouvrir le bon compte, puis l'aperçu du fournisseur de
  Postmill pour ce compte : son `sub` doit être égal au champ `uid`. Calculer l'empreinte et la comparer à celle de
  tous les comptes : une seule doit correspondre, celle du compte voulu. Ne rien copier d'autre que l'identifiant
  `p-…`.
- **Ajouter.** Recopier les blocs `p-…` de `personnes-keys.yaml`, `eso-k8s-reader-rbac.yaml`, `resources.yaml` (clé et
  `envFrom`), `postmill/externalsecret.yaml` et `agentgateway-usage-rules.yaml` (plafond de l'alerte). Ajouter
  `<id>=<plafond>` à `checksum/agentgateway-personnes`. La personne peut se connecter avant ou après.
- **Changer de niveau.** Trois valeurs, contrôlées par le test : dans `resources.yaml`, `amount` de la clé et
  `checksum/agentgateway-personnes` ; dans `agentgateway-usage-rules.yaml`, le plafond de l'alerte. La
  passerelle redémarre (courte coupure pour tous) et garde la consommation du jour. Elle sait aussi
  relire son fichier sans redémarrer, mais ce n'est pas assez prouvé pour s'y fier.
- **Révoquer.** Retirer les mêmes blocs. Pour la dernière personne, retirer aussi `personnes-keys.yaml` (fichier et
  ligne de `kustomization.yaml`), l'annotation `checksum/agentgateway-personnes`, tout l'ExternalSecret
  `postmill-llm-personnes` et `PERSONS_DIR` du Deployment de Postmill (sinon la boucle d'attente réessaie toutes les 10
  minutes, sans rien retirer) ; le test accepte zéro personne. La passerelle redémarre et répond 401 ; les autres clés
  ne changent pas.
  **La clé reste active tant que ce redémarrage n'a pas eu lieu** : vérifier après la fusion qu'Argo est synchronisé et
  que le pod de la passerelle est neuf. Dans Postmill, la ligne est vidée au redémarrage qui suit la copie du
  changement (une heure au plus) ; d'ici là, elle reçoit 401. Le Secret source reste dans le
  cluster. Désactiver le compte Authentik ne coupe pas la clé.
- **Changer une clé.** Révoquer, puis redéclarer la personne, en deux PR. Une nouvelle clé n'est générée que si
  l'ExternalSecret `llm-postmill--<id>` a été supprimé puis recréé, avec un statut vide (lu dans External Secrets
  v2.14.0, non essayé). Entre les deux PR, vérifier qu'il n'existe plus et que la passerelle a redémarré. La **même clé
  revient** s'il n'a jamais été supprimé ; supprimer seulement le Secret ne génère rien. Après une fuite, contrôler sans
  lire de valeur : la date de création de l'ExternalSecret suit la révocation, et son `status.refreshTime` suit cette
  création. Sinon, révoquer de nouveau. Le compteur du jour repart de zéro. Postmill peut
  garder l'ancienne clé, et recevoir 401, jusqu'à une heure (`refreshInterval` de `postmill-llm-personnes`).
- **Corriger un espace partagé ou multiple.** Retirer l'autre membre, ou quitter l'espace en trop. Rien d'autre à
  faire : la boucle repose la clé seule.

**Délai dans Postmill.** `register-ai-attente` contrôle les espaces sans fin : chaque minute pendant les 30 premières
minutes du pod, puis toutes les 10 minutes. Un ancien espace, ou un espace devenu partagé, peut donc garder la ligne
environ 11 minutes au plus (l'attente, puis un passage d'une minute au plus), tant que les passages réussissent. Si la
base ne répond pas, le passage suivant réessaie. Postmill relit la ligne à chaque appel : il n'a pas à redémarrer. Une
ligne que la personne supprime revient ; pour ne plus s'en servir, elle la désactive, et ce choix est gardé.

**À la fusion**, ajouter ou révoquer redémarre la passerelle (courte coupure de l'IA pour tous) et, dès que la copie de
la clé change, Postmill (courte coupure). Un Secret absent n'arrête ni l'une ni l'autre : la passerelle démarre et
refuse cette seule clé (401). Contrôles et reprise, si la clé ne marche pas après 45 minutes :

1. `postmill-llm-personnes` doit être `Ready` ; External Secrets réessaie seul quand le droit de lecture arrive
   (non essayé dans le cluster).
2. Le journal de `register-ai-attente` n'écrit que les changements et doit finir par
   `POSTMILL_IA_PERSONNE=<id>:AJOUTE_PRINCIPAL` ou `INCHANGE`. `POSTMILL_IA_RETRAIT=<id>` dit qu'une clé a été retirée
   d'un espace. Une première connexion à Postmill attend la clé pendant le même délai.
3. Si Postmill a la clé et reçoit 401, la passerelle a démarré avant le Secret : changer
   `checksum/agentgateway-runtime` par une PR la redémarre (non essayé dans le cluster).

## Limites

- Des demandes simultanées peuvent dépasser un peu le plafond.
- Une réponse sans compte de jetons ne débite pas le quota (prouvé sur du texte) : une image peut donc ne rien débiter
  ; d'où le plafond de demandes. Une demande refusée (403, par exemple deux images à la fois) compte aussi. Ce plafond
  est en mémoire : un redémarrage le remet à zéro.
- Le quota limite une personne ; il ne lui réserve rien. Tous partagent la fenêtre de l'abonnement MiniMax.
- Une fuite dans un service oblige à changer la clé dans tous les services de la personne.
- La mesure donne la personne et le modèle, pas le service. Le détail est dans le
  Prometheus local ; `docs/operations/telemetry-policy.md` dit ce qui part vers Grafana Cloud.
- Le `sub` vient du numéro du compte et de l'identifiant d'installation, gardés dans la base d'Authentik. Un compte
  recréé, ou une base neuve au lieu d'une restauration, change le `sub` : la personne n'est plus reconnue, aucune clé
  posée.

## Quand le plafond est atteint

`rolling: 24h` n'est pas glissant : la fenêtre est fixe et repart à 00:00 UTC (01:00 à Paris en hiver, 02:00 en été).
Un plafond atteint à midi bloque donc **tous** les services de la personne jusqu'à minuit UTC. Un service bavard coupe
les autres : une clé unique ne permet pas de réserver une part par service.

- **Message.** La passerelle répond 429, « budget exceeded », avec `Retry-After` jusqu'à minuit UTC. Postmill affiche
  une erreur de limite, sans dire quand réessayer. Rakazo a affiché « 429 budget exceeded » le 26/12/2026. Aucun
  service ne donne une phrase claire en français.
- **Débloquer.** Monter le niveau (« Gestes ») : effet dès le redémarrage de la passerelle, sans attendre minuit.
- **Prévenir à 80 %.** L'alerte `IaPersonneQuotaEleve` (`agentgateway-usage-rules.yaml`) compare la mesure des 24
  dernières heures au plafond. Gravité `warning` : Paul la reçoit dans le résumé silencieux du téléphone,
  sans l'identifiant ; rien n'écrit à la personne. Les 24 heures glissantes peuvent additionner deux jours de quota :
  l'alerte peut donc venir trop tôt. Après un redémarrage de la passerelle, la mesure est basse et l'alerte peut venir
  tard. Écarté : un
  second budget `onBudgetExceeded: Audit` donne le compte exact, mais écrit seulement dans le journal de la passerelle.
- **Cache.** Pas de réglage en `Tokens` : la passerelle débite le total rendu par le fournisseur. Pour MiniMax, ce
  total contient les lectures de cache. Un budget en `USD` compterait le cache à son tarif réduit (lu dans le code, non
  essayé), mais demande un `modelCatalog`, absent ici. À étudier avant de brancher un agent, qui relit beaucoup de
  cache.

## Un service partagé avec une seule clé

La passerelle ne connaît alors que le service. Un en-tête `x-user` serait cru sur parole : refusé. Deux voies sûres :

1. la clé de la personne est dans son propre compte du service. C'est la voie retenue, seule à donner le quota durable ;
2. le service transmet le jeton signé d'Authentik. La passerelle sait le vérifier (`jwtAuth`) et compter par `jwt.sub`,
   mais en mémoire seulement, car les budgets durables n'existent que pour les clés. Lu dans le code, non essayé.

**Rakazo** (non fait ; LibreChat est retiré) :

1. L'alerte à 80 % est posée. Décider du comptage du cache. Ajouter à la clé l'alias de Rakazo, et
   choisir un niveau adapté à un agent.
2. Admettre dans le contrat la copie d'une clé générée, puis ajouter `llm-rakazo--<id>`.
3. Rakazo : poser la clé dans la connexion de modèle personnelle du compte. `owner-model.mjs` le fait pour le
   propriétaire, avec le mot de passe d'application de ce compte : impossible pour un autre compte. À trouver d'abord :
   une pose sans mot de passe, liée au `sub`.
4. Prouver avec deux comptes de test : un dépassement dans Postmill bloque le second service, pour cette personne seule.
5. Seulement ensuite, la clé de la personne remplace pour elle la clé commune du service.

## Écarté

- Budget commun à plusieurs clés : n'existe pas dans la v1.7.0. Le test garde un témoin, à revoir à chaque version.
- `localRateLimit` en jetons par `apiKey.owner` : commun à plusieurs clés, mais remis à zéro à chaque redémarrage.
- `remoteRateLimit` : demande un service de plus ; durée de vie du compteur non étudiée.
- Générateur de manifestes : à revoir à la troisième personne (D-2026-12-25-02).
