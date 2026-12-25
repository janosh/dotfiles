# Seek

Run `zsh apps/seek/install.sh` on macOS to build the Swift app, register it at login and link `~/.local/bin/seek` to the same executable. Press ⌘Space to open the panel and ⌘/ for help. Run `seek --help` for the commands.

`seek find '<query>'` prints the paths that the panel would list for the same query, best first and with a slash after folders. It takes the filters that ⌘/ lists, so quote the query: `seek find --limit 5 'report .pdf in:~/Documents mod:7d'`. `--json` adds dates, sizes and, for `?text` searches, the matching line. It asks the running app, whose index follows changes within a few seconds.

## File drawer

Start dragging files in any app, or out of Seek's results, and a drawer appears at the right edge of that screen. Drop files on it, go to where you need them and drag them out. What you drop together stays selected, so dragging one item takes all of them. To take only one, click it and drag it once the others are no longer highlighted. Dragging out works as from Finder: it moves within a drive and copies to another, and ⌥ copies. Items leave the drawer once another app accepts them.

⌃⌥⌘D shows or hides the drawer at any time, even when it is empty. Hiding keeps its items.

Click an item and press Space to preview it with Quick Look. The arrow keys go to the next one, and Space, Esc or a click in another app closes the preview. Esc again hides the drawer. Clicking an item or opening the drawer with its shortcut gives it the keyboard, dropping or dragging files doesn't.

Double-click an item to open it. Right-click it to preview it, open it with another app, share, copy or reveal it. All but the preview take all selected items at once. The menu also brings back what last left the drawer and adds files from the clipboard.

The drawer keeps paths, not copies, and forgets them when Seek quits. It closes by itself when empty. Items that were renamed, moved or ejected with their drive are gone from it the next time it opens. It only takes files that are already on disk, not images dragged from a web page or attachments that an app has yet to write.

## Settings

Open Seek and press ⌘, or edit `~/.config/seek/config.json` directly. **Show config.json** reveals the file in Finder. The app watches the file for changes and each SSH command reads it afresh. Reinstalling validates the file without replacing it. The installer creates a private file with no SSH targets on first use.

| JSON field | In Settings |
| --- | --- |
| `hotkey` | Record a shortcut in General to set the key code, modifier mask and label together. |
| `editor` | Choose the application for ⌘E. The file stores its bundle identifier. |
| `drawer` | Choose the screen edge for the file drawer or turn it off: `right` (if left out), `left` or `off`. |
| `drawer_hotkey` | Record the shortcut that shows or hides the drawer, ⌃⌥⌘D if left out. |
| `index_excludes` | Enter folders or patterns, one per line. Leaving Settings applies changes and queues a reindex. |
| `ssh` | Add or edit a profile in SSH Targets and click Save Target. Remove only deletes the profile. |

Keep the file private and owner-only (`chmod 600 ~/.config/seek/config.json`). Anyone who can edit it can change future credential destinations. Keep passwords, setup keys and codes out of this file. Search history, encrypted tokens, site bindings and counters stay separate.

Seek validates edits and writes the file atomically. If the file becomes invalid while Seek is running, the launcher keeps its last valid settings and reports the error. Fix the file before running SSH commands. If another editor changes the SSH targets during an edit, the pane preserves the draft and blocks saving. Copy anything you want to keep before clicking Reload.

## SSH access

Run `seek ssh --help` to list the configured profiles and aliases. In the panel, omit `seek` and press Return. `ssh <alias>` there also opens a shell on the host in Rio. From the command line, use OpenSSH for the shell or remote command once Seek has prepared access.

| Command | Behavior |
| --- | --- |
| `seek ssh status` | Check local certificates, when they expire, and control sockets. The CLI accepts `--json`. |
| `seek ssh <alias>` | Start a missing master and its gateway, or replace a certificate that is missing, expired or in the last twelfth of its lifetime (2 of 24 hours). |
| `seek ssh <profile>` | For a group, start its gateway and default hosts in order. |
| `seek ssh renew <profile>` | Explicitly replace a certificate even if it is valid. |
| `seek ssh verify <profile>` | Check the password field type and compare the local OTP with 1Password. This does not log in to the server. |
| `seek ssh allow <profile>` | Approve once to let Seek log in to this profile without asking again. |
| `seek ssh forget <profile>` | Delete the stored login, so that 1Password asks again. |

