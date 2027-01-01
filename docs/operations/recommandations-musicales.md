# Recommandations musicales (Polyfin)

Service maison `recos` (`k8s/applications/catalog/recos`), page `https://recos.smadja.dev`
(partout : Cloudflare Access puis
Authentik ; groupes `family` et `authentik-admins`). Chaque semaine, pour chaque personne qui l'a activé :

- une playlist privée **Recommandations** (40 titres au plus, deux par artiste) ;
- une playlist privée **Nouveautés** (sorties des 45 derniers jours, d'artistes proches) ;
- à la demande, ses anciennes playlists Spotify, nommées « … (Spotify) ».

## Ce que la personne fait

1. Ouvrir la page, se connecter avec Authentik, lire les points essentiels (le détail est sous « En savoir plus »).
2. « J'accepte : activer mes recommandations ». La page affiche un code à six chiffres.
3. Ouvrir le lien de la page, `https://tv.smadja.dev/admin/me/quick-connect`, avec son propre
   compte Polyfin. Saisir le code, vérifier que l'appareil s'appelle « Demande de <son
   identifiant> », approuver. Les autres écrans de saisie ne montrent pas qui demande.
4. Sur la page : confirmer le nom du compte Polyfin affiché.
5. Facultatif : demander son export à Spotify (Compte, Confidentialité, Télécharger vos données),
   déposer le ZIP, cocher les playlists à importer.

Aucune clé, aucun compte extérieur à créer.

À savoir :

- Hors de la maison, tout passe par Cloudflare, qui voit en clair ce qui est envoyé, dont le ZIP
  Spotify.
- Ne pas lier un compte Polyfin administrateur.
- Ne jamais saisir un code Quick Connect reçu de quelqu'un d'autre.
- « Se déconnecter » ne ferme pas les sessions Authentik et Cloudflare : sur un appareil partagé,
  les fermer aussi.

## Liaison et droits

- L'identité sur la page est le `sub` du jeton OIDC.
- Le service ne peut pas obtenir de Polyfin une preuve du même Authentik : le lien OIDC natif de
  Polyfin ouvre une session de son site et n'est pas exposé à un autre service. La liaison passe
  donc par Quick Connect. Aucun nom n'est comparé. Un compte Polyfin ne se lie qu'à une personne.
- **Risque accepté à connaître : le code Quick Connect est hameçonnable.** Quelqu'un d'admis peut
  envoyer son code à une autre personne et, si elle l'approuve, confirmer la liaison et recevoir les
  playlists et écoutes de cette personne. Protections : la page d'approbation de Polyfin montre
  « Demande de <demandeur> », la page de recos fait confirmer le nom du compte lié, et l'accès est
  limité aux groupes admis. Elles n'arrêtent pas une personne qui approuve sans lire.
- Le service garde le jeton que Polyfin lui délivre : il a **tous les droits du compte**, droits
  d'administration compris pour un administrateur. La page le signale avant la confirmation. Ne pas
  lier un compte administrateur.
- Une liaison non confirmée est révoquée (refus, annulation, ou après dix minutes).
- La personne peut révoquer dans Polyfin : déconnecter l'appareil « Demande de … » ou
  « Recommandations musicales », ou changer de mot de passe. La page propose alors de reconnecter.

## Retrait d'accès

Le service n'interroge pas Authentik entre deux visites. Chaque connexion à la page redit les
groupes et prolonge le consentement de **30 jours**. Sans visite, le calcul s'arrête. Une personne
retirée d'un groupe ou désactivée ne peut plus prolonger : son calcul s'arrête au plus tard 30 jours
après sa dernière connexion (et tout de suite si elle se reconnecte sans le groupe). Le jeton reste
en base : pour le retirer tout de suite, déconnecter l'appareil dans Polyfin.

## Effacer

« Tout arrêter et effacer » efface les données, supprime sur demande les playlists, puis déconnecte
le jeton. Si Polyfin ne répond pas, le jeton reste dans la seule table des révocations et le service
réessaie chaque minute ; la page dit ce qui reste.

## Données

| Gardé (PVC `recos-data`) | Jamais gardé |
| --- | --- |
| liaison (identifiant Authentik, groupes, compte et jeton Polyfin) | adresse IP, appareil, pays |
| écoutes Spotify : date, durée, artiste, titre (30 s au moins) | écoutes en session privée |
| noms de playlists, artistes et titres à importer | le ZIP |

Envoyé à ListenBrainz, sans jeton : des noms d'artistes, un titre par artiste principal, des
identifiants MusicBrainz. La requête part de l'adresse de la maison. User-Agent générique. Les
artistes et titres sont aussi recherchés dans Polyfin, dont les addons musicaux interrogent des
services extérieurs avec ces mots.

L'administrateur de la plateforme peut techniquement lire la base et les sauvegardes.

**Durée réelle dans les sauvegardes** : Velero `velero-daily-recos` 14 jours (copie SQLite
cohérente), et copie Longhorn hebdomadaire `offsite-weekly` avec 4 copies gardées, soit environ
**5 semaines** après un effacement, plus si la tâche hebdomadaire ne tourne pas. **Une restauration
peut ramener des données effacées.** Après une restauration, effacer de nouveau les personnes qui
l'avaient demandé. Restauration non prouvée.

## Quotas

Par personne : 20 Mo d'écoutes (quelques dizaines de milliers, les plus récentes), 4 Mo de
playlists (100 au plus, 20 000 titres, 1 000 par playlist), textes coupés à 150 caractères. Au-delà,
le service garde ce qui tient et le dit. 10 dépôts par jour, 20 playlists par demande d'import,
1 000 titres importés par passage. Base limitée à 350 Mo sur un volume de 1 Gi : dix personnes au
maximum y tiennent. ZIP : 60 Mo, stocké ou deflate seulement, 20 Mo par fichier décompressé,
150 000 objets et 600 000 valeurs par fichier.

## Calcul

1. Chaque écoute pèse moins avec l'âge (demi-vie de 180 jours pour Spotify, 90 pour Polyfin).
2. Les 20 artistes les plus lourds sont les graines. ListenBrainz donne 30 voisins au plus.
3. Recommandations : les titres que Polyfin trouve pour les voisins puis pour les graines, sans
   ceux écoutés trois fois ou plus.
4. Nouveautés : les sorties récentes de ces artistes, retrouvées dans Polyfin. Moins de trois
   titres trouvés : la playlist précédente reste.

Un passage par personne à l'activation, à chaque dépôt ou demande, puis tous les sept jours. Un
échec est retenté après six heures.

## Accès

- **Ordre** : appliquer Access, puis le prouver, puis fusionner la route `external`. Jamais l'inverse.
- Internet : Cloudflare Access (`access_family_apps.recos`, homelab-infra), puis Authentik. France
  seulement, comme les autres services. Maison et VPN : Gateway `internal`, sans Access.
- Access admet tout compte qu'Authentik admet sur l'application `cloudflare` (`friends` compris).
  C'est la connexion à `recos` (liaisons du blueprint et `GROUPES_ADMIS`, égaux par test) qui n'admet
  que `family` et `authentik-admins`.
- Preuve qu'un anonyme est arrêté, hors du réseau de la maison :
  `curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' https://recos.smadja.dev/` rend `302`
  vers `smadja.cloudflareaccess.com`. Même résultat attendu sur `/oidc/retour` et `/export`.
- Retour : retirer d'abord le parent `external` de la route. L'application Access reste.
- Envoi : ZIP de 60 Mo au plus, sous la limite de 100 Mo de Cloudflare.

## Contrôles

- Alertes `RecosCalculEnEchec` (deux échecs de suite) et `RecosTacheMuette`. Le journal du pod ne contient que des types
  d'erreur, sans nom ni titre.
- `bash tests/harness/recos-test.sh` (quelques secondes, sans réseau).
- Après le premier déploiement : activer, approuver le code, attendre « Dernier calcul réussi »,
  ouvrir la playlist dans l'application d'écoute.

## Limites connues

- Le rapprochement se fait par artiste et titre : Polyfin ne donne ni MBID ni ISRC.
- La qualité dépend de la recherche de l'addon musical. Un titre introuvable est ignoré.
- La route ListenBrainz des titres populaires demande désormais un jeton : elle n'est pas utilisée.
- Les autres routes ListenBrainz (dont `labs`) peuvent changer sans préavis : l'alerte le signale.
