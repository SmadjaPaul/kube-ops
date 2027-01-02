# Foyers communs aux applications

Un foyer est un groupe de personnes qui peuvent partager entre elles. Une personne peut être dans plusieurs
foyers. Le foyer ne partage rien et n'ouvre aucune application : chaque membre choisit, élément par élément, ce
qu'il partage et avec quel foyer.

## Où il est défini

| Quoi | Où |
| --- | --- |
| Noms et membres | `homelab-infra` (dépôt privé), `terraform/migadu-lechaplais/foyers.json` |
| Transport | Doppler `cluster/prd`, clé `APP_AUTHENTIK_FOYERS` (JSON, aucun mot de passe) |
| Groupe Authentik `foyer-<id>` | modèle `k8s/infrastructure/auth/authentik/extra/foyers-externalsecret.yaml` |

Ce dépôt est public : n'y écrire ni le nom ni les membres d'un foyer.

La liste des membres fait autorité : une personne retirée du fichier sort du groupe à la synchronisation suivante
(une heure au plus pour ESO, puis une heure au plus pour Authentik). Une personne absente d'Authentik fait échouer le
blueprint entier : créer son compte d'abord. Retirer un foyer du fichier ne supprime pas son groupe : vider d'abord
sa liste de membres (`[]`).

## Tâches (Vikunja)

Chaque foyer devient une équipe, nommée `<nom> (Authentik)`. Dans un projet, menu « Partager », la personne choisit
l'équipe et le droit (lecture, écriture, administration). Sans ce geste, un projet reste privé.

Vikunja lit les foyers à la connexion seulement :

- une personne ajoutée voit l'équipe après une déconnexion et une connexion ;
- une personne retirée garde l'accès, son assistant compris, jusqu'à sa prochaine connexion. Pour couper tout de
  suite, retirer le partage du projet.

## Autres applications

| Application | Plusieurs foyers par personne | Choix de chacun | État |
| --- | --- | --- | --- |
| Recettes (Mealie) | Non : un compte a un seul foyer | Menus et courses communs à tout le foyer | Placement à la main ([procédure](recettes-assistant.md)) |
| Calendrier, coffre, objectifs | Oui | Par calendrier, collection ou objectif | Non commencé |

## Preuve

Lu dans le code de Vikunja 2.8.0 (`pkg/modules/auth/openid/openid.go`, `pkg/models/team_sync.go`). Contrat :
`tests/harness/authentik-foyers-contract-test.sh`. Essai avec deux vrais comptes : `NOT_TESTED`.

Retour arrière : annuler la PR. Les équipes restent dans Vikunja jusqu'à la connexion suivante de chaque membre.
