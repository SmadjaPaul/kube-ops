# Post-merge verification and automatic revert (PLT-390 lot 3)

Decision (Paul, 20/11/2026): after a merge that touches an app, wait for the production to be reconciled at that commit, run `just app-test APP NAMESPACE --phase runtime --cluster homelab`, and, when the deployment itself is broken, open a `git revert` PR, merge it once its checks pass, and notify through ntfy. Rules of revert come from PLT-141.

Cible PLT-394 : une Application par app (`app-<name>`) declaree par `argocd-app.yaml`, voir [argo-app-descriptor.md](argo-app-descriptor.md). La chaine ci-dessous decrit l'etat actuel (une Application par domaine).

## Chain

1. `scripts/post-merge-affected.sh SHA`: files of the commit to apps. `k8s/applications/<domain>/<app>/**` gives app `<app>`, Argo Application `apps-<domain>` (one Application per domain directory), or `app-<app>` when the app folder has an `argocd-app.yaml` descriptor (PLT-394), namespace from the kustomization. Documentation is ignored. A `platform` folder counts only with a descriptor (`platform=yes`): verified, never reverted (NOTIFY, `platform_notify_only_no_revert`). Everything else (domain-level files, `platform` folders without descriptor, infrastructure, optional, policy, scripts, tests, workflows) is OTHER.
2. `scripts/verify-revision.sh ARGO_APP SHA`: `status.sync.revision` contains the commit, `Synced`, `Healthy`, last operation not `Running`/`Failed`/`Error`. Evidence level RECONCILED. Timeout at most 600 s, then FAIL. The orchestrator passes `--allow-unhealthy`: it still waits for `Healthy`, but at the deadline a `Synced` Application whose last operation `Succeeded` at the commit proves the revision (`HEALTH=<status>` printed). Argo health is aggregate over the domain Application, so it does not gate the proof; a broken deploy (CrashLoop, bad image) reaches `app-test` runtime, whose FAIL leads to REVERT. A sync failure or a revision never reached stays NOT_PROVEN, hence NOTIFY.
3. `just app-test` (lot 1): `CHECK ...` lines then `APP_TEST=PASS|FAIL|BLOCKED`. Evidence level RUNTIME. It renders the app; Helm charts come from the GitHub-hosted `charts` job (`scripts/post-merge-charts.sh`, one-day artifact of the same run), because the in-cluster runner has no chart repository in its egress list and must not get one. A NOTIFY leaves the job green but writes a warning and a run summary: green is not a proof. A `verify` that stops without a decision fails its job, so `alert` notifies.
4. `scripts/lib/post-merge-decision.sh`: `NONE`, `NOTIFY`, `REVERT` or `ESCALATE`.
5. `scripts/post-merge-revert.sh`: branch `claude/post-merge-revert-<sha12>`, PR labelled `post-merge-revert`, no auto-merge: the `merge-revert` job squashes it with `sha` = the commit the bot pushed (PLT-694), only while its base is `main`, and fails if the merge commit is not in `main`, trailer `Post-merge-revert-of: <sha>`.
6. `scripts/post-merge-notify.sh`: ntfy; in the runner pod the URL comes from the cluster Secret `monitoring/alertmanager-ntfy-url`, elsewhere from Doppler through `doppler-safe.sh`.

## Decision table

