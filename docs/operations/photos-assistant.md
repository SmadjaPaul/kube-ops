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

## Ajouter une autre application

Demander l'accord du propriétaire ([mcp-ajouter.md](mcp-ajouter.md)).
Copier l'identité `mcp-photos`, la route `photos` et l'entrée `photos` de `CLES` dans le test de contrat, puis adapter la clé, les gardes et la réponse.

## Mise en service

1. Fusionner l'identité `mcp-photos`, puis attendre que `https://auth.smadja.dev/application/o/mcp-photos/jwks/` réponde 200.
2. Fusionner la route. Un appel sans jeton répond 401 et les autres routes répondent.
3. Lire ses photos avec deux comptes de test et des images synthétiques, et vérifier les libellés de la fiche.

Retour arrière : retirer la route, puis chaque personne supprime sa clé dans Photos.
