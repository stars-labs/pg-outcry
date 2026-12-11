// Unit check for backend resolution — no browser, no backend.
import assert from "node:assert/strict";
import test from "node:test";
import { resolveBackend, clearSavedBackend } from "../config.js";

const store = (init = {}) => {
  const m = new Map(Object.entries(init));
  return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v), removeItem: (k) => m.delete(k) };
};
const PAGES = { hostname: "stars-labs.github.io", search: "" };

test("bare GitHub Pages URL uses the hosted demo", () => {
  const b = resolveBackend(PAGES, store());
  assert.match(b.API, /^https:\/\/\w+\.supabase\.co$/);
  assert.match(b.ANON, /^sb_publishable_/);
});
test("localhost uses the local stack", () => {
  assert.equal(resolveBackend({ hostname: "127.0.0.1", search: "" }, store()).API, "http://127.0.0.1:54321");
});
test("URL params win over the saved backend and are persisted", () => {
  const s = store({ oc_api: "https://old", oc_anon: "oldkey" });
  const expected = { API: "https://new", ANON: "newkey" };
  assert.deepEqual(resolveBackend({ ...PAGES, search: "?api=https://new&anon=newkey" }, s), expected);
  assert.deepEqual(resolveBackend(PAGES, s), expected);
});
test("clearing a dead saved backend restores the host default", () => {
  const s = store({ oc_api: "https://dead", oc_anon: "deadkey" });
  clearSavedBackend(s);
  assert.deepEqual(resolveBackend(PAGES, s), resolveBackend(PAGES, store()));
});
