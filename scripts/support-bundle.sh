#!/usr/bin/env bash
# support-bundle.sh — collect a redacted diagnostic archive from a VibOps host.
#
# Written for installations the vendor cannot reach: sovereign, air-gapped, or
# simply behind a customer's change control. Support then depends on what the
# operator is allowed to hand over, so the archive has to be safe to hand over.
#
# What this script guarantees, and how:
#
#   1. Nothing is sent anywhere. The archive stays on this machine; the operator
#      reviews it and transfers it through their own channel.
#   2. Every file passes through one redaction pass before it enters the
#      archive: secret values, credentials in URLs, bearer tokens, JWTs, API key
#      shapes, e-mail addresses, IP and MAC addresses, and the host names this
#      installation declares. Pseudonyms are stable across files (`ip-priv-3` is
#      the same machine in every log), so the bundle stays readable.
#   3. The archive is then checked independently: if the literal value of any
#      sensitive `.env` entry is still present anywhere, no archive is written
#      and the script exits 2, naming the file and the variable — never the
#      value.
#   4. The pseudonym table is written next to the archive, mode 600, and is NOT
#      part of it. It lets the operator translate support's answer back.
#
# The earlier `make debug` recipe replaced `.env` values and shipped the logs
# untouched, while the manual promised "No secrets are included". Logs carry
# addresses, host names, e-mails and the occasional token.
#
# What it cannot know: a customer or project name written in a log line. Use
# `--mask NAME` for those, and read the archive before it leaves.
#
# Scope: the Docker Compose installation (options A, B and C of the manual).
#
# Usage:
#   scripts/support-bundle.sh                    # run from the install directory
#   scripts/support-bundle.sh --dir /opt/vibops --since 24h
#   scripts/support-bundle.sh --mask "Acme" --mask "projet-x"
#
# Exit: 0 archive written · 1 usage error · 2 leak check refused the archive.

set -uo pipefail
export LC_ALL=C

INSTALL_DIR="$PWD"
OUTPUT_DIR="$PWD"
SINCE="6h"
TAIL="5000"
WITH_LOGS=1
EXTRA_MASKS=""

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)     INSTALL_DIR="${2:?--dir needs a path}"; shift 2 ;;
    --output)  OUTPUT_DIR="${2:?--output needs a path}"; shift 2 ;;
    --since)   SINCE="${2:?--since needs a duration, e.g. 6h}"; shift 2 ;;
    --tail)    TAIL="${2:?--tail needs a line count}"; shift 2 ;;
    --mask)    EXTRA_MASKS="${EXTRA_MASKS}${2:?--mask needs a string}
"; shift 2 ;;
    --no-logs) WITH_LOGS=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

[ -d "$INSTALL_DIR" ] || { echo "No such directory: $INSTALL_DIR" >&2; exit 1; }
[ -d "$OUTPUT_DIR" ]  || { echo "No such directory: $OUTPUT_DIR" >&2; exit 1; }
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
ENV_FILE="$INSTALL_DIR/.env"

STAMP="$(date -u +%Y-%m-%d-%H%M%S)"
BUNDLE="vibops-debug-${STAMP}"
umask 077
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vibops-bundle.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
RAW="$WORK/raw"; OUT="$WORK/out/$BUNDLE"
mkdir -p "$RAW" "$OUT"
ERRORS="$RAW/collection-errors.txt"; : > "$ERRORS"

# ── Helpers ───────────────────────────────────────────────────────────────────

# Bound every external command: a hung Docker daemon is a plausible reason for
# running this script, and it must still produce an archive.
if command -v timeout >/dev/null 2>&1; then
  bounded() { timeout 30 "$@"; }
else
  bounded() { "$@"; }
fi

