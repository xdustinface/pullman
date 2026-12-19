# Pullman website

![Parallel agents. One clear queue.](media/preview.png)

[Watch the 1 min 40 sec demo](media/tour.mp4)

In a local checkout, open [index.html](index.html) directly or serve this directory as a static site. The site has no build step. To try it over HTTP from the repository root, run `python3 -m http.server 8080 --bind 127.0.0.1 --directory website`.

The site uses local assets. The copy button selects the commands for manual copying if the browser blocks clipboard access. The social preview points to the image on the main branch once the site lands.

For chapter navigation, enable byte-range requests on the server. On hosts without byte ranges the player can seek through an in-memory copy. If you set a Content Security Policy, allow same-origin requests and include `blob:` in `media-src` for that fallback.

## Updating the tour

The demo follows two tasks through review and merge. Codex paginates search in Rocket (#398 and #412). Claude adds a Load more button in acme-web (#213). Start with the [offline fixture](../pullman/web/index.html) and append `?fixture=1&hosted=1&pin=night` to the local URL. The recording simulates the second repository, agent replies, checks and merges. The standalone fixture includes only Rocket.

Use the Pullman palette in night mode. The 4:3 frame keeps the full board at a fixed scale with room for the session and the diff. The instrumental score uses GarageBand sounds at 100 BPM. All instructions appear on screen. Keep the transcript, chapter buttons and duration in `index.html` in sync with the MP4 chapters. Export H.264 with AAC audio and fast start, and use the first task prompt for `media/poster.webp`. Check playback and seeking on desktop and mobile.

## Artwork

The app icon comes from [the desktop app](../pullman/shell/tauri/icons/icon.svg). The GitHub, Claude and Codex marks come from [the board](../pullman/web/js/marks.js). See the [Octicons](media/LICENSE-octicons.txt) and [Lobe Icons](media/LICENSE-lobe-icons.txt) licenses. Provider names and marks identify their products and imply no endorsement.
