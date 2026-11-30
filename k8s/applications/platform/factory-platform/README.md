# Factory Platform (retiree)

Retrait definitif (PLT-478, MANDAT 39 D-2026-11-29-06, MANDAT 40 D-2026-11-30-02 et MANDAT 41
D-2026-11-30-04, journal homelab-infra). Les workloads, routes, bases et secrets de cette application ne sont plus rendus.
Optio la remplace.

Restent rendus, avec leur protection `Prune=false` :
- le namespace `factory-platform` ;
- le PVC `factory-cubestore-data` (a supprimer avec le namespace, MANDAT 41) ;
- l'enregistrement `Backup` `factory-platform-pg2-initial-20261111`.

Ne rien ajouter ici. Les sauvegardes hors du cluster ne sont pas supprimees.