# collect NAME CMD… — run a command, keep its output, record a failure.
collect() {
  local name="$1"; shift
  mkdir -p "$(dirname "$RAW/$name")"
  if ! bounded "$@" >> "$RAW/$name" 2>&1; then
    echo "$name: '$1' failed or is unavailable" >> "$ERRORS"
  fi
}
section() { mkdir -p "$(dirname "$RAW/$1")"; printf '\n# %s\n' "$2" >> "$RAW/$1"; }

HAVE_DOCKER=0
COMPOSE=""
if command -v docker >/dev/null 2>&1 && bounded docker version >/dev/null 2>&1; then
  HAVE_DOCKER=1
  if bounded docker compose version >/dev/null 2>&1; then COMPOSE="docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then COMPOSE="docker-compose"; fi
else
  echo "docker: not available or daemon not answering — container data skipped" >> "$ERRORS"
fi
compose() { (cd "$INSTALL_DIR" && bounded $COMPOSE "$@"); }

# env_value KEY — the value of KEY in .env, unquoted. Empty if absent.
env_value() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}$1=//p" "$ENV_FILE" | tail -1 \
    | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

SENSITIVE_KEY='PASSWORD|PASSWD|PASSPHRASE|SECRET|TOKEN|KEY|HASH|CREDENTIAL|PRIVATE|DSN'

# ── What must never leave: secret values and declared host names ──────────────

SECRETS="$WORK/secrets.tsv"; : > "$SECRETS"   # NAME<TAB>VALUE, never archived
HOSTS="$WORK/hosts.txt";     : > "$HOSTS"

if [ -f "$ENV_FILE" ]; then
  # Values of sensitive keys. Six characters is the floor: below that a value
  # ("true", "12", "none") would match ordinary text and blank out the logs.
  grep -E "^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=" "$ENV_FILE" \
    | sed -E 's/^[[:space:]]*(export[[:space:]]+)?//' \
    | while IFS= read -r line; do
        key="${line%%=*}"; val="${line#*=}"
        val="$(printf '%s' "$val" | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/")"
        if grep -Eiq "$SENSITIVE_KEY" <<< "$key"; then
          [ "${#val}" -ge 6 ] && printf '%s\t%s\n' "$key" "$val" >> "$SECRETS"
        fi
        # A password carried inside a URL (scheme://user:password@host).
        pw="$(printf '%s' "$val" | sed -n 's#^[A-Za-z][A-Za-z0-9+.-]*://[^:/@]*:\([^@/]*\)@.*#\1#p')"
        case "$pw" in ''|*'${'*) ;; *) [ "${#pw}" -ge 6 ] && printf '%s(url)\t%s\n' "$key" "$pw" >> "$SECRETS" ;; esac
        # The host of any URL-shaped or *_HOST value.
        host="$(printf '%s' "$val" | sed -n 's#^[A-Za-z][A-Za-z0-9+.-]*://\([^/@]*@\)\{0,1\}\([^:/?]*\).*#\2#p')"
        case "$key" in *_HOST|*_DOMAIN|DOMAIN) [ -z "$host" ] && host="$val" ;; esac
        [ -n "$host" ] && printf '%s\n' "$host" >> "$HOSTS"
      done
fi
# Site addresses in the Caddyfile: "example.org, www.example.org {".
if [ -f "$INSTALL_DIR/Caddyfile" ]; then
  grep -E '^[^#[:space:]].*\{[[:space:]]*$' "$INSTALL_DIR/Caddyfile" \
    | sed -e 's/{[[:space:]]*$//' -e 's#[a-z]*://##g' | tr ', ' '\n\n' \
    | sed -e 's/:[0-9]*$//' >> "$HOSTS"
