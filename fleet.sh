#!/usr/bin/env bash
# =============================================================================
#  fleet.sh — run server-inspect.sh on many servers over SSH and build one
#  summary (HTML table + CSV) of what runs where.
#
#  Usage: ./fleet.sh [options] servers.txt
#
#  servers.txt: one server per line, as you would type it after "ssh":
#      web1.example.com
#      admin@10.0.0.12
#      root@backup.lan:2222        (":port" is allowed)
#      # lines starting with # are ignored
#
#  Options:
#    -p N         how many servers to inspect at the same time (default 5)
#    -o DIR       output folder (default: fleet-report-<date>)
#    -s "OPTS"    extra ssh options, e.g. -s "-i ~/.ssh/id_admin -J jumphost"
#    -q           quick mode on the servers (skip slower checks)
#    --no-login   don't log in to databases / run commands in containers
#    -h           help
#
#  Needs: ssh key login to each server, and root or passwordless sudo there
#  (otherwise the server is inspected as a normal user, with less detail).
#  python3 on THIS machine builds the summary. The servers need only bash.
# =============================================================================
set -o pipefail
SCRIPT_URL="https://raw.githubusercontent.com/libre-data/server-inspect/main/server-inspect.sh"

PAR=5; OUT=""; SSH_EXTRA=""; ARGS=""
usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }
while [ $# -gt 0 ]; do
  case "$1" in
    -p) PAR="$2"; shift ;;
    -o) OUT="$2"; shift ;;
    -s) SSH_EXTRA="$2"; shift ;;
    -q) ARGS="$ARGS --quick" ;;
    --no-login) ARGS="$ARGS --no-login" ;;
    -h|--help) usage ;;
    -*) echo "Unknown option: $1" >&2; exit 2 ;;
    *) LIST="$1" ;;
  esac
  shift
done
[ -n "${LIST:-}" ] && [ -r "$LIST" ] || { echo "Usage: $0 [options] servers.txt   (see -h)" >&2; exit 2; }
[[ $PAR =~ ^[0-9]+$ ]] && [ "$PAR" -ge 1 ] || { echo "-p needs a number" >&2; exit 2; }
OUT=${OUT:-fleet-report-$(date +%Y%m%d-%H%M)}
mkdir -p "$OUT/json" "$OUT/text" "$OUT/logs" || exit 1

# Use the script next to this file, or download the current one
HERE=$(cd "$(dirname "$0")" && pwd)
if [ -r "$HERE/server-inspect.sh" ]; then SCRIPT="$HERE/server-inspect.sh"
else
  SCRIPT="$OUT/server-inspect.sh"
  curl -fsSL "$SCRIPT_URL" -o "$SCRIPT" || { echo "Could not download $SCRIPT_URL" >&2; exit 1; }
fi

# The command run on each server: as root if possible, else via sudo, else as the user
# shellcheck disable=SC2016
REMOTE='a="--json'"$ARGS"'"; if [ "$(id -u)" -eq 0 ]; then exec bash -s -- $a; elif sudo -n true 2>/dev/null; then exec sudo -n bash -s -- $a; else echo "no root and no passwordless sudo: inspecting as normal user (less detail)" >&2; exec bash -s -- $a; fi'

