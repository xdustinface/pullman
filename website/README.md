# Pullman website

![Parallel agents. One clear queue.](media/preview.png)

[Watch the 76-second demo](media/tour.mp4)

In a local checkout, open [index.html](index.html) directly or serve this directory as a static site. The site has no build step. To try it over HTTP from the repository root, run `python3 -m http.server 8080 --bind 127.0.0.1 --directory website`.

The site uses local assets. The copy button selects the commands for manual copying if the browser blocks clipboard access. The social preview points to the image on the main branch once the site lands.

For chapter navigation, enable byte-range requests on the server. On hosts without byte ranges the player can seek through an in-memory copy. If you set a Content Security Policy, allow same-origin requests and include `blob:` in `media-src` for that fallback.

## Updating the tour

The tour uses the board’s Pullman palette in night mode. Start with the [offline fixture](../pullman/web/index.html) and append `?fixture=1&hosted=1&pin=night` to the local URL. Use Rocket issue #398 and PR #412 for the review, then PR #431 for the Codex session. The recording uses simulated host responses for a second repository, acme-web. The standalone fixture includes only Rocket.

Keep the full board in view at a fixed scale. Use the cursor and captions to guide the viewer. The original instrumental track has no narration. Keep the transcript, chapter buttons and duration in `index.html` in sync with the MP4 chapters. Export H.264 with AAC audio and fast start, and save the opening view as `media/poster.webp`. Check playback and seeking on desktop and mobile.

## Artwork

The app icon comes from [the desktop app](../pullman/shell/tauri/icons/icon.svg). The GitHub, Claude and Codex marks come from [the board](../pullman/web/js/marks.js). See the [Octicons](media/LICENSE-octicons.txt) and [Lobe Icons](media/LICENSE-lobe-icons.txt) licenses. Provider names and marks identify their products and imply no endorsement.
