# Réseau des runners CI

Les politiques d'un scale set (`k8s/optional/github-actions-arc*/`) sont toute sa sortie réseau, DNS compris. Le test `tests/harness/arc-runners-network-contract-test.sh` liste les accès privés admis ; un nouvel accès s'ajoute dans la politique du scale set et dans ce test.

## Relevé des flux (lecture seule)

```bash
bash scripts/arc-runner-flows.sh 60 10 | tee /tmp/arc-flows.tsv   # 60 minutes, une lecture toutes les 10 s
```

Hubble garde ses événements en mémoire, dans un tampon commun à tout le nœud. Sa durée dépend du débit : le script l'affiche à chaque lecture (`COVERAGE buffer_seconds`). `FLOW_SURVEY=PARTIAL` : un flux absent du tableau n'est pas la preuve qu'il n'existe pas.

Un relevé ne voit que les jobs qui tournent. Il doit couvrir un plan de chaque racine locale : Proxmox, UniFi, Home Assistant, Polyfin et AIOStreams, puis l'export nocturne de Home Assistant.

## Retour arrière sans runner ni GitHub

Les politiques Cilium s'additionnent. Un manifeste séparé rend l'ancien accès sans modifier l'objet géré par Argo CD, que `selfHeal` rétablirait. Geste réservé à Paul ou à un agent Mac mandaté :

```bash
cd ../homelab-infra
just kubectl apply -f ../kube-ops/docs/runbooks/arc-runners-network-rollback.yaml
```

Ensuite, revert de la PR dans GitHub. Argo CD lit Git directement, sans runner. Quand le revert est synchronisé, supprimer le manifeste temporaire :

```bash
just kubectl delete ciliumclusterwidenetworkpolicy arc-runners-network-rollback
```