| Situation | Decision |
|---|---|
| the Kubernetes API of the cluster does not answer within 5 min (a `kube-apiserver` restart lasts about 4), app touched or not | NOT_TESTED `cluster_api_unreachable`: the job fails and `alert` notifies, no revert |
| no app touched | NONE, `POST_MERGE=NOT_TESTED` (exit 0): nothing was checked |
| only `platform` apps, one fails | NOTIFY, never REVERT |
| `platform` and ordinary apps in one commit, `DEPLOY_HEALTH=FAIL` | ESCALATE `commit_touches_platform_and_apps_no_revert`, never REVERT (without a broken deploy: the rule of an ordinary app). The commit counts, both clusters included: with `--only-cluster`, a `platform` app of the other cluster still makes the case mixed (PLT-1094) |
| neighbours `DEGRADED` or `NOT_PROVEN`, decision otherwise NONE | NOTIFY, `POST_MERGE=BLOCKED` |
| revision not proven in 10 min (any verdict) | NOTIFY, no revert |
| `APP_TEST=PASS` | NONE |
| the only `BLOCKED` check is `oidc BLOCKED ACCESS`, no `FAIL`, `DEPLOY_HEALTH=PASS`, revision proven | NONE `deployed_access_protected`, no ntfy, `POST_MERGE=DEPLOYED_NOT_PROBED` and a warning in the run summary: deployed, page not probed (several apps: every other one is `PASS`) |
| any other `APP_TEST=BLOCKED` or recipe absent | NOTIFY, no revert |
| `FAIL` but `DEPLOY_HEALTH` is not `FAIL` (golden-path debt: oidc, network, backup, exposure, observability, renovate; or `selfheal` "aucun pod", no workload) | NOTIFY `golden_path_fail_no_revert`, failing check ids in the message, no revert |
| `FAIL` with `DEPLOY_HEALTH=FAIL`, commit touches more than apps | ESCALATE, no revert |
| `DEPLOY_HEALTH=FAIL`, newer commit touches the same app | ESCALATE, no revert |
| `DEPLOY_HEALTH=FAIL`, a revert of this commit already exists | ESCALATE (one revert, then escalation) |
| `FAIL` on a commit that is itself a revert | ESCALATE (never a revert of a revert) |
| `DEPLOY_HEALTH=FAIL`, an affected app has a PVC or a CNPG Cluster | ESCALATE `stateful_app_no_auto_revert` (`verify-migration`): the revert does not undo a migration, Paul decides (PLT-398) |
| `DEPLOY_HEALTH=FAIL`, otherwise | REVERT |

`DEPLOY_HEALTH=PASS|FAIL|UNKNOWN` is printed by `app-test` (runtime) from the `selfheal` check: `FAIL` only for pods not Ready or recent restarts (pods `Failed`/Evicted and pods being deleted are ignored) (after exceptions and ratchet); `UNKNOWN` for no pod, scale to zero, BLOCKED. The runtime ratchet freezes only static debt, so the other checks cannot gate a revert. With several apps, one `FAIL` is enough.

The revert restores manifests only. It does not restore data or undo a migration: the PR body and the ntfy message say so.

## Neighbours and reads

- When a homelab app is touched, one Prometheus query (the existing `services/proxy` right) lists the other apps newly `Degraded` since the commit and the CNPG instances newly down since the commit. `NEIGHBOURS=NOT_PROVEN` when Prometheus does not answer or the metrics are absent. It never reverts.
- `verify-revision.sh` tries a read that times out three times at most.
- A `302` to the Cloudflare Access login page of the team (host read from `apps-cloudflare.yaml`) gives `oidc BLOCKED ACCESS`: protected, app not probed, not a PASS. Any other `302` outside Authentik stays `FAIL`.

## Reliability rules (PLT-398)

- `verify-revision.sh` runs `git fetch origin` when the Application revision or the commit is missing from the clone (main moves on during the wait). All waits share one global deadline (`--timeout`, passed as `--deadline`); one wait per Argo Application, shared by the apps of a domain.
- The loop guards read through a read-only `GITHUB_TOKEN` (`pull-requests: read`). A failing `gh` is `GUARD_UNKNOWN` and fails safe (treated as already reverted / a revert: ESCALATE). The revert commit itself carries the trailer `Post-merge-revert-of: <sha>`.
- Files of every commit of the push (`github.event.before..sha`) count, not only the tip (`post-merge-affected.sh SHA BASE`).
- Job `alert`: ntfy `urgent` when `verify`, `revert` or `announce` failed or was cancelled.
- `post-merge-notify.sh` retries the read of the ntfy URL for about 4 min. `alert` runs on homelab: if the homelab API stays down longer, the ntfy alert can be missing. The red job on the run page is then the only signal.
- The API probe needs a cluster: each workflow job passes `--only-cluster`. A local run without `--only-cluster` on a commit that touches no app does not probe the API (`NONE`, `no_app_touched`, `NOT_TESTED`).

## Identities and RBAC

No Doppler token and no kubeconfig in GitHub or in the workflow. The `verify` and `announce` jobs run on an ARC runner inside the cluster (scale set `kube-ops-ci-arc`, `k8s/optional/github-actions-arc-kube-ops`) with the pod's own ServiceAccount `arc-runners-kube-ops/kube-ops-post-merge`. `scripts/kubectl-ro.sh` runs in in-cluster mode there (`KUBECTL_RO_IN_CLUSTER=1`): no preflight, no Doppler, and the effective identity must be exactly that ServiceAccount. All read filters of the wrapper stay.

Rights (`rbac.yaml`, get/list only; no watch, create, update, patch, delete, exec, logs):

