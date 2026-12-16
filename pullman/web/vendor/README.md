# Vendored files

The page loads these files as they are, with no build step. Each one is a file copied unchanged from a published npm package. All three packages are MIT licensed. Their licence and copyright lines are in [`LICENSE-xterm.txt`](LICENSE-xterm.txt).

| File | Package | Version | Path in the package | sha256 |
|---|---|---|---|---|
| `xterm.js` | [`@xterm/xterm`](https://www.npmjs.com/package/@xterm/xterm/v/6.0.0) | 6.0.0 | `lib/xterm.js` | `14903579ff54664cd72f8e8699e6961a6272c21863ec1c3b118cdc8af5d4a972` |
| `xterm.css` | [`@xterm/xterm`](https://www.npmjs.com/package/@xterm/xterm/v/6.0.0) | 6.0.0 | `css/xterm.css` | `854a7c0fb70e8b1a083c16797ab827299fb18744f5ad34f227b48337e33293c6` |
| `addon-fit.js` | [`@xterm/addon-fit`](https://www.npmjs.com/package/@xterm/addon-fit/v/0.11.0) | 0.11.0 | `lib/addon-fit.js` | `ba3ea256ce0620a0992a197d6c9baea64823fc93d8da07a9e366ca9943c18527` |
| `addon-web-links.js` | [`@xterm/addon-web-links`](https://www.npmjs.com/package/@xterm/addon-web-links/v/0.12.0) | 0.12.0 | `lib/addon-web-links.js` | `b74864125ef3889753b94e61eb4dabb99b2a27f920f0c9a7bd53cbe6d10f032a` |

The status icons in `web/js/refs.js` are paths from GitHub's [Octicons](https://github.com/primer/octicons), also MIT licensed. Their licence is in [`LICENSE-octicons.txt`](LICENSE-octicons.txt).

The Claude and Codex marks in `web/js/accounts.js` are paths from [Lobe Icons](https://github.com/lobehub/lobe-icons) (`@lobehub/icons-static-svg` 1.107.0), also MIT licensed. Their licence is in [`LICENSE-lobe-icons.txt`](LICENSE-lobe-icons.txt). The marks are trademarks of Anthropic and OpenAI. The board shows them only to say whose account is meant, and neither company endorses it.

Source: [github.com/xtermjs/xterm.js](https://github.com/xtermjs/xterm.js). The addon versions were identified by matching the files byte for byte against the npm releases.

The `.map` files the scripts name in their last line are not vendored, so a browser's developer tools report them missing. That is harmless.

To check the copies against their releases, run `scripts/update-vendor.sh --check`. To move a package to a new version, run `scripts/update-vendor.sh <package>@<version>`, for example `scripts/update-vendor.sh @xterm/xterm@5.6.0`. It fetches each file from the registry, checks the tarball against the registry's integrity hash, copies it here and updates the version and sha256 in the table. Read the new release's licence and update `LICENSE-xterm.txt` by hand if it changed.
