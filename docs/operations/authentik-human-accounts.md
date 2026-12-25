# Comptes humains Authentik déclarés dans Git (PLT-176)

Les comptes humains déclarés dans Git sont dans `k8s/infrastructure/auth/authentik/extra/blueprints/groups.yaml`, à côté des groupes. Le mot de passe se définit par un lien admin : `flows-password-setup.yaml`. Contrôle : `tests/harness/authentik-human-users-contract-test.sh`.

## Règles

- `state: created` : le blueprint crée un compte absent et ne modifie jamais un compte existant (nom, e-mail, groupes, mot de passe, MFA). Les comptes créés au runtime (invitation) ne sont pas dans Git et ne sont pas touchés.
- Aucun mot de passe : Authentik pose un mot de passe inutilisable. Personne ne peut se connecter avant le lien.
- E-mail : la boîte `prénom@smadja.dev` si la personne en a une, sinon **aucun e-mail dans Git**. Une boîte Migadu n'est pas obligatoire. Sans boîte, Paul saisit l'adresse personnelle dans Authentik (runtime seulement) avant d'envoyer le lien. Les adresses personnelles ne vont jamais dans Git, une PR ou Linear ; celles des boîtes Migadu restent dans Doppler (`FAMILY_MAILBOX_RECOVERY_EMAILS`, homelab-infra `terraform/migadu-lechaplais`).
- L'accès passe par les groupes seulement (`family` aujourd'hui), jamais par une liaison par utilisateur. Aucun groupe superuser, aucun rôle depuis Git.

## Comptes déclarés

| Compte | Groupe |
|---|---|
| `corinne.smadja`, `philippe.smadja`, `theo.smadja`, `manon.smadja` (boîte smadja.dev) | `family` |
| `jocelyne`, `mamie` (sans boîte, e-mail saisi dans Authentik) | `family` |

Compte non humain, hors famille : `agent-freelance`, déclaré dans `apps-grist.yaml` (PRD-188), membre du seul groupe `grist-agents` (accès à Grist seul). Mêmes règles : `state: created`, ni mot de passe ni e-mail dans Git. Paul saisit une adresse qu'il contrôle dans Authentik, puis définit le mot de passe par « Create recovery link » (lien copié, pas d'envoi par e-mail). Contrôle : `tests/harness/grist-contract-test.sh`. Retrait : entrée `state: absent` sur ce compte, pas un simple revert.

Renommer un login : `state: created` ne modifie jamais un compte. Pour un compte jamais utilisé, déclarer le nouveau login et retirer l'ancien par une entrée `state: absent` (identifiants seuls), puis la supprimer une fois appliquée. L'e-mail saisi dans Authentik sur l'ancien compte est perdu : le ressaisir.

## Lien de définition du mot de passe

- Flux `password-setup` : mot de passe (12 caractères minimum, zxcvbn ≥ 3), écriture, connexion. Pas d'étape d'identification ni d'e-mail : il démarre seulement depuis un lien créé par un admin.
- Politique `password-setup-internal-non-admin` : le compte cible doit être `internal` et non superuser. Un visiteur anonyme, un compte de service ou un compte de `authentik-admins` reçoit « flow not applicable ».
- La marque `authentik-default` reçoit `flow_recovery = password-setup`. Le lien public « mot de passe oublié » ne change pas.
- Étape e-mail `password-setup-email` pour « Send recovery link ». La durée du lien vient du champ « durée » de l'action admin, sinon de la valeur par défaut du tenant (authentik 2026.8 : 1 jour). L'étape e-mail ne la fixe pas.

## E-mail d'accueil d'un proche (PLT-1112)

- Étape `accueil-email`, modèles `k8s/infrastructure/auth/authentik/extra/email-templates/accueil.{html,txt}`, montés sur `/templates/email`. `password-setup-email` garde le modèle neutre d'Authentik.
- Variables : `user.name` (prénom), `url`, `expires`. Durée : `token_expiry` de l'étape dans le parcours `accueil-proche` ; choisie à l'envoi (`token_duration`) pour un envoi depuis la fiche du compte.
- Toute modification d'un modèle redémarre server et worker.
- Contrôle : `tests/harness/authentik-accueil-email-contract-test.sh`.

## Accueillir un proche (PLT-1112)

Parcours `accueil-proche` (`flows-accueil-proche.yaml`). Il crée le compte et envoie l'e-mail d'accueil. Rien sur la personne ne va dans Git. Pour un compte avec une boîte smadja.dev, garder l'ordre de la section suivante.

1. Paul, connecté, ouvre `https://auth.smadja.dev/flows/-/cancel/?next=/if/flow/accueil-proche/`. Cette adresse commence toujours un nouveau parcours.
2. Il saisit le prénom et l'adresse, puis valide. Rien n'est encore créé ni envoyé.
3. La page suivante montre ce qui sera créé et envoyé : prénom, adresse, groupe (`family`), applications ouvertes. Il relit, continue, puis confirme avec sa passkey ou son code TOTP, à chaque fois. Les codes de secours ne servent pas ici. En cas d'erreur, il rouvre l'adresse de l'étape 1 sans confirmer.
4. La personne ouvre le lien (durée réglée au seul `token_expiry` de `accueil-email` ; l'e-mail affiche la durée réelle), confirme, choisit son mot de passe et arrive sur https://ai.smadja.dev.

- Compte créé : `internal`, chemin `users/internal/family`, groupe `family`, langue `fr`, attribut `accueil: true`. Identifiant : le prénom, avec un numéro s'il est pris.
- Renvoyer un lien : refaire le parcours avec la même adresse. Le compte ne change pas. Après le choix du mot de passe, le parcours refuse : utiliser « Send recovery link ».
- État d'un accueil : « invitée » (attribut `accueil: true`, pas de mot de passe), puis « mot de passe choisi ».
- Deux validations en même temps pour la même adresse : un seul compte. L'autre page affiche un échec, ou renvoie l'e-mail.
- Si l'adresse d'un compte d'accueil a été changée, l'ancienne adresse ne peut pas servir à un nouvel accueil.
- Une page de lien déjà confirmée puis fermée demande un nouvel envoi.
- Adresse d'un compte existant : refus, rien ne change.
- « Étape refusée » pendant l'accueil : aucun e-mail n'est parti. Refaire le parcours ; si le refus se répète, lire les événements d'Authentik.
- Contrôle : `tests/harness/authentik-accueil-parcours-contract-test.sh`.

## Ordre pour un nouveau compte

1. Avec boîte seulement : boîte `prénom@smadja.dev` créée (homelab-infra, Migadu) et MX en place.
2. Merge de la PR qui ajoute le compte : il existe, sans mot de passe.
3. Sans boîte seulement : Paul, Directory > Users > compte > Edit, saisit l'adresse personnelle. Elle n'existe que dans la base Authentik.
4. Paul : Directory > Users > compte > « Send recovery link », étape `password-setup-email`. Durée : 1 jour (laisser la valeur par défaut ou la saisir). Authentik envoie le lien par SMTP à l'e-mail du compte. Aucun agent ne voit le lien.

## Vérification

- Statique : `bash tests/harness/authentik-human-users-contract-test.sh`.
- Runtime (après merge) : les comptes existent, groupe `family`, `GET /api/v3/flows/executor/password-setup/` refusé en anonyme.
- Utilisateur : chaque personne définit son mot de passe et se connecte.
