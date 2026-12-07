#!/usr/bin/env bash
# Overvåger læger i en liste af postnumre og sender push via ntfy.sh ved HVER ændring
# af "åben for nye patienter" (Nej -> Ja og Ja -> Nej), samt når en klinik dukker op
# eller forsvinder fra listen.
#   NTFY_TOPIC=... ZIPS="3600 3650" ./laegeskift-check.sh        normal kørsel
#   NTFY_TOPIC=... ./laegeskift-check.sh test                    sender en test-push
# ZIPS: postnumre adskilt af mellemrum eller komma (standard: 3600)
set -euo pipefail

TOPIC="${NTFY_TOPIC:?Sæt NTFY_TOPIC}"
ZIPS="${ZIPS:-3600}"
API="${API:-https://laegeskift.dk/api/data}"
NTFY="${NTFY:-https://ntfy.sh}"
STATE_DIR="$(cd "$(dirname "$0")" && pwd)/state"
STATE="$STATE_DIR/clinics.json"

mkdir -p "$STATE_DIR"

# Sender en færdig ntfy-payload (JSON uden topic) fra stdin
push_json() {
  jq --arg topic "$TOPIC" '. + {topic:$topic, click:"https://laegeskift.dk"}' |
  curl -fsS --max-time 20 -H "Content-Type: application/json" -d @- "$NTFY" >/dev/null
}

if [[ "${1:-}" == "test" ]]; then
  jq -n '{title:"Test fra laegeskift-check", message:"Push virker.", priority:3, tags:["hospital"]}' | push_json
  echo "Test sendt"
  exit 0
fi

# Valider postnumre
IFS=', ' read -ra zips <<<"$ZIPS"
[[ ${#zips[@]} -gt 0 ]] || { echo "Ingen postnumre angivet" >&2; exit 1; }
for z in "${zips[@]}"; do
  [[ "$z" =~ ^[0-9]{4}$ ]] || { echo "Ugyldigt postnummer: '$z'" >&2; exit 1; }
done
zips_json=$(printf '%s\n' "${zips[@]}" | jq -Rn '[inputs | tonumber]')

# Hent og filtrer. Fejl her stopper scriptet FØR state overskrives.
tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
curl -fsS --max-time 30 "$API" |
  jq --argjson zips "$zips_json" '
    [.[] | select((.ZipCode|tonumber) as $z | any($zips[]; . == $z))
         | {ID,Name,Address,ZipCode,City,OpenForNewPatients}]
    | sort_by(.ZipCode, .ID)' > "$tmp"

# Tom liste = API'et har sandsynligvis ændret sig (eller alle postnumre er forkerte)
if [[ "$(jq length "$tmp")" -eq 0 ]]; then
  echo "Ingen klinikker fundet for: ${zips[*]} - API ændret eller forkerte postnumre?" >&2
  exit 1
fi

# Advarsel for enkelte postnumre uden klinikker (fx tastefejl)
for z in "${zips[@]}"; do
  jq -e --argjson z "$z" 'any(.[]; .ZipCode == $z)' "$tmp" >/dev/null ||
    echo "Advarsel: ingen klinikker fundet i $z" >&2
done

[[ -f "$STATE" ]] || echo '[]' > "$STATE"

# Sammenlign med forrige tilstand og byg en push-payload.
# Postnumre der ikke var i forrige state (første kørsel, eller nyt postnummer)
# gemmes som ny baseline uden besked.
result=$(jq -c --slurpfile old "$STATE" --argjson zips "$zips_json" -f <(cat <<'JQ'
def addr($c): "\($c.Name)\n\($c.Address), \($c.ZipCode) \($c.City)";
def block:
  if   .type == "aaben"   then "✅ ÅBEN for nye patienter\n\(addr(.c))\nOptag: \(.from) → \(.c.OpenForNewPatients)"
  elif .type == "lukket"  then "⛔ LUKKET for nye patienter\n\(addr(.c))\nOptag: \(.from) → \(.c.OpenForNewPatients)"
  elif .type == "aendret" then "🔄 Ændret optag\n\(addr(.c))\nOptag: \(.from) → \(.c.OpenForNewPatients)"
  elif .type == "ny"      then "🆕 Ny klinik på listen\n\(addr(.c))\nOptag: \(.c.OpenForNewPatients)"
  else                         "➖ Ikke længere på listen\n\(addr(.c))\nSidste optag: \(.c.OpenForNewPatients)" end;

. as $new
| $old[0] as $o
| ($o | map(.ZipCode) | unique) as $oz
| ($o   | map({key:(.ID|tostring), value:.}) | from_entries) as $om
| ($new | map({key:(.ID|tostring), value:.}) | from_entries) as $nm
| (
    [ $new[] | . as $c | $om[($c.ID|tostring)] as $p
      | if $p == null then
          (if any($oz[]; . == $c.ZipCode) then {type:"ny", c:$c} else empty end)
        elif $p.OpenForNewPatients != $c.OpenForNewPatients then
          {type: (if   $c.OpenForNewPatients == "Ja"  then "aaben"
                  elif $c.OpenForNewPatients == "Nej" then "lukket"
                  else "aendret" end),
           from: $p.OpenForNewPatients, c: $c}
        else empty end ]
    + [ $o[] | . as $p
        | select($nm[($p.ID|tostring)] == null and any($zips[]; . == $p.ZipCode))
        | {type:"fjernet", c:$p} ]
  ) as $ch
| def cnt($t): [$ch[] | select(.type == $t)] | length;
  ["aaben","lukket","aendret","ny","fjernet"] as $order
| ([ (cnt("aaben")   | select(. > 0) | "\(.) åbnet"),
     (cnt("lukket")  | select(. > 0) | "\(.) lukket"),
     (cnt("aendret") | select(. > 0) | "\(.) ændret"),
     (cnt("ny")      | select(. > 0) | "\(.) ny"),
     (cnt("fjernet") | select(. > 0) | "\(.) fjernet") ] | join(", ")) as $summary
| ($ch | sort_by(. as $x | $order | index($x.type)) | map(block) | join("\n\n")) as $msg
| {
    n: ($ch | length),
    title: "Læge-optag ændret (\($summary))",
    message: (if ($msg | length) > 3000 then $msg[0:3000] + "\n…(forkortet)" else $msg end),
    priority: (if (cnt("aaben") > 0) or ([$ch[] | select(.type == "ny" and .c.OpenForNewPatients == "Ja")] | length) > 0
               then 4 else 3 end),
    tags: (["hospital"]
           + (if cnt("aaben")  > 0 then ["white_check_mark"] else [] end)
           + (if cnt("lukket") > 0 then ["x"] else [] end))
  }
JQ
) "$tmp")

if [[ "$(jq '.n' <<<"$result")" -gt 0 ]]; then
  # Push FØR state gemmes: fejler push, bliver ændringen fundet igen ved næste kørsel
  jq 'del(.n)' <<<"$result" | push_json
elif [[ "$(jq length "$STATE")" -eq 0 ]]; then
  echo "Første kørsel: baseline gemt ($(jq length "$tmp") klinikker). Ingen besked sendt."
fi

mv "$tmp" "$STATE"; trap - EXIT
