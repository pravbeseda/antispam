# MailKit anti-spam extension powered by Jev

Apple Mail extension (macOS) that classifies every incoming message in all Mail accounts with TypeSafe Jev and moves confident spam to Junk.

## Decisions

| # | Topic | Decision |
|---|-------|----------|
| 1 | Signing | Personal use, free Apple ID (Personal Team), Apple Development certificate |
| 2 | Action | `spam`/`phishing` with confidence ≥ threshold (default 0.9) → Junk; below threshold → yellow background and gray flag, stays in Inbox; `promo` with confidence ≥ threshold → purple flag |
| 3 | Categories | One Jev `choice`: `spam` / `phishing` / `promo` / `legit`; `legit` and `promo` below threshold → no action |
| 4 | Payload | Key headers (`From`, `Reply-To`, `Return-Path`, `To`, `Subject`, `Date`, `List-Unsubscribe`, `Authentication-Results`) + plain-text body truncated to 8000 chars + link domains; no attachments |
| 5 | Project | XcodeGen `project.yml` (`.xcodeproj` not committed) + local Swift package `AntispamCore` |

Routine defaults: deployment target macOS 14; model pinned to `jev-1.13.0` (thresholds are calibrated per model); request timeout 10 s; on any error the message is left untouched (fail open).

## Layout

```
project.yml                 # XcodeGen: host app + Mail extension
App/                        # SwiftUI host app: API key, threshold, "Test connection"
MailExtension/              # MEExtension + MEMessageActionHandler
Packages/AntispamCore/      # pure logic, tested with `swift test`
  MIME/                     # header + multipart parser, decoders
  Jev/                      # request builder, HTTP client, response model
  Policy/                   # (category, confidence, threshold) -> action
  Log/                      # last 200 decisions as JSON in the App Group
```

## Steps

1. **Scaffold** — `git init`, `.gitignore`, `brew install xcodegen`, `project.yml` with both targets; `DEVELOPMENT_TEAM` goes into git-ignored `Config/Local.xcconfig`.
   Verify: `xcodegen generate && xcodebuild build` succeeds; the extension shows up in Mail → Settings → Extensions.
2. **Spike: shared storage under Personal Team** — team-prefixed App Group for settings and the API key (`Shared/SharedSettings.swift`). The key was first kept in a shared keychain group, which needs the `keychain-access-groups` entitlement and therefore an embedded provisioning profile (otherwise `-34018`); Personal Team profiles expire after 7 days, and the item was unreadable while the screen was locked, when Mail still fetches mail. The App Group needs no profile, so builds are only bound by the development certificate (expires 2027-10-05).
   Verify: value written by the app is read by the extension (os_log). If Personal Team blocks it, stop and choose a fallback.
3. **MIME parser (TDD)** — header unfolding, RFC 2047 encoded words, multipart walk, base64 / quoted-printable, charsets `utf-8`, `windows-1251`, `koi8-r`, HTML → text, link domains. Inline message fixtures.
   Verify: `swift test` green.
4. **Jev client (TDD)** — state builder (headers + body ≤ 8000 chars + domains), `choice` question with 4 options, `POST https://api.typesafe.ai/v1/systemone` with Bearer key, parse answer + confidence, non-200 → `JevError.http(status:)`.
   Verify: `swift test` green with an injected transport closure.
5. **Decision policy (TDD)** — `spam|phishing` & confidence ≥ threshold → `moveToJunk`; `spam|phishing` below threshold → yellow background + gray flag; `promo` & confidence ≥ threshold → purple flag; otherwise / on error → no action.
   Verify: `swift test` green.
6. **MailKit handler** — `decideAction(for:)`: `rawData == nil` → `.invokeAgainWithBody`; otherwise parse → Jev → policy → `MEMessageActionDecision`; log category and confidence.
   Verify: build succeeds; handler logs a decision for a test message.
7. **Host app UI** — API key field (App Group), threshold slider (default 0.9), "Test connection" button.
   Verify: key saved and connection test passes against the real API.
7a. **Decision log** — every decision goes to the system log at `notice` level with sender and subject, and to `decisions.json` in the App Group (newest 200); the app shows them in a table refreshed every 5 s.
   Verify: `swift test` green; a received message appears in the table and in `log show --predicate 'subsystem == "com.kalugaman.antispam"'`.
8. **End-to-end check** — send obvious spam, phishing, a newsletter and a normal email to a real account; then review ~20 real Russian messages.
   Verify: spam lands in Junk, newsletter and normal mail untouched; note Russian accuracy.

9. **Install** — `scripts/install.sh` builds Release, unregisters development builds (two registered copies make Mail fail with PlugInKit error 16), installs `/Applications/Antispam.app`. App icon source: `Design/AppIcon.svg`, rendered by `scripts/render-icon.swift`.
   Verify: `pluginkit -m -v -i com.kalugaman.antispam.mail-extension` lists only the `/Applications` copy; after restarting Mail a new message appears in the decisions table.

10. **Watchdog** — `scripts/doctor.sh` reports: Mail cannot reach the extension, extension crash reports, a failed latest decision (Jev error, missing key), the app missing from `/Applications`. Failures superseded by a later successful decision are ignored. `install.sh` installs a LaunchAgent that runs it with `--notify` at load and every 30 minutes (output in `~/Library/Logs/Antispam/watchdog.log`).
   Verify: `scripts/doctor.sh --since 3h` finds the 10:24 crash; the agent's first run exits 0.

11. **Junk review** — `Antispam --review-junk`, started by a LaunchAgent every 30 minutes, reads Junk of all accounts through Mail's scripting interface (MailKit cannot reach existing mail or move to the Inbox) and moves `legit` with confidence ≥ threshold to the Inbox of the same account. Each message is judged once per account, which `junk-ledger.json` in the App Group remembers without a limit; mail the extension saw on arrival (`seen-messages.json`) is skipped. A moved message found in Junk again means the user rejected its sender, whose mail is then left in Junk. Until the option is turned on in the app, good mail is only listed.
   Mail takes a message out of Gmail's Junk by copying it to All Mail and adding the Inbox label; Gmail answers OK but ignores the label of a fresh copy, so the message drops out of the Inbox at the next sync. The review therefore syncs after moving, repeats a lost move from All Mail, and confirms a move only in the next run, since Mail does not report when it has synced.
   Verify: `swift test` green; a run with the option off lists suggestions and moves nothing; with it on, the listed messages land in the Inbox.

## Risks

- The API key is stored in plain text in the App Group container; revoke it in the TypeSafe console if it leaks.
- The development certificate expires 2027-10-05; rebuild with `scripts/install.sh` after renewing it.
- Jev accuracy on Russian is lower than on English (vendor docs); step 8 measures it.
- Every incoming message leaves the Mac for TypeSafe servers; zero data retention is enterprise-only.
- `MEMessageActionHandler` runs on newly received messages only, not on existing mail; only Junk is reviewed separately.
- Phishing that Jev takes for `legit` is moved from Junk to the Inbox.

## Out of scope

Sender allow/block lists, learning from user corrections (except the senders rejected in the junk review), distribution (Developer ID / App Store), IMAP daemon.
