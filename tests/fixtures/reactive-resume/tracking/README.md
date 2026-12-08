# Suivi des candidatures — PRD-181

Suivi local : préparer, approuver explicitement, enregistrer, relancer. Aucun accès mail, aucun compte externe, aucun envoi automatique — l'envoi reste une action humaine.

## Sources de vérité

- Offre : fixtures fictives (PRD-176), issues de la liste retenue au tri.
- Version du CV : empreinte sha256 du fichier exact, copie dans `private/cv/` ; le document envoyé est celui approuvé.
- Destinataire, canal, date, statut : saisie explicite, puis `private/applications.json` (source unique, rejouable).

## Règles

- Une approbation lie document, destinataire et canal ; changer le CV ou le destinataire l'invalide.
- `markSent` refuse sans approbation valide ; un rejeu (même clé) est sans effet, une autre clé est refusée : pas de doublon.
- Une offre déjà suivie (même source) n'est pas enregistrée deux fois ; annulée, elle peut être reprise, avec le canal au choix.
- Une candidature envoyée n'est plus modifiable ; seule la relance en attente s'annule.
- Canaux : `email` (brouillon), `portal` (dépôt manuel), `manual` (remise).

## Guide de reprise

1. Retenir une offre des fixtures (PRD-176), choisir le canal et saisir le destinataire.
2. Enregistrer la candidature, puis approuver explicitement le document et le destinataire.
3. Modifier le CV ou le destinataire : l'approbation devient invalide, il faut réapprouver.
4. Rejouer l'étape ou reprendre après sauvegarde : aucune candidature en double.
5. Suivre le statut, préparer la relance ou le brouillon ; rien n'est envoyé.

## Recette

`node --test tests/fixtures/reactive-resume/tracking/tracker.test.mjs` — offre fictive et destinataire de test : record → approve → draft → sent → report → cancel, puis reprise après sauvegarde. Aucun envoi.

## Limites

- Ne remplace pas le suivi natif de l'éditeur CV (Réactive Resume) : couvre l'envoi, la relance et le statut.
- Pas d'import de compte mail, de navigation de portail ni de dépôt automatique.
- État : JSON local, non chiffré, à usage unique.
- Relances signalées, jamais envoyées ; le délai (7 jours) est à arbitrer.

## Preuves

- STATIC — PASS : `tracker.mjs` et les règles ci-dessus ; CI — NOT_TESTED : `node --test tests/fixtures/reactive-resume/tracking/tracker.test.mjs` n'est lancé par aucun job ; RECONCILED, RUNTIME, USER — NOT_TESTED.

## Reste à arbitrer

- Envoi automatisé : à la demande de l'utilisatrice, si un canal le supportait, avec permission et identité dédiées, jamais par défaut ; l'interface de suivi pour l'utilisatrice reste à concevoir.
- Persistance, SSO, sauvegardes, hébergement : Homelab. Hermes pourra réutiliser approbation et relance ; aucune dépendance ni prérequis.
