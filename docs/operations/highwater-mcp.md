# MCP de Highwater (suivi des coûts) sur la passerelle plateforme

Décision de po, 31/12/2026 : le MCP de Highwater est une capacité de la passerelle `plateforme`, pas une connexion directe.

## Chemin
- Agents : routes `/plateforme/rakazo/mcp` et `/plateforme/admin-ia/mcp`, cible `highwater`, sept outils en lecture (`spend_summary`, `forecast`, `budget_status`, `service_spend`, `subscription_spend`, `list_alerts`, `data_freshness`). Aucun outil `operate` ni admin, et pas `card_transactions` (transactions de cartes : finances, réservé par D-2026-12-22-10 ; à rouvrir seulement avec l'accord de po).
- Identité et droits : Authentik fixe le propriétaire de la route (Paul) ; Highwater vérifie le grant `highwater:read` de cette personne à chaque appel et écrit chaque appel dans `mcp_audit`.
- Jeton : `hwat_` + sha256 hexadécimal de `graine:highwater:plateforme`. La graine est `APP_HIGHWATER_MCP_SEED` (Doppler `cluster/prd`, créée par homelab-infra). La passerelle calcule le jeton ; la tâche `highwater-mcp-enrol` (namespace `highwater`, toutes les 6 h) écrit son seul sha256 dans `mcp_token`, avec un grant de 8 jours. Les jetons d'une ancienne graine sont fermés.
- Base : rôle `highwater_mcp` (tables `mcp_*` seulement, `mcp_audit` en insertion seule), droits posés par l'initContainer de la tâche, sous le propriétaire de la base.
- Réseau : la passerelle atteint le pod web de Highwater sur 8080, et rien d'autre dans ce namespace.

## Limites
- Un seul jeton pour les agents de la plateforme (le propriétaire de ces routes est unique). Une route par personne demanderait un grant par personne, calculé du sujet Authentik comme pour Sure.
- `web.mcp.enabled` ouvre aussi le serveur OAuth propre de Highwater (`/oauth/*`) sur `highwater.smadja.dev` (LAN et NetBird, connexion Authentik requise pour le consentement). Il n'est pas utilisé par la passerelle.
- Évidence : STATIC (test de contrat de la passerelle). Le chemin réel est NOT_TESTED jusqu'à la fusion.
