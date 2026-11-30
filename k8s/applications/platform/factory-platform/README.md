# Factory Platform (retiree)

Retrait definitif (PLT-478, MANDAT 39 D-2026-11-29-06 et MANDAT 40 D-2026-11-30-02, journal
homelab-infra). Les workloads, routes, bases et secrets de cette application ne sont plus rendus.
Optio la remplace.

Restent rendus, avec leur protection `Prune=false` :
- le namespace `factory-platform` ;
- le PVC `factory-cubestore-data` (hors liste des mandats) ;
- l'enregistrement `Backup` `factory-platform-pg2-initial-20261111`.

Ne rien ajouter ici. Les sauvegardes existantes ne sont pas supprimees.
