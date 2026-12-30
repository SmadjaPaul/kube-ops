# Contacts de l'assistant (RustiCal, CardDAV)

**Conclusion.** La route `contacts` de l'agent de Paul ouvre trois outils en lecture (`list_addressbooks`, `search_contacts`, `get_contact`). Niveau de preuve : `STATIC` (contrat de la passerelle, test de l'adaptateur sur un serveur fictif). Rien n'est déployé ni essayé : `NOT_TESTED`. L'adaptateur reste à 0 réplique tant que personne ne l'active.

## Ce qui est livré (PLT-1155)

- Adaptateur `mcp-gateway/contacts-mcp/contacts_mcp.py` : lecture seule, aucun verbe d'écriture, réponse réduite (nom, organisation, e-mails, téléphones, anniversaire).
- Route : cible `contacts` sur `/paul-agent/mcp` seulement. Jeton porteur né dans le cluster (`contacts-mcp-bearer`).
- Compte : celui de `calendar-mcp` (`calendar-mcp-account`, clés Doppler `APP_MCP_GATEWAY_PAUL_RUSTICAL_USER` et `_APP_TOKEN`). Le carnet de Paul est vide tant que rien n'est importé.

## Pour activer (relecture de Paul)

1. Vérifier que `calendar-mcp` marche (même compte).
2. Passer `replicas: 0` à `1` dans `contacts-mcp.yaml` (PR).
3. Essai : `search_contacts` sur un contact fictif créé dans RustiCal. Chemin `/carddav` et découverte `PROPFIND` : `NOT_PROVEN` contre RustiCal 0.20.3.

## Accès par personne, sans clé à coller (D-2026-12-28-03)

**Non fait, et pas faisable à l'aveugle.** Modèle de la clé calculée ([assistants-cle-calculee.md](assistants-cle-calculee.md)) : la passerelle calcule `sha256(graine:contacts:sujet)` depuis le jeton Authentik, un composant inscrit son empreinte dans RustiCal. Lu à la source (v0.20.3) : table `app_tokens (id, principal, token, displayname)`, `token` = hachage PBKDF2-SHA512 au format PHC, `principal` = `principals.id`. L'inscription est donc possible par SQL, comme pour TREK (conteneur dans le pod, volume SQLite).

Ce qui manque avant d'écrire le code :
1. L'identifiant `principals.id` que RustiCal donne à un compte OIDC (sujet, nom d'utilisateur ou e-mail) : `NOT_PROVEN`, à lire sur l'instance pilote avec deux comptes de test.
2. Le code de vérification d'un jeton (comparaison au hachage) : non lu.
3. Un adaptateur multi-personnes : celui-ci prend un seul compte par variable d'environnement ; il devra lire le compte et la clé d'une en-tête posée par la passerelle.
4. FAMILY_GO de RustiCal (restauration réelle prouvée) : sans elle, aucune donnée de proche (D-2026-12-26-01).
5. Écriture dans la base active de RustiCal : relecture de Paul (réservé). Garde : clé supprimée jamais recréée, administrateurs exclus.

Prochaine étape quand 1, 2 et 4 sont connus : un conteneur `inscription` dans le pod RustiCal (modèle TREK), une graine `ExternalSecret`, une route `/contacts/mcp` du groupe `family` avec la même liste d'outils.
