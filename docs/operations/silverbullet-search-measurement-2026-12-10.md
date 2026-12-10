# Mesure de la recherche native SilverBullet — 10/12/2026

## Résultat

La recherche native de SilverBullet 3.0.1 retrouve les résultats synthétiques prévus dans les deux tailles testées. La latence médiane reste entre 156 et 158 ms, avec un p95 maximal de 167 ms; le processus atteint 66,6 MiB RSS avec 1 000 notes. Le résultat ne justifie pas d'ajouter QMD ou un deuxième index pour ce parcours.

## Restauration locale synthétique — 10/12/2026

Une seconde exécution a créé 1 000 pages fictives, arrêté proprement le serveur, copié son répertoire de données vers un nouvel espace temporaire, puis redémarré SilverBullet 3.0.1 sur cette copie. L'empreinte SHA-256 du contenu Markdown de toutes les pages avant et après copie est identique : `059159e1e2e25314080d5ab83f30aa69f68ff85fa9be4941bcff4b87f313bde4`. Login du compte jetable et recherche native post-restauration réussis; le script supprime les deux espaces et le cookie à la fin. Cette preuve couvre un snapshot local synthétique, pas Velero/Kopia, un PVC Kubernetes, une sauvegarde de production ou un compte réel.

## Méthode

- Binaire serveur officiel macOS arm64, release 3.0.1, SHA-256 de l'archive `d89f24792bf7232e46d883a3a781561624d3fb3b67eb5c4c228b6d37db5cee65`.
- Serveur éphémère lié à `127.0.0.1`, compte `benchmark` jetable, shell désactivé, aucune donnée ou identité réelle. Le dossier temporaire, les cookies et les notes sont supprimés à la fin.
- 100 puis 1 000 pages Markdown synthétiques (moitié FR, moitié EN). Pour chaque langue, 10 pages contiennent la phrase attendue, 10 autres les mêmes termes dans un ordre non contigu; les autres pages sont des archives sans ces mots.
- Requêtes `POST /.search/query` au vrai backend natif, modes `words` et `phrase`, scope `pages`, index rattrapé par `X-Await-Index: 1`. 16 mesures par requête; la première est écartée, p50 et p95 sont calculés sur les 15 autres. Les passages répétés d'une page sont dédupliqués avant le calcul de pertinence.
- La précision et le rappel comparent les pages retrouvées à l'ensemble connu des pages positives (20 en mode `words`, 10 en mode `phrase`). Les mesures RAM sont le RSS du processus serveur sur macOS; ce n'est pas la mémoire d'un conteneur Kubernetes.

## Mesures

| Notes | Langue | Mode | Pages trouvées / attendues | Précision | Rappel | p50 | p95 |
|---:|:---:|:---:|---:|---:|---:|---:|---:|
| 100 | FR | words | 20 / 20 | 1,00 | 1,00 | 157 ms | 167 ms |
| 100 | FR | phrase | 10 / 10 | 1,00 | 1,00 | 156 ms | 160 ms |
| 100 | EN | words | 20 / 20 | 1,00 | 1,00 | 158 ms | 160 ms |
| 100 | EN | phrase | 10 / 10 | 1,00 | 1,00 | 156 ms | 160 ms |
| 1 000 | FR | words | 20 / 20 | 1,00 | 1,00 | 158 ms | 160 ms |
| 1 000 | FR | phrase | 10 / 10 | 1,00 | 1,00 | 156 ms | 160 ms |
| 1 000 | EN | words | 20 / 20 | 1,00 | 1,00 | 157 ms | 158 ms |
| 1 000 | EN | phrase | 10 / 10 | 1,00 | 1,00 | 156 ms | 166 ms |

| Notes | Écriture des fixtures | RSS serveur |
|---:|---:|---:|
| 100 | 0,89 s | 61,1 MiB |
| 1 000 | 8,99 s | 66,6 MiB |

## Décision et limites

Garder la recherche native; ne pas déployer QMD sur la base de cette mesure. Aucun gain comparatif de QMD n'a été démontré, tandis que le parcours natif répond aux requêtes de qualification sans deuxième index. Cette expérience vérifie uniquement deux termes contrôlés par langue, sur un corpus artificiel et une machine macOS arm64. Elle ne représente pas encore les notes réelles ni les ressources et la latence en production. La preuve reste `RUNTIME` sur un serveur local jetable; la vérification d'usage et de qualité par Paul (`USER`) demeure distincte.