inspect_host() {
  local entry=$1 target port=() safe rc
  target=$entry
  if [[ $entry =~ ^(.+):([0-9]+)$ ]]; then target=${BASH_REMATCH[1]}; port=(-p "${BASH_REMATCH[2]}"); fi
  safe=${entry//[^A-Za-z0-9._@-]/_}
  # shellcheck disable=SC2086
  ssh -n -o BatchMode=yes -o ConnectTimeout=15 $SSH_EXTRA "${port[@]}" "$target" true 2>"$OUT/logs/$safe.log" || {
    printf '  %-35s FAILED (ssh: %s)\n' "$entry" "$(tail -1 "$OUT/logs/$safe.log")"; return 1; }
  # shellcheck disable=SC2086
  ssh -o BatchMode=yes -o ConnectTimeout=15 $SSH_EXTRA "${port[@]}" "$target" "$REMOTE" \
      < "$SCRIPT" > "$OUT/json/$safe.json" 2>>"$OUT/logs/$safe.log"
  rc=$?
  if [ $rc -eq 0 ] && [ -s "$OUT/json/$safe.json" ]; then
    printf '  %-35s ok%s\n' "$entry" "$(grep -q 'normal user' "$OUT/logs/$safe.log" && echo ' (not root — less detail)')"
  else
    printf '  %-35s FAILED (exit %s, see %s)\n' "$entry" "$rc" "$OUT/logs/$safe.log"; return 1
  fi
}

mapfile -t HOSTS < <(sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$LIST" | grep -v '^$')
[ ${#HOSTS[@]} -gt 0 ] || { echo "No servers in $LIST" >&2; exit 2; }
echo "Inspecting ${#HOSTS[@]} servers, $PAR at a time ..."
running=0
for h in "${HOSTS[@]}"; do
  inspect_host "$h" &
  running=$((running+1))
  if [ "$running" -ge "$PAR" ]; then wait -n; running=$((running-1)); fi
done
wait

if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 not found on this machine: per-server JSON is in $OUT/json, but no summary was built."
  exit 0
fi

python3 - "$OUT" <<'PY'
import csv, html, json, os, sys, glob, datetime
out = sys.argv[1]
hosts, failed = [], []
for f in sorted(glob.glob(os.path.join(out, "json", "*.json"))):
    name = os.path.basename(f)[:-5]
    try:
        d = json.load(open(f, encoding="utf-8", errors="replace"))
    except Exception:
        failed.append(name); continue
    open(os.path.join(out, "text", name + ".txt"), "w", encoding="utf-8").write(d.get("report_text", ""))
    facts = {}
    for x in d.get("facts", []):
        facts.setdefault(x["key"], x["value"])
    d["_name"], d["_facts"] = name, facts
    hosts.append(d)
for f in glob.glob(os.path.join(out, "logs", "*.log")):
    n = os.path.basename(f)[:-4]
    if n not in [h["_name"] for h in hosts] and n not in failed:
        failed.append(n)

def svc_label(s):
    return s["name"] + (" " + s["version"] if s.get("version") else "")

# CSV: one row per server
with open(os.path.join(out, "summary.csv"), "w", newline="", encoding="utf-8") as fh:
    w = csv.writer(fh)
    w.writerow(["server", "hostname", "os", "machine", "uptime", "ip_addresses", "root",
                "critical", "warnings", "last_update", "services", "databases", "backups", "top_problems"])
    for h in hosts:
        f = h["_facts"]
        w.writerow([h["_name"], h.get("host"), f.get("OS"), f.get("Machine"), f.get("Uptime"), f.get("IP addresses"),
                    h.get("root"), h["counts"]["critical"], h["counts"]["warnings"], f.get("Last package update"),
                    "; ".join(svc_label(s) for s in h["services"]),
                    "; ".join(f'{x["engine"]}:{x["database"]}' for x in h["databases"]),
                    "; ".join(x["job"] for x in h["backups"]),
                    " | ".join(x["message"] for x in h["warnings"] if x["severity"] in ("CRIT", "WARN"))[:1000]])
# CSV: one row per service per server (good for filtering in a spreadsheet)
with open(os.path.join(out, "services.csv"), "w", newline="", encoding="utf-8") as fh:
    w = csv.writer(fh)
    w.writerow(["server", "category", "service", "version", "runs_on", "evidence"])
    for h in hosts:
        for s in h["services"]:
            w.writerow([h["_name"], s["category"], s["name"], s["version"], s.get("where", ""), s["evidence"]])

# HTML
e = html.escape
rows = []
for h in sorted(hosts, key=lambda h: (-h["counts"]["critical"], -h["counts"]["warnings"], h["_name"])):
    f = h["_facts"]
    chips = "".join(f'<span class="chip" title="{e(s.get("where", "") + " — " + s["evidence"])}">{e(svc_label(s))}</span>' for s in sorted(h["services"], key=lambda s: (s["category"], s["name"])))
    probs = "".join(f'<li class="{x["severity"].lower()}"><b>{e(x["severity"])}</b> {e(x["message"])}</li>'
                    for x in h["warnings"] if x["severity"] in ("CRIT", "WARN"))
    badge = ""
    if h["counts"]["critical"]: badge += f'<span class="b crit">{h["counts"]["critical"]} critical</span>'
    if h["counts"]["warnings"]: badge += f'<span class="b warn">{h["counts"]["warnings"]} warnings</span>'
    if not badge: badge = '<span class="b ok">ok</span>'
    if not h.get("root"): badge += '<span class="b info">not root</span>'
    rows.append(f'''<tr><td><a href="text/{e(h["_name"])}.txt"><b>{e(h["_name"])}</b></a><div class="sub">{e(h.get("host",""))}</div></td>
<td>{e(f.get("OS",""))}<div class="sub">{e(f.get("Machine",""))} · up {e(f.get("Uptime",""))}</div></td>
<td>{chips}</td><td>{badge}{"<details><summary>details</summary><ul>"+probs+"</ul></details>" if probs else ""}</td></tr>''')

matrix = {}
for h in hosts:
    for s in h["services"]:
        matrix.setdefault((s["category"], s["name"]), []).append(h["_name"] + (f' ({s["version"]})' if s["version"] else ""))
mrows = "".join(f'<tr><td class="sub">{e(c)}</td><td><b>{e(n)}</b></td><td>{len(v)}</td><td>{e(", ".join(sorted(v)))}</td></tr>'
                for (c, n), v in sorted(matrix.items()))
fail_html = f'<p class="crit">Could not inspect: {e(", ".join(sorted(failed)))} (see logs/)</p>' if failed else ""
now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M")
page = f'''<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Server fleet report {now}</title>
<style>
body{{font:14px/1.45 system-ui,sans-serif;margin:24px;color:#1d2430;background:#f6f7f9}}
h1{{font-size:22px;margin:0 0 4px}} h2{{font-size:17px;margin:28px 0 8px}}
table{{border-collapse:collapse;width:100%;background:#fff;box-shadow:0 1px 2px #0001}}
th,td{{text-align:left;vertical-align:top;padding:8px 10px;border-bottom:1px solid #e6e8ec}}
th{{background:#eef0f3;font-size:12px;text-transform:uppercase;letter-spacing:.03em}}
.sub{{color:#6b7280;font-size:12px}} a{{color:#1f4fbf;text-decoration:none}}
.chip{{display:inline-block;background:#eef2ff;border:1px solid #d6dcf5;border-radius:10px;padding:1px 8px;margin:2px;font-size:12px}}
.b{{display:inline-block;border-radius:4px;padding:1px 7px;margin:0 4px 4px 0;font-size:12px;font-weight:600}}
.b.crit{{background:#fde2e1;color:#a4161a}} .b.warn{{background:#fff1d6;color:#8a5300}} .b.ok{{background:#dff5e3;color:#17663a}} .b.info{{background:#eceff3;color:#4b5563}}
li.crit{{color:#a4161a}} li{{margin:2px 0}} ul{{padding-left:18px;margin:6px 0}} p.crit{{color:#a4161a}}
input{{padding:6px 10px;width:320px;border:1px solid #cfd4dc;border-radius:6px;margin:8px 0}}
</style></head><body>
<h1>Server fleet report</h1><div class="sub">{now} · {len(hosts)} servers inspected · hover a service to see how it was detected · click a server for its full report</div>
{fail_html}
<input id="q" placeholder="Filter servers (e.g. nextcloud, debian, critical)" oninput="for(const r of document.querySelectorAll('#hosts tbody tr'))r.style.display=r.textContent.toLowerCase().includes(this.value.toLowerCase())?'':'none'">
<table id="hosts"><thead><tr><th>Server</th><th>System</th><th>Detected software</th><th>Problems</th></tr></thead><tbody>
{"".join(rows)}</tbody></table>
<h2>Which software runs where</h2>
<table><thead><tr><th>Category</th><th>Software</th><th>#</th><th>Servers</th></tr></thead><tbody>{mrows}</tbody></table>
</body></html>'''
open(os.path.join(out, "summary.html"), "w", encoding="utf-8").write(page)
print(f"\nDone: {len(hosts)} servers inspected, {len(failed)} failed.")
print(f"  {out}/summary.html   overview table (open in a browser)")
print(f"  {out}/summary.csv    one row per server")
print(f"  {out}/services.csv   one row per service per server")
print(f"  {out}/text/          full report of each server")
PY
