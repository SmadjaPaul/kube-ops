# Réseau des runners CI

Les politiques d'un scale set (`k8s/optional/github-actions-arc*/`) décrivent sa sortie réseau, DNS compris. Le test `tests/harness/arc-runners-network-contract-test.sh` liste les accès privés admis, avec leur port, et exige leur présence ; un nouvel accès s'ajoute dans la politique du scale set et dans ce test.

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

Avant de fusionner un retrait d'accès :

- chaque tranche du relevé finit par `FLOW_SURVEY=COMPLETE` ;
- aucune ligne n'a `clusterwide-dns-kubeapi` seule dans `allowed_by`. Une telle ligne bloque la fusion : ajouter d'abord la règle précise, puis refaire le relevé.

## Accès fermés : API Talos et SSH Proxmox

Aucune règle n'ouvre l'API Talos (TCP 50000) aux runners. Un `plan` de `terraform/proxmox` ne la contacte pas ; un `apply` qui change la configuration des nœuds ou renouvelle le kubeconfig la contacte. Aucune règle n'ouvre non plus SSH (TCP 22) vers l'hôte Proxmox : le provider peut s'en servir pendant un `apply`, par exemple pour créer un disque de VM depuis une image. Avant un tel `apply` par la CI, ajouter une règle précise au scale set et la déclarer dans le test.

## Retour arrière sans runner

Les politiques Cilium s'additionnent. Un manifeste séparé rend l'ancien accès sans modifier l'objet géré par Argo CD, que `selfHeal` rétablirait. Geste réservé à Paul ou à un agent Mac mandaté :

```bash
git fetch origin main   # si GitHub ne répond pas, continuer avec la dernière copie locale
f=$(mktemp)
git show origin/main:docs/runbooks/arc-runners-network-rollback.yaml > "$f"
cd ../homelab-infra
just kubectl apply --dry-run=server -f "$f"   # doit réussir avant la suite
just kubectl apply -f "$f"
```

L'essai `--dry-run=server` se fait aussi une fois avant la fusion, depuis la branche : il prouve que l'API accepte le manifeste.

Ensuite, revert de la PR dans GitHub. Argo CD lit Git directement, sans runner. Quand le revert est synchronisé, supprimer le manifeste temporaire :

```bash
just kubectl delete ciliumclusterwidenetworkpolicy arc-runners-network-rollback
```
