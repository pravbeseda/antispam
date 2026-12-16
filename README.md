# Antispam

An Apple Mail extension for macOS that classifies every newly received message, in every Mail account, with [TypeSafe Jev](https://typesafe.ai) and acts on the result.

| Jev category | Confidence ≥ threshold | Below threshold |
|--------------|------------------------|-----------------|
| `spam`, `phishing` | moved to Junk | yellow background and gray flag, stays in Inbox |
| `promo` | purple flag | no action |
| `legit` | no action | no action |

The threshold defaults to 0.9. On any error — no API key, network failure, unexpected response — the message is left untouched.

Every 30 minutes, while Mail is running, it also looks for good mail that a server or Mail itself put into Junk: `legit` with confidence ≥ threshold goes back to the Inbox. See [Junk review](#junk-review).

## Requirements

- macOS 14 or later
- Xcode with an Apple Development certificate (a free Personal Team is enough)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- A TypeSafe Jev API key

## Install

1. Put your team ID into `Config/Local.xcconfig` (git-ignored):

   ```
   DEVELOPMENT_TEAM = <your team id>
   ```

2. Build and install:

   ```sh
   scripts/install.sh
   ```

   It builds a Release copy into `/Applications/Antispam.app`, unregisters other copies of the extension (two registered copies make Mail fail with PlugInKit error 16) and installs the LaunchAgents for the watchdog and the junk review.

3. Quit and reopen Mail, then enable Antispam in Mail → Settings → Extensions.
4. Open Antispam, paste the API key, set the threshold, press **Save** and **Test connection**.
5. Allow Antispam to control Mail when macOS asks; the junk review needs it.

The app shows the latest 200 decisions about new mail and all decisions of the junk review. They also go to the system log:

```sh
log show --last 1h --predicate 'subsystem == "com.kalugaman.antispam"'
```

## Junk review

The review only lists what it would move until **Move good mail from Junk to Inbox** is turned on in the app. The list is under **Junk review** in the decisions table, as `suggestInbox`; turning the option on moves those messages at the next run.

- Every message is judged once.
- After a move the review checks that the message stayed in the Inbox, a minute later and again in the next run: Gmail tends to leave it in All Mail instead, and then the review moves it again from there. Until that is confirmed, the table shows `movingToInbox`. If you archive such a Gmail message yourself before the next run, it comes back to the Inbox once.
- Put a moved message back into Junk and it stays there, together with all other mail from its sender; the table shows it as `keepInJunk`. To start over, delete `junk-ledger.json` from the App Group container (`~/Library/Group Containers/<team id>.com.kalugaman.antispam/`): all of Junk is judged again and the rejected senders are forgotten.
- Mail that the extension already saw on arrival is skipped: if it is in Junk now, you or the extension put it there. MailKit does not say which account a message came to, so this also skips a copy in the Junk of another account.
- `promo` and anything below the threshold stays in Junk.

Run it by hand:

```sh
/Applications/Antispam.app/Contents/MacOS/Antispam --review-junk
```

## Versions

After a merge to `main`, the Release workflow tags the head of `main` with the next patch version (`v0.1.0`, `v0.1.1`, …) and publishes a GitHub release with notes from the pull requests merged since the previous one. Merges that land while a release is running share the next one, so not every merge commit gets its own tag. For a minor or major bump, publish the release by hand before the next merge:

```sh
gh release create v0.2.0 --target main --generate-notes
```

`install.sh` builds the version from `git describe`, so pull before installing. A build off a tag shows its distance from it, e.g. `0.1.3-2-gabc1234`, or `-dirty` with uncommitted changes.

The app shows its own version next to the version of the extension Mail last ran. Mail keeps the old extension loaded after a reinstall until it is reopened; the line turns orange until Mail checks a message with the new one.

## Watchdog

`scripts/doctor.sh` checks that filtering works: Mail can reach the extension, the extension has not crashed, the latest Jev check and junk review succeeded, the app is in `/Applications`, and Mail runs the installed version.

```sh
scripts/doctor.sh --since 6h
```

`install.sh` runs it with `--notify` every 30 minutes and posts a notification when it finds a problem. Output goes to `~/Library/Logs/Antispam/watchdog.log`.

## Development

```sh
xcodegen generate                              # creates Antispam.xcodeproj from project.yml
swift test --package-path Packages/AntispamCore
```

Debug builds use their own bundle ID (`com.kalugaman.antispam.debug`), so they do not compete with the installed extension in Mail.

| Path | Contents |
|------|----------|
| `project.yml` | XcodeGen spec: host app and Mail extension |
| `App/` | SwiftUI host app: API key, threshold, decisions table; junk review through Mail's scripting interface |
| `MailExtension/` | `MEMessageActionHandler` that turns a Jev answer into a Mail action |
| `Shared/` | settings shared through the App Group |
| `Packages/AntispamCore/` | pure logic: MIME parser, Jev client, spam policy, junk review, decision log |
| `scripts/` | install, watchdog, icon rendering |

## Limitations

- Only newly received messages and Junk are checked, not other existing mail.
- A message you put into Junk on another device before Mail on this Mac received it can be moved back once.
- Key headers, up to 8000 characters of plain-text body and link domains of every checked message, Junk included, are sent to TypeSafe servers.
- The API key is stored in plain text in the App Group container.
- Jev is less accurate on Russian than on English.
- A Personal Team build stops working when the development certificate expires; rerun `scripts/install.sh` after renewing it.
