# Contributing

## The short version

Rules are data. Add a row to `rules.default.json`, cover it with a test if the
rule is not a plain `delete`, run `npm test`, open a pull request.

## Adding a rule

Every rule must answer three questions:

1. **What exactly is removed?** `paths` are relative to the user's home. No
   absolute paths, no `~`, no globs. Prefer the narrowest directory that the
   owning tool rebuilds itself.
2. **What does it cost the user?** `risk` is one of `safe` (nothing to lose),
   `rebuild` (tool re-downloads), or `user-files` (anything the user might
   miss — those must also set `"optIn": true`).
3. **How does the user get it back?** `reclaim` is one sentence, written for
   the person reading the report.

Rules that must never be added:

- Anything outside the user's home directory.
- Anything under `Documents`, `Desktop`, `Pictures`, `Projects`, `.ssh`,
  `Library/Containers`, or `Library/Mobile Documents`; the guard rejects them.
- Anything that needs `sudo`.
- Anything that guesses what is safe by scanning for large files.

If an app owns the cache, set `"app": "App Name"`. The cleaner skips that rule
while the app is running.

Prefer a target-scoped `"kind": "delete"` rule for a shipped cache: preview and
removal then cover exactly the same home-relative paths. Do not add a
first-party cache command to the shipped registry merely because the tool has
one; ambient HOME, cache variables, and tool config can redirect it outside the
declared target. `"kind": "command"` remains available for careful custom
rules, but is not the default for shipped caches.

## Testing

```bash
node --test test/*.test.mjs
```

Unit tests must not touch the real home directory. Use `mkdtemp` and pass
`home` explicitly; every module accepts injected `runCmd`, `appRunning`, and
`measure` hooks for exactly this reason.

## Style

Plain ESM, no dependencies, no build step. Node 20+. Prefer a small function
with an injected dependency over a framework.
