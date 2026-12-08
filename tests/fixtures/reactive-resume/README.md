# Atelier CV local — PRD-177
Ce dossier est un kit de qualification local dans kube-ops, hors des racines GitOps k8s/. Aucun CV réel, credential, dump, image privée ou export ne doit entrer dans Git. Ne pas utiliser ce Compose en production.

## Démarrage avec Claude
1. Lire PRD-176 et PRD-177, puis les règles de kube-ops et le mandat PRD-176 ; le handoff créatif reste dans website. Vérifier les accès, l'architecture du Mac, les outils et le contexte Docker local. Ne rien installer avec sudo ni changer les permissions sans accord. Si le runtime manque, choisir avec l'utilisatrice un runtime local approuvé compatible avec sa machine ; ne pas imposer une VM ou un abonnement.
2. Dans ce dossier : `bash local.sh init`, puis `bash local.sh up` et `bash local.sh check`. Ouvrir http://localhost:3000. Le port est publié uniquement en loopback ; PostgreSQL n'a aucun port publié. La version v6.1.2 est un point de départ à revérifier avant utilisation.
3. Créer un compte et un CV **fictifs**. Après le premier compte, modifier localement FLAG_DISABLE_SIGNUPS=true dans .env puis relancer up. Pas de SMTP, clé IA, SSO, accès cluster ni tunnel requis. Ne pas afficher .env ni les logs bruts contenant des données personnelles.
4. `bash local.sh down` arrête les conteneurs en conservant les volumes. Ne jamais utiliser down -v sur des données uniques. Avant toute vraie donnée, démontrer export, sauvegarde DB + uploads et restauration isolée. Ne pas confondre export de CV et sauvegarde complète.

## Recette fonctionnelle
- Créer puis dupliquer un CV fictif ; tester modèles, contenu, modification visuelle et export PDF.
- Ajouter des liens fictifs (https://example.com/portfolio, https://example.com/linkedin, https://example.com/instagram), dont un dans une description. Cliquer réellement dans le PDF et vérifier les URI.
- Tester une image Sanity publique explicitement autorisée, en JPEG/PNG si nécessaire, sans publier un asset privé ; vérifier aperçu et PDF hors ligne. Demander quels visuels sont vraiment utiles.
- Contrôler texte et ordre de lecture, puis tester une version ATS simple. Une extraction réussie ne garantit pas la compatibilité avec tous les ATS.
- Facultatif : installer pypdf dans un venv dédié après accord (`python3 -m venv .venv`, `.venv/bin/python -m pip install pypdf`), puis lancer :
  ```sh
  .venv/bin/python check_pdf.py private/test.pdf --url https://example.com/portfolio --text "Projet fictif"
  ```
  Le script ne prétend pas vérifier le rendu, l'ordre de lecture complet ou l'intégration d'images : inspection humaine nécessaire.
- Noter preuves anonymisées, versions, résultats PASS/FAIL/NOT_PROVEN dans PRD-177. Demander la validation visuelle de l'utilisatrice. Ensuite PRD-178.

## Sources et limites
[Docker officiel](https://docs.rxresu.me/self-hosting/docker), [variables](https://docs.rxresu.me/self-hosting/environment-variables), [MCP](https://docs.rxresu.me/guides/using-the-mcp-server). Pas de fork ni nouveau service de rendu. L'intégration Homelab relève d'une PR Kubernetes distincte et d'une revue ultérieure par le propriétaire du dépôt. Ce kit n'est pas une preuve runtime.
