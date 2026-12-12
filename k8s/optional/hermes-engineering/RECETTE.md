# Recette Hermes Engineering — première lecture Linear (PLT-746)

Aucune étape ne s'exécute avant que tous les prérequis soient prouvés. Synchro manuelle uniquement.

## Prérequis (état au 12/12)

1. #2626 mergée (clé et alias d'inférence) : Secret `llm-hermes-engineering` présent, `k8s-agentgateway` Ready.
2. #2627 mergée (projet Argo, client OIDC, groupe `hermes-engineering-owner`, politique réseau) : AppProject présent.
3. Route MCP Linear (#2632) mergée ; secret `mcp-gateway-engineering-linear` synchronisé depuis Doppler `cluster/prd` ; pod passerelle Ready.
4. Groupe Authentik `hermes-engineering-owner` : Paul seul (état d'exécution, pas Git).
5. Route privée de l'interface : pas encore dans le dépôt. Aucune route publique ni tunnel.

## Ordre

1. Merger l'admission (cette PR) : l'Application apparaît `OutOfSync`, sans ressource.
2. Synchroniser à la main `hermes-engineering` ; attendre le Deployment Ready (PVC, ExternalSecret `hermes-engineering-runtime`).
3. Depuis le pod : `tools/list` sur `https://mcp.smadja.dev/engineering/mcp` avec le jeton Authentik de Paul (consentement de Paul, pas de MFA simulé).
4. Appel autorisé : `list_issues` (lecture). Appel hors périmètre attendu refusé : outil d'écriture (`save_issue`) ou autre audience.
5. Consigner dans PLT-746 : SHA, horodatage, sorties sans secret.

## Retour arrière

Désactiver la synchro, supprimer l'Application (le PVC est conservé), révoquer seulement la clé Linear `hermes-engineering-linear-read` et la clé d'inférence Engineering. Hermes Personal n'est pas touché.
