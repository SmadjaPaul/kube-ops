# PLT-806 — enregistrer un article Miniflux dans Karakeep

Le chemin utilise l'[intégration native de Miniflux](https://miniflux.app/docs/karakeep.html). Seul un article choisi par « Sauvegarder » part dans Karakeep. Il n'y a ni import en masse ni service ajouté.

## Ce que Git déclare

- `INTEGRATION_ALLOW_PRIVATE_NETWORKS=1` : `karakeep.smadja.dev` résout sur le VIP privé de la Gateway interne. L'option vaut pour toutes les intégrations sortantes de Miniflux. La lecture des flux reste bloquée vers les réseaux privés.
- Egress `miniflux` vers `karakeep-web:3000` : sans cette règle, la Gateway Cilium répond 403 au pod Miniflux. La CiliumNetworkPolicy reste la borne des destinations internes.
- Namespace `miniflux` exclu de la politique commune `clusterwide-dns-kubeapi`. Les politiques Cilium s'additionnent : sans cette exclusion, le pod atteint tout `10.0.0.0/8` (LAN, Proxmox, console UniFi) et l'API Kubernetes (constaté le 08/12). `miniflux-app` est alors sa seule autorisation de sortie.

Contrôle après réconciliation des deux applications Argo (`app-miniflux` et celle des politiques réseau), avant de configurer l'intégration. Depuis le pod : `nc -z -w 3 10.0.20.51 8006` et `nc -z -w 3 10.96.0.1 443` doivent échouer ; `wget -qO- https://karakeep.smadja.dev/api/health` doit répondre (pas de 403). L'accès direct au Service `web.karakeep.svc` reste refusé par la politique d'entrée de Karakeep : le chemin passe par la Gateway.

## Ce que Git ne peut pas déclarer

Miniflux 2.3.6 garde l'intégration par utilisateur, dans sa base. Aucune variable ni API ne l'écrit. Karakeep 0.32.0 crée une clé seulement depuis une session connectée. Le propriétaire du compte fait donc ce geste, une fois.

1. Karakeep, `https://karakeep.smadja.dev/settings/api-keys` : nouvelle clé nommée `miniflux`, portée **Bookmarks en lecture et écriture** seulement (pas d'accès complet).
2. Miniflux, `https://actualites.smadja.dev` : Réglages, Intégrations, Karakeep. Cocher « Sauvegarder les articles vers Karakeep », coller la clé, puis saisir l'URL `https://karakeep.smadja.dev/api/v1/bookmarks`. L'URL doit inclure `/api/v1/bookmarks`. Laisser les libellés vides. Mettre à jour.
3. Ouvrir un article puis cliquer « Sauvegarder ». Il apparaît dans Karakeep avec le même lien.

La clé ne va ni dans Git, ni dans Doppler, ni dans un ticket. Elle est propre à ce consommateur. Pour la révoquer, supprimer la clé `miniflux` dans Karakeep.

## Limites connues

- « Sauvegarder » répond « Terminé ! » avant l'envoi. Un échec ne se voit que dans les journaux : `Unable to send entry to Karakeep`.
- Un lien déjà présent dans Karakeep ne crée pas de doublon : Karakeep répond 200 et Miniflux, qui attend 201, journalise la même erreur.
