#!/usr/bin/env bash
# Tjekker læger i postnummer 3600 og sender push via ntfy.sh når en klinik skifter til "Ja".
#   NTFY_TOPIC=... ./laegeskift-check.sh        normal kørsel
#   NTFY_TOPIC=... ./laegeskift-check.sh test   sender en test-push
set -euo pipefail

TOPIC="${NTFY_TOPIC:?Sæt NTFY_TOPIC}"
ZIP=3600
API="https://laegeskift.dk/api/data"
NTFY="https://ntfy.sh"
STATE_DIR="$(cd "$(dirname "$0")" && pwd)/state"
STATE="$STATE_DIR/zip-$ZIP.json"

mkdir -p "$STATE_DIR"

push() {  # push <titel> <besked> <prioritet 1-5>
  jq -n --arg topic "$TOPIC" --arg title "$1" --arg msg "$2" --argjson prio "$3" \
    '{topic:$topic, title:$title, message:$msg, priority:$prio,
      tags:["hospital","tada"], click:"https://laegeskift.dk"}' |
  curl -fsS --max-time 20 -H "Content-Type: application/json" -d @- "$NTFY" >/dev/null
}

if [[ "${1:-}" == "test" ]]; then
  push "Test fra laegeskift-check" "Push virker." 3
  echo "Test sendt"
  exit 0
fi

tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
curl -fsS --max-time 30 "$API" |
  jq --argjson zip "$ZIP" \
     '[.[] | select((.ZipCode|tonumber)==$zip) | {ID,Name,Address,OpenForNewPatients}] | sort_by(.ID)' > "$tmp"

# Tom liste = API'et har sandsynligvis ændret sig. State urørt, jobbet fejler.
if [[ "$(jq length "$tmp")" -eq 0 ]]; then
  echo "Ingen klinikker fundet for $ZIP - API ændret?" >&2
  exit 1
fi

[[ -f "$STATE" ]] || echo '[]' > "$STATE"

newly_open=$(jq -r --slurpfile old "$STATE" '
  ($old[0] | map(select(.OpenForNewPatients=="Ja") | .ID)) as $was
  | .[] | select(.OpenForNewPatients=="Ja"
                 and ((.ID as $i | any($was[]; . == $i)) | not))
  | "• \(.Name), \(.Address)"' "$tmp")

if [[ -n "$newly_open" ]]; then
  push "Læge i $ZIP åben for nye patienter" "$newly_open" 4
fi

mv "$tmp" "$STATE"; trap - EXIT