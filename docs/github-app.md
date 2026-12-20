# Connect through a GitHub App

The GitHub App option is available when a registration is configured. It applies to **all Pullman boards under your local user account**. GitHub lets the app act as you on the repositories you both have access to. Your existing GitHub CLI login stays available to your other tools.

## Connect a board

1. Install the GitHub CLI (`gh`). Pullman uses it to make requests even with app sign-in. On macOS unlock your login keychain. On Linux you need a running Secret Service and `secret-tool` (on Debian, `libsecret-tools`).
2. Run `pullman setup` and choose **Connect with GitHub App**. Use only the code from your own setup. Check the app name on github.com before authorizing.
3. Choose **Choose repositories on GitHub**. Install the app on the appropriate account and select **Only select repositories**. If the app is already installed, [configure its repository access](https://github.com/settings/installations). An organization may require approval.
4. Return to Pullman and choose **Refresh repositories**. Continue to pick boards. GitHub controls access. Picking fewer boards here does not narrow the installation.

The board uses an expiring [user access token](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-user-access-token-for-a-github-app). It can read public data that GitHub makes available independently of an installation. App sign-in limits the board's credential. Local Git, custom commands and agent sessions can still use their own logins. That includes an agent pushing a branch or merging a pull request. See [the security guide](security.md#files-on-disk).

## Configure a registration

For a development build or your own installation, [open a prefilled registration on GitHub](https://github.com/settings/apps/new?name=Pullman&url=https%3A%2F%2Fgithub.com%2Fxdustinface%2Fpullman&webhook_active=false&public=false&contents=read&checks=read&statuses=read&issues=write&pull_requests=write&actions=write). Choose a unique name, enable **Device flow**, keep **Expire user authorization tokens** on, and leave webhooks off. A private registration works for the owning account. A shared distribution needs a registration installable by its users.

Check these repository permissions before creating the app.

| Permission | Access | Used for |
| --- | --- | --- |
| Metadata | Read | Repository information |
| Contents | Read | Commits, file previews and initial HTTPS checkout |
| Checks and commit statuses | Read | Build and review status |
| Pull requests | Read and write | Comments, reviews and marking a PR ready |
| Issues | Read and write | Issue comments and task boxes |
| Actions | Read and write | Viewing jobs and rerunning failures |

Leave Workflows, account permissions and organization permissions off. GitHub's Actions write permission allows more than reruns. Set Actions to read if you want to disable reruns at the credential level.

Use the app slug from its public URL and the **Client ID** from its settings. The numeric App ID is different. Provide only those two public values. Pullman never needs a client secret or private key.

```sh
PULLMAN_GITHUB_APP='your-app-slug:your-public-client-id' pullman setup
```

The first successful sign-in saves this selection. A distribution can supply the same public pair in `DEFAULT_APP` in `pullman/github_app.py`. Without a registration or a previous app selection, setup uses the usual CLI flow.

## Reconnect or switch back

If the login expires or is revoked, run `pullman setup` and choose **Reconnect GitHub App**. A missing or locked credential store stops app requests. Pullman will not silently switch to your CLI login.

To return all boards to the CLI, stop them first. [Revoke the app authorization on GitHub](https://github.com/settings/apps/authorizations), remove the `pullman.github` entry for the client ID from the system credential store and remove the selection file `~/.local/share/pullman/github/active`. Restart the boards with your intended CLI login. Removing the app installation itself affects everyone using that installation.
