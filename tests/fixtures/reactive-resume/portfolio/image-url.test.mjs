import test from "node:test";
import assert from "node:assert/strict";
import { imageUrl } from "./image-url.mjs";
const valid = "https://cdn.sanity.io/images/abc123/test/abc123-1600x900.webp?auto=format";
test("stable format and bounded width", () => {
  const url = new URL(imageUrl(valid, "abc123", "test", "jpg"));
  assert.equal(url.searchParams.get("auto"), null);
  assert.equal(url.searchParams.get("fm"), "jpg");
  assert.equal(url.searchParams.get("w"), "800");
});
test("rejects foreign, insecure and ambiguous sources", () => {
  for (const bad of [valid.replace("cdn.sanity.io", "cdn.sanity.io.example.com"), valid.replace("https:", "http:"), valid.replace("/test/", "/prod/"), valid.replace("https://", "https://user@"), "http://127.0.0.1/a", valid.replace("/images/", "/files/")]) {
    assert.throws(() => imageUrl(bad, "abc123", "test"));
  }
  assert.throws(() => imageUrl(valid, "abc123", "test", "avif"));
});