| Scope | Resource | Verbs | Used by |
|---|---|---|---|
| cluster | `namespaces` | get | app-test |
| cluster | `pods`, `services`, `persistentvolumeclaims` | get, list | app-test |
| cluster | `httproutes.gateway.networking.k8s.io` | get, list | app-test |
| cluster | `clusters.postgresql.cnpg.io`, `backups.postgresql.cnpg.io` | get, list | app-test |
| cluster | `scaledobjects.keda.sh` | get, list | app-test |
| `argocd` | `applications.argoproj.io` | get | verify-revision |
| `velero` | `backups.velero.io` | get, list | app-test |
| `monitoring` | `services/proxy` named `kube-prometheus-stack-prometheus:9090` | get | app-test, neighbours |
| `monitoring` | `secrets` named `alertmanager-ntfy-url` | get | ntfy |

The only Secret is the ntfy publish URL. ntfy.sh topics have no authentication: the topic in the URL is the secret, so it stays a cluster Secret (External Secrets from Doppler, `alertmanager-secrets.yaml`) readable under one `resourceName`, never a GitHub variable or secret. The runner registers with GitHub through the existing ARC GitHub App (`arc-github-app`, copied by External Secrets from Doppler like the other scale sets); no new registration secret. Tools missing from the stock runner image (kubectl, jq, yq, just) are installed by `scripts/ci-install-tools.sh` with pinned versions and sha256.

Egress (CiliumNetworkPolicy, default deny): DNS, GitHub, Kubernetes API, `dl.k8s.io`, `ntfy.sh`, `cloudflare-dns.com`, and the Cloudflare edge ranges on 443 (the public probe of app-test pins the address with `curl --resolve`).

## Gestures of Paul (all that remains)

1. ARC GitHub App installation: add `SmadjaPaul/kube-ops` to the installation of the existing ARC App (GitHub, Settings, Applications), as for `website`. Without it the scale set cannot register.
2. Revert bot, one-time: create the GitHub App `kube-ops-revert-bot`, installed on `kube-ops` only, permissions Contents read/write, Pull requests read/write, Metadata read. Then set the repository variable `REVERT_BOT_APP_ID`, and the secret `REVERT_BOT_PRIVATE_KEY` in the environment `post-merge-revert` (deployment branches: `main` only; no required reviewer, the revert is automatic), never as a repository secret (PLT-694) (the one external identity: only a GitHub App can write to `main` and start the required checks; `GITHUB_TOKEN` cannot, and `AGENT_GITHUB_TOKEN` is a personal admin token).
3. Switch: set `vars.POST_MERGE_VERIFY_ENABLED=true` once the scale set is Healthy and the App exists.

Nothing else: no Doppler token, no kubeconfig, no ntfy URL in GitHub. The repository already allows squash; the required checks stay in force on the revert PR. The workflow runs on `push` to `main` only, never on PR code (the repository is public).

## Evidence

Contract tests: `tests/harness/verify-revision-test.sh`, `post-merge-decision-test.sh`, `post-merge-verify-test.sh` and `post-merge-revert-test.sh` are played by the local gate (`mise run check`) and, since PLT-631, by the pull-request CI (check `v1-contract` → `npm run check` → `scripts/check-bash-tests-ci.list`): a green CI proves them. `tests/agent-guard/kubectl-ro-in-cluster-test.sh` is played by the local gate and, since PLT-633, by the pull-request CI as well: a green CI proves it. `just post-merge-verify --dry-run SHA` shows the decision and the revert plan without creating a PR or sending ntfy.

## OKE (PLT-407)

Apps with an `argocd-app.oracle-a1.yaml` are verified by the job `verify-oke`, on the ARC scale set `kube-ops-oke-arc` that runs inside oracle-a1 (`k8s/clusters/oracle-a1/arc-runner`), not by the homelab runner: `post-merge-verify.sh --only-cluster oracle-a1` there, `--only-cluster homelab` on the homelab runner. The OKE runner reads the cluster with its own read-only ServiceAccount (`KUBECTL_RO_IN_CLUSTER_CLUSTER=oracle-a1`), so the homelab holds no access to OKE and OKE none to the homelab. The decision on OKE is NOTIFY at most (ntfy from the Secret `arc-runners-oke/ntfy-publish-url`), never a revert. `app-test` skips the local-Prometheus check on oracle-a1 (Grafana Cloud export, `scripts/verify-delivery.sh`).
