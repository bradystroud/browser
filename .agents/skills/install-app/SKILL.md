---
name: install-app
description: Build the browser and update the local /Applications/Browser.app installation. Use when Brady types /install-app, or says "ship it", "update my install", or wants the installed app refreshed with the latest code.
---

# Install app: build → install → relaunch

Update Brady's local installation at /Applications/Browser.app from the current working tree.

0. **Pull first.** `but pull` before building, never after. A build from a tree behind origin/main removes whatever already landed from Brady's installed app (this is how the profile pill and Touch ID passkeys vanished after a ship). `scripts/install.sh` refuses such a build; never pass `BRW_ALLOW_STALE_SHIP=1` to get around it. If the pull leaves conflicts, stop and resolve them (or ask) before building.
1. **Build.** `./scripts/build.sh` from the repo root. On failure: stop, show the last ~20 lines of build output, do not touch the installed app.
2. **Install.** `./scripts/install.sh` — this quits any running Browser instance first (required: two instances must never share `root_cache_path`), copies the built app to /Applications with `ditto`, and re-registers it with Launch Services (keeps default-browser eligibility).
3. **Relaunch.** `open /Applications/Browser.app`, then confirm the process is up (`pgrep -f Applications/Browser.app`). Profiles/settings/history are safe — all state lives in `~/Library/Application Support/Browser/`, which install never touches.
4. **Say what shipped.** Print `git log --oneline -8` and one line per user-visible change since the last ship. If any just-shipped change has an unverified Test/Expect/Report hand-off (check the recent commits' messages and the beads issues they name), surface that checklist now — shipping is when Brady can actually run it.

Ship from the current tree even if it has uncommitted work — that's usually the point (testing in-flight changes). Mention in the report if the shipped build includes uncommitted files.
