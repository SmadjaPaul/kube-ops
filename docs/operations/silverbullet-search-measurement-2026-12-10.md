# Mesure de la recherche native SilverBullet — 10/12/2026

## Résultat

La recherche native de SilverBullet 3.0.1 retrouve les résultats synthétiques prévus dans les deux tailles testées. Dans les mesures ci-dessous, les p50 vont de 153 à 155 ms et le p95 par requête le plus élevé est de 176 ms (100 pages, anglais, mode `words`). Le RSS mesuré est de 62,3 MiB avec 100 pages et 73,8 MiB avec 1 000 pages. Ces résultats ne justifient pas d'ajouter QMD ou un deuxième index pour ce parcours.

## Restauration locale synthétique — 12/12/2026

Une exécution a créé 1 000 pages fictives, arrêté proprement le serveur, copié son répertoire de données puis comparé les fichiers persistés avant de relancer SilverBullet 3.0.1 sur la copie. Pour cette exécution, le SHA-256 run-specific des chemins et octets persistés vaut `189a33682680c2e6dde30a1304b40050ca846dca323a879681dadc74ccc2162f`; le contrôle valide l'égalité entre source et copie au sein de la même exécution. Ce hash peut varier entre exécutions et ne sert pas d'identifiant stable. Après redémarrage, le SHA-256 du contenu Markdown servi est identique : `059159e1e2e25314080d5ab83f30aa69f68ff85fa9be4941bcff4b87f313bde4`; login jetable et recherche native 10/10 réussis (FR, mode `phrase`). Depuis le 14/12/2026, le script rejoue les quatre requêtes mesurées sur la copie. Le script supprime l'espace temporaire, ses cookies et données. Cette preuve couvre une copie locale synthétique, pas Velero/Kopia, un PVC Kubernetes, une sauvegarde de production ou un compte réel.

## Méthode

- Binaire serveur officiel macOS arm64, release 3.0.1, SHA-256 de l'archive `d89f24792bf7232e46d883a3a781561624d3fb3b67eb5c4c228b6d37db5cee65`.
- Le check CI télécharge, vérifie par SHA-256 l'archive 3.0.1 épinglée pour l'OS/architecture, vérifie `--version`, puis exécute ce benchmark local en plus des tests purs des fixtures.
- Serveur éphémère lié à `127.0.0.1`, compte `benchmark` jetable, shell désactivé, aucune donnée ou identité réelle. Le dossier temporaire, les cookies et les notes sont supprimés à la fin.
- 100 puis 1 000 pages Markdown synthétiques (moitié FR, moitié EN). Pour chaque langue, 10 pages contiennent la phrase attendue, 10 autres les mêmes termes dans un ordre non contigu; les autres pages sont des archives sans ces mots.
- Requêtes `POST /.search/query` au vrai backend natif, modes `words` et `phrase`, scope `pages`, index rattrapé par `X-Await-Index: 1`. 16 mesures par requête; la première est écartée, p50 et p95 sont calculés sur les 15 autres, requête par requête : avec 15 échantillons, ce p95 est le maximum observé de la requête, pas un p95 du parcours complet. Les passages répétés d'une page sont dédupliqués avant le calcul de pertinence.
- La précision et le rappel comparent les pages retrouvées à l'ensemble connu des pages positives (20 en mode `words`, 10 en mode `phrase`). Les mesures RAM sont le RSS du processus serveur sur macOS; ce n'est pas la mémoire d'un conteneur Kubernetes.

## Mesures

| Notes | Langue | Mode | Pages trouvées / attendues | Précision | Rappel | p50 | p95 |
|---:|:---:|:---:|---:|---:|---:|---:|---:|
| 100 | FR | words | 20 / 20 | 1,00 | 1,00 | 155 ms | 157 ms |
| 100 | FR | phrase | 10 / 10 | 1,00 | 1,00 | 154 ms | 155 ms |
| 100 | EN | words | 20 / 20 | 1,00 | 1,00 | 155 ms | 176 ms |
| 100 | EN | phrase | 10 / 10 | 1,00 | 1,00 | 154 ms | 160 ms |
| 1 000 | FR | words | 20 / 20 | 1,00 | 1,00 | 154 ms | 155 ms |
| 1 000 | FR | phrase | 10 / 10 | 1,00 | 1,00 | 153 ms | 154 ms |
| 1 000 | EN | words | 20 / 20 | 1,00 | 1,00 | 154 ms | 159 ms |
| 1 000 | EN | phrase | 10 / 10 | 1,00 | 1,00 | 153 ms | 154 ms |

| Notes | Écriture des fixtures | RSS serveur |
|---:|---:|---:|
| 100 | 1,94 s | 62,3 MiB |
| 1 000 | 17,85 s | 73,8 MiB |

## Décision et limites

Garder la recherche native; ne pas déployer QMD sur la base de cette mesure. Aucun gain comparatif de QMD n'a été démontré, tandis que le parcours natif répond aux requêtes de qualification sans deuxième index. Cette expérience vérifie uniquement deux termes contrôlés par langue, sur un corpus artificiel et une machine macOS arm64. Elle ne représente pas encore les notes réelles ni les ressources et la latence en production. La preuve reste `RUNTIME` sur un serveur local jetable; sauvegarde Velero/Kopia/PVC et usage/qualité par Paul (`USER`) restent distincts et NOT_PROVEN.
