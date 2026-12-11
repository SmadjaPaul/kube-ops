# OKE homelab-isolation rehearsal (PLT-762)

Status: preparation only. This document does not authorize or perform an outage, workflow dispatch, credential access, or cluster mutation. The runtime window remains with Paul through PLT-362 and follows PLT-761.

## Purpose and evidence levels

During a bounded, reversible isolation of the homelab network, record whether OKE continues to reconcile and serve independently. `STATIC` describes repository intent; `RUNTIME` describes observed behavior during the window; `USER` requires Paul to confirm receipt of the notification. A healthy pod alone is not proof of public reachability or successful reconciliation.

Record the UTC start/end, isolation method, operator, the exact `origin/main` SHA at start, the OKE cluster and the observation time for each row. Use the existing read-only OKE wrapper (`scripts/kubectl-ro.sh --cluster oracle-a1`) for cluster reads. Never print Secret data or use an ambient kubeconfig. Do not trigger a workflow to manufacture evidence.

## Rehearsal checklist

| Capability | Before isolation | During isolation: evidence and PASS condition | Restore / follow-up |
| --- | --- | --- | --- |
| Argo CD pull/reconcile | Record the main SHA and Argo Application revision/status using `bash scripts/verify-revision.sh <ARGO_APP> <START_SHA> --cluster oracle-a1 --timeout 600`. | Wait for an ordinary change to merge naturally to main during the isolation window. Record that new merge SHA and run `bash scripts/verify-revision.sh <ARGO_APP> <CHANGE_SHA> --cluster oracle-a1 --timeout 600` while isolation is still active. PASS only when Argo reports `Synced` at a revision containing that change SHA, with no manual sync. If no natural change arrives or Argo observes it only after recovery, report `NOT_TESTED`, not PASS. | Confirm Argo resumes normal polling and records the latest main revision. |
| ESO / Doppler | Read `ClusterSecretStore/doppler-cluster` and ExternalSecret conditions without reading Secret values. | PASS only if the existing ESO reconciliation remains healthy and a naturally due refresh succeeds. Do not rotate or edit a token to provoke a refresh. | Recheck Ready/conditions after connectivity is restored; record only condition/status and age. |
| Public application routes | Select OKE hostnames already declared by the existing application descriptors and record baseline results. | Run the existing `scripts/app-test.sh <APP> <NAMESPACE> --phase runtime --cluster oracle-a1` for the selected apps. PASS per route requires the public probe to succeed; pod readiness or tunnel health alone does not count. | Repeat the same probes and compare results. Open a follow-up ticket for each reproducible FAIL. |
| Cloudflare tunnel | Record the current `cloudflared` workload state and a public route baseline. | Record workload readiness and repeat the same public route probe. PASS requires both the tunnel workload and at least one declared route to respond. `cloudflared` readiness alone is partial evidence. | Confirm route response after restore and preserve the time window/result only. |
| Notification reaches Paul | Record the configured notification path and its existing alert/check evidence; do not reveal its URL or token. | Observe only a notification emitted by a natural event. PASS requires Paul to confirm receipt and time. A successful send/job status is not USER evidence. Do not send a synthetic alert. | If none occurs during the window, mark `USER: NOT_TESTED` and agree a separate authorized test in PLT-362. |
| OKE ARC arm64 runner | Record the current scale-set and the latest ordinary `verify-oke` workflow/job evidence. | Observe the next naturally scheduled/triggered post-merge job. PASS requires the OKE runner to start and complete its existing verification job while the homelab is isolated. Do not dispatch a new run for this rehearsal. | Confirm the job completes after restore; record runner architecture, workflow run URL and SHA. |

## Hidden dependencies to report

| Dependency | Existing evidence/source | Effect if it depends on the homelab |
| --- | --- | --- |
| CI runners | `.github/workflows/` and PLT-442/PLT-766 | PR validation or OpenTofu work may stop even while OKE workloads continue. |
| Authentik / OIDC | PLT-762 acceptance criteria and application descriptors | Human login may fail; distinguish this from public route availability. |
| DNS / Cloudflare | OKE `cloudflared` overlay and declared hostnames | A healthy tunnel does not prove DNS or ingress works. |
| Image registry | Existing workload image references and pull events | New pods may fail to start while existing pods continue. Do not force a restart. |
| NetBird | `k8s/clusters/oracle-a1/README.md` and router overlay | Administrative access may be unavailable; this is separate from OKE's outbound service. |

Only mark a dependency `RUNTIME: FAIL` when the outage window supplies direct evidence. Otherwise retain `STATIC` or `NOT_TESTED`.

## Reserved controls and report

The network isolation, duration, recovery step, and any manual workflow decision remain reserved for Paul in PLT-362. Do not stop Proxmox, change routing/firewall policy, restart workloads, alter DNS, or write to the cluster as part of this preparation.

The eventual report should have one row per capability with `PASS / FAIL / BLOCKED / NOT_TESTED`, timestamp, exact evidence link, dependency and follow-up issue. A failed check becomes a separate ticket only after the owner confirms it is not already tracked. Until a dated runtime run and Paul’s receipt are recorded, PLT-762 remains open and OKE independence is not established.
