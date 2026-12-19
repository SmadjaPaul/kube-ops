# Polyfin `tv.smadja.dev` : accès hybride et matrice de validation (PLT-149)

## Chemins

| Client | DNS | Entrée |
| ------ | --- | ------ |
| LAN, et pair NetBird du groupe Admin | privé : `10.0.20.192` | Gateway interne |
| Internet sans VPN (Smart TV distante) | public Cloudflare | Cloudflare Tunnel, puis Gateway externe |

Le nom public et le tunnel ne changent pas. Aucun Cloudflare Access sur `tv` :
Polyfin authentifie (comptes locaux, Quick Connect, OIDC Authentik).
`tv.smadja.dev` est le seul nom servi (PLT-939 : l'ancien alias interne est
retiré). Le changement DNS ne touche ni Polyfin ni le chemin vidéo (302 vers le
CDN quand le client le permet).

## État mesuré avant changement (2026-12-14, 21:10 UTC)

Poste de mesure : Mac sur le VLAN `10.0.10.0/24`, à la maison, NetBird connecté.
Statuts : `PASS` = conforme à la cible, `FAIL` = non conforme, `NOT_TESTED`.

| Contrôle | LAN | NetBird hors maison | WAN sans NetBird |
| -------- | --- | ------------------- | ---------------- |
| Cible A | `10.0.20.192` | `10.0.20.192` | Cloudflare |
| Cible AAAA, TYPE65, TYPE64 | sans réponse (NODATA) | NODATA | réponses publiques |
| A | PASS (`10.0.20.192`) | NOT_TESTED | contenu public : `104.21.31.133`, `172.67.176.140` |
| AAAA | **FAIL** (2 adresses Cloudflare) | NOT_TESTED | contenu public : 2 adresses |
| TYPE65 (HTTPS) | **FAIL** (enregistrement Cloudflare) | NOT_TESTED | contenu public : présent |
| TYPE64 (SVCB) | PASS (NODATA) | NOT_TESTED | contenu public : NODATA |
| TLS | PASS (Let's Encrypt `*.smadja.dev`) | NOT_TESTED | NOT_TESTED |
| Accès HTTP | PASS (`/System/Info/Public` 200) | NOT_TESTED | PASS, HTTP seul (sonde hors réseau) |
| Surface d'authentification | PASS | NOT_TESTED | NOT_TESTED |
| Connexion réelle (local, Quick Connect, OIDC) | NOT_TESTED | NOT_TESTED | NOT_TESTED |
| Chemin vidéo (CDN direct) | NOT_TESTED | NOT_TESTED | NOT_TESTED |

Lecture des limites :

- La colonne WAN donne le contenu DNS public, lu en DoH. Ce n'est pas la preuve
  qu'un client distant joue une vidéo. La sonde hors réseau est un seul `GET`
  public par un service de lecture web : pas de DNS, TLS ni vidéo observés.
- Depuis la maison, `curl --resolve` vers le bord Cloudflare (`104.21.31.133`)
  donne TLS valide (Google Trust Services) et les mêmes codes que le LAN. Le
  tunnel et le Gateway externe répondent. Ce n'est pas un test WAN.
- Le résolveur NetBird du Mac (`100.75.255.254`) donne les mêmes réponses que le
  LAN. Cela prouve le nameserver, pas le chemin distant.
- Depuis ce VLAN, UniFi intercepte tout UDP/53 : `dig @1.1.1.1` rend aussi
  `10.0.20.192`. Lire le DNS public en DoH.
- Surface d'authentification, sans identifiant : `/Users`, `/Items`,
  `/System/Info` 401 ; `/Users/Public` liste vide ; `/QuickConnect/Enabled`
  `true` ; `/admin/api/provider/start` 303 vers `auth.smadja.dev`.
- `tv` n'est pas encore délégué : `plt149-probe.tv.smadja.dev` rend le wildcard
  public. Un sous-nom d'un nom déjà délégué rend NODATA.

## Commandes (lecture seule)

```sh
# DNS vu par le client (LAN ou NetBird). Répéter avec : @10.0.20.1, @100.75.255.254
for t in A AAAA TYPE65 TYPE64; do dig -t $t tv.smadja.dev +noall +comments +answer; done
# DNS public (DoH, non intercepté)
for t in A AAAA HTTPS SVCB; do curl -sS -H 'accept: application/dns-json' \
  "https://cloudflare-dns.com/dns-query?name=tv.smadja.dev&type=$t" | jq -c '{Status, Answer}'; done
# Chemin pris par le système : attendu 10.0.20.192 (LAN, NetBird), Cloudflare sinon
curl -sS -o /dev/null -w '%{http_code} %{remote_ip}\n' https://tv.smadja.dev/System/Info/Public
# TLS et accès sur une entrée choisie (10.0.20.192 = interne ; IP Cloudflare = externe)
IP=10.0.20.192
curl -sSv --resolve tv.smadja.dev:443:$IP -o /dev/null https://tv.smadja.dev/web/ 2>&1 |
  grep -E 'subject:|issuer:|verify|^< HTTP'
for p in /System/Info/Public /Users/Public /Users /Items /System/Info /QuickConnect/Enabled \
  /admin/api/provider/start; do
  curl -sS --resolve tv.smadja.dev:443:$IP -o /dev/null -w "$p %{http_code}\n" https://tv.smadja.dev$p
done
```

## Tests qui demandent un vrai client (gestes de Paul)

1. **Smart TV ou Apple TV hors de la maison, sans NetBird.** Ajouter le serveur
   `https://tv.smadja.dev`, choisir Quick Connect, approuver le code depuis une
   session ouverte sur `https://tv.smadja.dev/web/`, lire un film 2 minutes et
   avancer une fois.
2. **Téléphone en 4G, Wi-Fi coupé, NetBird coupé.** Ouvrir
   `https://tv.smadja.dev/web/`, se connecter (compte local, puis OIDC depuis
   `/admin/api/provider/start` avec un compte administrateur), lire un titre.
3. **NetBird hors maison (pair Admin).** Mettre le Mac en partage de connexion
   sur le téléphone en 4G, `netbird up`, puis lancer les commandes ci-dessus.
   Attendu après changement : `remote_ip` `10.0.20.192`, AAAA et TYPE65 NODATA.
4. **Chemin vidéo**, pendant les tests 1 et 2 : dans Grafana, lire
   `rate(container_network_transmit_bytes_total{namespace="media",pod=~"polyfin-[a-z0-9]+-[a-z0-9]{5}"}[1m])`.
   Un débit proche du débit vidéo signale un relais par le serveur (à distance :
   il passe par le tunnel). Un débit faible indique le CDN direct.

## Après le changement

Ordre : merger et synchroniser le résolveur, puis appliquer la délégation UniFi
(`homelab-infra`). Rejouer la colonne LAN et le test 3. La colonne WAN ne doit
pas changer. Retour arrière : d'abord retirer la délégation UniFi, puis le nom
du résolveur ; l'inverse crée une boucle.

## Risques

- À la maison, les requêtes AAAA, TYPE65 et TYPE64 de `tv` dépendront du
  résolveur exact (un seul réplica). Le A reste servi par l'enregistrement local
  d'UniFi. Comportement des clients résolveur arrêté : NOT_TESTED.
- NetBird : le nameserver `Homelab private DNS` ne vise que le groupe Admin
  (`homelab-infra` `terraform/netbird`, lu en STATIC). Un pair non Admin ne
  reçoit pas la réponse privée par NetBird : hors maison il prend le chemin
  public ; à la maison il suit le DNS du LAN. Configuration NetBird réelle :
  NOT_TESTED.
- Un client qui force son propre DoH garde la réponse publique, même à la maison.