fi
{ hostname 2>/dev/null; hostname -f 2>/dev/null; printf '%s' "$EXTRA_MASKS"; } >> "$HOSTS"
# Keep names that identify this site: anything with a dot, plus this machine's
# own name and what the operator asked for. Compose service names ("core",
# "postgres") are the product's, and masking them would unlabel every log.
SELF="$(hostname 2>/dev/null || true)"
printf '%s' "$EXTRA_MASKS" > "$WORK/extra.txt"
awk -v self="$SELF" -v extra="$WORK/extra.txt" '
  BEGIN { while ((getline e < extra) > 0) if (e != "") keep[e] = 1 }
  { gsub(/^[ \t]+|[ \t]+$/, "") }
  $0 == "" || $0 == "localhost" || $0 == "host.docker.internal" { next }
  $0 ~ /^[0-9.]+$/ { next }
  (index($0, ".") || $0 == self || ($0 in keep)) && !seen[$0]++ { print length($0) "\t" $0 }
' "$HOSTS" | sort -rn | cut -f2- > "$HOSTS.sorted"
mv "$HOSTS.sorted" "$HOSTS"

# ── Collection (raw, never archived as-is) ────────────────────────────────────

echo "Collecting from $INSTALL_DIR …"

{
  echo "bundle_format: 1"
  echo "generated_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "declared_version: $(env_value VIBOPS_VERSION)"
  echo "log_window: since=$SINCE tail=$TAIL logs=$WITH_LOGS"
  echo "docker_available: $HAVE_DOCKER"
  echo "compose_command: ${COMPOSE:-none}"
} > "$RAW/manifest.txt"

section host/system.txt "Kernel";  collect host/system.txt uname -srm
section host/system.txt "OS";      [ -r /etc/os-release ] && collect host/system.txt cat /etc/os-release
section host/system.txt "Uptime";  collect host/system.txt uptime
section host/system.txt "CPU";     collect host/system.txt sh -c 'nproc 2>/dev/null || getconf _NPROCESSORS_ONLN'
section host/system.txt "Memory";  collect host/system.txt sh -c 'free -m 2>/dev/null || echo "free: not available"'
section host/system.txt "Disk";    collect host/system.txt df -h "$INSTALL_DIR"

# A skewed clock breaks tokens, signatures and TLS, and looks like anything but
# a clock problem from inside the application.
section host/clock.txt "Host clock (UTC)"; collect host/clock.txt date -u +%Y-%m-%dT%H:%M:%SZ
section host/clock.txt "Time sync";        collect host/clock.txt sh -c 'timedatectl 2>/dev/null || echo "timedatectl: not available"'

# Names, sizes and dates only: which files exist says whether the compose file
# or the Caddyfile was replaced, without shipping their neighbours' content.
section config/install-dir.txt "Files in the install directory"
collect config/install-dir.txt sh -c "cd '$INSTALL_DIR' && ls -l | awk '{print \$5, \$6, \$7, \$8, \$9}'"
section config/install-dir.txt "Checksum of docker-compose.yml"
collect config/install-dir.txt sh -c "cd '$INSTALL_DIR' && { sha256sum docker-compose.yml 2>/dev/null || shasum -a 256 docker-compose.yml; }"

