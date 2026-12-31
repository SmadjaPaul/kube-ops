# Agenda de l'agent de Paul : ce qui marche sans import (PLT-1155)

**Conclusion.** L'agent de Paul peut créer un événement, y compris une série (lundi et jeudi), si un agenda existe déjà dans RustiCal. Aucun outil ne crée l'agenda lui-même : un geste unique de Paul, sans clé. Niveau de preuve : `STATIC` (gardes de la passerelle et exemples du test de contrat). Rien n'est essayé en vrai : `NOT_TESTED`.

## Ce qui marche

- Outils ouverts sur `/paul-agent/mcp` : `list_calendars`, `list_events`, `create_event`, `update_event` (préfixe `calendar_`). L'adaptateur `calendar-mcp` tourne dans la passerelle, avec le jeton d'application RustiCal de Paul déjà dans Doppler : rien à coller.
- Séance de sport le lundi et le jeudi : `create_event` avec `recurrenceRule: {"freq": "WEEKLY", "byday": ["MO", "TH"]}` (plus `count` ou `until`). Le test de contrat admet déjà `byday` avec `MO` à `SU`. Dates avec décalage horaire (`2027-01-04T18:00:00+01:00`).
- Rappel : `reminderBefore: "PT30M"`. Libre ou occupé : `transparent`.
- Sans import Google : l'import ne sert qu'à reprendre l'historique ; il n'est pas un préalable pour écrire de nouveaux événements.

## Ce qui manque

1. **Aucun agenda au départ.** L'adaptateur ne crée pas d'agenda (`list_calendars` renvoie une liste vide tant que Paul n'en a pas créé). Geste unique : sur `calendrier.smadja.dev`, créer un agenda (nom au choix, par exemple « Perso »). Après, l'agent le voit et y écrit.
2. **Heure d'été.** Les dates portent un décalage fixe (`+01:00`). Une série créée en hiver peut se décaler d'une heure après le passage à l'heure d'été du 28/03/2027 (`NOT_PROVEN` : l'adaptateur n'écrit peut-être pas de fuseau). À vérifier au premier essai ; sinon limiter les séries avec `until` et les recréer.
3. **Déplacer ou supprimer** : `update_event` ne change ni les dates ni la répétition, et la suppression est fermée. Ces gestes restent à Paul.
4. **Participants et invitations** : refusés, d'un côté par la passerelle, de l'autre par l'adaptateur.

## Essai (Paul, une fois)

1. Créer l'agenda « Perso » dans RustiCal.
2. Demander à l'agent : « Inscris mes séances de sport, lundi et jeudi à 18 h, pendant 8 semaines. »
3. Regarder l'agenda dans RustiCal et sur le téléphone ; contrôler l'heure après le 28/03.
