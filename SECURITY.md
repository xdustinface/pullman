# Security policy

## Supported versions

Pullman is in its 0.x series. Only the latest release gets security fixes. Upgrade to it before you report a problem, unless the problem is that you cannot.

| Version | Supported |
| --- | --- |
| Latest 0.x release | Yes |
| Older releases | No |

## Reporting a vulnerability

Open the repository's **Security** tab and choose **Report a vulnerability** to [report privately on GitHub](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/report-privately). Remove board URLs, tokens and personal data from logs and screenshots before sharing them.

Do not open a public issue, pull request or discussion for a vulnerability.

A useful report says:

- the Pullman version, or the commit if you run from a clone,
- the operating system, Python version and browser,
- what an attacker needs (another local user, a web page you visit, a crafted PR title, a config file),
- the steps to reproduce it, and what happens.

We aim to acknowledge a report within 7 days and to agree a disclosure date with you once a fix is ready. We credit reporters in the advisory unless you ask us not to.

For guidance on running code from a pull request, see [Reviewing outside contributions](docs/security.md#reviewing-outside-contributions).

## Scope

Pullman is a server on the loopback interface that runs `git`, `gh` and coding agent sessions on your behalf. It treats these as untrusted: other local users, any web page open in your browser, and text that arrives from GitHub or from a session's output.

In scope:

- The loopback server's checks: the board token and session cookie, the `Host` and `Origin` checks, and the JSON-only rule for writes. Anything that lets a web page or another local user drive the board is in scope.
- Path traversal in the routes that serve the page, assets or files.
- Shell or argument injection in any command the board runs, including through branch names, PR titles or other text from GitHub.
- Text from GitHub or from a session that reaches the page unescaped, a link that escapes the board's link checks, and any way around the page's Content-Security-Policy.
- State, lock and temp files that another local user can read, replace or plant.
- The optional desktop app for macOS and Linux in `pullman/shell/`.

Out of scope:

- Commands you configure yourself. A `.pullman.toml` runs the commands it names by design, so treat a config from someone else like a script from someone else.
- An attacker who already runs code as your own user.
- Bugs in `git`, `gh`, zmx, Claude Code, Codex or your browser. Report those to their projects.
- The demo data that `?fixture=1` loads.
