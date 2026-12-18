# Fleet SAML SSO via Authentik (PLT-316)

Authentik is the SAML identity provider; Fleet is the service provider. Access is limited to the groups `admin` and
`authentik-admins` (policy bindings, `policy_engine_mode: any`).

## Declared in Git

| Item | Value |
|---|---|
| Blueprint | `k8s/infrastructure/auth/authentik/extra/blueprints/apps-fleet.yaml` (listed in `extra/kustomization.yml`) |
| Provider | `k8s.smadja.dev/identity/fleet`, ACS `https://fleet.smadja.dev/api/v1/fleet/sso/callback`, audience `https://fleet.smadja.dev` |
| Schema check | the schema alone is not enough: the Authentik 2026.8.6 serializer (`providers/saml/api/providers.py`) also refuses `signing_kp` without `sign_assertion` or `sign_response`. Fleet signs the assertion; `tests/harness/authentik-retirements-contract-test.sh` enforces the rule |
| Metadata source (Fleet side) | XML of `https://auth.smadja.dev/application/saml/fleet/metadata/`, pasted into `sso_settings.metadata`. Do not set `metadata_url` (see below) |

## Fleet side (not in this repository's manifests)

Fleet stores SSO settings in its database. Apply them with GitOps Fleet (`fleetctl apply` of a `kind: config` document, settings under `spec`) or `PATCH /api/v1/fleet/config`, with an admin API token that never appears in Git or logs:

```yaml
apiVersion: v1
kind: config
spec:
  sso_settings:
    enable_sso: true
    entity_id: https://fleet.smadja.dev
    metadata: "<XML of the Authentik metadata, fetched from the URL above>"
    metadata_url: ""
    idp_name: Authentik
    enable_jit_provisioning: false
```

Without JIT provisioning, a Fleet user with the same e-mail address must already exist before the first SAML login. That user must also have `sso_enabled: true`; a matching e-mail address alone is not sufficient. The e-mail address is the one of the Authentik account (not another address of the person).

### Why `metadata` and not `metadata_url` (proven 18/12/2026, PLT-316)

Fleet fetches `metadata_url` from inside the cluster at login time and refuses private addresses. Inside the cluster `auth.smadja.dev` resolves to the internal Gateway (10.0.20.192), so the login fails with "Authentication failed" and the Fleet log shows `connections to private network addresses are blocked`. Paste the public XML into `sso_settings.metadata` instead and leave `metadata_url` empty. The metadata is then frozen in Fleet: re-apply it when the Authentik signing certificate changes.

### API token for automation

Use an API-only Fleet user with the admin role. A token copied from a logged-in session stops working at logout (observed 18/12/2026).

## Verification levels

- STATIC/CI: signing rule above, `kustomize build` of the auth tree.
- RECONCILED: Argo `infra-auth` Synced/Healthy and the application `fleet` visible in Authentik.
- RUNTIME/USER: SSO login with a member of `admin`, refusal for an account outside the groups. A password login on
  auth.smadja.dev is a human or browser-operator step, not an executor one.

## Rollback

1. In Fleet, set `enable_sso: false` first. The local Fleet admin account is untouched and keeps working at every step.
2. Revert the PR (removes the blueprint and its line in `extra/kustomization.yml`).
3. Removing a file-based blueprint only removes its blueprint instance: Authentik keeps the objects it created. Delete the
   application `fleet` and the provider `k8s.smadja.dev/identity/fleet` in the Authentik admin UI (the policy bindings go
   with the application).
