# A phone remote for Pullman

**Proposal only.** Today the [board runs on loopback](security.md). This plan adds no listener, changes no permissions and supplies no remote setup command.

Build a small web app you can put on the Home Screen of an iPhone or Android phone. Start with one job. When an agent stops for a decision, see which card is waiting, answer a question and see whether work resumed. Keep the repo, credentials, agents and authoritative state on the computer already running Pullman.

**Default to no Pullman service and no extra server to administer.** Offer private HTTPS over Tailscale first. Someone who already has a private route and trusted HTTPS should be able to use those instead. Leave sharing off until the owner turns it on locally.

The cost of this choice is availability. The computer has to be awake, online and running the board. Closing the phone is fine. Closing a laptop lid may make the board unreachable. For all-day access, run that repo and board on a machine that stays awake. A relay cannot make a sleeping machine run a command.

## What the owner does

1. **Connect.** Join the computer and phone to the same private network. On the computer, choose **Connect phone** for one repo. Check the private HTTPS address, who can reach it and any name disclosure before enabling it. Show an actionable setup error if HTTPS, network policy or the sharing port needs attention. Never silently make a service public.
2. **Pair.** Scan the board's QR code or open its address. Offer Home Screen installation before pairing so the owner pairs in the browser context they intend to use. On the computer, match the code shown on the phone and grant either **View** or **View and answer questions**. Show the repo and computer on both devices.
3. **Triage.** Open **Needs you** first. Show waiting cards by oldest wait, then failures, with a compact **Running** list below. Each row names the PR or work card, agent, state and age. Show last successful contact separately from the age of the data. An empty inbox is meaningful only after a successful read.
4. **Answer.** Open a card, read the full question and its options, select one, then tap **Send answer**. Show the selected answer in context until the board responds. Distinguish “Answer sent” from “Agent running”. If someone got there first, show “Already handled” and refresh. There is no automatic choice.
5. **Disconnect.** Sign out on the phone or revoke a named pairing from the computer. Turning sharing off stops the route and invalidates all pairings for that board. The desktop continues working.

For example, a card might read **#42 · Codex · Waiting 8 min**. Opening it shows “Which exports should we support?” with “CSV” and “CSV and JSON”. If the next step needs permission to run a command, the row changes to **Continue on computer**. A question can still influence what an agent does with existing permissions. Grant the ability to answer only to a trusted device.

Start with complete, single-question, single-choice requests that have options and are safe to display. Keep free text, multi-part forms, secret fields, command and file approvals, terminal input, new sessions, merges and settings on the computer. Show a reason when a card needs the desktop. Never infer a safe action from terminal text.

## What to borrow from T3 Code

