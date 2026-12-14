# Vendored files

The page loads these files as they are, with no build step. Each one is a file copied unchanged from a published npm package. All three packages are MIT licensed. Their licence and copyright lines are in [`LICENSE-xterm.txt`](LICENSE-xterm.txt).

| File | Package | Version | Path in the package | sha256 |
|---|---|---|---|---|
| `xterm.js` | [`@xterm/xterm`](https://www.npmjs.com/package/@xterm/xterm/v/5.5.0) | 5.5.0 | `lib/xterm.js` | `1f991ac3b4b283ebf96e60ae23a00a52765dd3a2e46fa6fdda9f1aab032f7495` |
| `xterm.css` | [`@xterm/xterm`](https://www.npmjs.com/package/@xterm/xterm/v/5.5.0) | 5.5.0 | `css/xterm.css` | `ba8e6985669488981ccf40c0cefe3aba80722cb6c92de7ad628b0bd717faf2b6` |
| `addon-fit.js` | [`@xterm/addon-fit`](https://www.npmjs.com/package/@xterm/addon-fit/v/0.10.0) | 0.10.0 | `lib/addon-fit.js` | `bdaefa370b1bfc42ee88d46fe6072400902a4d4b2d45cd93438dda9b23c97089` |
| `addon-web-links.js` | [`@xterm/addon-web-links`](https://www.npmjs.com/package/@xterm/addon-web-links/v/0.12.0) | 0.12.0 | `lib/addon-web-links.js` | `b74864125ef3889753b94e61eb4dabb99b2a27f920f0c9a7bd53cbe6d10f032a` |

The status icons in `web/js/refs.js` are paths from GitHub's [Octicons](https://github.com/primer/octicons), also MIT licensed. Their licence is in [`LICENSE-octicons.txt`](LICENSE-octicons.txt).

The Claude and Codex marks in `web/js/accounts.js` are paths from [Lobe Icons](https://github.com/lobehub/lobe-icons) (`@lobehub/icons-static-svg` 1.107.0), also MIT licensed. Their licence is in [`LICENSE-lobe-icons.txt`](LICENSE-lobe-icons.txt). The marks are trademarks of Anthropic and OpenAI. The board shows them only to say whose account is meant, and neither company endorses it.

Source: [github.com/xtermjs/xterm.js](https://github.com/xtermjs/xterm.js). The addon versions were identified by matching the files byte for byte against the npm releases. `addon-fit.js` is also identical in 0.9.0.

The `.map` files the scripts name in their last line are not vendored, so a browser's developer tools report them missing. That is harmless.

To check the copies against their releases, run `scripts/update-vendor.sh --check`. To move a package to a new version, run `scripts/update-vendor.sh <package>@<version>`, for example `scripts/update-vendor.sh @xterm/xterm@5.6.0`. It fetches each file from the registry, checks the tarball against the registry's integrity hash, copies it here and updates the version and sha256 in the table. Read the new release's licence and update `LICENSE-xterm.txt` by hand if it changed.
