# Optio : jobs dispatcher et triage en objets de l'organisation (PLT-963, lot 3)

## Conclusion

Les deux jobs privés de Paul (dispatcher, triage) ont leur équivalent `Work` d'organisation dans Git, livré
désactivé et sans planning : rien ne tourne en double. **La bascule n'est pas exécutable en l'état** : un `Work`
d'organisation de l'espace `ws-12b02c53` ne peut lire aucun des secrets dont les deux jobs ont besoin (voir
« Blocage »). Niveau : STATIC. Décision D1 de Paul (20/12/2026) à reconfirmer avec ce constat.

## Objets

| Objet | Fichier | Reprend le job privé | État livré |
|---|---|---|---|
| `Work` `dispatch-sans-llm` | `optio/config/work-dispatch-sans-llm.yaml` | `ae417dc8-49ec-4325-a030-27a0eb8be39c`, `*/10 * * * *` | `enabled: false`, sans `when` |
| `Work` `triage-tickets` | `optio/config/work-triage-tickets.yaml` | `6a8d4770-3a85-447e-9433-ab176dc8b063`, `5 * * * *` | `enabled: false`, sans `when` |

Repris tels quels des jobs privés (lus par `optio_get_work` et `optio_list_triggers` le 20/12/2026) : commande
(`runtime: shell`), `retries: 0`, `priority: 100`, secrets de pod. Les noms diffèrent de ceux des jobs privés
(un nom identique à une ressource privée fait échouer le manifeste). Optio n'expose ni délai ni image pour ces
jobs : rien de plus à reproduire.

## Secrets

| Secret | Dispatcher | Triage | Source dans le cluster |
|---|---|---|---|
| `LINEAR_INTAKE_KEY` | oui | oui | `optio-linear` (écrit par `optio-secret-sync`, portée utilisateur) |
| `OPTIO_API_TOKEN` | oui | oui | aucune (créé dans Optio, portée utilisateur) |
| `TRIAGE_GITHUB_READ_TOKEN` | oui | oui | `optio-triage-github` (`optio-secret-sync`, portée utilisateur) |
| `OPTIO_GATEWAY_URL`, `OPTIO_GATEWAY_KEY` | non | oui | `agentgateway` et `optio-llm` (`optio-secret-sync`, portée utilisateur) |

Tous sont aujourd'hui des secrets de portée utilisateur : un job privé les lit en premier (`resolvePodSecrets`,
secret du propriétaire). Un `Work` d'organisation n'a pas de propriétaire.

## Blocage (constaté dans Optio 0.26.12 et 0.29.3, et en base)

1. Un travail d'organisation lit, pour ses secrets de pod : le secret du dépôt de la tâche (aucun dépôt ici),
   puis le secret « global ». Aucun secret utilisateur.
2. Les secrets « globaux » sont ceux du déploiement (espace NULL : `storeSecret` refuse un secret global lié à un
   espace). Seul l'espace fondateur, le plus ancien (`default`, créé le 26/11 à 00:12), peut les choisir
   (`mayUseDeploymentSecrets`). `ws-12b02c53` (09:18) ne l'est pas : ses `Work` auraient tous leurs secrets
   « manquants » (avertissement `Picked pod secrets not found`), le dispatcher et le triage échoueraient.
3. Écrire les secrets au niveau d'un dépôt (portée dépôt de l'espace) les ferait injecter dans tous les pods de ce
   dépôt, `OPTIO_API_TOKEN` et la clé Linear d'écriture compris : refusé.

Constat identique pour les 5 secrets : aucun geste de Paul (coller en global) ne le résout, et
`optio-secret-sync` ne peut pas les écrire à une portée utilisable sans l'exposer. Sa copie de `OPTIO_MCP_KEY`
par dépôt (lot 2) n'est acceptable que parce que la clé est en lecture seule.

Options, pour décision de Paul :

- A (recommandée) : laisser les deux jobs privés. Aucun changement ; supprimer les deux manifestes (ou les laisser
  dormants).
- B : faire de `ws-12b02c53` l'espace fondateur (modifier `created_at` en base) : touche tous les secrets du
  déploiement, non recommandé.
- C : attendre une version d'Optio qui permette à un travail d'organisation de choisir des secrets propres à son
  espace (non trouvée en 0.29.3).

## Procédure de bascule (sans l'exécuter ; seulement si le blocage est levé)

1. Prérequis : les secrets ci-dessus lisibles par un `Work` de `ws-12b02c53` (option B ou C) ; relire l'état
   des deux jobs privés (`optio_get_work`, `optio_list_triggers`).
2. Une PR par objet, dispatcher d'abord : ajouter le `when` en commentaire du manifeste et passer `enabled` à
   `true`. Ne pas la merger avant l'étape suivante dans Optio.
3. Dans Optio, désactiver le job privé (`optio_set_work_enabled` ou l'interface), attendre qu'aucun run ne soit
   en cours (`optio_list_runs`), puis merger la PR : l'ordre garantit qu'un seul dispatcher tourne. Le
   manifeste est lu à la minute suivante.
4. Vérifier : le `Work` d'organisation a un déclencheur actif (`optio_list_triggers`), un premier run
   `completed` au prochain créneau, aucun doublon de dispatch (tâches, commentaires Linear), `optio-triage-watch`
   au vert après le triage.
5. Triage seulement : le nouvel objet a un nouvel id. Mettre à jour `TRIAGE_WORK_ID` dans
   `optio/triage-watch.yaml` (même PR que l'activation, id lu après la création de l'objet désactivé, donc en
   deux PR) ; sans cela `OptioTriageUnhealthy` se déclenche, la veille suivant l'ancien id.
6. Retour arrière : repasser `enabled: false` dans le manifeste (PR, merge), réactiver le job privé dans Optio ;
   l'ordre inverse de la bascule (le privé ne se réactive qu'après l'arrêt de l'objet d'organisation). Remettre
   `TRIAGE_WORK_ID` à l'ancien id. `prune: false` : rien n'est supprimé.
7. Après une semaine saine : supprimer le job privé (accord de Paul, registre des opérations).

## Preuve

STATIC : `kustomize build --enable-helm k8s/applications/platform/optio` contient les deux manifestes. NOT_TESTED :
le premier passage de la synchronisation (création désactivée, sans déclencheur ; un nom ou un secret refusé
apparaît comme erreur d'un seul objet dans le compte rendu), `optio diff`.
