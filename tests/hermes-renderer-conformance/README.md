# Hermes renderer conformance test

This test exercises the real renderer code used by the deployed stack, with
synthetic values only and no cluster or credentials:

- Argo CD ApplicationSet `RenderTemplateParams` from `github.com/argoproj/argo-cd/v3`
  `v3.6.3`;
- Helm `v4.3.2` with `hermes-agent` chart `1.31.0` (archive SHA-256 pinned by
  `run.sh`);
- External Secrets Operator EngineV2 from
  `github.com/external-secrets/external-secrets` `v0.14.0`.

Run from any directory with `bash tests/hermes-renderer-conformance/run.sh`.
The script downloads the public chart to a temporary directory, verifies its
checksum, and uses `mise x` to install Go `1.27.5` and Helm `4.3.2` without
changing the repository's toolchain declaration.

The test renders the checked-in generated ApplicationSet with a synthetic
tenant parameter map, asserts that the ESO placeholder survives exactly, and
proves that the former unescaped expression fails with Argo's
`missingkey=error`. It then renders the chart, checks Kubernetes object and
ExternalSecret target uniqueness (including `hermes-data`), and asks the real
ESO EngineV2 to substitute a fake publisher password.

This is a renderer regression test, not proof of live Argo reconciliation or
runtime Secret ownership. The normal runtime delivery checks remain separate.
