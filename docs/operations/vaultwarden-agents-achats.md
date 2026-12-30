# Comptes partagés utilisables par l'agent : courses et titres de transport

Statut : recommandation (PRD-231), rien de déployé. Complète [vaultwarden-agents.md](vaultwarden-agents.md).

## Conclusion

Faire utiliser à l'agent les comptes partagés comme la personne est faisable **sans développement par site**, avec ce que Rakazo fournit déjà. Trois conditions : le navigateur isolé doit exister, l'achat doit être borné par des règles techniques de Rakazo (pas par une consigne), et le paiement final reste à la personne. Le navigateur n'est pas prouvé aujourd'hui (`NOT_PROVEN`), et rien ne s'essaie sur le nœud avant la fin des travaux du 30/12.

## Un seul mécanisme, pour tous les sites et toutes les personnes

| Pièce | Rôle | Coût de maintenance |
|---|---|---|
| Collection `Agent/<personne>` du coffre | La personne choisit les comptes partagés (courses, transports). | Aucun code. Un geste par personne. |
| Passerelle `ecp1` de Rakazo (une par personne) | `fill_secret` et `fill_code` saisissent identifiant, mot de passe et code TOTP dans le navigateur de l'agent. Le modèle ne voit jamais la valeur. | Un pod par personne, `bw` et Node 24 suivent la version de Rakazo (Renovate). |
| Navigateur isolé de Rakazo | Navigue, remplit, prépare le panier. | Image de calcul de Rakazo, mise à jour avec Rakazo. |
| Carte bancaire | Dans le coffre natif de Rakazo (D-2026-12-28-02), jamais dans Vaultwarden. | Aucune. |

Aucun adaptateur par commerçant ni par transporteur. Un site nouveau demande seulement qu'une entrée existe dans la collection. Le coût récurrent se limite à suivre les versions de Rakazo et à garder le format de l'entrée (URL, identifiant, mot de passe, TOTP).

## Barrière technique pour l'achat

Ce que Rakazo applique lui-même (source : `docs/approvals.md` et `docs/bot-secrets.md` en amont) :

- En mode **Ask** et **Auto**, le clic de paiement ou de validation de commande et la saisie d'une carte enregistrée demandent **toujours** l'accord de la personne, même avec « Always allow ». La carte affiche le site et le total lu sur la page.
- Un appel qui connecte le compte **et** valide un achat, ou saisit une carte, est refusé.
- Le **plafond de dépense** (par jour, semaine ou mois) refuse un paiement qui le dépasse avant même de demander. Avec un plafond, un total illisible ou en autre devise est refusé.
- Les règles **Block** par site ou par outil refusent sans carte.
- La carte n'est saisie que si la page est restée sur l'origine HTTPS enregistrée.

Le point faible est le mode **Never ask** : il saisit la carte sans demander (`bot-secrets`). Il faut donc couper cette porte à la source : désactiver « Allow Never ask mode » et « Allow permanent approvals » dans Settings → Organization → Policies, et garder le mode Ask pour l'agent (D-2026-12-25-07 l'interdit déjà). Alors seul un clic de la personne sur la carte d'approbation débloque le paiement. C'est une barrière du produit, pas une consigne au modèle.

Limite connue : une carte enregistrée paie ce que le site facture ; le plafond de Rakazo repose sur le total affiché par la page. Le portefeuille Rakazo à carte à usage unique (Link) est limité aux États-Unis et au Canada : inutilisable ici. Voir « Plafond et carte virtuelle ».

## Ce qui reste à la personne

