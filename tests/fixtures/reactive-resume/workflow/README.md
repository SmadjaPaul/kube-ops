# Recette locale de l'assistant carrière — PRD-176 / 179 / 180 / 181

Ce dossier complète les deux PR de qualification de l'éditeur et du portfolio. Aucun nouveau service, connecteur, workflow exécutable autonome ou stockage métier n'est imposé. Les fixtures sont fictives ; les données réelles restent dans l'espace privé de l'utilisatrice, hors dépôt et logs.

## PRD-179 — Trier
- Charger fixtures.json ; présenter les dix offres sans inventer d'informations. Dédupliquer J11 par la source. Expliquer le classement à partir du profil et des préférences.
- Demander les décisions. Tester le refus ponctuel J03, l'acceptation J01, le report J07 ; distinguer la décision ponctuelle d'une exclusion d'entreprise explicite, puis tester sa révocation.
- Chercher d'abord les capacités natives de suivi et de préférences de Reactive Resume. Si absentes, choisir un support local minimal et documenter sa récupération ; ne pas créer un second registre si le premier suffit. Reprendre après une nouvelle session Claude et vérifier que les décisions ne sont pas perdues.
- Aucune offre non retenue ne déclenche un envoi ou une génération non demandée. Utiliser uniquement des sources autorisées lors d'un test réel.

## PRD-180 — Générer
- Vérifier les outils et schémas MCP/API de la version installée à partir de la documentation et de la découverte réelle ; ne pas supposer de noms d'outils. Connecter Claude Code au service local uniquement via une méthode supportée et une identité utilisateur dédiée ; ne pas exposer de jeton dans le repo, les logs, le chat ou une commande shell visible. Si accès manquant, utiliser l'éditeur manuellement pour la recette.
- Créer un CV fictif maître à partir de F01/F02, retenir J01 et dupliquer le CV. Ne pas ajouter de compétence absente du profil (p. ex. animation 3D) ; signaler les écarts. Vérifier la sélection des faits et projets, les liens, l'édition humaine, l'export et la reprise.
- Simuler un conflit entre modification manuelle et agent : ne pas écraser la version humaine, demander une décision seulement si nécessaire. Conserver la version exportée exacte dans l'espace privé.

## PRD-181 — Suivre
- Simuler un dossier prêt à candidater et une approbation explicite liée à la révision du CV et à une destination fictive. Modifier le CV et vérifier que l'approbation n'est plus valable. Répéter une opération et vérifier l'absence de doublon.
- Suivre les statuts, préparer une relance et un brouillon ; ne rien envoyer pendant la recette. Ne pas utiliser une adresse réelle, même pour tester.
- Demander à l'utilisatrice si l'usage manuel ou l'automatisation est souhaité avant toute intégration mail/portail. Respecter les restrictions des plateformes.

## Remise au propriétaire du dépôt / Homelab (ultérieure)
Une fois le parcours local validé, consigner version, besoins réels de persistance, API/MCP, limites du rendu, dépendances, droits, tests et résultats. Préparer l'intégration dans kube-ops selon AGENTS.md et la skill deploy-a-service, sans recopier la configuration Compose en production. Qualifier PostgreSQL partagé avec rôle dédié, stockage privé, SSO Authentik, séparation des comptes, signups et partage, secrets générés selon le golden path, backup/restauration avant données uniques, réseau et probes. Pas d'activation, de route publique, d'identité ou de secret tant que le propriétaire du dépôt n'a pas donné le mandat correspondant. Hermes pourra réutiliser les interfaces et le parcours validés ; pas de nouvelle couche aujourd'hui.

## Evidence
Utiliser les fixtures pour les tests ; consigner PASS/FAIL/NOT_PROVEN pour chaque scénario, sans donnée personnelle. Cette recette ne constitue ni une implémentation complète ni une preuve runtime. Maintenir les tickets Linear et le guide de reprise.
