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
# $RECHECK ("all" or a key prefix like desktop/development) picks seen builds instead.
groups() {
   jq -c --argjson old "$old" --arg re "${RECHECK:-}" '[to_entries[]
      | if $re != "" then select($re == "all" or (.key | startswith($re)))
        else select(($old[.key] // {} | [.version, .sha256, .version_code]) != (.value | [.version, .sha256, .version_code]))
           | .value.previous = $old[.key].version end]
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

# Prints a JSON array with one {name, ok, missed} or {name, error} per binary of a
# build. Binaries are downloaded into $tmp and deleted right after, nothing is kept.
check() {
   local build=$1 bin=$tmp/bin out=$tmp/sigscan name file pattern abi lib
   local -a files=() results=()
   fail() { results+=("$(jq -nc --arg n "$1" --arg e "$2" '{name: $n, error: $e}')"); }
   rm -rf "$bin" && mkdir -p "$bin"
   case $(jq -r .kind <<<"$build") in
      desktop)
         name=$(jq -r '"\(.platform) \(.arch)"' <<<"$build")
         case $(jq -r .platform <<<"$build") in
            win) pattern='files/Discord*.exe' ;;
            osx) pattern='files/*.app/Contents/MacOS/*' ;;
            linux) pattern='files/bin/discord-phoenix' ;;
         esac
         if ! curl -fsSL --retry 2 -o "$tmp/pkg" "$(jq -r .url <<<"$build")"; then
            fail "$name" "download failed"
         elif [ "$(sha256sum "$tmp/pkg" | cut -d' ' -f1)" != "$(jq -r .sha256 <<<"$build")" ]; then
            fail "$name" "package sha256 does not match the manifest"
         else
            brotli -dc "$tmp/pkg" | tar -x -C "$bin" --wildcards "$pattern" 2>/dev/null || true
            # The executable is the largest match (helpers sit beside it).
            file=$(find "$bin" -type f -printf '%s\t%p\n' | sort -n | tail -1 | cut -f2)
            if [ -n "$file" ]; then files+=("$name=$file"); else fail "$name" "no executable matching $pattern"; fi
         fi
         rm -f "$tmp/pkg"
         ;;
      android)
         # 358207 moved most of the host into libapp.so, so both libraries are checked.
         for abi in arm64_v8a armeabi_v7a; do
            if ! curl -fsSL --retry 2 -o "$tmp/split.apk" "$(jq -r .splits_url <<<"$build")config.$abi"; then
               fail "$abi" "split download failed"
               continue
            fi
            for lib in liblibdiscord_wasm_host.so libapp.so; do
               if unzip -p "$tmp/split.apk" "lib/${abi/_/-}/$lib" >"$bin/$abi-$lib" 2>/dev/null; then
                  files+=("$abi $lib=$bin/$abi-$lib")
               elif [ "$lib" = liblibdiscord_wasm_host.so ]; then
                  fail "$abi $lib" "not in the split"
               fi
            done
            rm -f "$tmp/split.apk"
         done
         ;;
   esac
   for entry in "${files[@]}"; do
      name=${entry%%=*}
      file=${entry#*=}
      "$SIGSCAN" "$file" check >"$out" 2>&1 || true
      rm -f "$file"
      echo "::group::sigscan $(jq -r '"\(.kind) \(.channel) \(.version)"' <<<"$build") $name" >&2
      cat "$out" >&2
      echo "::endgroup::" >&2
      results+=("$(jq -Rnc --arg n "$name" '[inputs] as $l
         | ($l | map(select(startswith("ok "))) | length) as $ok
         | ($l | map(select(startswith("MISS ")) | .[6:26] | sub(" +$"; ""))) as $missed
         | if $ok + ($missed | length) == 0 then {name: $n, error: ($l | last // "no output")[:200]}
           else {name: $n, ok: $ok, missed: $missed} end' <"$out")")
   done
   rm -rf "$bin"
   if [ ${#results[@]} -eq 0 ]; then echo '[]'; else printf '%s\n' "${results[@]}" | jq -sc .; fi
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
            echo "$(jq -r ".[$j].key" <<<"$group"): $(jq -c 'map({name, ok, missed: (.missed | length?), error})' <<<"$result")"
            group=$(jq -c --argjson j "$j" --argjson r "$result" '.[$j].value.sigscan = $r' <<<"$group")
         done
      fi
      # Discord caps a message's embeds at 6000 characters in total, so each
      # sigscan field is cut to 350 and the run log holds the full output.
      payload=$(jq -c --arg log "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
         --arg re "${RECHECK:-}" --arg rev "${SUNBIRD_REV:-main}" '
         def mb: "\(. / 1048576 * 100 | round / 100) MB (\(.) bytes)";
         def show: if type == "array" then join(", ") else tostring end;
         def cut($n): if length > $n then .[:$n - 1] + "…" else . end;
         def bad: any(.sigscan[]?; .error or (.missed // [] | length) > 0);
         (.[0].value) as $b
         | [.[].value.sigscan[]?] as $all
         | ($all | map(.ok // 0) | add // 0) as $ok
         | ($all | map(.missed // [] | length) | add // 0) as $missed
         | ($all | map(select(.error)) | length) as $errors
         | {
         content: ((if $re != "" then "Recheck of Phoenix" else "New Phoenix" end)
            + " \($b.kind) build: \($b.channel) \($b.version)"
            + if $all == [] then "" else
               "\nsigscan from sunbird \($rev): \($missed) missed, \($ok) ok across \($all | length) binaries"
               + (if $errors > 0 then ", \($errors) not checked" else "" end)
               + " ([log](<\($log)>))" end),
         embeds: [.[] | .key as $k | .value | {
            title: $k,
            url: (.url // .splits_url),
            color: (if bad then 15548997 elif .kind == "android" then 3066993 else 5793266 end),
            fields: ([to_entries[]
               | select(.key != "kind" and .key != "sigscan" and .value != null and .value != [] and .value != "")
               | {name: .key, value: (if (.key | endswith("size")) then (.value | mb) else (.value | show) end)[:1024],
                  inline: ((.value | show | length) < 40)}]
               + [.sigscan[]? | {name: "sigscan \(.name)", value: (
                  if .error then "not checked: \(.error)"
                  elif .missed == [] then "\(.ok)/\(.ok) ok"
                  else "\(.ok)/\(.ok + (.missed | length)) ok, \(.missed | length) missed: \(.missed | join(", "))" end
                  | cut(350))}])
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
