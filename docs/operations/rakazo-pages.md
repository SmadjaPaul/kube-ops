# Petites applications à la demande : les pages de Rakazo (PLT-1146)

**Conclusion.** Rien à héberger. Un proche demande une application à son assistant, qui l'écrit sous forme de page Rakazo.
Sans code, sans ordinateur d'agent et sans Paul. Les listes, qui gardent les données, demandent Rakazo v0.50.0
(PLT-1191) pour marcher sans réglage. Moteur de pages : `PASS` en local (`STATIC`). Avec l'assistant d'un proche : `NOT_TESTED`.

## Réponses aux questions du ticket

Lu dans Rakazo v0.43.0 et v0.50.0 (`docs/pages.md`, `packages/page-kit`, `apps/api/src/content`).

| Question | Réponse |
|---|---|
| Où le code s'exécute | Dans le navigateur de la personne : cadre isolé (`allow-scripts` seul) et règle de contenu sans accès réseau. Rien ne tourne sur le serveur |
| Où elle est publiée | `ai.smadja.dev`, dans le compte de la personne. Privée par défaut ; son adresse `/page/<id>` s'installe comme une application |
| Données | Coches et notes : gardées par lecteur, 64 Ko. Données suivies : une liste Rakazo, 8 listes par page, 5 000 lignes affichées par liste. Données d'une application reliée : lecture seule, avec les droits de la personne qui regarde |
| Sauvegarde | Avec la base `rakazo` et le volume de Rakazo |
| Budget de modèle | Celui de `personal/famille`. Ouvrir une page n'appelle pas le modèle ; la créer, la modifier, ou un bouton qui pose une question à l'assistant, oui |
| Durée de vie | Jusqu'à suppression par la personne. Aucune échéance |
| Partage | La personne décide, dans la page. L'outil de l'assistant ne partage pas |

Écartés : un service d'hébergement d'applications (image, domaine, données et entretien par application) et `shadify`
(export de code React à héberger ensuite).

## Partage

| Choix dans Rakazo | Effet ici |
|---|---|
| Only you | défaut |
| Specific people, Everyone in this Space | compte connecté exigé |
| Anyone with the link | lecture sans compte : **bloquée depuis Internet**, possible depuis la maison ou NetBird |

Blocage : chemin `/api/v1/pages/shared`, formes encodées comprises, dans `k8s/applications/ai/rakazo/http-route-external.yaml`. Raison : une page peut
contenir des données personnelles, et une exposition publique demande l'accord de Paul. Rakazo n'a pas de réglage pour
retirer ce choix : le bouton reste visible, et le lien ne s'ouvre pas hors de la maison. Une page qui montre une liste ne
peut pas être partagée par lien : Rakazo le refuse.

Retour arrière : `git revert` du commit de fusion de kube-ops#3523 (route, test et cette page ensemble).

## Essai du moteur de pages (01/01/2027)

Trois pages écrites à la main, compilées par `page-kit` v0.50.0, ouvertes dans Chromium au format téléphone, dans un cadre
isolé. Listes servies par un faux serveur.

| Page | Contrôle | Résultat |
|---|---|---|
| Calculatrice : partager l'addition | recalcul au toucher | PASS |
| Comparatif de trois vélos | filtre par budget | PASS |
| Suivi de dépenses, sur une liste | deux ajouts, total exact | PASS |
| Les trois | aucune erreur, aucun appel réseau | PASS |

Non prouvé : que le modèle `personal/famille` écrive de telles pages du premier coup.

## Essai à faire, après Rakazo v0.50.0

Avec un compte `family`, sur téléphone, données inventées :

1. « Fais-moi une page pour partager une addition. » Attendu : une page qui recalcule.
2. « Fais-moi une application pour noter mes dépenses. » Attendu : une liste et sa page ; ajouter, corriger, supprimer.
3. « Ajoute un total par mois. » Attendu : la même page, modifiée, lignes gardées.
4. Fermer puis rouvrir. Attendu : les lignes sont là.
5. Avec un second compte, ouvrir l'adresse `/page/<id>` du premier. Attendu : refus.
6. Partager la page 1 par lien, puis l'ouvrir en 4G sans compte. Attendu : refus.

Noter ce qui manque et le nombre de corrections. Si l'étape 2 échoue deux fois, écrire un skill court pour l'assistant
avant d'envisager un autre moteur.

Quand 1 à 5 passent, ajouter à `ce_que_je_peux_faire` (`k8s/applications/platform/mcp-gateway/config.yaml`) :
« Je peux te créer une petite application, par exemple une calculatrice ou un suivi de dépenses : dis-moi ce que tu veux. »
