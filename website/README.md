# Pullman website

![Parallel agents. One clear queue.](media/preview.png)

[Watch the 45-second demo](media/tour.mp4)

In a local checkout, open [index.html](index.html) directly or serve this directory as a static site. The site has no build step. To try it over HTTP from the repository root, run `python3 -m http.server 8080 --bind 127.0.0.1 --directory website`.

The site uses local assets. The copy button selects the commands for manual copying if the browser blocks clipboard access. The social preview points to the image on the main branch once the site lands.

For chapter navigation, enable byte-range requests on the server. On hosts without byte ranges the player can seek through an in-memory copy. If you set a Content Security Policy, allow same-origin requests and include `blob:` in `media-src` for that fallback.

## Desktop downloads

As the install section approaches the viewport, the site checks the latest release and the nightly prerelease on GitHub. Allow `https://api.github.com` in `connect-src` for those checks. A channel appears when both installers are uploaded. The links use fixed GitHub URLs. If the API is unavailable, the link to Releases and both source options still work. Keep the filenames in sync with the desktop release workflow.

## Updating the tour

The demo opens on a pile of notices, then follows one question from Chat to a merged pull request in Rocket (#412). On the way it shows agents working in several repositories, the task board, the GitHub views and the coordinator. Titles speak of all your agents and repositories, never a fixed number. The screens come from the [offline fixture](../pullman/web/index.html) with `?fixture=1&hosted=1&pin=night` on the local URL, captured at three times their size so close-ups stay sharp. Other repositories, agent replies, checks and merges are simulated. The standalone fixture includes only Rocket.

Cut on the beat. The film runs at 120 BPM, so a bar lasts two seconds and every shot starts on one. Aim each camera move at the control or text the title talks about. Render at 60 frames per second in a 4:3 frame and blur only the fast moves. The score mixes GarageBand loops with generated sound effects.

Keep the transcript, chapter buttons and duration in `index.html` in sync with the MP4 chapters. Export H.264 with AAC audio and fast start, and take `media/poster.webp` from the film. Check playback and seeking on desktop and mobile.

## Artwork

The app icon comes from [the desktop app](../pullman/shell/tauri/icons/icon.svg). The GitHub, Claude and Codex marks come from [the board](../pullman/web/js/marks.js). See the [Octicons](media/LICENSE-octicons.txt) and [Lobe Icons](media/LICENSE-lobe-icons.txt) licenses. Provider names and marks identify their products and imply no endorsement.
