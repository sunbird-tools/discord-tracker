#!/usr/bin/env bash
# Tracks Discord Phoenix builds in two steps:
#   track.sh       polls the sources into $CURRENT and writes `new=<count>` to $GITHUB_OUTPUT
#   track.sh post  runs `sigscan check` on new builds when $SIGSCAN is set, posts them to
#                  $DISCORD_WEBHOOK_URL and rewrites $STATE
set -euo pipefail

STATE=${STATE:-state.json}
CURRENT=${CURRENT:-${RUNNER_TEMP:-/tmp}/current.json}
TRACKER=https://tracker.vendetta.rocks/tracker
MANIFEST=https://discord.com/api/updates/distributions/phoenix/manifests/latest
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

old=$(cat "$STATE" 2>/dev/null || echo '{}')

# Entries whose version or hash differ from the state, grouped by channel and version.
groups() {
   jq -c --argjson old "$old" '[to_entries[]
      | select(($old[.key] // {} | [.version, .sha256, .version_code]) != (.value | [.version, .sha256, .version_code]))
      | .value.previous = $old[.key].version]
      | group_by(.value | [.kind, .channel, .version])' "$CURRENT"
}

fetch() {
   local current='{}' channel platform arch m url head size modified index code
   add() { current=$(jq -c --arg k "$1" --argjson v "$2" '.[$k] = $v' <<<"$current"); }

   # ptb and stable answer 500 and linux arm64 answers 400 today; they are polled
   # anyway so they show up once Discord serves them.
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
   jq . <<<"$current" >"$CURRENT"
   local new=0
   [ "$(jq length <<<"$old")" = 0 ] || new=$(groups | jq length)
   echo "$new new builds"
   [ -z "${GITHUB_OUTPUT:-}" ] || echo "new=$new" >>"$GITHUB_OUTPUT"
}

# Prints one line summarising `sigscan check` on every binary of a build. Binaries
# are downloaded into $tmp and deleted right after, nothing is kept or uploaded.
check() {
   local build=$1 bin=$tmp/bin out=$tmp/sigscan line="" name file pattern abi
   rm -rf "$bin" && mkdir -p "$bin"
   local -a files=()
   case $(jq -r .kind <<<"$build") in
      desktop)
         case $(jq -r .platform <<<"$build") in
            win) pattern='files/Discord*.exe' ;;
            osx) pattern='files/*.app/Contents/MacOS/*' ;;
            linux) pattern='files/bin/discord-phoenix' ;;
         esac
         curl -fsSL --retry 2 -o "$tmp/pkg" "$(jq -r .url <<<"$build")" || { echo "download failed"; return; }
         if [ "$(sha256sum "$tmp/pkg" | cut -d' ' -f1)" != "$(jq -r .sha256 <<<"$build")" ]; then
            rm -f "$tmp/pkg"
            echo "package sha256 does not match the manifest"
            return
         fi
         brotli -dc "$tmp/pkg" | tar -x -C "$bin" --wildcards "$pattern" 2>/dev/null || true
         rm -f "$tmp/pkg"
         # The executable is the largest match (the .app's MacOS folder can hold helpers).
         file=$(find "$bin" -type f -printf '%s\t%p\n' | sort -n | tail -1 | cut -f2)
         [ -n "$file" ] || { echo "no executable matching $pattern"; return; }
         files=("$(jq -r '"\(.platform) \(.arch)"' <<<"$build")=$file")
         ;;
      android)
         for abi in arm64_v8a armeabi_v7a; do
            if curl -fsSL --retry 2 -o "$tmp/split.apk" "$(jq -r .splits_url <<<"$build")config.$abi" \
               && unzip -p "$tmp/split.apk" "lib/${abi/_/-}/liblibdiscord_wasm_host.so" >"$bin/$abi.so" 2>/dev/null; then
               files+=("$abi=$bin/$abi.so")
            else
               line+="$abi: no liblibdiscord_wasm_host.so; "
            fi
            rm -f "$tmp/split.apk"
         done
         ;;
   esac
   for entry in "${files[@]}"; do
      name=${entry%%=*}
      file=${entry#*=}
      "$SIGSCAN" "$file" check >"$out" 2>&1 || true
      echo "::group::sigscan $(jq -r '"\(.kind) \(.channel) \(.version)"' <<<"$build") $name" >&2
      cat "$out" >&2
      echo "::endgroup::" >&2
      local ok miss
      ok=$(grep -c '^ok ' "$out" || true)
      miss=$(awk '/^MISS / { n = substr($0, 7, 20); sub(/ +$/, "", n); print n }' "$out" | paste -sd, -)
      if [ -n "$miss" ]; then
         line+="$name: MISS $miss ($ok ok); "
      elif [ "$ok" -gt 0 ]; then
         line+="$name: pass ($ok locators); "
      else
         line+="$name: failed: $(tail -1 "$out" | cut -c1-200); "
      fi
   done
   rm -rf "$bin"
   echo "${line%; }"
}