# .env: sensitive keys keep their name and whether they are set. "Empty" is the
# single most useful fact in a support case, and it reveals nothing.
if [ -f "$ENV_FILE" ]; then
  mkdir -p "$RAW/config"
  awk -v pat="$SENSITIVE_KEY" '
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    {
      line = $0; sub(/^[ \t]*(export[ \t]+)?/, "", line)
      eq = index(line, "="); if (!eq) next
      key = substr(line, 1, eq - 1); val = substr(line, eq + 1)
      if (toupper(key) ~ pat) print key "=" (val ~ /^[ \t"\047]*$/ ? "<empty>" : "<set-redacted>")
      else print key "=" val
    }' "$ENV_FILE" > "$RAW/config/env.txt"
else
  echo "config/env.txt: no .env in $INSTALL_DIR" >> "$ERRORS"
fi
[ -f "$INSTALL_DIR/Caddyfile" ] && { mkdir -p "$RAW/config"; cp "$INSTALL_DIR/Caddyfile" "$RAW/config/Caddyfile"; }

if [ "$HAVE_DOCKER" = 1 ]; then
  section docker/version.txt "Docker";  collect docker/version.txt docker version --format 'client={{.Client.Version}} server={{.Server.Version}}'
  section docker/version.txt "Compose"; [ -n "$COMPOSE" ] && collect docker/version.txt $COMPOSE version
  section docker/version.txt "Daemon"
  collect docker/version.txt docker info --format 'storage={{.Driver}} cgroup={{.CgroupDriver}} logging={{.LoggingDriver}} cpus={{.NCPU}} mem_bytes={{.MemTotal}} root={{.DockerRootDir}}'
  collect docker/stats.txt docker stats --no-stream
fi

SERVICES=""
if [ -n "$COMPOSE" ] && [ -f "$INSTALL_DIR/docker-compose.yml" ]; then
  mkdir -p "$RAW/docker" "$RAW/logs"
  compose ps -a > "$RAW/docker/ps.txt" 2>&1 || echo "docker/ps.txt: compose ps failed" >> "$ERRORS"
  # `config --images` and `--services` only. The full `config` output resolves
  # every variable, secrets included.
  compose config --images > "$RAW/docker/images-resolved.txt" 2>&1 || echo "docker/images-resolved.txt: compose config failed" >> "$ERRORS"
  SERVICES="$(compose config --services 2>/dev/null || true)"

  # What each container actually runs, and how it last died. Reported state is
  # not trusted on its own: image id, restart count and OOM flag are facts.
  FMT='{{.Name}} image={{.Config.Image}} image_id={{.Image}} status={{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} restarts={{.RestartCount}} exit={{.State.ExitCode}} oom_killed={{.State.OOMKilled}} started={{.State.StartedAt}} finished={{.State.FinishedAt}} error={{.State.Error}}'
  HFMT='{{.Name}}{{if .State.Health}}{{range .State.Health.Log}}
  [{{.End}}] exit={{.ExitCode}} {{.Output}}{{end}}{{end}}'
  for cid in $(compose ps -aq 2>/dev/null); do
    bounded docker inspect --format "$FMT"  "$cid" >> "$RAW/docker/containers.txt" 2>&1
    bounded docker inspect --format "$HFMT" "$cid" >> "$RAW/docker/healthcheck-output.txt" 2>&1
  done

  if [ "$WITH_LOGS" = 1 ]; then
    for svc in $SERVICES; do
      compose logs --no-color --timestamps --since "$SINCE" --tail "$TAIL" "$svc" \
        > "$RAW/logs/$svc.log" 2>&1 || echo "logs/$svc.log: compose logs failed" >> "$ERRORS"
    done
  fi

  # Schema revision: a core that restarts in a loop after an upgrade is a
  # migration that did not finish, more often than anything else.
  section checks/database.txt "pg_isready"
  collect checks/database.txt docker exec vibops_postgres pg_isready -U vibops -d vibops_db
  section checks/database.txt "Schema revision (alembic_version)"
  collect checks/database.txt docker exec vibops_postgres psql -U vibops -d vibops_db -Atc 'select version_num from alembic_version'

  section host/clock.txt "Core container clock (UTC) — compare with the host clock above"
  collect host/clock.txt docker exec vibops_core date -u +%Y-%m-%dT%H:%M:%SZ

  # Can the agent reach its model? On an isolated site this fails on DNS, on a
  # firewall rule or on a certificate signed by an authority the container does
  # not know — three causes with three different lines below.
  LLM_URL="$(env_value LLM_BASE_URL)"; [ -z "$LLM_URL" ] && LLM_URL="$(env_value OLLAMA_URL)"
  section checks/llm-endpoint.txt "Reachability of the model endpoint, from the agent container"
  if [ -n "$LLM_URL" ]; then
    collect checks/llm-endpoint.txt docker exec -e "PROBE_URL=$LLM_URL" vibops_agent python -c '
import os, socket, ssl, sys
from urllib.parse import urlparse
u = urlparse(os.environ["PROBE_URL"])
host, port = u.hostname, u.port or (443 if u.scheme == "https" else 80)
print(f"target: {u.scheme}://{host}:{port}")
try:
    addrs = sorted({a[4][0] for a in socket.getaddrinfo(host, port)})
    print("dns: ok", ", ".join(addrs))
except Exception as e:
    print("dns: FAILED", e); sys.exit(0)
try:
    s = socket.create_connection((host, port), timeout=5)
    print("tcp: ok")
except Exception as e:
    print("tcp: FAILED", e); sys.exit(0)
if u.scheme == "https":
    try:
        t = ssl.create_default_context().wrap_socket(s, server_hostname=host)
        print("tls: ok", t.version(), "certificate expires", t.getpeercert().get("notAfter"))
    except Exception as e:
        print("tls: FAILED", e)
'
  else
    echo "No LLM_BASE_URL or OLLAMA_URL in .env: the provider's default endpoint is used and was not probed." >> "$RAW/checks/llm-endpoint.txt"
  fi
fi

# Core's own deep health: PostgreSQL, Redis and workers as the application sees
# them. Published on the loopback interface by the shipped compose file.
if command -v curl >/dev/null 2>&1; then
  section checks/health.txt "GET /api/v1/health/live"
  collect checks/health.txt curl -s -m 5 -w '\nhttp_status=%{http_code}\n' http://127.0.0.1:8000/api/v1/health/live
  section checks/health.txt "GET /api/v1/health"
  collect checks/health.txt curl -s -m 10 -w '\nhttp_status=%{http_code}\n' http://127.0.0.1:8000/api/v1/health
else
  echo "checks/health.txt: curl not available" >> "$ERRORS"
fi

# ── Redaction: one pass, one pseudonym table for every file ───────────────────

cat > "$WORK/redact.awk" <<'AWK_EOF'
# Portable awk (mawk, gawk, BSD awk): no interval expressions, no gensub.
function rep(s, n,   r) { r = ""; while (n-- > 0) r = r s; return r }
function lit(s, needle, repl,   out, i) {
  if (needle == "") return s
  out = ""
  while ((i = index(s, needle)) > 0) { out = out substr(s, 1, i - 1) repl; s = substr(s, i + length(needle)); hits[repl]++ }
  return out s
}
function pseudo(kind, v,   k) {
  k = kind SUBSEP v
  if (!(k in map)) { map[k] = kind "-" (++count[kind]); order[++norder] = k }
  return map[k]
}
function fixed(s, re, repl, label,   out) {
  out = ""
  while (match(s, re)) { out = out substr(s, 1, RSTART - 1) repl; s = substr(s, RSTART + RLENGTH); total[label]++ }
  return out s
}
function ip4(v,   o, n, i) {
  n = split(v, o, ".")
  for (i = 1; i <= 4; i++) if (o[i] + 0 > 255 || length(o[i]) > 3) return v
  if (v == "127.0.0.1" || v == "0.0.0.0") return v
  total["ipv4"]++
  if (o[1] == 10 || (o[1] == 172 && o[2] >= 16 && o[2] <= 31) || (o[1] == 192 && o[2] == 168)) return pseudo("ip-priv", v)
  if (o[1] == 169 && o[2] == 254) return pseudo("ip-link", v)
  return pseudo("ip-pub", v)
}
function ip6(v,   c, t) {
  if (v == "::1" || v == "::") return v
  t = v; c = gsub(/:/, "", t)
  if (c >= 4 || (index(v, "::") && v ~ /[0-9]/ && length(v) >= 6)) { total["ipv6"]++; return pseudo("ip6", v) }
  return v
}
function each(s, re, kind,   out, m, st, len, pre) {
  out = ""
  while (match(s, re)) {
    st = RSTART; len = RLENGTH; m = substr(s, st, len)
    pre = out substr(s, 1, st - 1)
    if (kind == "ipv4") m = ip4(m)
    else if (kind == "ipv6") m = ip6(m)
    else if (kind == "email") { total["email"]++; m = pseudo("user", m) "@redacted.invalid" }
    else if (kind == "hex") { if (substr(pre, length(pre) - 6) != "sha256:") { total["long-hex"]++; m = "<hex>" } }
    out = pre m
    s = substr(s, st + len)
  }
  return out s
}
# name=value / "name": "value" for names that say they hold a secret. A purely
# numeric value is kept: `prompt_tokens=1234` is a measurement, not a token.
function keyval(s,   out, low, st, len, seg, sep, val) {
  out = ""
  while (1) {
    low = tolower(s)
    if (!match(low, KV)) break
    st = RSTART; len = RLENGTH; seg = substr(s, st, len)
    match(seg, /["\047]?[ \t]*[:=][ \t]*["\047]?/)
    sep = RSTART + RLENGTH - 1; val = substr(seg, sep + 1)
    if (val ~ /^[0-9.]+$/ || val ~ /^(true|false|null|none|True|False|None)$/ || substr(val, 1, 1) == "<") out = out substr(s, 1, st - 1) seg
    else { out = out substr(s, 1, st - 1) substr(seg, 1, sep) "<redacted>"; total["key=value"]++ }
    s = substr(s, st + len)
  }
  return out s
}
BEGIN {
  FS = "\t"
  while ((getline line < SECRETS) > 0) { i = index(line, "\t"); sname[++ns] = substr(line, 1, i - 1); sval[ns] = substr(line, i + 1) }
  while ((getline line < HOSTS) > 0) if (line != "") host[++nh] = line
  H = "[0-9A-Fa-f]"; T = "[A-Za-z0-9_-]"
  JWT   = "eyJ" T "+\\." T "+\\." T "*"
  KEYS  = "(sk-|ghp_|gho_|glpat-|vib_|vbops_|xox[bap]-)" rep(T, 8) "[A-Za-z0-9_.-]*"
  AUTH  = "([Bb]earer|[Bb]asic)[ \t]+" rep("[A-Za-z0-9._~+/=-]", 8) "[A-Za-z0-9._~+/=-]*"
  UINFO = "://[^/@ \t\"\047]+@"
  MAIL  = "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z][A-Za-z]+"
  MAC   = H H rep("[:-]" H H, 5)
  V6    = "[0-9A-Fa-f:]*:[0-9A-Fa-f:]*:[0-9A-Fa-f]*"
  V4    = "[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+"
  HEX   = rep(H, 32) H "*"
  KV    = "(password|passwd|passphrase|secret|token|api[_-]?key|apikey|authorization|access[_-]?key|private[_-]?key|credential)[a-z0-9_-]*[\"\047]?[ \t]*[:=][ \t]*[\"\047]?[^ \t\"\047,;&})]+"
}
FNR == 1 {
  if (dst != "") close(dst)
  dst = OUTDIR substr(FILENAME, length(RAWDIR) + 1)
}
{
  s = $0
  for (i = 1; i <= ns; i++) if (index(s, sval[i])) { s = lit(s, sval[i], "<redacted:" sname[i] ">"); total["env-secret"]++ }
  s = fixed(s, UINFO, "://<redacted>@", "url-credentials")
  s = fixed(s, AUTH, "<redacted-authorization>", "authorization")
  s = fixed(s, JWT, "<jwt>", "jwt")
  s = fixed(s, KEYS, "<api-key>", "api-key")
  s = keyval(s)
  s = each(s, MAIL, "email")
  for (i = 1; i <= nh; i++) if (index(s, host[i])) { s = lit(s, host[i], pseudo("host", host[i])); total["host"]++ }
  s = fixed(s, MAC, "<mac>", "mac")
  s = each(s, V6, "ipv6")
  s = each(s, V4, "ipv4")
  s = each(s, HEX, "hex")
  print s > dst
}
END {
  for (i = 1; i <= norder; i++) { split(order[i], p, SUBSEP); print map[order[i]] "\t" p[2] > MAPFILE }
  for (k in total) print k "\t" total[k] > REPORT
}
AWK_EOF

MAPFILE="$OUTPUT_DIR/$BUNDLE.mapping.txt"
REPORT="$WORK/report.tsv"; : > "$REPORT"; : > "$MAPFILE"
(cd "$RAW" && find . -type d) | while IFS= read -r d; do mkdir -p "$OUT/$d"; done
FILES="$WORK/files.txt"
(cd "$RAW" && find . -type f | sort) > "$FILES"
while IFS= read -r f; do : > "$OUT/$f"; done < "$FILES"
# shellcheck disable=SC2046
if ! awk -v SECRETS="$SECRETS" -v HOSTS="$HOSTS" -v RAWDIR="$RAW" -v OUTDIR="$OUT" \
        -v MAPFILE="$MAPFILE" -v REPORT="$REPORT" -f "$WORK/redact.awk" \
        $(sed "s#^\.#$RAW#" "$FILES"); then
  echo "Redaction failed — no archive written." >&2
  rm -f "$MAPFILE"; exit 2
fi

{
  echo "VibOps support bundle — $BUNDLE"
  echo
  echo "Every file here went through redaction before being archived. Replaced:"
  if [ -s "$REPORT" ]; then sort "$REPORT" | awk -F'\t' '{ printf "  %-18s %s occurrence(s)\n", $1, $2 }'; else echo "  nothing matched"; fi
  echo
  echo "Pseudonyms (ip-priv-N, ip-pub-N, host-N, user-N) are stable across files."
  echo "The table that maps them back stayed on the originating host."
  echo
  echo "Not collected: database rows, the audit log, the full compose"
  echo "configuration, backups, the content of any volume."
  if [ -s "$ERRORS" ]; then echo; echo "Collection problems:"; sed 's/^/  /' "$OUT/collection-errors.txt"; fi
} > "$OUT/README.txt"

# ── Independent leak check ────────────────────────────────────────────────────
# A different tool on the finished tree, so that a file which bypassed the pass
# above, or a rule that misfired, stops the archive instead of leaving with it.
LEAK=0
if [ -s "$SECRETS" ]; then
  while IFS= read -r row; do
    name="${row%%	*}"; value="${row#*	}"
    hit="$(grep -rlF -- "$value" "$OUT" 2>/dev/null | head -1)"
    if [ -n "$hit" ]; then
      echo "LEAK: the value of $name is still present in ${hit#"$WORK/out/"}" >&2
      LEAK=1
    fi
  done < "$SECRETS"
fi
# Same check for the host names this installation declares.
while IFS= read -r h; do
  [ -n "$h" ] || continue
  hit="$(grep -rlF -- "$h" "$OUT" 2>/dev/null | head -1)"
  if [ -n "$hit" ]; then
    echo "LEAK: a declared host name is still present in ${hit#"$WORK/out/"}" >&2
    LEAK=1
  fi
done < "$HOSTS"
if [ "$LEAK" = 1 ]; then
  echo "No archive written. Please report the line above to VibOps support (it contains no secret)." >&2
  rm -f "$MAPFILE"; exit 2
fi

ARCHIVE="$OUTPUT_DIR/$BUNDLE.tar.gz"
tar -czf "$ARCHIVE" -C "$WORK/out" "$BUNDLE" || { echo "tar failed" >&2; exit 1; }
chmod 600 "$ARCHIVE" "$MAPFILE"

echo
echo "→ $ARCHIVE"
echo "  Nothing has been sent. Review it before it leaves this machine:"
echo "      tar -xzf $BUNDLE.tar.gz && less $BUNDLE/README.txt"
echo "  Names this script cannot know (customer, project) : re-run with --mask NAME."
echo "→ $MAPFILE"
echo "  Pseudonym table. Keep it here — it is what the archive hides."
[ -s "$ERRORS" ] && { echo; echo "  Some items could not be collected (listed in README.txt)."; }
exit 0
