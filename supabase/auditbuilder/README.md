# BrandWield on the auditbuilder project

Since December 2026 BrandWield's backend runs inside the shared Supabase project
`auditbuilder` (vvekkbboqqkxnlpmxazh) instead of its own project, which sits paused
at the free plan's two-project limit. It started clean: no data was carried over.

Nothing here touches the other apps in that project:

- Tables, views, types and RPCs live in schema `brandwield`; the RLS helper and the
  fact history trigger live in `brandwield_private`. `public` and `private` are untouched.
- Edge functions are deployed with a `bw-` prefix: `bw-keys`, `bw-collect`, `bw-infer`,
  `bw-mine`, `bw-generate`, `bw-harvest`, `bw-ingest`, `bw-feed`. Every one verifies the
  caller's JWT except `bw-ingest`, the public webhook, which authenticates on its token.
- `0001_brandwield.sql` is generated from `supabase/migrations/*` by
  `public -> brandwield`, `private -> brandwield_private`. The old migrations stay as
  history for the paused project.

Setup outside the database, done once in the Supabase dashboard:

1. Settings > Data API > Exposed schemas: add `brandwield` (keep the existing ones).
2. Authentication > URL Configuration > Redirect URLs: add `https://brandwield.jakelabate.com/**`.
3. Optional: edge function secret `BW_KEY_SECRET`. Without it, stored model keys are
   encrypted with a key derived from the project's service role key.
