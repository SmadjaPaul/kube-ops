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

## Ce qui sort, et les limites

| Point | État |
|---|---|
| Photos | Date, type, lien |
| Albums | Nom, nombre, dates, lien ; albums partagés avec la personne compris |
| Personnes | Nom, lien |
| Jamais rendu | Image, lieu, appareil, fichier, chemin, empreinte, propriétaire, courriel |
| Photos archivées, masquées ou verrouillées | Hors des recherches |
| Erreur d'Immich ou réponse inattendue | Remplacée par un texte fixe |
| Droits de la clé | Trois lectures. La passerelle ne voit pas les droits d'une clé : les vérifier dans Immich à la mise en service |
| Destination | Dates, noms d'albums et de personnes partent au fournisseur du modèle (accord de Paul du 26/12/2026) |

La recherche par texte se fait en anglais ; la première peut échouer pendant le réveil du service.

## Ajouter une autre application à clé personnelle

Il faut un nouvel accord de Paul ([mcp-ajouter.md](mcp-ajouter.md)). Ensuite, sans nouveau service :

1. Identité : copier les trois entrées de `mcp-photos` dans `apps-mcp-gateway.yaml`. Une par application : le jeton d'une
   route est refusé sur les autres.
2. Route : copier `photos` dans `config.yaml`. L'en-tête reste `X-Cle-Personnelle`. Changer le format de la clé, les
   gardes et la liste blanche des réponses. Si deux applications ont le même format de clé, la passerelle ne peut pas les
   distinguer : donner alors un en-tête propre à la nouvelle.
3. Test : une entrée dans `CLES` de `mcp-gateway-contract-test.sh`. Les cas à deux personnes sont communs.

## Mise en service

1. Fusionner l'identité `mcp-photos`, puis attendre que `https://auth.smadja.dev/application/o/mcp-photos/jwks/` réponde 200.
2. Fusionner la route. Un appel sans jeton répond 401 et les autres routes répondent.
3. Avec deux comptes de test et des images synthétiques, chacun ne lit que son compte. NOT_TESTED avant ce point, comme les
   libellés de la fiche.

Retour arrière : retirer la route, puis chaque personne supprime sa clé dans Photos.