[T3 Code's remote access guide](https://t3.codes/docs/remote-access) separates a paired machine from the routes used to reach it. It supports QR pairing, private networks, Tailscale HTTPS and a hosted option. Adopt explicit pairing and individually revocable access. Start with one reliable address per board. Let the private network handle Wi-Fi to cellular changes. Adding automatic route discovery would also require proving that two addresses reach the same board.

[T3 Code's mobile notifications](https://t3.codes/docs/mobile-notifications) cover completion, failure and requests for input. Its background push requires T3 Connect even for directly connected devices. Borrow the event priorities. Decide separately whether Pullman should send notifications.

## What “no central server” buys us

| Route | Who runs what | Where it works and what can fail |
| --- | --- | --- |
| Existing private LAN or VPN | The owner supplies private routing, DNS and trusted HTTPS. A LAN alone needs no internet rendezvous service. | Works within that network. Away from home, a direct [WireGuard](https://www.wireguard.com/quickstart/) setup needs a reachable peer. Carrier NAT and home router policy can prevent that. |
| **Tailscale Serve** | The owner installs Tailscale on both devices. Tailscale operates coordination and fallback relays. Pullman runs only on the user's computer. | A stable private HTTPS name works across networks. Requires an account, tailnet access, HTTPS and a compatible phone VPN policy. |
| Self-managed network | The owner runs a reachable VPN endpoint or a [Headscale control server](https://headscale.net/stable/setup/requirements/) and chooses relay and certificate arrangements. | Useful for an existing deployment. Budget for updates, uptime, TLS and relay coverage. Verify HTTPS separately before promising parity with hosted Tailscale. |
| Custom peer connection or hosted tunnel | Someone operates discovery and usually relay infrastructure. [WebRTC commonly needs TURN](https://webrtc.org/getting-started/turn-server) when a direct connection fails. | Can reduce onboarding steps with a dedicated client. Adds service operations, device identity, abuse handling and recovery to Pullman's responsibilities. Defer. |

Tailscale's [coordination service](https://tailscale.com/docs/concepts/control-data-planes) sees device and network metadata. [Connections](https://tailscale.com/docs/reference/connection-types) begin relayed and try to go direct. Relayed traffic stays end-to-end encrypted between Tailscale peers. A relay can add latency. A coordination outage can affect new connections, so test reconnects separately from ongoing use.

[Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve) terminates HTTPS on the computer and shares only inside the tailnet. Restrict access to the intended phone or owner and service port. Avoid Funnel, public tunnels and router port forwarding to Pullman. [Public certificate logs](https://tailscale.com/docs/how-to/set-up-https-certificates) can disclose the full DNS name even for a private service. Use a neutral machine name and keep repo names out of DNS.

If zero third-party coordination is a hard requirement, choose the first row and accept its reachability limits. If the phone cannot use a second VPN, test the existing network first. There is no promise of reliable access from arbitrary networks with neither a reachable endpoint nor a relay.

## Keep the desktop private

```mermaid
flowchart LR
    phone[Phone web app] <-->|Private HTTPS| serve[Tailscale Serve]
    subgraph computer[Owner's computer]
        serve <-->|Loopback| remote[Phone handler]
        remote <-->|Summary and questions only| board[One repo board]
        desktop[Desktop browser] <--> local[Existing loopback handler]
        local <--> board
        board <--> agents[Agent drivers]
    end
```

Keep [the local server](../pullman/server.py) and its token, cookies, Host and Origin checks intact. Never proxy its port to the phone. Add an opt-in second loopback listener in the board process with an independent handler, credentials and explicit allowlist. It serves a small static app and a few typed operations. It cannot forward arbitrary URLs or driver commands. Use the existing Python standard library and classic JavaScript. Keep enablement in personal settings under local control, outside versioned repo config.

Treat the following as requirements for a private pilot.

- **Own the route.** Try [foreground Serve](https://tailscale.com/docs/reference/examples/serve) tied to the board lifetime. Refuse to replace an existing route. Verify the forwarded Host and browser Origin against one configured HTTPS origin. Ignore client-supplied identity headers for authentication. Test abrupt exit and port reuse. Block release if a leftover proxy can forward a phone cookie to another process.
- **Isolate the origin.** Require a dedicated, trusted hostname for one shared board in the pilot. [Cookies cross ports](https://www.rfc-editor.org/rfc/rfc6265.html#section-8.5), so another port on that name offers insufficient isolation. Keep other boards local. If ordinary machines cannot meet this or safe teardown proves impractical, evaluate a separately packaged [tsnet](https://tailscale.com/docs/reference/tsnet-server-api) helper with its own node, hostname and TLS listener. That adds Go packaging and another identity to maintain.
- **Pair locally.** The QR contains only the HTTPS address. Open a two-minute pairing window on the desktop. The phone starts a request with a random, browser-bound pending secret. Show a matching short code, chosen device label and scope for the owner to confirm on the desktop. The code only identifies the request. Rate-limit attempts, expire unused requests, consume approval once and rotate the pending secret on success. No desktop token, pairing secret or cookie goes in a URL or log.
- **Limit access.** Issue a random opaque [session cookie](https://cheatsheetseries.owasp.org/cheatsheets/Session_Management_Cheat_Sheet.html) with a `__Host-` name, `Secure`, `HttpOnly`, `SameSite=Strict` and `Path=/`. Store its digest, board identity, scope, device label, expiry and last use in private per-board state. Propose seven days idle and 30 days absolute for the pilot. Recheck scope, expiry and revocation on every protected read and at dispatch. For a lost phone revoke both the pairing and network access. Show last use and a short action history without question or answer text.
- **Minimize data.** Require JSON writes, exact Origin and a session-bound anti-forgery token. Deny cross-origin reads. Enforce body, time, concurrency and rate limits. Serve local assets under a strict CSP, use plain text for all external content and mark private responses `no-store`. Exclude paths, account data, tool output, transcripts, raw errors and desktop APIs. Agent questions and titles can themselves contain sensitive text. Show them only to authorized devices, with question details restricted to answer scope. Omit any request marked secret.
- **Keep it private.** Python [warns against production use of http.server](https://docs.python.org/3/library/http.server.html). Keep a hardened HTTPS endpoint in front, restrict the network and require a security review of the handler and lifecycle before a real pilot. If the isolation requirements cannot be met, keep the feature off.

## Make one answer reliable

Use the [snapshot and cache](architecture.md#the-snapshot) for the list and the [agent driver](agent-driver.md) for the live question. A snapshot may be stale. The agent process that owns a pending request must decide whether it can still be answered.

| Proposed operation | Contract |
| --- | --- |
| Read inbox | Return board identity, launch ID, feature flags, opaque card IDs, labels, states, wait times and source freshness. Compute an ETag over the filtered result. |
| Read question | Resolve the card on this board. Return the supported question, option IDs and a revision bound to this launch, session instance, turn, request and exact options. Otherwise return a desktop-only reason. |
| Send answer | Accept only the revision, one offered option ID and a new random operation ID. Resolve the option on the host. Return a receipt, a refusal or an uncertain outcome. |
| Read receipt | Look up the operation for this pairing and board. Disclose no other device's history. Refresh the card independently. |

1. **Refresh when visible.** Start with one conditional read every five seconds while visible. Pause when [hidden](https://developer.mozilla.org/en-US/docs/Web/API/Page_Visibility_API). On resume or network change, discard older in-flight responses and refresh immediately. After a timeout show “Last seen …”, disable actions and back off with jitter up to 30 seconds. Offer manual retry. On a new launch discard old revisions. On revocation clear the view and require pairing again.
2. **Validate at the owner.** Both agents use `approve` for questions and permissions. Introduce a question-only path through [drivers.py](../pullman/drivers.py) to the pending request in [Claude](../pullman/claude_driver.py) or [Codex](../pullman/codex_driver.py). Check kind, revision, allowed choice and current session there. Serialize the claim with desktop answers, cancellation and resolution, including across the Claude host boundary. Never accept a generic decision from the phone. Return a conflict if the question changed.
3. **Record before dispatch.** Adopt [caller-provided operation IDs](https://aws.amazon.com/builders-library/making-retries-safe-with-idempotent-APIs/). Atomically reserve the ID and question in private board state before sending. Bind the ID to the pairing and a digest of the request. Reject reuse with different content. Return the recorded status for identical duplicates. Persist the result and bound receipt retention, for example to 24 hours. Reject expired revisions even after receipts age out.
4. **Recover without replay.** A lost response can mean the agent already heard the answer. Keep only the opaque operation ID for reconciliation. On reconnect, read the receipt and live state. If the board crashed between sending and recording, say “Delivery uncertain — check on computer”. A resolved event alone cannot say who answered. Never queue offline writes, automatically replay an uncertain action or promise exactly-once delivery.

## Alerts and native apps

A foreground web app can answer questions without an app store release or a Pullman account. The trade-off is that the owner has to look. Do not depend on an open socket while the phone is locked.

If missed questions are the main problem, prototype opt-in [Web Push](https://web.dev/articles/push-notifications-web-push-protocol) from the awake computer to the browser's push service. [On iOS and iPadOS](https://webkit.org/blog/13878/web-push-for-web-apps-on-ios-and-ipados/) this requires a Home Screen web app and permission requested after a user gesture. This still involves a provider. Budget for subscription expiry, key management and a maintained encryption implementation in an optional sender. Keep cryptography out of the Python core.

Send only a generic “Pullman needs you” alert. Opening it must reconnect and fetch current state before any action. Deduplicate alerts, expire stale ones and remove subscriptions on revocation. A delayed or missing alert must never change board state. Reconsider native clients if tests show that people need widgets, deeper device integration or a pairing experience the browser cannot provide.

## Delivery and exit criteria

Each step can stop without exposing the next capability.

1. **Prototype with fake data.** Build a separate phone page under `pullman/web/` with the existing fixture approach. Test waiting, empty, stale, revoked, long text and uncertain states at 320 and 430 CSS pixels with large text, screen reader labels and touch controls. Observe whether users can find the blocked card and answer without opening the desktop.
2. **Prove private access with a dummy service.** Try iPhone and Android against macOS and Linux, both in browser and from the Home Screen. Measure time to pair, Wi-Fi to cellular recovery, relayed latency and battery impact. Include a busy Serve port, VPN off, certificate failure, host sleep, process kill, restart and a second repo. Stop if the route can outlive its owner unsafely or pairing is lost on normal reopen.
3. **Ship a read-only pilot.** Add the scoped handler, local pairing controls, device list and inbox. Extend `tests/board-security-test.sh` and `tests/board-routes-test.sh` for default-off behavior, origin checks, expiry, cross-board isolation, revocation and field filtering. Verify desktop behavior is unchanged. Exercise the phone UI with the Node harness and fake data.
4. **Enable answers separately.** Extend `tests/board-agent-driver-test.sh` for both agents and test the Claude host. Race two phones and the desktop. Drop responses before and after dispatch, restart mid-answer and change the question under an open card. Require zero duplicate dispatches, zero stale or unauthorized answers and an explicit outcome for every tap.
5. **Decide on alerts and broader control from pilot use.** Count missed waits, desktop handoffs and uncertain deliveries locally with consent. If most waits require terminal input or permissions, reconsider the scope before building push. Starting work, steering sessions and merging each need a separate permission and confirmation design.

Proposed usability targets for the pilot are pairing in under two minutes once the private network is ready, a fresh inbox within ten seconds of restoring a working route in 19 of 20 trials, and no need to re-pair after a routine board restart. Record direct and relayed results separately. These are targets to test, not measured performance.
