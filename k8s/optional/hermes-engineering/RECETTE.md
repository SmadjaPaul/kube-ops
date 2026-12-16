# Recette Hermes Engineering — première lecture Linear (PLT-746)

Aucune étape ne s'exécute avant que tous les prérequis soient prouvés. Synchro manuelle uniquement.

## Prérequis (état au 12/12)

1. #2626 mergée (clé et alias d'inférence) : Secret `llm-hermes-engineering` présent, `k8s-agentgateway` Ready.
2. #2627 mergée (projet Argo, client OIDC, groupe `hermes-engineering-owner`, politique réseau) : AppProject présent.
3. Route MCP Linear (#2632) mergée ; secret `mcp-gateway-engineering-linear` synchronisé depuis Doppler `cluster/prd` ; pod passerelle Ready.
4. Groupe Authentik `hermes-engineering-owner` : Paul seul (état d'exécution, pas Git).
5. Route privée de l'interface : préparer le manifeste et vérifier son seul parent interne, le callback strict et le refus hors groupe avant exposition. Aucune route publique ni tunnel.

## Ordre

1. Merger l'admission (cette PR) : l'Application apparaît `OutOfSync`, sans ressource.
2. Après preuve des prérequis, synchroniser manuellement sans prune ; attendre le Deployment Ready (PVC, ExternalSecret `hermes-engineering-runtime`). Qualifier les probes et l'accès via la seule gateway interne ; ne pas élargir aux nœuds.
3. Après admission de la route privée et connexion OAuth, depuis le pod : `tools/list` sur `https://mcp.smadja.dev/engineering/mcp` avec le jeton Authentik de Paul (consentement de Paul, pas de MFA simulé).
4. Appel autorisé : `list_issues` (lecture). Appel hors périmètre attendu refusé : outil d'écriture (`save_issue`) ou autre audience.
5. Consigner dans PLT-746 : SHA, horodatage, sorties sans secret.

## Retour arrière

Suspendre les réveils, retirer la route et arrêter le Deployment Engineering par changement GitOps approuvé. Ne pas supprimer l'Application ou le PVC ; conserver la mémoire. Révoquer seulement les credentials Engineering si nécessaire. Hermes Personal n'est pas touché.

## Reprise après recréation du PVC (PLT-746)

Les fichiers du job `factory-suivi` viennent du ConfigMap `hermes-factory-suivi` (source Git) : après sync, vérifier leur présence et leur empreinte. Restent à Paul : `hermes mcp login engineering`, puis recréation du job `factory-suivi`. Procédure et test de survie : README, section « Persistance du job `factory-suivi` ».
