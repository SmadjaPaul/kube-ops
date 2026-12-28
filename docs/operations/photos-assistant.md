# Photos lues par l'assistant (Immich)

Lectures : chercher par dates, personne, album ou lieu, chercher par ce que montre la photo, lister ses albums et ses
lieux, trouver une personne nommée. Aucune écriture, aucune image. Une seule écriture existe, sur une connexion à part :
créer un album (« Mes albums », plus bas). Route `https://mcp.smadja.dev/photos/mcp`, ouverte au groupe `family`.
La personne ne crée et ne colle aucune valeur.

Deux clés dormantes existent pour **chaque** compte Photos relié à Authentik, administrateur compris, même sans « Mes photos » ni
« Mes albums » : une clé de lecture et une clé d'**écriture** (créer un album). Leur valeur n'est écrite nulle part. Aucun
assistant ne les utilise tant que la personne n'a pas accepté le consentement. Elles apparaissent dans Photos, « Clés
d'API » : « Assistant (Mes applications) » et « Assistant albums (Mes applications) ».

**Arrêter** : dans l'assistant, supprimer les connexions « Mes photos » et « Mes albums » ; dans Photos, supprimer les deux
clés. Supprimer la clé de lecture ne retire pas la clé d'album.

## Qui a l'accès

1. L'application Photos est dans ses applications Authentik (groupe `family`).
2. Elle s'est connectée une fois à `photos.smadja.dev` avec Authentik. La clé arrive dans les 5 minutes.
3. Elle ajoute « Mes photos » dans son assistant et accepte la page de consentement, qui nomme les photos, leurs lieux et
   leur envoi au fournisseur du modèle (MiniMax).

Dans Rakazo : https://ai.smadja.dev/app?mcp, « Ajouter un serveur », nom « Mes photos », « Moi uniquement » si
« Disponible pour » s'affiche, URL https://mcp.smadja.dev/photos/mcp, « Ajouter un serveur », « Connecter OAuth »,
accepter. La même procédure sort avec le guide de Photos, par l'outil `get_guide_application` (`accueil.json`, `liaisons`).
La personne n'y arrive pas : après son oui, l'assistant envoie `liaison: photos` et `confirmation: true` par l'outil des
demandes.

### Connexion faite avant le 27/12 (clé collée)

La connexion ne lit plus : la portée `photos` manque au jeton. La personne fait trois gestes :

1. Dans ses connecteurs, supprimer « Mes photos ».
2. L'ajouter de nouveau avec « Connecter OAuth », sans en-tête de clé.
3. Dans Photos, « Clés d'API », supprimer son ancienne clé « Assistant ». La tâche ne la touche jamais : tant qu'elle
   existe, elle reste valable.

Un en-tête `X-Cle-Personnelle` encore envoyé est retiré par la passerelle et masqué dans les journaux.

## Lieux

La ville, la région et le pays font partie de la lecture : relier « Mes photos », c'est aussi les accepter. Il n'y a pas
d'accord à part, car l'assistant demande toutes les portées et la personne consent en bloc. La page de consentement le
dit : « les lieux (ville, région, pays, jamais la position exacte) […] envoyé au fournisseur de son modèle (MiniMax) ».
Cela vaut aussi pour les photos d'un partenaire ou d'un album partagé que la personne voit. Les noms de lieux viennent
d'Immich, en anglais (« Lisbon »). Aucune permission de clé en plus : `asset.read` suffit.

Immich rend à la passerelle les détails EXIF complets, position comprise ; la liste blanche ne laisse passer que la ville
et le pays.

## Mes albums : créer un album

Connexion à part, que la personne ajoute ou non. Dans Rakazo : https://ai.smadja.dev/app?mcp, « Ajouter un serveur »,
nom « Mes albums », « Moi uniquement » si « Disponible pour » s'affiche, URL https://mcp.smadja.dev/photos/albums/mcp,
« Ajouter un serveur », « Connecter OAuth », accepter. Texte du consentement : « Créer des albums dans Photos avec des
photos que tu peux voir, y compris celles d'un partenaire ou d'un album partagé, sans rien supprimer, modifier ni
partager. Les noms d'albums et les identifiants des photos passent par le fournisseur du modèle de ton assistant
(MiniMax). » L'assistant cherche les photos par « Mes photos », puis crée l'album. Un second appel crée un second album.

