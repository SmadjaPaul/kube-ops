# Optio : index des guides d'exploitation (PLT-520)

Guides d'exploitation d'Optio dans `docs/operations/`, un par sujet :

- [optio.md](optio.md) — composants, accès, routage HTTP, isolation réseau, secrets et sauvegarde.
- [optio-alerts.md](optio-alerts.md) — les trois alertes de capacité du namespace `optio` et leur première vérification.
- [optio-capacite.md](optio-capacite.md) — plafonds d'agents simultanés, quotas du namespace, ordre pour lever une limite.
- [optio-dispatch.md](optio-dispatch.md) — l'orchestrateur sans LLM : `scripts/optio/dispatch.sh`, mode essai par défaut, règles de création.
- [optio-entretien.md](optio-entretien.md) — le CronJob `optio-secret-sync` : secrets privés et nettoyage des pods inactifs.
- [optio-factory-report.md](optio-factory-report.md) — le rapport Markdown sans modèle de ce que chaque tâche a fait, de ce qu'elle demande, du coût par ticket et du bilan hebdomadaire des blocages.
- [optio-pi-run-records.md](optio-pi-run-records.md) — collecte d'un enregistrement court par run Pi (PLT-980) : usage, contrôles, limites.
- [optio-gateway.md](optio-gateway.md) — travail privé par Agentgateway, vérification des journaux, retour arrière.
- [optio-mcp-lecture.md](optio-mcp-lecture.md) — lecture GitHub et Linear par la route MCP `optio` (PLT-961), clé, gestes de Paul.
- [optio-pi-breaker.md](optio-pi-breaker.md) — coupe-circuit de l'admission Pi : règles, levée par Paul seul, échec fermé.
- [optio-review-job.md](optio-review-job.md) — Job Kubernetes de revue Pi hors d'Optio : état réel (aucun lanceur), rendu et admission du Job, reste du retrait.
- [optio-intake.md](optio-intake.md) — prise des tickets Linear par l'orchestrateur, configuration et limites.
- [optio-triage.md](optio-triage.md) — le triage planifié : tickets rendus prenables, découpés, bloqués, soldés.
- [optio-harness-triage.md](optio-harness-triage.md) — le triage hebdomadaire des frictions du harnais (`/harness-triage`), sa garde de sortie bornée (PLT-979).
- [optio-review.md](optio-review.md) — revue et merge automatiques, ce qui bloque un merge, retour arrière.
- [optio-pi-merge.md](optio-pi-merge.md) — merge sans modèle d'une PR de la factory : conditions, format du verdict, indépendance du relecteur.
- [optio-pi-isolation.md](optio-pi-isolation.md) — isolation des revues Pi : constats Optio 0.26.4, options, preuve RUNTIME.
- [optio-config-as-code.md](optio-config-as-code.md) — réglages des Repo Optio en Git (`configAsCode`), où changer, retour arrière (PLT-963).
- [optio-credential-secret.md](optio-credential-secret.md) — la clé `OPTIO_CREDENTIAL_SECRET` lisible dans la spécification des pods : qui lit, ce que kube-ops ferme, rotation.
