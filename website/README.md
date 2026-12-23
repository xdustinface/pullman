# Pullman website

[![Everything you build, in one window.](public/media/preview.png)](https://pullman.dustinface.me)

The website is live at [pullman.dustinface.me](https://pullman.dustinface.me). Everything in `public/` is served as it is, with no build step. To see it locally, run this from the repository root and open http://127.0.0.1:8080. Opening the file from disk shows the text alone.

```bash
python3 -m http.server 8080 --bind 127.0.0.1 --directory website/public
```

`public/dive.js` holds the camera's stops and moves it while the page scrolls. `public/screen.js` shows the app's screens, and `public/site.js` does the rest. Without scripts, or when the screens do not load, the page is its text alone.

## Updating the screens

The screens are the app's own HTML and CSS rather than pictures, so they stay sharp at any size and follow the theme. With Chrome and [uv](https://docs.astral.sh/uv/) installed, this records them all from the current app:

```bash
uv run scripts/record-website.py
```

Add names to record only those, such as `review diff`. When the app's styles changed, all screens are recorded. The sample repositories and sessions live in `demo/`. They are made up, except for the pull requests of Pullman itself. Give a made-up repository the owner `you`, or one that nobody has on GitHub. The recorder freezes each screen into `public/screens.pack` and takes the pictures in `public/media/wall` and the link preview `public/media/preview.png`.

The pack is gzipped JSON, so a new recording changes one binary file instead of thousands of lines. `gunzip -c website/public/screens.pack | python3 -m json.tool` shows what is inside. The website test checks that it holds every screen the page names, and nothing that runs or loads.

The screens `branches`, `file`, `line` and `blame` come from the design of the Branches tab, which the app does not have yet. The recorder changes only the repositories at their top, and adds the tab to the other screens. Record them like the rest once the tab is there.

## Publishing

Cloudflare Workers serves the site. This command uploads it, and creates the address and its certificate the first time:

```bash
npx wrangler@4 deploy --config website/wrangler.jsonc
```

It needs a Cloudflare login that can edit Workers, from `npx wrangler@4 login` or the variables `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID`. With `dev` in place of `deploy`, the same setup runs on your machine.

`worker.mjs` answers requests for parts of the film, which Safari needs to play it. `public/_headers` limits what the page may load. Allow a new outside address there first.

## Updating the tour

The film opens on a pile of notices, then follows one question from Chat to a merged pull request in `mintkite/rocket` (#412). On the way it shows agents working in several repositories, the task board, the GitHub views and the coordinator. Titles speak of all your agents and repositories, never a fixed number. The screens come from the [offline fixture](../pullman/web/index.html) with `?fixture=1&hosted=1&pin=night` on the local URL, captured at three times their size so close-ups stay sharp. The film shows `mintkite/web` and `xdustinface/pullman` in place of the fixture's `oatandrye/shop` and `upstream/cursors`, so give the page a copy of `js/fixture.js` with those names. Other repositories, agent replies, checks and merges are simulated.

Cut on the beat. The film runs at 120 BPM, so a bar lasts two seconds and every shot starts on one. Aim each camera move at the control or text the title talks about. Render at 60 frames per second in a 4:3 frame and blur only the fast moves. The score mixes GarageBand loops with generated sound effects.

Export H.264 with AAC audio and fast start, and take `public/media/poster.webp` from the film. Keep the text version and the length given in `public/index.html` in step with it. Check playback and seeking on desktop and mobile.

## Artwork

The app icon comes from [the desktop app](../pullman/shell/tauri/icons/icon.svg). The GitHub, Claude, Codex and Antigravity marks come from [the board](../pullman/web/js/marks.js). See the [Octicons](public/media/LICENSE-octicons.txt) and [Lobe Icons](public/media/LICENSE-lobe-icons.txt) licenses. Provider names and marks identify their products and imply no endorsement. The typeface is [Archivo](https://github.com/Omnibus-Type/Archivo), under the [Open Font License](public/fonts/LICENSE-archivo.txt).
