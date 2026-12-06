# discord-tracker

Watches for new Discord Phoenix builds every 15 minutes and posts each one to a Discord webhook.

It tracks:

- Desktop Phoenix from `https://discord.com/api/updates/distributions/phoenix/manifests/latest` for every channel (`canary`, `development`, `ptb`, `stable`), platform (`win`, `osx`, `linux`) and arch (`x64`, `arm64`) that returns a manifest: version, package URL, SHA-256, size and upload time of the full distro, and the versions it has deltas from.
- Android Discord from `https://tracker.vendetta.rocks/tracker/index` for every channel the index lists (alpha, beta, stable): version code, the version name derived from it, base split size and the splits download URL.

`track.sh` compares what it finds with `state.json`, posts one message per new channel and version (one embed per platform and arch), and the workflow commits the updated `state.json`. The first run posts a single summary instead of one message per build.

When there are new builds, the workflow builds `sigscan` from [sunbird](https://github.com/sunbird-tools/sunbird)'s `main` and runs `sigscan check` on each one: the Windows exe, the macOS app binary and the Linux binary from the full distro (after checking its SHA-256 against the manifest), and `liblibdiscord_wasm_host.so` from the Android arm64 and arm32 splits. The result goes in the embed's `sigscan` field and the full output in the run log. Binaries only live on the runner for the check; nothing is uploaded or committed.

## Setup

Create a webhook in the target channel (Channel settings, Integrations, Webhooks), then add its URL as a repository secret:

```sh
gh secret set DISCORD_WEBHOOK_URL -R sunbird-tools/discord-tracker
```

Without the secret the workflow still updates `state.json` but posts nothing. Run it by hand with `gh workflow run track.yml -R sunbird-tools/discord-tracker`.

## Re-checking

After fixing a locator, re-run the checks on builds the tracker has already seen:

```sh
gh workflow run track.yml -R sunbird-tools/discord-tracker -f recheck=all
gh workflow run track.yml -R sunbird-tools/discord-tracker -f recheck=desktop/development -f ref=310
```

`recheck` is `all` or a state key prefix (`desktop/canary`, `desktop/development/win`, `android/alpha`). `ref` picks the sunbird code sigscan is built from: `main` by default, any branch, tag or sha on GitHub, or a Gerrit change number (its latest patchset) or `refs/changes/..` ref fetched from review.sunbird.tools. Results post as "Recheck of ..." with the sunbird ref and commit. An unmerged change runs its code in this workflow with the webhook secret, so read it before passing its number.
