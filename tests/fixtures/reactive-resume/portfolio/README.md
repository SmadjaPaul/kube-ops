# Portfolio Sanity → CV — PRD-178
Pré-travail pour Claude, en complément de PRD-177. Aucun changement de schéma, de site, de contenu ou de publication. Les fichiers restent des fixtures locales, hors des racines GitOps.

## Démarche
1. Lire les consignes kube-ops et PRD-176. Dans SmadjaPaul/website (lecture seule), consulter le document de handoff et le point d'entrée de l'application portfolio, puis vérifier son schéma Sanity. Demander à l'utilisatrice quel projet et quelle image elle veut réellement montrer ; ne pas inventer de client ou de réalisation.
2. Essayer d'abord une URL d'image publique qu'elle a explicitement approuvée. Le helper image-url.mjs normalise hors ligne l'URL vers PNG/JPEG, limite la largeur et refuse les autres domaines/projets/datasets. Il ne télécharge rien, ne garantit ni les droits ni le type réel des octets. Lancer `node --test image-url.test.mjs`.
3. Tester le champ photo natif et les liens de projet. Si utile, utiliser projects.groq via un client Sanity autorisé, perspective published, en lecture seule, dataset de test en priorité. La projection se limite aux projets publiés et aux couvertures éditorialisées explicitement autorisées pour le web, non expirées. Le droit web n'est pas automatiquement un droit d'inclusion dans un CV : faire valider chaque projet/image par l'utilisatrice, y compris les restrictions de licence ou de confidentialité. Ne pas élargir les filtres pour obtenir plus de résultats sans validation. Ne jamais requêter les raw assets ni les champs originalPath/originalFilename. Les résultats restent locaux, hors Git/Linear/logs ; aucune clé dans un prompt.
4. Si nécessaire, construire un petit adaptateur autour des interfaces natives de Reactive Resume. Si le besoin d'une galerie/plusieurs images persiste, présenter les options avec une preuve visuelle avant d'ajouter un fork. Ne pas modifier le site public pour résoudre un problème de CV.
5. Pour tout téléchargement ultérieur : contrôler destination et redirections, refuser les accès internes, limiter taille et type MIME et valider le contenu décodé. Conserver le document exact approuvé et sa version, pas de synchronisation rétroactive des candidatures.
6. Consigner ce qui est prouvé et le retour utilisateur dans PRD-178 ; enchaîner PRD-179.

## Limites
La requête GROQ est une proposition fondée sur le schéma versionné ; elle n'a pas été exécutée sur Sanity. Pas de compte, token ou URL personnelle dans ce kit. Aucun nouveau service nécessaire par défaut.
