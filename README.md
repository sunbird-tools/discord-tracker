# discord-tracker

Watches for new Discord Phoenix builds every 15 minutes and posts each one to a Discord webhook.

It tracks:

- Desktop Phoenix from `https://discord.com/api/updates/distributions/phoenix/manifests/latest` for every channel (`canary`, `development`, `ptb`, `stable`), platform (`win`, `osx`, `linux`) and arch (`x64`, `arm64`) that returns a manifest: version, package URL, SHA-256, size and upload time of the full distro, and the versions it has deltas from.
- Android Discord from `https://tracker.vendetta.rocks/tracker/index` for every channel the index lists (alpha, beta, stable): version code, the version name derived from it, base split size and the splits download URL.

`track.sh` compares what it finds with `state.json`, posts one message per new channel and version (one embed per platform and arch), and the workflow commits the updated `state.json`. The first run posts a single summary instead of one message per build.

## Setup

Create a webhook in the target channel (Channel settings, Integrations, Webhooks), then add its URL as a repository secret:

```sh
gh secret set DISCORD_WEBHOOK_URL -R sunbird-tools/discord-tracker
```

Without the secret the workflow still updates `state.json` but posts nothing. Run it by hand with `gh workflow run track.yml -R sunbird-tools/discord-tracker`.