- Le clic de paiement (montant et commerçant visibles sur la carte d'approbation).
- Le code à usage unique reçu par SMS ou courriel : l'agent s'arrête et le demande. Seul un code TOTP d'une entrée de la collection peut être saisi par l'agent.
- La validation 3-D Secure sur l'application de la banque.
- Le compte bancaire, le courriel principal, Authentik et l'administration restent hors de la collection.

Une carte déjà enregistrée chez le commerçant : l'agent peut choisir ce moyen de paiement, mais le bouton « Payer » demande toujours l'accord, donc la personne confirme le montant et le commerçant.

## Ce qui bloque le navigateur

1. `SANDBOX_PROVIDER: none` pour toute l'instance (PLT-1114). Il faut passer à `kubernetes` (fournisseur natif, pas de code à écrire).
2. D-2026-12-25-07 exige gVisor. Le runtime `gvisor` et son extension sont déjà sur le nœud (Talos 1.13.10). **Chrome sous gVisor n'est pas prouvé** (`NOT_PROVEN`).
3. La montée Talos 1.13.14 → 1.14.9 → 1.15.0 se fait avec po sur place (nœud unique) et garde son accord propre. Je ne la tiens **pas** pour un prérequis du navigateur : seule la preuve de Chrome sous gVisor en dépend. Longhorn sous Talos 1.14 et 1.15 reste `NOT_PROVEN`, mais c'est un sujet de la montée, pas du navigateur.

## Chemin sûr sans attendre Talos

Recommandé, après la fin des travaux du 30/12, avec l'accord de po :

1. Pod jetable sous `RuntimeClass: gvisor`, namespace dédié, sans accès LAN ni API Kubernetes, avec Chrome seul et un site factice local. Résultat attendu : `PASS` ou `FAIL` pour Chrome sous gVisor.
2. Si `PASS` : `SANDBOX_PROVIDER=kubernetes` avec gVisor obligatoire, liste d'agents admis, shell et fichiers retirés, un ordinateur à la fois, mode Ask.
3. Essai sur un compte de test et un site de test, jamais sur un vrai compte. Le premier vrai usage (une course) est un essai de po présent, plafond bas (par exemple 50 EUR par semaine).

Chemins écartés : fournisseurs distants (E2B, Daytona, etc.) car les connexions passeraient par un tiers et un coût hors budget ; Docker car il demande un socket ; Chrome sans gVisor car D-2026-12-25-07 l'interdit.

## Plafond et carte virtuelle (Rakazo v0.43.0, en service)

Source : `docs/approvals.md`, `docs/bot-secrets.md`, `docs/self-host-integrations.md`, `docs/content-encryption.md` au tag v0.43.0. `STATIC` : rien n'est essayé.

**1. Le plafond.**
- Il est **par personne** : « covers every bot and space on your account, and only you can change it ». La personne le règle elle-même (Settings → Approvals).
- Il n'existe **pas de valeur par défaut d'organisation**. Les politiques d'organisation ne portent que « Allow Never ask mode » et « Allow permanent approvals ». Les 100 EUR proposés se règlent donc par un geste à l'accueil de chaque personne.
- La période est le jour, la semaine, le mois ou « jamais ». Il n'y a **pas de plafond par achat**. Le montant est en USD, EUR, GBP ou ILS.
- Au-delà : l'achat est **refusé avant toute demande d'accord**, et l'agent le dit. Il n'y a pas de dépassement par accord. Total illisible ou autre devise : refusé.
- Limite : sans plafond réglé, rien ne borne l'agent à part l'accord de la personne. Chaque personne doit donc le régler avant de pouvoir payer ; tant qu'il n'y a pas de carte, rien ne peut être payé.

**2. Carte virtuelle dans le coffre natif.**
- Une carte virtuelle émise par la banque ou un service se saisit comme une carte ordinaire (numéro, expiration, code, nom). Rakazo ne sait pas qu'elle est virtuelle et n'a pas besoin d'adaptation. Une carte à usage unique ou limitée à un marchand fonctionne tant que le site accepte la carte ; une carte à usage unique doit être remplacée après chaque achat.
- Pour le modèle : `list_secrets` montre marque, quatre derniers chiffres, expiration, nom. Jamais le numéro ni le code. Le numéro est masqué dans toutes les sorties d'outil. **Le code de sécurité n'est pas masqué** dans les sorties (trois ou quatre chiffres, décision amont) ; seul un site qui l'afficherait le ferait apparaître.
- Chaque saisie de carte demande l'accord de la personne (site nommé), et le clic de paiement redemande avec le total.
- Pour l'administrateur : le coffre est chiffré avec une clé par espace, elle-même protégée par la clé maîtresse du déploiement (`CONTENT_ENCRYPTION: on`, `SECRET_STORE: encrypted` ici). Il n'y a pas de bouton d'administration pour lire la carte d'une autre personne, mais ce n'est pas du chiffrement de bout en bout : celui qui détient la base **et** la clé maîtresse (po, via Doppler) peut techniquement la déchiffrer. `NOT_PROVEN` : aucun test, lecture de la documentation seule.
- Wallet Link (carte à usage unique à l'approbation, montant exact) : États-Unis et Canada seulement, donc écarté.

**3. Solution la moins chère à maintenir : le plafond porté par la carte.**
1. Plafond de la carte virtuelle chez l'émetteur (par personne, par marchand ou à usage unique), qui tient même si le site facture plus que le total affiché. C'est la seule limite que l'agent ne peut pas contourner. Zéro code, zéro maintenance côté plateforme.
2. Plafond Rakazo réglé par la personne à son premier usage, en deuxième filet (refus avant demande). Un geste d'accueil dans la check-list d'`assistants-acces.md`, à rédiger après accord.
3. Contribution amont ou fork pour un défaut d'organisation : **non recommandé**. Le gain est un geste en moins par personne, le coût est un correctif à rebaser à chaque version de Rakazo. À reconsidérer seulement si le nombre de personnes dépasse une poignée.

L'accord avant chaque paiement reste en place dans tous les cas.

## Essai Chrome sous gVisor (brouillon, à lancer après le 30/12)

Fichiers : `k8s/optional/chrome-gvisor-essai/` (hors Argo CD). Deux Jobs identiques, l'un sous `runtimeClassName: gvisor` (`chrome-gvisor-essai`), l'autre sans (`chrome-temoin-essai`). `essai.cjs` pilote le Chrome de l'image par le protocole DevTools (l'image n'embarque pas Playwright) sur un formulaire fictif servi en local : il remplit un champ avec un faux identifiant, soumet, relit la page et capture l'écran. Aucun secret, aucun volume, aucune sortie réseau, 300 s maximum chacun. Sortie : version de Chrome, valeur du champ, taille de la capture, `TEMOIN_RENDU=PASS` ou `FAIL` avec les erreurs de Chrome.

Preuve hors cluster : le même script a rendu la page et rempli le champ dans l'image épinglée, sur un runner GitHub hébergé sans réseau (`TEMOIN_RENDU=PASS`, Chrome 140, tête `c62c039`). Les deux premiers essais ne prouvaient rien : le test était mal réglé. Lecture d'un seul passage :

| Témoin | gVisor | Conclusion |
|---|---|---|
| PASS | PASS | Chrome rend la page sous gVisor : `PASS`. |
| PASS | FAIL | gVisor est en cause, le détail est dans les erreurs de Chrome. |
| FAIL | FAIL | le test ou l'image est en cause, rien n'est prouvé sur gVisor (le témoin a pourtant passé en CI : chercher une différence de nœud). |

Ce que l'essai demande sur le nœud :

- **Aucune installation ni modification de Talos.** Le `RuntimeClass` `gvisor` et l'extension (20260810.0) sont déjà là. Si le Job échoue parce que `runsc` manque, c'est une `FAIL` à rapporter, et toute modification de Talos revient à po.
- Un namespace, un Job et une ConfigMap créés puis supprimés (`kubectl delete namespace chrome-gvisor-essai`), sans toucher à Argo ni à Rakazo.
- Environ 250m de CPU et 1 Gi de mémoire demandés (limite 2 CPU, 3 Gi) pendant quelques minutes.
- L'image Playwright est épinglée au digest. `NOT_TESTED` : le manifeste a été rendu par kustomize, jamais exécuté.
- Lancement par po ou un agent admin mandaté, après la fin des travaux du 30/12.

Réglages Rakazo à faire à la main dans l'interface (ils ne sont pas dans Git) :

1. Settings → Organization → Policies : désactiver « Allow Never ask mode » et « Allow permanent approvals ».
2. Settings → Approvals → Spending limit : **0**. Aucun paiement n'est possible tant que po ne fixe pas un plafond. Ne pas enregistrer de carte avant son accord.

## Décisions pour po

1. Accord pour l'essai Chrome sous gVisor après le 30/12 (point 1 ci-dessus).
2. Désactiver le mode « Never ask » et les approbations permanentes au niveau organisation.
3. Plafond : réglage par personne et carte virtuelle plafonnée (section « Plafond et carte virtuelle »). Valeur proposée : 100 EUR par mois par personne.
4. Quelles personnes ouvrent la collection `Agent/<personne>` aux comptes de courses et de transport.

## Preuves

`STATIC` : lecture de la documentation amont de Rakazo (sha fd3c4c34) et des décisions citées. `NOT_TESTED` : Chrome sous gVisor, le comportement réel des cartes d'approbation, la réglementation d'un site précis (les sites peuvent refuser un navigateur automatisé ou imposer 3-D Secure à chaque achat).
