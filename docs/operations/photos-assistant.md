# Photos lues par l'assistant (Immich)

Quatre lectures : chercher par dates, personne ou album, chercher par ce que montre la photo, lister ses albums, trouver
une personne nommée. Aucune écriture, aucune image. Route `https://mcp.smadja.dev/photos/mcp`, ouverte au groupe `family`.

## Fiche pour la personne

1. Dans Photos : ton compte, « Clés API », nouvelle clé « Assistant ». Coche seulement `asset.read`, `album.read` et `person.read`, puis copie-la.
2. Dans ton assistant : Connexions, connecteur personnalisé, « Moi uniquement ». Adresse : `https://mcp.smadja.dev/photos/mcp`.
3. Authentification : « En-tête de clé API ». Nom : `X-Cle-Personnelle`. Valeur : ta clé seule.
4. Choisis « Connecter OAuth », connecte-toi avec ton compte habituel et accepte.
5. Demande « Quelles photos ai-je prises en juillet ? », puis ouvre un lien : la photo s'affiche dans Photos.

La clé est personnelle : ne la partage pas. Colle-la seulement dans le connecteur Photos. Pour la retirer, supprime-la dans Photos.

La même procédure, pas à pas, sort de l'outil `get_guides_liaison` (`accueil.json`, `liaisons`) pour qui a l'application Photos.
La personne n'y arrive pas : après son oui, l'assistant envoie `liaison: photos` et `confirmation: true` par l'outil des demandes.
La passerelle écrit le ticket. Le propriétaire fait ensuite la liaison avec la personne, depuis le compte de la personne.

## Ce que l'assistant reçoit

| Lecture | Réponse |
|---|---|
| Photos | Date, type, lien ; 20 par page |
| Albums | Nom, nombre, dates, lien ; albums partagés avec la personne compris |
| Personnes | Nom, lien |
| Refus d'Immich | « Photos indisponibles », avec quoi vérifier |
| Panne d'Immich ou réponse illisible | Un message d'erreur, sans contenu : redemander dans une minute |

Une recherche inclut aussi les photos d'un partenaire affiché dans ta chronologie ; dans un album partagé, celles des autres
participants. L'assistant en reçoit la date, le type et le lien, jamais le nom de leur propriétaire. Le nom d'un album partagé est
transmis tel quel ; les personnes trouvées sont seulement celles nommées dans ton compte.

Ni image, ni lieu, ni nom de fichier, ni courriel. Les photos archivées, masquées ou verrouillées restent hors des recherches.
Dates, noms d'albums et de personnes partent au fournisseur du modèle (accord du propriétaire, 26/12/2026).
La recherche par texte se fait en anglais ; la première peut échouer pendant le réveil du service.

## Guide Voyages, non publié

À ajouter à `liaisons.guides` (`id` : `trek`, `liaison` : `voyages`) le jour où Voyages est ouvert à `family`. Avant : activer « Immich »
dans l'administration de Voyages et relire les libellés. `asset.view` et `asset.download` servent à afficher les photos choisies.

> **Mettre tes photos dans Voyages**
>
> Normalement, cela te prend moins de 3 minutes. Tu choisis les photos, une par une. Celles que tu ajoutes à un journal sont vues
> par les personnes invitées dans ce journal.
>
> 1. Ouvre tes clés dans Photos : https://photos.smadja.dev/user-settings?isOpen=api-keys
> 2. Appuie sur « Nouvelle clé API ».
> 3. Dans « Nom », écris : Voyages
> 4. Dans « Autorisation », coche cinq cases, et seulement elles : `user.read`, `album.read`, `asset.read`, `asset.view` et `asset.download`. Laisse « Tout sélectionner » décoché.
> 5. Appuie sur « Créer ».
> 6. Appuie sur « Copier dans le presse-papiers ». Ne colle pas la clé dans une conversation.
> 7. Ouvre les réglages de Voyages : https://voyages.smadja.dev/settings?tab=integrations
> 8. Sous « Immich », dans « URL du serveur », colle : http://immich-server.immich.svc.cluster.local:2283
> 9. Dans « Clé API », colle ta clé.
> 10. Laisse éteints « Ignorer la vérification du certificat SSL » et « Répliquer les photos du journey vers Immich au téléversement ».
> 11. Appuie sur « Tester la connexion ».
> 12. Appuie sur « Enregistrer ».
> 13. Ouvre un journal et ajoute une photo.
>
> Dans le journal, laisse aussi « Partage public » éteint : toute personne qui a le lien verrait tes photos.
>
> Ta clé est visible dans une conversation ? Dans Photos, supprime-la dans « Clés d'API », puis refais-en une.
>
> Un petit mot de Paul : « Si tu bloques, dis-le à ton assistant. Il me prévient si tu es d'accord, et je le fais avec toi. La clé se
> crée depuis ton compte, alors on s'y mettra ensemble. »

## Ajouter une autre application

Demander l'accord du propriétaire ([mcp-ajouter.md](mcp-ajouter.md)).
Copier l'identité `mcp-photos`, la route `photos` et l'entrée `photos` de `CLES` dans le test de contrat, puis adapter la clé, les gardes et la réponse.

## Mise en service

1. Fusionner l'identité `mcp-photos`, puis attendre que `https://auth.smadja.dev/application/o/mcp-photos/jwks/` réponde 200.
2. Fusionner la route. Un appel sans jeton répond 401 et les autres routes répondent.
3. Lire ses photos avec deux comptes de test et des images synthétiques, et vérifier les libellés de la fiche.

Retour arrière : retirer la route, puis chaque personne supprime sa clé dans Photos.
