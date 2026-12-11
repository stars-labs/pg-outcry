// Backend config shared by the terminal (app.js) and the back-office (admin.js).
// Resolution order: URL params (?api=&anon=) → localStorage → default for this host.
// Publishable/anon keys are public by design (RLS is the boundary).
const LOCAL = {
  api: "http://127.0.0.1:54321",
  anon: "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZS1kZW1vIiwicm9sZSI6ImFub24iLCJleHAiOjE5ODM4MTI5OTZ9.CRXP1A7WOeoJeXxjNni43kdQwgnWNReilDMblYTn_I0",
};
const HOSTED_DEMO = {
  api: "https://gbppwrzdtjqishdeqkbv.supabase.co",
  anon: "sb_publishable_HuV1Oyjolj7F5RSnwqdFjQ__98GbYfD",
};

// GitHub Pages visitors have no local stack, so they get the hosted demo.
export const defaultBackend = (hostname) => hostname.endsWith(".github.io") ? HOSTED_DEMO : LOCAL;

export function resolveBackend(loc, store) {
  const q = new URLSearchParams(loc.search);
  if (q.get("api"))  store.setItem("oc_api",  q.get("api"));
  if (q.get("anon")) store.setItem("oc_anon", q.get("anon"));
  const def = defaultBackend(loc.hostname);
  return { API: store.getItem("oc_api") || def.api, ANON: store.getItem("oc_anon") || def.anon };
}

export function clearSavedBackend(store) {
  store.removeItem("oc_api");
  store.removeItem("oc_anon");
}
