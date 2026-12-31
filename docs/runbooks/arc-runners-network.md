# Réseau des runners CI

Les politiques d'un scale set (`k8s/optional/github-actions-arc*/`) décrivent sa sortie réseau, DNS compris. Le test `tests/harness/arc-runners-network-contract-test.sh` liste les accès privés admis (adresse, entité, pod), avec leur port, et exige leur présence ; il ne contrôle pas l'adresse que donne un nom DNS admis ; un nouvel accès s'ajoute dans la politique du scale set et dans ce test. La politique globale `clusterwide-dns-kubeapi` s'ajoute aux politiques des scale sets : le test fige ses sorties et ne les juge pas scale set par scale set. `kube-ops-pr-ci-arc` en est exclu : sa politique propre est toute sa sortie, et le test échoue s'il la retrouve.

## Relevé des flux (lecture seule)

```bash
bash scripts/arc-runner-flows.sh 60 10 | tee /tmp/arc-flows.tsv   # 60 minutes, une lecture toutes les 10 s
```

Le premier nombre est la durée totale en minutes, le second la pause entre deux lectures en secondes. Le script passe par `scripts/kubectl-ro.sh` avec l'identité `agent-operator`. Il ouvre un port-forward local vers `hubble-relay` : aucun `exec`, aucun objet créé ou modifié dans le cluster. Le CLI `hubble` doit être installé sur le poste.

Hubble garde ses événements en mémoire, dans un tampon commun à tout le nœud. Sa durée dépend du débit : le script l'affiche à chaque lecture (`COVERAGE buffer_seconds`). `FLOW_SURVEY=PARTIAL` : un flux absent du tableau n'est pas la preuve qu'il n'existe pas.

### Lecture continue

Quand `COVERAGE buffer_seconds` est plus court qu'une lecture, le premier mode rend toujours `PARTIAL`. Utiliser alors une seule connexion continue. `scripts/kubectl-ro.sh` refuse `--follow` : ce mode est réservé à un agent admin mandaté par Paul, qui ouvre le tunnel par la voie d'administration (AGENTS.md, « Cluster access ») et le ferme après.

```bash
# Terminal 1, depuis homelab-infra
just kubectl port-forward -n kube-system svc/hubble-relay --address 127.0.0.1 4245:80
# Terminal 2, depuis kube-ops ; caffeinate garde le Mac éveillé
caffeinate -i bash scripts/arc-runner-flows.sh --follow 127.0.0.1:4245 120 > arc-flows.tsv
```

Lancer les jobs après la ligne `FOLLOW=STARTED`. Le script n'ouvre aucun accès : il lit le tunnel local, 240 minutes au plus. Il rend `PARTIAL` si des événements sont perdus (`lost_events`), si le flux est coupé (`cuts`), si le poste s'endort (`stalls`) ou si un nœud ne répond plus (`node_errors`).

Un relevé ne voit que les jobs qui tournent. Il doit couvrir un plan de chaque racine locale : Proxmox, UniFi, Home Assistant, Polyfin et AIOStreams, puis l'export quotidien de Home Assistant.

La colonne `port` donne `icmp4/TYPE` pour un message ICMP. Un message ICMP vers le DNS n'est pas une requête DNS : chaque scale set a déjà sa règle DNS (TCP et UDP 53), exigée par le test.

## Retirer un accès

Un ajout de règle se fait sans relevé. Un retrait passe par une PR séparée, pour un seul scale set à la fois, avec dans la même PR :

- un relevé des jobs de ce scale set qui finit par `FLOW_SURVEY=COMPLETE` ; un relevé `PARTIAL` montre des flux, il ne prouve pas l'absence des autres ;
- une explication pour chaque ligne sans règle propre au scale set dans `allowed_by` : une règle précise si un job en a besoin, sinon la raison ;
- un retour arrière qui marche sans runner : les politiques Cilium s'additionnent, donc un manifeste temporaire séparé rend l'accès sans modifier l'objet géré par Argo CD ;
- après la synchronisation Argo CD : un job réussi et aucun refus (`DROPPED`) pour ce scale set, avant de passer au suivant.

### Retour arrière de `kube-ops-pr-ci-arc`

Depuis le Mac, voie d'administration : lancer depuis le dépôt `homelab-infra` (`just kubectl`). Ce manifeste rend l'accès sans toucher un objet géré par Argo CD. Le supprimer après le revert Git.

```bash
just kubectl apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: rollback-common-egress
  namespace: arc-runners-kube-ops-pr
spec:
  endpointSelector: {}
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: UDP
            - port: "53"
              protocol: TCP
          rules:
            dns:
              - matchPattern: "*"
    - toEntities: [kube-apiserver]
    - toCIDR: ["10.0.0.0/8"]
EOF
just kubectl -n arc-runners-kube-ops-pr delete ciliumnetworkpolicy rollback-common-egress   # après le revert
```

### Retour arrière de `atlas-ci-arc`

Même manifeste que ci-dessus, avec `namespace: arc-runners-atlas`. Le supprimer après le revert Git.

```bash
just kubectl -n arc-runners-atlas delete ciliumnetworkpolicy rollback-common-egress   # après le revert
```

### Retour arrière de `devices-ci-arc`

Même manifeste que pour `kube-ops-pr-ci-arc`, avec `namespace: arc-runners-devices`. Le supprimer après le revert Git : `just kubectl -n arc-runners-devices delete ciliumnetworkpolicy rollback-common-egress`.

### Retour arrière de `agent-harness-ci-arc` et `agent-harness-agents-arc`

Les deux scale sets partagent le namespace `arc-runners-agent-harness` : une seule exclusion. Même manifeste que pour `kube-ops-pr-ci-arc`, avec `namespace: arc-runners-agent-harness`. Le supprimer après le revert Git : `just kubectl -n arc-runners-agent-harness delete ciliumnetworkpolicy rollback-common-egress`.

### ICMP type 3 vers CoreDNS : abandon voulu

Un scale set exclu de la politique commune perd les messages ICMP type 3 (destination injoignable) vers CoreDNS (`10.96.0.10`). Relevé du 31/12 sur `arc-runners-atlas` après l'exclusion : 132 flux DNS autorisés par la politique propre, un seul `DROPPED`, cet ICMP, sans effet sur un job (RUNTIME). Même constat après fusion sur `arc-runners-agent-harness` : 1028 flux DNS autorisés par la règle propre, 7 ICMP type 3 en `DROPPED`, job vert (RUNTIME, 31/12). Ce sont des erreurs liées à une requête DNS déjà close : aucune règle n'est ajoutée. Un `DROPPED` ICMP type 3 vers `10.96.0.10` sur un scale set exclu est donc attendu et ne bloque pas une PR d'exclusion.

## API Talos et SSH Proxmox

Les politiques des scale sets ne déclarent ni l'API Talos (TCP 50000) ni SSH (TCP 22) vers l'hôte Proxmox. Un `plan` de `terraform/proxmox` ne s'en sert pas. Un `apply` Talos depuis la CI est interdit (D-2026-11-24) et `tests/harness/arc-runners-no-talos-egress-test.sh` refuse toute règle vers cette API. Un `apply` Proxmox peut se servir de SSH, par exemple pour créer un disque de VM depuis une image : ajouter d'abord une règle précise au scale set et la déclarer dans le test.
