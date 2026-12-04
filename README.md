# BrewTUI-Bar
Native macOS menu bar companion for BrewTUI-Bar. It watches Homebrew updates, surfaces service status, shows security notifications, and provides quick actions from the menu bar.
## Requirements
- macOS 14+
- Xcode with Swift 6 support
- Tuist
- Homebrew and the `brewtui-bar` CLI installed on the target machine (`brew install --formula molinesdesigns/tap/brewtui-bar`)

The Homebrew formula supplies its own `node` dependency and an absolute
interpreter path. Finder launches do not require NVM or a shell-configured PATH.
The native app does not embed Node.js; it calls the CLI for version checks and
Homebrew directly for package operations.
## Development
```bash
npm run generate
npm run build
npm test
```
The app version is read from `package.json` by `Project.swift` during `tuist generate`.
## Release
```bash
NOTARY_PROFILE=brewbar-notary ./scripts/release.sh
```
Use `./scripts/notarize.sh` to notarize and upload an already exported archive.

`npm run version:sync-tap` updates the published artifact URLs and checksums.
It preserves the formula's `revision` when resyncing the same upstream version
and removes it for a new upstream version. The formula must retain
`depends_on "node"`; versioned Node dependencies require a documented upstream
incompatibility with the current runtime. `brewpublish.sh` in the CLI repository
delegates tap updates to this command.

Verify this release logic with `node --test scripts/tap-formula.test.mjs`.

If an existing cask receipt still lists an old transitive runtime after the
formula upgrade, `brew reinstall --cask molinesdesigns/tap/brewtui-bar` refreshes
that receipt without changing the app version or its preferences.

See [the Node.js runtime audit](docs/node-runtime-audit-2026-12-04.md) for the
compatibility results, cleanup and remaining warnings.
