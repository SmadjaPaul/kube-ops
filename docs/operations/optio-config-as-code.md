# Optio : config as code, objets Repo (PLT-963)

## Conclusion

Les réglages des 8 `Repo` d'Optio vivent dans Git : `k8s/applications/platform/optio/config/repo-*.yaml`,
servis par la ConfigMap `optio-manifests` et lus chaque minute par l'API (`configAsCode`, Optio 0.26.12).
Les manifestes reprennent l'état lu le 20/12/2026, plus `maxConcurrentTasks: 1` (décision du 22/12/2026). Niveau : STATIC.
RUNTIME : NOT_TESTED (aucun diff contre l'instance avant le merge, voir « Preuve »).

## Où sont les réglages

| Quoi | Où |
|---|---|
| Activation | `values.yaml`, clé `configAsCode` : `enabled`, `configMap: optio-manifests`, `prune: false`, `workspace` |
| ConfigMap | `kustomization.yaml`, `configMapGenerator` (`disableNameSuffixHash: true`) à partir de `config/*.yaml` |
| Un dépôt | `config/repo-<nom>.yaml`, `kind: Repo`, identité = `spec.url` |
| Connexion MCP de lecture | `config/connection-passerelle-lecture.yaml`, `kind: Connection` (`custom-mcp`), tous dépôts, secret `OPTIO_MCP_KEY` (voir [optio-mcp-lecture.md](optio-mcp-lecture.md)) |
| Connexion `GitHub` désactivée | `config/connection-github.yaml`, `kind: Connection` (`github-enhanced`), `enabled: false`, sans `config` (PLT-1066) |

Réglages déclarés (seuls ceux-là sont gérés, les autres gardent leur valeur dans l'UI) :
`reviewEnabled: false`, `reviewTrigger: on_ci_pass`, `cautiousMode: false`, `maxAutoResumes`
(3 pour kube-ops, `null` pour les sept autres, donc le plafond global `OPTIO_MAX_AUTO_RESUMES=3`) et
`maxConcurrentTasks: 1` (un agent par dépôt, [optio-capacite.md](optio-capacite.md)).
Valeurs lues par `optio_get_environment` ; `maxTurnsCoding`, `autoResume`, `autoMerge`, le runtime par
défaut et les autres champs ne sont pas lisibles par cet outil : ils ne sont pas déclarés.

## Comment changer un réglage

1. Ajouter le champ au manifeste du dépôt (schéma : `RepoSettingsSchema` d'Optio, noms identiques à
   `PATCH /api/repos/:id`).
2. PR, merge, Argo met la ConfigMap à jour ; l'API relit le dossier à la minute suivante, sans redémarrage.
3. Ne plus modifier un objet géré dans l'UI : la modification est remise en état à la synchronisation
   suivante (dérive signalée).

## Garde-fous

- `prune: false` (le défaut du chart est `true`) : un manifeste retiré ne supprime rien, l'orphelin est signalé.
- Un manifeste adopte l'objet existant de même identité ; il n'en crée pas de doublon.
- `workspace: ws-12b02c53` (slug de `c96f5285-7175-4f7b-87c5-18a9ddbce898`, lu dans la table
  `workspaces` le 20/12). Ne jamais le laisser vide : l'API prendrait le plus ancien espace,
  `default`, et y créerait neuf Repo en double, sans toucher les vrais.
- Valeurs relevées le 20/12 dans l'espace `ws-12b02c53` : identiques aux neuf manifestes
  (`reviewEnabled: false`, `reviewTrigger: on_ci_pass`, `cautiousMode: false`, `maxAutoResumes` 3 pour
  kube-ops, `null` ailleurs). Seul `maxConcurrentTasks` change une valeur.

## Preuve avant le merge

Dry-run : `POST /api/config/source/sync?dryRun=true` (ou « Preview » dans Optio, Paramètres, Config as
code). Attendu avec les plafonds : neuf `update` (ou `adopt`) limités à `maxConcurrentTasks`, aucun `replace`
ni `delete`. Premier passage
réel : relire le compte rendu de la synchronisation, puis la valeur des réglages non déclarés (inchangés).

## Retour arrière

`configAsCode.enabled: false` dans `values.yaml`, PR, merge : l'API ne lit plus le dossier. Les objets
déjà adoptés restent tels quels dans Optio (ils ne sont pas supprimés) ; Paramètres, Config as code
permet de les détacher (`objects/:id/detach`).
