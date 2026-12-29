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

Limite connue : une carte enregistrée paie ce que le site facture ; le plafond repose sur le total affiché par la page. Les cartes à usage unique d'un portefeuille Rakazo tiennent le montant, mais ne sont pas prévues ici.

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

## Essai Chrome sous gVisor (brouillon, à lancer après le 30/12)

Fichiers : `k8s/optional/chrome-gvisor-essai/` (hors Argo CD). Un Job unique, `runtimeClassName: gvisor`, page fictive en `data:`, faux identifiant, aucun secret, aucun volume, aucune sortie réseau (CiliumNetworkPolicy deny-all), 300 s maximum, pod conforme aux règles de `k8s/CLAUDE.md`. Résultat attendu dans les logs : `CHROME_GVISOR=PASS` ou `FAIL`.

Ce que l'essai demande sur le nœud :

- **Aucune installation ni modification de Talos.** Le `RuntimeClass` `gvisor` et l'extension (20260810.0) sont déjà là. Si le Job échoue parce que `runsc` manque, c'est une `FAIL` à rapporter, et toute modification de Talos revient à po.
- Un namespace, un Job et une ConfigMap créés puis supprimés (`kubectl delete namespace chrome-gvisor-essai`), sans toucher à Argo ni à Rakazo.
- Environ 250m de CPU et 1 Gi de mémoire demandés (limite 2 CPU, 3 Gi) pendant quelques minutes.
- Le tag de l'image Playwright est à épingler au digest avant le lancement. `NOT_TESTED` : le manifeste a été rendu par kustomize, jamais exécuté.
- Lancement par po ou un agent admin mandaté, après la fin des travaux du 30/12.

Réglages Rakazo à faire à la main dans l'interface (ils ne sont pas dans Git) :

1. Settings → Organization → Policies : désactiver « Allow Never ask mode » et « Allow permanent approvals ».
2. Settings → Approvals → Spending limit : **0**. Aucun paiement n'est possible tant que po ne fixe pas un plafond. Ne pas enregistrer de carte avant son accord.

## Décisions pour po

1. Accord pour l'essai Chrome sous gVisor après le 30/12 (point 1 ci-dessus).
2. Désactiver le mode « Never ask » et les approbations permanentes au niveau organisation.
3. Plafond de dépense initial et carte réservée à l'agent.
4. Quelles personnes ouvrent la collection `Agent/<personne>` aux comptes de courses et de transport.

## Preuves

`STATIC` : lecture de la documentation amont de Rakazo (sha fd3c4c34) et des décisions citées. `NOT_TESTED` : Chrome sous gVisor, le comportement réel des cartes d'approbation, la réglementation d'un site précis (les sites peuvent refuser un navigateur automatisé ou imposer 3-D Secure à chaque achat).
