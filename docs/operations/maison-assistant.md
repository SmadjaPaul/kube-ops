# Ma maison : Home Assistant ouvert aux agents de la famille

**Conclusion.** Une route commune `/maison-agent/mcp` ouvre Home Assistant à tout membre du groupe Authentik `family`, avec le compte commun `agent-maison` du foyer (D-2026-12-29-04). Plus de route à copier par personne. Niveau de preuve : `STATIC` (contrat de la passerelle). Rien n'est déployé ni essayé : `NOT_TESTED`.

## Ce qui est ouvert

Les règles et les gardes sont celles de l'agent de Paul, sans l'agenda ni aucun autre service.

| Lecture | Écriture courante (réversible) |
|---|---|
| état de la maison (`GetLiveContext`), date et heure, listes de tâches, recherche de média | allumer et éteindre `light`, `fan`, `media_player` ; régler une lumière ; ajouter et cocher un élément de liste ; pause, reprise, suivant, précédent, volume, muet ; aspirateur (démarrer, retour base, zone) ; scripts de musique `maison_musique_*` (une seule enceinte nommée) |

## Ce qui est exclu (liste des commandes sensibles)

Refusé par la passerelle (liste blanche, tout le reste est refusé et masqué) :

- **Serrures** (`lock`), **alarme** (`alarm_control_panel`), **portes de garage, volets, ouvrants** (`cover`), **vannes** (`valve`) : `HassTurnOn` et `HassTurnOff` exigent un domaine parmi `light`, `fan`, `media_player` ; `HassLockLock`, `HassUnlock`, `HassOpenCover`, `HassCloseCover` et leurs équivalents ne sont pas dans la liste.
- **Caméras** : aucun outil d'image ni de flux n'est dans la liste.
- **Scènes, automatisations, scripts autres que `maison_musique_*`, interrupteurs (`switch`)** : absents.
- **Lancement d'une adresse libre** (`media_player__play_media`) : absent, comme la recherche de média avec identifiant de contenu.
- Administration de Home Assistant, utilisateurs, jetons : hors de l'API Assist.

Une commande sensible demandée par une personne est une demande à Paul (`/famille/demandes/mcp`), pas un outil. Rouvrir une serrure ou l'alarme est un changement de règle : accord nommé de po avec le numéro de PR.

## Limites connues (`NOT_PROVEN`)

- Les outils d'intention n'atteignent que les entités exposées à Assist dans Home Assistant : la liste exposée est à relire une fois (serrures, alarme, caméras non exposées). Je n'ai pas accès au cluster depuis cette session.
- `GetLiveContext` rend l'état de toutes les entités exposées, serrures et alarme comprises si elles le sont : lecture seule, mais visible de toute la famille.
- Un seul compte HA pour tous : les actions ne sont pas attribuées à une personne dans Home Assistant. La passerelle journalise l'agent et le sujet (`accessLog`).

## Mise en service

1. Fusionner la PR ; Argo applique `config.yaml` et le blueprint Authentik (application « Ma maison », liée à `family`).
2. Essai à deux comptes de test : lecture d'état, allumer une lumière ; `HassTurnOn` sur `lock` refusé ; outil de serrure absent de `tools/list`.
3. La personne ajoute le connecteur `https://mcp.smadja.dev/maison-agent/mcp` dans Rakazo (consentement explicite, aucune clé à coller).

## Couper

Retirer la route de `config.yaml` (PR), ou retirer la personne du groupe `family`, ou la personne retire son connecteur (effet immédiat). La route `/maureen-agent/mcp` reste telle quelle ; elle peut être retirée une fois « Ma maison » essayée.
