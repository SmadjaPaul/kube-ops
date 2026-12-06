# Polyfin `tv.smadja.dev` : renouvellement unique de l'exception publique (2026-12-06)

Statut : décision du propriétaire, renouvellement unique. Échéance
`2026-12-20T23:59:59Z`, non renouvelable. Plafond testé par
`tests/harness/polyfin-private-pilot-contract-test.sh` et
`scripts/polyfin-admission-check.sh` (`publicDecision.renewals` <= 1).

Décision de Paul dans le chat, 2026-12-06 (relayée par le coordinateur,
consignée par un agent ; le texte de la « reco » est reformulé) : « Polyfin on renouvelle, je suis ta
reco ». La reco : une seule prolongation de 7 jours au plus, par PR relue,
avec ré-analyse d'atteignabilité de CVE-2026-137992 et règle WAF/limitation de
débit Cloudflare laissée au propriétaire. Aucun renouvellement ensuite : une
suite exige un correctif (Debian/image amont) ou une nouvelle décision
explicite avec scan rejoué.

## CVE-2026-137992 (libexpat) : atteignabilité publique

Défaut (Debian tracker, securityonline) : `defineAttribute()` de libexpat
(<= 2.11.0) ne détecte pas les déclarations ATTLIST dupliquées ; un document
XML avec un sous-ensemble DTD interne contenant ces répétitions provoque un
coût CPU quadratique dans `storeAtts()`. Impact : disponibilité seulement
(CVSS 3.1 7.5). Debian 13 (trixie) : `2.9.0-1~deb13u1`, non corrigé (bug
Debian 1155562, correctif amont libexpat PR #1537 non publié dans Debian).
Condition d'exploitation : un parseur expat qui lit un XML non fiable avec DTD.

Relevé (commandes : `docker pull` par digest, puis `docker run --rm --network none
--entrypoint /bin/sh` avec `dpkg -s`, `grep -rl libexpat.so`, `ldd` ; sortie non
conservée, reproductible) dans l'image `ghcr.io/moodiness/polyfin:0.89.2@sha256:f90a4813…6956f08`
(linux/amd64, lecture seule, `docker run --network none`) :

- `libexpat1` 2.9.0-1~deb13u1 est présent (`dpkg -s`).
- Les seuls fichiers de `/usr`, `/lib`, `/opt` et `/polyfin` qui référencent
  `libexpat.so` sont `libgallium`, `libgbm`, `libEGL_mesa` et `dri_gbm.so`
  (pile graphique Mesa), plus `libexpat` lui-même.
- `/polyfin` (binaire Go) ne référence pas `libexpat.so` ; son XML passe par
  `encoding/xml` de Go (README Polyfin), qui n'utilise pas expat.
- `ldd` sur `/usr/local/bin/ffmpeg`, `/usr/local/bin/ffprobe` et
  `/usr/bin/tesseract` ne montre aucune dépendance à expat ni à Mesa (tesseract
  charge `libxml2`, autre famille de CVE déjà suivie).

Conclusion (limitée au digest `f90a4813…`) : aucune liaison dynamique à
expat n'est constatée pour `/polyfin`, ffmpeg, ffprobe ni tesseract ; seule la
pile Mesa y est liée. Aucun chemin d'un client externe vers un parseur expat
n'a été trouvé. Ce n'est pas une preuve de non-atteignabilité : relevé par
`ldd` et recherche de la chaîne `libexpat.so`, sans analyse de code.

NON PROUVÉ, à dire explicitement :

- l'usage de Mesa : on ignore s'il lit du XML (fichiers drirc locaux ou autre) ;
- une liaison statique d'expat (cgo) dans `/polyfin`, ffmpeg ou tesseract, que
  `ldd` ne montre pas ;

- l'absence de `dlopen` d'expat par FFmpeg/Polyfin à l'exécution (analyse
  statique des binaires fermés non faite) ;
- l'absence d'un chemin Mesa/VAAPI atteint par un utilisateur authentifié via
  la transcodage matériel (aucun GPU n'est supposé configuré ; non vérifié au
  runtime) ;
- que le contenu XML d'AIOStreams/Stremio ne soit jamais passé à un outil
  lié à expat (le contenu amont est du JSON ; XMLTV n'est pas admis, README) ;
- le score CVSS et la version corrigée : les sources se contredisent
  (« corrigé en 2.11.0 » et « affecte <= 2.11.0 ») ; le correctif amont n'a
  pas été vérifié ligne à ligne.

Reste vrai : l'image n'a pas été re-scannée depuis 2026-11-30 (run
`46322899587`).

## Cloudflare WAF / limitation de débit pour `tv.smadja.dev`

Géré par `homelab-infra` (`terraform/cloudflare`, module `rate-limit`), pas par
kube-ops : aucun changement n'est donc proposé ici et rien n'est appliqué.

État relevé dans `homelab-infra` (README `terraform/cloudflare`) : la zone est en
plan Free. Elle ne tient qu'une règle par phase `http_ratelimit` : le modèle
« Leaked credential check » déjà adopté (PLT-419). Le module `rate-limit` reste
désactivé, car une seconde règle échoue (erreur Cloudflare 20217).

Geste restant (propriétaire, NOT_TESTED) : décider entre
1. une règle de blocage/challenge WAF personnalisée (phase
   `http_request_firewall_custom`, le plan Free en autorise quelques-unes),
   proposition à valider, expression
   `(http.host eq "tv.smadja.dev" and http.request.uri.path contains "/Users/AuthenticateByName" and ip.src.country ne "FR")`
   action `managed_challenge` ; ou
2. remplacer la règle de rate-limit unique par une règle limitant
   `http.host eq "tv.smadja.dev"` à 60 requêtes/10 s par IP — ce qui supprime le
   Leaked credential check, donc à ne pas faire sans décision.

Réserves : un `managed_challenge` casse les clients Jellyfin natifs et ne
couvre pas une source en FR ; durée de blocage et seuils peuvent ne pas être
configurables sur le plan Free et limiter la lecture légitime (non vérifié).

Seuil proposé pour une limitation par IP si le plan le permet : 60 requêtes
par 10 s sur `tv.smadja.dev`, action `block` 60 s. Aucun de ces points n'a été
testé ni appliqué.

## Preuve d'accès externe après merge (lecture seule)

```sh
curl -sS -o /dev/null -w '%{http_code}\n' https://tv.smadja.dev/System/Info/Public
curl -sS -o /dev/null -w '%{http_code}\n' https://tv.smadja.dev/Users/Public
curl -sS -o /dev/null -w '%{http_code}\n' https://tv.smadja.dev/Items
```

Attendu : la première réponse est publique par conception (info serveur) ou
401/404 selon la version ; `/Users/Public` ne doit pas lister d'utilisateurs ;
`/Items` doit renvoyer 401 sans jeton. Un accès anonyme à une API
authentifiée révoque l'exception (clause de révocation de la politique).