### Add an SSH target

1. Set up aliases in `~/.ssh/config`. Check them with `ssh -G <alias>` and verify the host keys independently. Seek uses the SSH username. The resolved hostname must be a subdomain of the profile's `domain`.
2. Enable [1Password CLI integration](https://www.1password.dev/cli/app-integration) at `/opt/homebrew/bin/op`. Enter the name of a login, like `Research`, to use its main password, or `ITEM/SECTION/FIELD` to select a custom field. Seek looks for it in every vault of all signed-in accounts, so it can move between them. If several logins share the name, Seek stops and lists where they are: rename one or enter its ID, which also works for names with a `/`. The verify command also expects a standard one-time password field on the login.
3. Use **Settings → SSH Targets** or add an object to the `ssh` array. If you have several 1Password accounts, set the optional `account` to the sign-in address of the one with the login (such as `my.1password.com`), so that only that one asks for approval. Choose a unique profile name and an issuer that identifies exactly one token in the encrypted authenticator, ignoring case. Use lowercase letters, digits, hyphens and underscores for names and aliases, starting with a letter or digit.
4. Check `seek ssh --help` and `seek ssh status --json`. To connect, run `seek ssh gpu && ssh -o BatchMode=yes gpu hostname`, substituting your alias. Stop on failure or denial.

Examples of both supported methods follow.

```json
[
  {
    "name": "research",
    "login": "Research",
    "issuer": "Research",
    "domain": "example.org",
    "access": { "master": { "port": 22, "hosts": ["gpu", "cpu"] } }
  },
  {
    "name": "office",
    "login": "Office",
    "account": "my.1password.com",
    "issuer": "Office",
    "domain": "example.net",
    "access": { "certificate": { "identity": "office-key", "endpoint": "https://ca.example.net/issue" } }
  }
]
```

**SSH masters.** Configure a distinct absolute ControlPath for each destination. The port must match the profile. Set `gateway` to an SSH alias if a jump host is required and configure that alias as ProxyJump for each internal host. Custom ProxyCommand routes are unsupported. Use `extra` for aliases that should only start individually. Seek uses OpenSSH askpass over a private socket for the password and OTP. Idle masters stay open for the `ControlPersist` time in your SSH configuration.

**SSH certificates.** Use `access.certificate` with an `identity` filename and an HTTPS `endpoint` under the profile's domain. The profile name is the SSH alias. Set `IdentityFile ~/.ssh/<identity>` and `IdentitiesOnly yes`. This method supports services that accept the password followed by the OTP via HTTP Basic authentication and return an unencrypted private key followed by an OpenSSH user certificate. Seek checks the principal, validity dates and all three key files before replacement. Other authentication protocols require a new Swift implementation.

**Unattended logins.** By default 1Password approves every new master or certificate. If the site permits it, `seek ssh allow <profile>` stores the password, encrypted with the vault key, so that agents can connect while you are away.

- Anything running as you can then log in to that profile and, by changing your SSH configuration, obtain the password itself. `seek ssh forget <profile>` deletes the stored login but no copies, so change the password to revoke access fully.
- The stored login only works for the exact profile you approved. Changing or removing the profile in Settings deletes it, as does a refusal by the server, which avoids a lockout and shows a macOS notification. Run `allow` again afterwards. Before renaming or removing a profile in `config.json`, run `forget`.
- `seek ssh --help` marks these profiles `[unattended]` and `~/.config/seek/auth/unattended.log` records each login.
- A new Seek build can ask for Keychain access, which blocks unattended logins until you choose Always Allow.

Each request for credentials runs in a private terminal. 1Password controls approval and the authentication methods available on the Mac. Protect the SSH keys and control sockets while they grant access. A sandboxed agent needs access to 1Password, SSH sockets and the network.

## Authenticator and Brave

| Panel command | Behavior |
| --- | --- |
| `otp` or `otp list` | Approve with Touch ID to see account labels and stable token numbers. |
| `otp check` | Authenticate the vault and check each token without displaying credentials or labels. |
| `otp fill 3 login.example.org` | Request Touch ID to fill the paired field in Brave. Substitute your own token number and exact hostname. |

1. For a new vault, prepare a mode 0600 export containing one `otpauth://totp/` URI per line. Use `seek otp import <export-file>` to import and verify it. Import refuses to overwrite a vault. Only six-digit SHA-1 tokens with a 30-second period are supported.
2. To compare every byte with the original export, run `seek otp audit <export-file>`. Keep an independent recovery method and remove the plaintext export once verified. The encrypted file alone is insufficient to recover tokens.
3. For suggestions, enable Seek under System Settings → Privacy & Security → Device Control and Data Access (Accessibility on older macOS). If Seek is missing, use **+** and select `/Applications/Seek.app`. This grants broad control of other apps.
4. In Brave, focus the code field on the HTTPS login page. Click **Choose token…** and approve Touch ID to view unpaired accounts. On an already paired site, use **+** to add another account.
5. Check the exact hostname and selected account. Click **Pair & Fill** and approve that token and site with Touch ID. Keep Brave focused until the code arrives. **Cancel** or leaving the field closes the chooser. It also closes after 45 seconds.
6. On subsequent visits, click **Fill code** or press **⌃⌥O** when shown. Cycle through paired tokens with the arrows if more than one matches. Each fill needs Touch ID.

Seek compares the issuer (or the label before the colon when there is no issuer) with the hostname and common domain forms. For example, an issuer of `Example` can match `login.example.org`. A single match is preselected. Multiple matches appear first and require a choice. A suggested name cannot verify a site's identity. Only the exact approved hostname is saved. Each token can have one binding, and only the account owner should pair it. To pair without filling, run `seek otp bind 3 login.example.org` in the terminal.

To try the chooser, open Seek Settings (⌘,) → General → **Preview in Brave…**. For two minutes, Seek uses sample accounts, including one named after the site's domain. Preview never opens the vault, saves a pairing or fills a field. **Stop Preview** ends it early.

Seek looks for one editable field with a recognizable code label, placeholder or identifier. Separate boxes for each digit, embedded frames and combined password-and-code fields are unsupported. For a single field with an unrecognized label, use the panel command or let an authorized agent run `~/.local/bin/seek otp fill 3 login.example.org` in the background. macOS may require Accessibility access for the invoking app.

Seek rechecks the Brave executable, top-level page, exact hostname and focused field before setting its value directly. It never reads the field value or sends codes to the clipboard, search history or agent output. A site may display or submit the code automatically. Avoid reading or capturing the field after filling.

Each private `site-<number>.enc` file includes a SHA-256 digest of the token number and hostname for matching before Touch ID. Anyone who can read the file can test hostname guesses. Seek verifies an existing encrypted binding after approval before issuing a code. During first pairing it saves the binding after approval and a successful focus check, before waiting for a fresh code. If focus changes during the wait or Brave rejects the update, the pairing remains available for a retry.

The vault at `~/.config/seek/auth/authenticator.enc` uses P-256 ECIES and AES-GCM. Its private key remains in the login Keychain. Seek retains the original Keychain service identifier so existing vaults need no re-encryption. Touch ID protects inspection, pairing and browser filling in Seek. SSH uses 1Password approval unless you allowed unattended logins. SSH and Brave share one counter per token number, even after a profile rename. It records only the last time step used. A fresh code can take up to 30 seconds.

**Keychain prompts after an update.** Seek asks for Touch ID on each paired fill. macOS separately controls access to the `cluster-login local authenticator` item. With local signing, [Keychain can identify each build by its code hash](https://github.com/apple-oss-distributions/Security/blob/main/securityd/src/clientid.cpp#L1444-L1483), so the first use after an update can also request your Keychain password. [Always Allow](https://support.apple.com/en-gb/guide/mac-help/kychn002/26/mac/26) grants the requesting app ongoing access to that item. Check the app and item names before granting access. To test the current build without a website, run `seek otp check`. Existing site pairings survive updates.

## Tests

From the repository root on macOS, run `uv run --no-project pytest tests/test_seek.py -k 'authentication or auth_cli or ssh_profiles or ssh_askpass or ui_check_help_and_tab'`. These checks use a throwaway UI settings domain, public test vectors, a private terminal and disposable SSH keys.
