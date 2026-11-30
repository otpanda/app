# Release scheme

Versions look like `v1.0.0aM.K`. `1.0.0` is the first official release; until then every release is an alpha of it.

- **Milestones** carry the full version they lead to: `v1.0.0a1`, `v1.0.0a2`, ... Never the short form (`a1`), because a later version such as `v1.1.0a1` would clash with it. Each milestone holds the issues to resolve for that step.
- **Incremental releases** toward milestone `v1.0.0aN` are `v1.0.0a(N-1).k`: `v1.0.0a0.1`, `v1.0.0a0.2`, ... toward `v1.0.0a1`. Each resolves one or a few issues from the next milestone.
- When every issue in milestone `v1.0.0aN` has been verified by the project owner, release `v1.0.0aN.0` and mark the milestone complete. The next milestone is `v1.0.0a(N+1)`.
- Issues are never closed by the person who fixed them. A merged fix gets a comment and the `awaiting user verification` label. Only the owner closes an issue after verifying it himself.
- Old tags and releases (`v0.1.0-alpha.*`) are kept. The new scheme starts at `v1.0.0a0.1`.

## How versions map to builds

The release workflow runs when a release is published for a tag that is `vX.Y.Z` optionally followed by a suffix that does not start with a digit or dot (`v1.0.0a0.1`, `v0.1.0-alpha.35`). A four-part tag such as `v1.0.0.1` is rejected.

- Android: `versionName` is the full tag without `v` (`1.0.0a0.1`). `versionCode` is `2026112600 + run number`, which only goes up, so a new build always updates over an older one without uninstalling. It never depends on the tag text, so `v1.0.0a0.1` updates over `v0.1.0-alpha.35`.
- Web, Windows, macOS, Linux: the build name is the leading numeric `X.Y.Z` of the tag (`1.0.0`), the build number is the run number, and the full version is passed as `APP_VERSION` and shown in About.
- Browser extension: its manifest version is the fixed `0.0.1` in `tool/extension/package.mjs`, not derived from the tag.
