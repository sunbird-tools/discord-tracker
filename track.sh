#!/usr/bin/env bash
# Polls Discord Phoenix's desktop manifests and the Android tracker, posts each
# new build to $DISCORD_WEBHOOK_URL and rewrites state.json.
set -euo pipefail

STATE=${STATE:-state.json}
TRACKER=https://tracker.vendetta.rocks/tracker
MANIFEST=https://discord.com/api/updates/distributions/phoenix/manifests/latest
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

current='{}'
add() { current=$(jq -c --arg k "$1" --argjson v "$2" '.[$k] = $v' <<<"$current"); }

# ptb and stable answer 500 and linux arm64 answers 400 today; they are polled
# anyway so they show up once Discord starts serving them.
for channel in canary development ptb stable; do
   for platform in win osx linux; do
      for arch in x64 arm64; do
         if ! m=$(curl -fsS --retry 2 "$MANIFEST?channel=$channel&platform=$platform&arch=$arch" 2>/dev/null); then
            echo "desktop $channel $platform $arch: no manifest"
            continue
         fi
         url=$(jq -r .full.url <<<"$m")
         head=$(curl -fsSI --retry 2 "$url" | tr -d '\r') || head=
         size=$(awk -F': ' 'tolower($1) == "content-length" { print $2 }' <<<"$head" | tail -1)
         modified=$(awk -F': ' 'tolower($1) == "last-modified" { print $2 }' <<<"$head" | tail -1)
         add "desktop/$channel/$platform/$arch" "$(jq -c --arg c "$channel" --arg p "$platform" \
            --arg a "$arch" --arg size "$size" --arg modified "$modified" '{
            kind: "desktop", channel: $c, platform: $p, arch: $a,
            version: (.full.host_version | map(tostring) | join(".")),
            url: .full.url, sha256: .full.package_sha256,
            size: ($size | tonumber? // null),
            uploaded: (if $modified == "" then null else $modified end),
            deltas_from: [.deltas[]? | .host_version | map(tostring) | join(".")],
            modules: (.modules // {} | keys),
            required_modules: (.required_modules // [])
         }' <<<"$m")"
      done
   done
done

if index=$(curl -fsS --retry 2 "$TRACKER/index"); then
   for channel in $(jq -r '.latest | keys[]' <<<"$index"); do
      code=$(jq -r --arg c "$channel" '.latest[$c]' <<<"$index")
      # Range-read one byte through the Play redirect to learn the base split's size.
      size=$(curl -fsSL --retry 2 -r 0-0 -D - -o /dev/null "$TRACKER/download/$code/base" \
         | tr -d '\r' | awk -F/ 'tolower($0) ~ /^content-range:/ { print $NF }' | tail -1) || size=
      add "android/$channel" "$(jq -nc --arg c "$channel" --argjson code "$code" --arg size "$size" \
         --arg url "$TRACKER/download/$code/" '{
         kind: "android", channel: $c, version_code: $code,
         version: "\($code / 1000 | floor).\($code % 100)",
         base_size: ($size | tonumber? // null),
         splits_url: $url
      }')"
   done
else
   echo "android tracker: index unavailable"
fi

if [ "$current" = '{}' ]; then
   echo "::error::every source failed"
   exit 1
fi

post() {
   if [ -z "${DISCORD_WEBHOOK_URL:-}" ]; then
      echo "DISCORD_WEBHOOK_URL is empty, not posting"
      return 0
   fi
   local attempt code
   for attempt in 1 2 3 4 5; do
      code=$(curl -sS -o "$tmp/resp" -w '%{http_code}' -H 'Content-Type: application/json' \
         --data-binary @- "$DISCORD_WEBHOOK_URL" <<<"$1") || code=000
      case $code in
         2??) return 0 ;;
         429)
            wait=$(jq -r '.retry_after // 1' "$tmp/resp" 2>/dev/null || echo 1)
            echo "webhook rate limited, sleeping ${wait}s"
            sleep "$wait"
            ;;
         *)
            echo "webhook returned $code: $(head -c 300 "$tmp/resp" 2>/dev/null)"
            return 1
            ;;
      esac
   done
   return 1
}

old=$(cat "$STATE" 2>/dev/null || echo '{}')

if [ "$(jq length <<<"$old")" = 0 ]; then
   echo "seeding state with $(jq length <<<"$current") builds"
   post "$(jq -c '{embeds: [{
      title: "Discord tracker started",
      description: (to_entries | map("`\(.key)` \(.value.version)" +
         (if .value.version_code then " (\(.value.version_code))" else "" end)) | join("\n")),
      color: 5793266
   }]}' <<<"$current")" || echo "::warning::summary post failed"
   jq . <<<"$current" >"$STATE"
   exit 0
fi

# One message per channel and version, with one embed per platform and arch.
groups=$(jq -c --argjson old "$old" '[to_entries[]
   | select(($old[.key] // {} | [.version, .sha256, .version_code]) != (.value | [.version, .sha256, .version_code]))
   | .value.previous = $old[.key].version]
   | group_by(.value | [.kind, .channel, .version])' <<<"$current")
echo "$(jq length <<<"$groups") new builds"

state=$old
for i in $(seq 0 $(($(jq length <<<"$groups") - 1))); do
   group=$(jq -c ".[$i]" <<<"$groups")
   payload=$(jq -c '
      def mb: "\(. / 1048576 * 100 | round / 100) MB (\(.) bytes)";
      def show: if type == "array" then join(", ") else tostring end;
      (.[0].value) as $b | {
      content: "New Phoenix \($b.kind) build: \($b.channel) \($b.version)",
      embeds: [.[] | .key as $k | .value | {
         title: $k,
         url: (.url // .splits_url),
         color: (if .kind == "android" then 3066993 else 5793266 end),
         fields: [to_entries[]
            | select(.key != "kind" and .value != null and .value != [] and .value != "")
            | {name: .key, value: (if (.key | endswith("size")) then (.value | mb) else (.value | show) end)[:1024],
               inline: ((.value | show | length) < 40)}]
      }]}' <<<"$group")
   if post "$payload"; then
      state=$(jq -c --argjson g "$group" '. + ($g | map(.value |= del(.previous)) | from_entries)' <<<"$state")
   else
      echo "::warning::posting $(jq -r '.[0].key' <<<"$group") failed, retrying next run"
   fi
done
jq . <<<"$state" >"$STATE"