- Clé à part, `sha256(graine:immich-album:sujet)`, avec la seule permission `album.create`, sous le nom
  « Assistant albums (Mes applications) ». Elle ne supprime rien, ne modifie rien et n'ajoute rien à un album existant.
- La passerelle n'admet que le nom (100 caractères) et 1 à 500 identifiants : jamais `albumUsers`, donc aucun partage.
  La réponse ne porte que l'identifiant, le nom, le nombre et le lien.
- **Limite.** Immich accepte à la création les photos que la personne peut voir et partager : les siennes, celles d'un
  partenaire et celles d'un album partagé. L'album reste à elle seule ; si elle le partage ensuite, ces photos suivent.
  Une photo qu'elle ne peut pas voir est écartée sans erreur.
- La clé n'est inscrite qu'à un compte dont la clé de lecture est encore là. Supprimer l'une ne supprime pas l'autre :
  chacune se supprime dans Photos, définitivement.
- Une clé d'album dérobée (graine) permet, sur l'API de Photos, de créer un album **partagé** avec un autre compte : ce
  compte verrait alors les images. La graine reste le secret à protéger.

## Pas d'accès, volontairement

- Compte sans lien Authentik, lien qui n'est pas un identifiant Authentik, identifiant porté par deux comptes.
- Compte supprimé.

## Compte administrateur

Il a les mêmes deux clés, avec les mêmes permissions : « Mes photos » et « Mes albums » comme les autres (demande du
propriétaire, 28/12/2026). Lu dans Immich 3.4.3 :

- Une clé ne passe qu'une route dont elle porte la permission (`auth.service.ts`). Une route qui n'en déclare pas exige
  `all`, routes d'administration et WebSocket compris. Une route d'administration exige les deux : compte administrateur
  **et** permission.
- Les routes ouvertes à toute clé ne lisent ni n'écrivent les données d'autrui : clé courante, validité du jeton, liste
  des déclencheurs, enregistrement d'une clé d'accès (qui exige en plus une session, et la refuse à une clé).
- Les lectures de photos, d'albums et de personnes ne regardent pas `isAdmin` : un administrateur voit ce qu'un autre
  compte verrait à sa place (les siennes, partenaires, albums partagés).

Limite : s'il coche lui-même `all` sur une de ces clés dans Photos, elle vaut son compte administrateur jusqu'au passage
suivant de la tâche (5 min), et sans fin si la tâche échoue. Relire ce point à chaque montée d'Immich.

## Ce que l'assistant reçoit

| Lecture | Réponse |
|---|---|
| Photos | Date, type, lien, ville et pays ; 20 par page |
| Albums | Nom, nombre, dates, lien ; albums partagés avec la personne compris |
| Personnes | Nom, lien ; seulement les personnes de son compte |
| Refus d'Immich | « Photos indisponibles », avec quoi faire |
| Panne d'Immich ou réponse illisible | Un message d'erreur, sans contenu : redemander dans une minute |

Partage, lu dans Immich 3.4.3 (`search.service.ts`, `asset.util.ts`, `album.service.ts`) :

- **Partenaire.** Une recherche sans album inclut les photos d'un partenaire qui partage avec la personne, seulement si
  elle a activé « Afficher dans la vue chronologique ».
- **Album partagé.** La liste des albums le montre. Une recherche dans cet album rend les photos de tous ses participants.
- L'assistant reçoit de ces photos la date, le type, le lien, la ville et le pays, jamais le nom de leur propriétaire. Il
  peut aussi les mettre dans un album.

Ni image, ni position exacte, ni nom de fichier, ni courriel. Les photos archivées, masquées ou verrouillées restent hors des recherches.
Dates, lieux, noms d'albums et de personnes partent au fournisseur du modèle (accord du propriétaire, 26/12/2026).
La recherche par texte se fait en anglais ; la première peut échouer pendant le réveil du service.