post() {
   if [ -z "${DISCORD_WEBHOOK_URL:-}" ]; then
      echo "DISCORD_WEBHOOK_URL is empty, not posting"
      return 0
   fi
   local attempt code wait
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

publish() {
   if [ "$(jq length <<<"$old")" = 0 ]; then
      echo "seeding state with $(jq length "$CURRENT") builds"
      post "$(jq -c '{embeds: [{
         title: "Discord tracker started",
         description: (to_entries | map("`\(.key)` \(.value.version)" +
            (if .value.version_code then " (\(.value.version_code))" else "" end)) | join("\n")),
         color: 5793266
      }]}' "$CURRENT")" || echo "::warning::summary post failed"
      cp "$CURRENT" "$STATE"
      return
   fi

   # One message per channel and version, with one embed per platform and arch.
   local groups group payload i j build result
   groups=$(groups)
   echo "$(jq length <<<"$groups") new builds"
   state=$old
   for ((i = 0; i < $(jq length <<<"$groups"); i++)); do
      group=$(jq -c ".[$i]" <<<"$groups")
      if [ -n "${SIGSCAN:-}" ]; then
         for ((j = 0; j < $(jq length <<<"$group"); j++)); do
            build=$(jq -c ".[$j].value" <<<"$group")
            result=$(check "$build")
            echo "$(jq -r ".[$j].key" <<<"$group"): $result"
            group=$(jq -c --argjson j "$j" --arg r "$result" '.[$j].value.sigscan = $r' <<<"$group")
         done
      fi
      payload=$(jq -c '
         def mb: "\(. / 1048576 * 100 | round / 100) MB (\(.) bytes)";
         def show: if type == "array" then join(", ") else tostring end;
         (.[0].value) as $b | {
         content: "New Phoenix \($b.kind) build: \($b.channel) \($b.version)",
         embeds: [.[] | .key as $k | .value | {
            title: $k,
            url: (.url // .splits_url),
            color: (if (.sigscan // "") | test("MISS|fail|no |not ") then 15548997
               elif .kind == "android" then 3066993 else 5793266 end),
            fields: [to_entries[]
               | select(.key != "kind" and .value != null and .value != [] and .value != "")
               | {name: .key, value: (if (.key | endswith("size")) then (.value | mb) else (.value | show) end)[:1024],
                  inline: ((.value | show | length) < 40)}]
         }]}' <<<"$group")
      if post "$payload"; then
         state=$(jq -c --argjson g "$group" '. + ($g | map(.value |= del(.previous, .sigscan)) | from_entries)' <<<"$state")
      else
         echo "::warning::posting $(jq -r '.[0].key' <<<"$group") failed, retrying next run"
      fi
   done
   jq . <<<"$state" >"$STATE"
}

case ${1:-} in
   post) publish ;;
   *) fetch ;;
esac
