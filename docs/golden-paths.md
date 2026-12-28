# Golden paths — page d'entrée

Une ligne par besoin : lire la notice, copier l'exemple, tester, puis prouver. Règles du dépôt : [AGENTS.md](../AGENTS.md) et `k8s/CLAUDE.md`. Les décisions priment sur cette page : [homelab-infra docs/decisions.md](https://github.com/SmadjaPaul/homelab-infra/blob/main/docs/decisions.md).

Avant toute PR : `kustomize build --enable-helm <dossier changé>` puis `mise run check`. Après fusion d'une app : workflow [Post-merge verify](operations/post-merge-verify.md), puis `mise run status-app <app>`. Livraison (worktree, fusion, retour arrière) : skill `gitops-deploy` du plugin `homelab-ops` (dépôt agent-harness).

| Je veux… | Notice | Exemple réel | Test local | Preuve après fusion |
|---|---|---|---|---|
| ajouter une application | [deploy-a-service](../.agents/skills/deploy-a-service/SKILL.md) ; retrait : [service-onboarding](operations/service-onboarding.md) | `k8s/applications/catalog/mealie` (lire ses écarts connus dans la notice) | `just app-test <app> <ns> --phase static` | `just app-test <app> <ns> --phase runtime` |
| publier, renommer ou retirer une adresse ; accès réseau (NetBird, famille, public, Cilium) | [accès réseau](golden-paths/acces-reseau.md) | `k8s/applications/catalog/postmill` (PR #2993) | `just app-test` (checks `exposure`, `network`) | un essai autorisé et un essai refusé |
| brancher le SSO Authentik (application, groupe, blueprint) | [oidc-integration](../.agents/skills/oidc-integration/SKILL.md), [modèle d'accès](operations/authentik-access-model.md) | `k8s/infrastructure/auth/authentik/extra/blueprints/apps-postmill.yaml` ; sans OIDC : `apps-hubble.yaml` au même endroit | `mise run check` | blueprint appliqué (lire le modèle d'accès), puis connexion réelle |
| sauvegarder une donnée | [sauvegarde](golden-paths/sauvegarde.md) | `k8s/infrastructure/controllers/velero/schedules/daily-vikunja.yaml` | `mise run check` | sauvegarde `Completed`, puis restauration isolée |
| créer un secret (interne ou Doppler) | [secret d'application](golden-paths/identifiants-application.md) ; détail : [secrets générés](operations/secrets-generated-runbook.md) ; classes : [spec, section 4.1](architecture/secrets-migration-spec.md) | `k8s/applications/catalog/postmill` | `bash scripts/scaffold-app-secrets.sh APP --namespace NS` + options (sans `--write` : aperçu) | `ExternalSecret` prêt, sans lire de valeur |
| créer une base PostgreSQL | gabarit `k8s/infrastructure/database/pg-shared-homelab/app-database.example.tmpl`, [inventaire CNPG](operations/cnpg-cluster-inventory.md) | `k8s/infrastructure/database/pg-shared-homelab/postmill-database.yaml` | `mise run check` (refuse un `Cluster` non listé) | `Database` appliquée, puis présente dans le dump suivant |
| superviser et alerter | [supervision et alerte](golden-paths/supervision-alerte.md) | `k8s/applications/platform/orilue/alerts.yaml` | `bash tests/harness/prometheus-rule-contract-test.sh` | cible `up`, règle chargée |
| monter une version | Renovate (`renovate.json`) ; fusion : [fusionner une PR](golden-paths/fusionner-une-pr.md) ; avec données : sauvegarde d'abord | app avec migrations : [Postmill](runbooks/postmill-upgrade.md) | `mise run check` | Post-merge verify ; un revert ne défait pas une migration |
| ajouter un serveur MCP | [mcp-ajouter](operations/mcp-ajouter.md) | voir la notice | voir la notice | voir la notice |
| savoir ce qu'un assistant peut lire, couper un accès | [assistants-acces](operations/assistants-acces.md) | voir la notice | voir la notice | voir la notice |
| diagnostiquer le cluster | [cluster-investigation](../.agents/skills/cluster-investigation/SKILL.md), [cilium-hubble](../.agents/skills/cilium-hubble/SKILL.md) | — | lecture seule | — |

## Autres dépôts

- Réseau de bout en bout (cible du 12/12, pas une preuve) : [Atlas, golden paths réseau](https://github.com/SmadjaPaul/Atlas/blob/main/docs/network-golden-paths.md).
- Cloudflare, NetBird (compte), DNS LAN, Doppler racine et tout OpenTofu : [homelab-infra](https://github.com/SmadjaPaul/homelab-infra). Ce dépôt n'en contient pas.
