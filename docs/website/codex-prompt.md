# Prompt for updating the website source

The website at hermes-fleet.aiowa.dev is a Next.js App Router site whose
source is not in this repository (content in `src/content/fleet/*.ts`, pages
in `src/app/(site)/`). Paste the prompt below into Codex (or another coding
agent) running in the site's source folder. It makes the changes on a branch
and stops before any deploy.

```text
You are updating the Hermes Fleet website's docs. Work on a new git branch.
Do not deploy, do not run `vercel`, and do not push to a production branch.
Stop when the build passes and show me the diff summary.

Sources of truth (read them first; they are in the AIowa-LLC/hermes-fleet
repository on GitHub, branch claude/project-thread-plyai5):
- docs/user-guide/*.md  (ten user pages)
- docs/website/README.md (the page-by-page fix list)
- PRIVACY.md (current policy, last updated 2026-12-21)
- RELEASES.md (build records)

Rules:
1. Keep every existing route and URL working. Only add routes, never rename
   or remove one.
2. Match the site's existing structure: content lives in
   src/content/fleet/*.ts (changelog, faqs, known-issues, troubleshooting,
   security-claims, search, site), pages in src/app/(site)/. Reuse the
   existing page layout and components for doc pages.
3. Copy wording from docs/user-guide as written. Don't invent features,
   numbers or dates. Where the fix list says "build 104", put that content
   behind a clear "Build 104" label, or leave it out if I tell you 104 isn't
   in TestFlight yet. Ask me which before you start.
4. Add these routes, one per user-guide page: /docs/connect, /docs/chats,
   /docs/voice-and-carplay, /docs/approvals-and-notifications,
   /docs/widget-and-shortcuts, /docs/terminal, /docs/settings-and-privacy,
   /docs/fleet-bots-groups, /docs/gateway-requirements. Add a "Use the app"
   group to the /docs hub that links them, and add them to the search index
   (src/content/fleet/search.ts and the /search-index.json route).
5. Apply every fix under "Fixes to existing pages" in docs/website/README.md,
   page by page. Update faqs.ts, known-issues.ts, troubleshooting.ts and
   changelog.ts as it says.
6. Regenerate the /privacy page from the current PRIVACY.md, the same way the
   site already builds it from the repository policy.
7. Regenerate the /terms page from the current TERMS.md. Section 7 now names
   the State of Iowa. Don't change any other Terms wording.
8. Don't add links to GitHub releases that don't exist. Before linking
   fleet-liveops-v0.3.0, check that its release page and ZIP download open.
9. Run the site's lint, type check and build. Fix anything you broke.
10. Report: files changed, routes added, any fix from the list you couldn't
    apply and why.
```
