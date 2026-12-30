import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mealie_import as m  # noqa: E402


class Fake:
    def __init__(self):
        self.db, self.log = {}, []

    def call(self, method, path, body=None):
        self.log.append(method)
        if method == "GET":
            return (200, {}) if path.rsplit("/", 1)[1] in self.db else (404, None)
        if method == "POST":
            s = m.slugify(body["name"])
            self.db[s] = body
            return 201, s
        if method == "PATCH":
            self.db[path.rsplit("/", 1)[1]].update(body)
            return 200, {}
        raise AssertionError("méthode interdite " + method)


R = {"name": "Soupe à l'œuf été", "recipeYield": "4 portions", "prepTime": "PT1H5M", "keywords": ["batch"],
     "recipeIngredient": ["1 oignon"], "recipeInstructions": [{"name": "A", "text": "Cuire."}],
     "nutrition": {"proteinContent": "24 g"}, "x_cuisine": {"conservation": "Frigo 4 j"}}


class T(unittest.TestCase):
    def test_slug(self):
        self.assertEqual(m.slugify("Soupe à l'œuf été"), "soupe-a-l-uf-ete")

    def test_idempotent_no_delete(self):
        f = Fake()
        self.assertEqual(m.run([R], f)["créées"], 1)
        self.assertEqual(m.run([R], f)["ignorées"], 1)
        self.assertNotIn("DELETE", f.log)

    def test_patch(self):
        p, _ = m.build_patch(R)
        self.assertEqual(p["prepTime"], "1 h 5 min")
        self.assertEqual(p["nutrition"]["proteinContent"], "24")
        self.assertIn("Étiquettes : batch", p["description"])
        self.assertEqual(p["notes"][0]["title"], "Conservation")

    def test_duplicates_rejected(self):
        f = os.path.join(tempfile.mkdtemp(), "a.json")
        json.dump([R, R], open(f, "w"))
        with self.assertRaises(SystemExit):
            m.load([f])

    def test_shipped_recipes_valid(self):
        d = os.path.join(os.path.dirname(os.path.abspath(__file__)), "recettes", "*.json")
        for r in m.load([d]):
            self.assertTrue(r["recipeIngredient"] and r["recipeInstructions"], r["name"])
            self.assertTrue(r.get("keywords"), r["name"])


if __name__ == "__main__":
    unittest.main()
