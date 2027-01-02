# Site saves

Build the Supabase Edge Function bundle with `node scripts/build-site-saves.mjs <output-directory>`. Deploy that directory as `site-saves` with `index.ts` as its entry point and `deno.json` as its import map. Disable gateway JWT verification for this function because the application uses opaque World Script sessions. The adapter requires a session header, and the existing API handlers verify the session and its permissions before saving. Supabase supplies the service credential to the Edge runtime.

Keep `site-save-routes.js` in sync with the copy in the site repository. The Edge Function uses the existing API handlers for the listed site writes. Authentication, password changes, external collectors and image processing keep their existing endpoints. Ready-to-store PNG and JPEG uploads from the leadership and range editors use the same validated upload handlers on Edge. Deploy this function again when changes to the bundled API handlers should go live on the site.
