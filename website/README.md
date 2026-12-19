# Pullman website

![Parallel agents. One clear queue.](media/preview.png)

[Watch the 32-second demo](media/tour.mp4)

In a local checkout, open [index.html](index.html) directly or serve this directory as a static site. The site has no build step. To try it over HTTP from the repository root, run `python3 -m http.server 8080 --bind 127.0.0.1 --directory website`.

The site uses local assets. The copy button selects the commands for manual copying if the browser blocks clipboard access. The social preview points to the image on the main branch once the site lands.

For chapter navigation, enable byte-range requests on the server. On hosts without byte ranges the player can seek through an in-memory copy. If you set a Content Security Policy, allow same-origin requests and include `blob:` in `media-src` for that fallback.

## Updating the tour

The silent video follows the [README tour](../scripts/record-readme.py) using the fictional Rocket repository. Record from the offline fixture, keeping the GitHub refresh successful as in the README tour. Include the on-screen instructions and keep the text transcript and chapter times in `index.html` in sync. Export the MP4 with H.264 and fast start, and save the first frame as `media/poster.webp`. Check playback, seeking and the installation examples on both desktop and mobile.

## Artwork

The app icon comes from [the desktop app](../pullman/shell/tauri/icons/icon.svg). The GitHub, Claude and Codex marks come from [the board](../pullman/web/js/marks.js). See the [Octicons](media/LICENSE-octicons.txt) and [Lobe Icons](media/LICENSE-lobe-icons.txt) licenses. Provider names and marks identify their products and imply no endorsement.
