import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mealie_import as m  # noqa: E402


R = {"name": "Soupe à l'œuf été", "recipeYield": "4 portions", "prepTime": "PT1H5M", "keywords": ["batch"],
     "recipeIngredient": ["1 oignon"], "recipeInstructions": [{"name": "A", "text": "Cuire."}],
     "nutrition": {"proteinContent": "24 g"}, "x_cuisine": {"conservation": "Frigo 4 j"}}


class T(unittest.TestCase):
    def test_slug(self):
        self.assertEqual(m.slugify("Soupe à l'œuf été"), "soupe-a-l-oeuf-ete")

    def test_patch(self):
        p, _ = m.build_patch(R)
        self.assertEqual(set(p), {"name", "description", "recipeYield", "recipeIngredient", "recipeInstructions"})
        self.assertIn("Préparation 1 h 5 min", p["description"])
        self.assertIn("Étiquettes : batch", p["description"])
        self.assertTrue(p["recipeInstructions"][-1]["text"].startswith("Conservation : "))

    def test_chunks_respect_limits(self):
        self.assertTrue(all(len(c) <= 50 for c in m.chunks("mot " * 100, 50)))

    def test_duplicates_rejected(self):
        f = os.path.join(tempfile.mkdtemp(), "a.json")
        with open(f, "w", encoding="utf-8") as fh:
            json.dump([R, R], fh)
        with self.assertRaises(SystemExit):
            m.load([f])

    def test_shipped_recipes_valid(self):
        d = os.path.join(os.path.dirname(os.path.abspath(__file__)), "recettes", "*.json")
        for r in m.load([d]):
            self.assertTrue(r["recipeIngredient"] and r["recipeInstructions"], r["name"])
            self.assertTrue(r.get("keywords"), r["name"])
            p, _ = m.build_patch(r)
            self.assertLessEqual(len(p["description"].encode()), 2000)
            self.assertTrue(all(len(i["note"].encode()) <= 300 for i in p["recipeIngredient"]), r["name"])
            self.assertTrue(all(len(i["text"].encode()) <= 2000 for i in p["recipeInstructions"]), r["name"])


if __name__ == "__main__":
    unittest.main()
