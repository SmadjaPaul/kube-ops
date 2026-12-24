"""Mode `pr` de plan_diff sur un depot Git jetable (git >= 2.38 et kustomize)."""
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "scripts", "plan"))
sys.path.insert(0, HERE)
import plan_diff  # noqa: E402
from test_plan_diff import cluster, configmap, namespace, pvc  # noqa: E402

LINE = "homelab\tCluster.postgresql.cnpg.io\tapp/pg\tdrill termine\n"


def kustomize_skip_reason(env=None, which=None):
    """Motif d'ignorance du mode `pr`, ou None si `kustomize` est present.

    En CI (`CI=true`), l'absence de `kustomize` echoue : les tests ne disparaissent pas
    en silence. En local, sans `CI`, ils restent ignores.
    """
    which = shutil.which if which is None else which
    if which("kustomize"):
        return None
    env = os.environ if env is None else env
    if env.get("CI") == "true":
        raise AssertionError(
            "kustomize absent : les tests du mode pr ne peuvent pas etre ignores"
            " quand CI=true (installer kustomize dans le job)")
    return "kustomize absent"


class KustomizeAvailability(unittest.TestCase):
    """Garde de l'outil : l'absence de `kustomize` echoue en CI, ignore en local."""

    def test_ci_without_kustomize_fails_with_a_clear_message(self):
        with self.assertRaises(AssertionError) as caught:
            kustomize_skip_reason(env={"CI": "true"}, which=lambda name: None)
        self.assertIn("kustomize", str(caught.exception))
        self.assertIn("CI=true", str(caught.exception))

    def test_local_without_kustomize_stays_skipped(self):
        self.assertEqual(kustomize_skip_reason(env={}, which=lambda name: None), "kustomize absent")

    def test_kustomize_present_never_skips(self):
        self.assertIsNone(kustomize_skip_reason(env={"CI": "true"},
                                                which=lambda name: "/usr/bin/kustomize"))

    def test_class_fails_in_ci_when_kustomize_is_missing(self):
        with mock.patch.object(shutil, "which", return_value=None), \
                mock.patch.dict(os.environ, {"CI": "true"}):
            with self.assertRaises(AssertionError):
                PullRequestMode.setUpClass()

    def test_class_skips_in_local_when_kustomize_is_missing(self):
        with mock.patch.object(shutil, "which", return_value=None), \
                mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(unittest.SkipTest):
                PullRequestMode.setUpClass()

    def test_class_runs_when_kustomize_is_present(self):
        with mock.patch.object(shutil, "which", return_value="/usr/bin/kustomize"):
            self.assertIsNone(PullRequestMode.setUpClass())


class PullRequestMode(unittest.TestCase):
    """`pr` sur un depot Git jetable : `main` avance, la branche `pr` part d'un commit plus ancien."""

    ROOT = "k8s/applications/app"
    TSV = "scripts/plan/exceptions.tsv"

    @classmethod
    def setUpClass(cls):
        reason = kustomize_skip_reason()
        if reason:
            raise unittest.SkipTest(reason)

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="plan-git-")
        self.repo = os.path.join(self.tmp, "repo")
        os.makedirs(self.repo)
        self.env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                        GIT_AUTHOR_NAME="test", GIT_AUTHOR_EMAIL="test@example.invalid",
                        GIT_COMMITTER_NAME="test", GIT_COMMITTER_EMAIL="test@example.invalid")
        self.git("init", "-q", "-b", "main")
        self.roots = os.path.join(self.tmp, "roots.txt")
        with open(self.roots, "w", encoding="utf-8") as fh:
            fh.write(self.ROOT + "\n")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def git(self, *args):
        subprocess.run(["git", "-C", self.repo, *args], check=True, env=self.env, capture_output=True)

    def commit(self, files):
        for path, content in files.items():
            full = os.path.join(self.repo, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as fh:
                fh.write(content if isinstance(content, str) else yaml.safe_dump_all(content))
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "c")

    def fork(self, a, b, tsv="# exceptions\n"):
        self.commit({f"{self.ROOT}/kustomization.yaml": "resources: [a.yaml, b.yaml]\n",
                     f"{self.ROOT}/a.yaml": a, f"{self.ROOT}/b.yaml": b, self.TSV: tsv})
        self.git("branch", "pr")

    def on(self, branch, files):
        self.git("checkout", "-q", branch)
        self.commit({k if k == self.TSV else f"{self.ROOT}/{k}": v for k, v in files.items()})

    def plan(self):
        md = os.path.join(self.tmp, "plan.md")
        with mock.patch.object(sys, "stdout", io.StringIO()):
            rc = plan_diff.main(["pr", "--repo", self.repo, "--roots", self.roots,
                                 "--base-ref", "main", "--head-ref", "pr", "--md", md])
        with open(md, encoding="utf-8") as fh:
            return rc, fh.read()

    def test_namespace_removed_while_main_added_a_pvc_in_it_blocks(self):
        other = configmap("other")
        self.fork([namespace("app")], [other])
        self.on("pr", {"a.yaml": [configmap("gone")]})
        self.on("main", {"b.yaml": [other, pvc("data", sync="Prune=false,Delete=false")]})
        rc, md = self.plan()
        self.assertEqual(rc, plan_diff.EXIT_BLOCK)
        self.assertIn("Namespace app", md)

    def test_addition_on_main_only_passes(self):
        self.fork([configmap("one")], [configmap("two")])
        self.on("pr", {"a.yaml": [configmap("one"), configmap("three")]})
        self.on("main", {"b.yaml": [cluster("new", sync="Prune=false,Delete=false")]})
        self.assertEqual(self.plan()[0], plan_diff.EXIT_PASS)

    def test_merge_conflict_is_blocked_with_its_cause(self):
        self.fork([configmap("one")], [configmap("two")])
        self.on("pr", {"b.yaml": [configmap("from-pr")]})
        self.on("main", {"b.yaml": [configmap("from-main")]})
        rc, md = self.plan()
        self.assertEqual(rc, plan_diff.EXIT_BLOCKED)
        self.assertIn("conflit de fusion", md)
        self.assertIn(f"{self.ROOT}/b.yaml", md)

    def test_line_written_by_the_pr_lifts_the_block(self):
        self.fork([cluster("pg")], [configmap("two")])
        self.on("pr", {"a.yaml": [configmap("one")], self.TSV: LINE})
        self.assertEqual(self.plan()[0], plan_diff.EXIT_PASS)

    def test_line_purged_from_main_has_no_effect(self):
        self.fork([cluster("pg")], [configmap("two")], tsv=LINE)
        self.on("pr", {"a.yaml": [configmap("one")]})
        self.on("main", {self.TSV: "# purge\n"})
        self.assertEqual(self.plan()[0], plan_diff.EXIT_BLOCK)

    def test_line_already_on_main_has_no_effect(self):
        self.fork([cluster("pg")], [configmap("two")])
        self.on("main", {self.TSV: LINE})
        self.on("pr", {"a.yaml": [configmap("one")], self.TSV: LINE})
        self.assertEqual(self.plan()[0], plan_diff.EXIT_BLOCK)

    def test_invalid_line_reports_its_cause(self):
        self.fork([configmap("one")], [configmap("two")])
        self.on("pr", {self.TSV: "Cluster\tapp/pg\traison\n"})
        rc, md = self.plan()
        self.assertEqual(rc, plan_diff.EXIT_BLOCKED)
        self.assertIn("ligne d'exception invalide.**", md)
        self.assertNotIn("rendu impossible.**", md)


if __name__ == "__main__":
    unittest.main()