## Mécanisme

| Pièce | Rôle |
|---|---|
| `Password` + `ExternalSecret` `immich-assistant-seed` | Graine de 48 caractères, faite dans le cluster |
| store `k8s-immich` | Copie de la graine vers `mcp-gateway`, ce seul Secret |
| rôle `immich_assistant` (`spec.managed.roles`) | Aucun droit sur une table : exécute `mes_applications.synchroniser(graine)`, rien d'autre |
| Job `immich-assistant-grants` (PostSync) | Sous le propriétaire de la base : table de suivi, fonction `SECURITY DEFINER`, droits |
| CronJob `immich-assistant` (5 min) | Appelle la fonction : `sha256(clé)` en octets dans `api_key`, avec `album.read`, `asset.read`, `person.read` |
| `CiliumNetworkPolicy` `immich-assistant` | Toute la sortie des deux tâches (DNS, base d'Immich), hors des ouvertures communes du cluster |
| Application Authentik « Mes photos » (`mcp-photos`) | Portée `photos` (`photos: "lecture"`), liste des applications |
| route `/photos/mcp` | `clé = sha256(graine:immich:sujet)`, sujet signé par Authentik, envoyée dans `x-api-key` |

Le sujet est celui qu'Immich enregistre à la connexion (`user.oauthId`) : les fournisseurs `mcp-photos` et `immich` sont
en `sub_mode: hashed_user_id`.

La fonction fixe les comptes, les permissions de chaque usage et les lignes touchées (celles qu'elle suit). Son seul paramètre est
la graine : qui détient le rôle et une autre graine connaîtrait des clés de lecture et d'album, celles des
administrateurs comprises, jamais une clé `all`. Son propriétaire est `immich` : un propriétaire sans connexion demanderait `CREATEROLE` et casserait la
restauration d'un export d'Immich. Son `search_path` se limite à `pg_catalog`, et le droit de créer dans `public` est
retiré à tous (`immich` le garde).

## Liaison sur un appareil partagé

Immich permet de lier un compte Photos à la session Authentik ouverte dans le navigateur (réglages du compte). Sur un
appareil partagé, la session d'une autre personne peut ainsi être liée à ce compte : son assistant lirait alors les photos
du compte. Se déconnecter avant de lier. En cas de doute, délier le compte : la clé part au passage suivant.

## Révocation

La table `mes_applications.cle_assistant` retient les clés inscrites pour chaque compte.

- La personne supprime une clé dans Photos : coupure immédiate, **définitive**, de cet usage seulement. La tâche ne la
  recrée pas, même après un changement de graine, ni si la suppression tombe pendant un remplacement. Supprimer « Assistant
  (Mes applications) » laisse « Assistant albums (Mes applications) » : pour tout couper, supprimer les deux.
- La personne renouvelle une clé ou retire un droit : la tâche ne rend rien. Elle ramène les droits ajoutés à ceux de
  l'usage (trois lectures, ou `album.create`).
- Compte délié ou supprimé : les clés sont retirées au passage suivant (5 min). Elles reviennent si
  le compte redevient admissible. Devenir administrateur, ou cesser de l'être, ne change rien.

Remettre l'accès, à sa demande (propriétaire, sur la base `immich`), puis attendre 5 minutes :

```sql
DELETE FROM mes_applications.cle_assistant WHERE user_id = '<uuid du compte Photos>' AND usage = 'lecture'; -- ou 'album'
```

Si elle avait renouvelé la clé au lieu de la supprimer, supprimer aussi la clé dans Photos.

## Pannes et rotation

- Tâche en échec « schéma de … changé » : une montée d'Immich a changé les tables. Rien n'est écrit, Photos reste en
  service. **Les retraits sont suspendus aussi** : un compte délié ou supprimé garde sa ligne tant que la
  tâche échoue. Retirer au besoin ses clés dans Photos, puis relire Immich avant d'adapter
  `k8s/applications/media/immich/assistant.yaml`.
- Tâche en échec « schéma public ouvert en écriture » ou `permission denied`, après une restauration de base :
  synchroniser l'application `immich` (le Job repose les droits).
- Restaurer un export de base d'Immich sur un **autre** PostgreSQL : créer d'abord le rôle `immich_assistant`, que
  l'export nomme dans ses droits.
- **Export antérieur aux clés.** Le restaurer retire les clés mais garde le suivi : la tâche lit chaque ligne comme une
  révocation et ne recrée rien, **sans alerte**. Après la restauration, noter les personnes qui avaient révoqué (lignes du
  suivi sans clé avant la restauration), puis vider le suivi des autres et attendre 5 minutes :
  `DELETE FROM mes_applications.cle_assistant WHERE user_id NOT IN ('<uuid révoqués>');`
  (sans révocation connue : `DELETE FROM mes_applications.cle_assistant;`).
- **Base d'avant une révocation.** La restaurer fait renaître la clé supprimée, et elle vaut de nouveau : la supprimer de
  nouveau dans Photos.

La rotation de la graine se fait par renommage, dans Git (`secrets-generated-runbook.md`, « Loss of a generated
Secret ») : renommer l'ExternalSecret source `immich-assistant-seed` en `immich-assistant-seed--r2`, en gardant
`target.name`. La tâche réécrit les clés intactes ; les clés révoquées restent révoquées.

Après une fuite (graine ou clé). La graine donne les clés de lecture **et** les clés d'album : avec elle, un tiers peut
créer un album partagé avec un autre compte, qui verrait alors les images. Une clé de lecture vaut sur toute l'API publique
de Photos que ses trois lectures ouvrent, bien au-delà des cinq outils :

- les métadonnées complètes des photos, lieux compris, et le texte reconnu dans les images (OCR, `/assets/:id/ocr`) ;
- les positions d'un album sur la carte (`/albums/:id/map-markers`) ;
- les vignettes des visages (`/people/:id/thumbnail`) et les visages reliés à des comptes (`/people/users`).

Retirer les deux routes, suspendre la tâche, supprimer les clés « Assistant (Mes applications) » et « Assistant albums
(Mes applications) » par SQL
(`DELETE FROM api_key WHERE id IN (SELECT key_id FROM mes_applications.cle_assistant)`), tourner la graine, puis
`DELETE FROM mes_applications.cle_assistant` pour les rouvrir. Les comptes révoqués avant la fuite se notent avant : ce
sont les lignes du suivi sans clé.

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

Demander l'accord du propriétaire ([mcp-ajouter.md](mcp-ajouter.md)). Préférer une clé calculée par la passerelle, sur ce
modèle, à une clé collée.

## Mise en service

1. Fusionner. Authentik reçoit la portée `photos` ; le Job pose les droits ; la tâche inscrit les clés.
2. Vérifier : Job `immich-assistant-grants` réussi, `mcp-gateway-immich-seed` prêt, un passage de `immich-assistant` réussi.
3. Lire ses photos avec deux comptes de test et des images synthétiques, et vérifier les libellés de la fiche.

## Retour arrière

1. Annuler la PR et laisser Argo CD synchroniser : la route redemande une clé collée, les tâches disparaissent.
2. Sur la base `immich`, en superutilisateur (`immich` ne peut pas supprimer un rôle), dans cet ordre :

```sql
BEGIN;
DELETE FROM public.api_key k USING mes_applications.cle_assistant c
  WHERE k.id = c.key_id AND k."userId" = c.user_id AND k.key = c.key_hash;
DROP SCHEMA mes_applications CASCADE;
DROP OWNED BY immich_assistant;
COMMIT;
DROP ROLE immich_assistant;
```

   Une clé renouvelée par la personne reste la sienne : elle la supprime dans Photos. Le droit de créer dans `public`
   reste retiré (défaut de PostgreSQL).
3. Supprimer les Secrets que personne ne supprime (`creationPolicy: Orphan`) dans le namespace `immich` :
   `immich-assistant-seed` et `immich-assistant-db`. La copie `mcp-gateway-immich-seed` part avec son ExternalSecret.
