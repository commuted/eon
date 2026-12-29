#!/usr/bin/env bash
# Read-only health check of the deployed site. Changes nothing; safe to run any
# time, and safe to run when you suspect something is already wrong.
#
# It exists because of a real failure: the config was once copied to BOTH
# conf.d/default.conf and conf.d/epistemic-ontology.net.conf. Since nginx.conf
# includes conf.d/*.conf, both declared `default_server`, nginx refused to
# start, and the site was down until someone happened to look. `nginx -t` was
# failing the whole time -- nothing was asking it.
#
# Checks, in order of how badly you want to know:
#   1. nginx is running, enabled, and its config passes nginx -t
#   2. exactly one site config is loaded, and no strays sit in conf.d
#   3. the live config is byte-identical to nginx/ in this repo
#   4. the served tree matches site/ in this repo
#   5. the namespace IRIs actually negotiate, with CORS and charset intact
#
# Usage:  ./check-server.sh [user@host] [ssh-key]
set -uo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
CONF_NAME="epistemic-ontology.net.conf"

# deploy.env is Makefile syntax (`KEY = value`, with $(HOME)), so it is parsed
# rather than sourced -- bash would read $(HOME) as a command substitution.
# Precedence: command-line argument, then environment, then deploy.env.
if [ -f "$REPO/deploy.env" ]; then
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) : ;; *) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    k="${k// /}"
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    v="${v//\$(HOME)/$HOME}"
    case "$k" in
      DEPLOY_HOST) ENV_HOST="$v" ;;
      SSH_KEY)     ENV_KEY="$v" ;;
      DEPLOY_PATH) ENV_PATH="$v" ;;
    esac
  done < "$REPO/deploy.env"
fi

HOST="${1:-${DEPLOY_HOST:-${ENV_HOST:-}}}"
KEY="${2:-${SSH_KEY:-${ENV_KEY:-}}}"
WEBROOT="${DEPLOY_PATH:-${ENV_PATH:-/var/www/html}}"

if [ -z "$HOST" ] || [ -z "$KEY" ]; then
  echo "error: no deploy target." >&2
  echo "  cp deploy.env.example deploy.env && \$EDITOR deploy.env" >&2
  echo "  or: ./check-server.sh user@host /path/to/key.pem" >&2
  exit 2
fi

# ONE connection, multiplexed: every later "${SSH[@]}" rides the master opened
# in step 0 instead of doing its own TCP + key exchange. The script makes eight
# remote calls; each separate handshake was a separate chance to fail, and on
# 2026-12-26 one did -- the probe's connection timed out mid-run, came back
# empty, and was reported as six unrelated nginx failures. If the master dies,
# ssh falls back to a direct connection on its own.
MUX="$(mktemp -d)"
SSH_OPTS=(-i "$KEY" -o BatchMode=yes -o ConnectTimeout=10
          -o ServerAliveInterval=15 -o ControlPath="$MUX/ctl")
SSH=(ssh "${SSH_OPTS[@]}" "$HOST")
trap 'ssh "${SSH_OPTS[@]}" -O exit "$HOST" >/dev/null 2>&1; rm -rf "$MUX"' EXIT

fails=0
# Colour only when writing to a terminal, so piping to a file or a log stays clean.
if [ -t 1 ]; then G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; Z=$'\033[0m'
else G=''; R=''; Y=''; Z=''; fi
ok()   { printf '  %sok%s    %s\n' "$G" "$Z" "$1"; }
bad()  { printf '  %sFAIL%s  %s\n' "$R" "$Z" "$1"; fails=$((fails + 1)); }
warn() { printf '  %swarn%s  %s\n' "$Y" "$Z" "$1"; }
head_() { printf '\n%s\n' "$1"; }

# A remote query that returns NOTHING means the connection failed, not that
# nginx is broken; parsing the empty output anyway produced a page of false
# FAILs. Stop instead, saying what was lost and ssh's reason, and do not go on
# to report results that were never measured.
lost() {
  bad "lost the connection to $HOST during the $1 -- the rest could not be checked:"
  sed 's/^/          /' "$MUX/cmd.err"
  echo; echo "$fails problem(s) found on $HOST (check INCOMPLETE)."
  exit 1
}

# --- 0. reachable ----------------------------------------------------------
# Three tries, 10 s apart, so a link that is still coming up is not reported as
# a server that is down. ssh's own message is kept and printed: "Network is
# unreachable" (this machine is offline) and "Connection timed out" (the server
# or its firewall) are different problems, and both used to read the same.
#
# The master is started with -f and ALL its stdio redirected to files -- a
# backgrounded ssh that inherits a $(...) pipe holds it open, and the command
# substitution would never return.
head_ "connection"
connected=0
for attempt in 1 2 3; do
  if ssh "${SSH_OPTS[@]}" -o ControlMaster=yes -fN "$HOST" \
       </dev/null >/dev/null 2>"$MUX/err"; then
    connected=1; break
  fi
  [ "$attempt" -lt 3 ] && sleep 10
done
if [ "$connected" = 0 ]; then
  bad "cannot ssh to $HOST with $KEY (3 attempts):"
  sed 's/^/          /' "$MUX/err"
  echo; echo "1 problem: the server is unreachable, so nothing else could be checked."
  exit 1
fi
ok "ssh to $HOST$([ "$attempt" -gt 1 ] && echo " (attempt $attempt)")"

# --- 1..2. nginx state, and what it loads ----------------------------------
remote=$("${SSH[@]}" '
  echo "ACTIVE=$(systemctl is-active nginx 2>/dev/null)"
  echo "ENABLED=$(systemctl is-enabled nginx 2>/dev/null)"
  echo "TEST=$(sudo nginx -t 2>&1 | grep -c "test is successful")"
  echo "TESTERR<<EOT"; sudo nginx -t 2>&1 | grep -E "emerg|\[error\]" ; echo "EOT"
  echo "LOADED<<EOT"; sudo nginx -T 2>/dev/null | sed -n "s/^# configuration file \(.*\):$/\1/p"; echo "EOT"
  echo "CONFD<<EOT"; ls -1 /etc/nginx/conf.d/ 2>/dev/null; echo "EOT"
' 2>"$MUX/cmd.err")
[[ -n $remote ]] || lost "nginx state query"

section() { awk -v k="$1" '$0==k"<<EOT"{f=1;next} $0=="EOT"{f=0} f' <<<"$remote"; }

head_ "nginx service"
[[ $(grep -oP '(?<=^ACTIVE=).*' <<<"$remote")  == active  ]] && ok "running"  || bad "not running (systemctl is-active != active)"
[[ $(grep -oP '(?<=^ENABLED=).*' <<<"$remote") == enabled ]] && ok "enabled at boot" || bad "not enabled — it will not come back after a reboot"
if [[ $(grep -oP '(?<=^TEST=).*' <<<"$remote") == 1 ]]; then
  ok "nginx -t passes"
else
  bad "nginx -t FAILS — a reload or reboot will not come up:"
  section TESTERR | sed 's/^/          /'
fi


# --- certificate ----------------------------------------------------------
# Expiry is invisible to every other check in this script. On 2026-09-24 this
# certificate expired and the site served a browser interstitial for 13 days
# while every check here still looked plausible: curl returns 000 on a TLS
# failure, which reads as "unreachable", not as "expired". certbot renews at 30
# days remaining, so a 21-day threshold fires only once renewal has genuinely
# stopped working.
#
# Coverage is checked too, not just expiry: for a name the certificate lacks,
# nginx still completes the handshake with the one certificate it has, so an
# expiry-only check reports that name as "valid". That is exactly the state
# openpgpkey. is in between its DNS record going live and the certbot expand.
head_ "certificate"
CERT_WARN_DAYS=21
for host in epistemic-ontology.net www.epistemic-ontology.net \
            epistemic-ontology.org www.epistemic-ontology.org \
            openpgpkey.epistemic-ontology.net; do
  pem=$(echo | openssl s_client -servername "$host" -connect "$host:443" 2>/dev/null \
          | openssl x509 2>/dev/null)
  notafter=$(openssl x509 -noout -enddate <<<"$pem" 2>/dev/null | cut -d= -f2)
  if [ -z "$notafter" ]; then
    bad "$host: no certificate readable (TLS handshake failed, or the name does not resolve)"; continue
  fi
  if ! openssl x509 -noout -checkhost "$host" <<<"$pem" 2>/dev/null | grep -q 'does match'; then
    bad "$host: the certificate served does NOT cover this name -- expand it (README: OpenPGP keys)"
    continue
  fi
  left=$(( ( $(date -d "$notafter" +%s) - $(date +%s) ) / 86400 ))
  if   [ "$left" -lt 0 ]; then
    bad "$host: certificate EXPIRED ${left#-} days ago ($notafter)"
  elif [ "$left" -lt "$CERT_WARN_DAYS" ]; then
    bad "$host: expires in $left days ($notafter) -- renewal is not working"
  else
    ok "$host: valid, $left days left"
  fi
done

# The check that would have prevented the outage rather than reported it.
timer=$("${SSH[@]}" 'systemctl is-enabled certbot-renew.timer' 2>/dev/null)
if [ "$timer" = "enabled" ]; then
  ok "certbot-renew.timer enabled"
else
  bad "certbot-renew.timer is '${timer:-unknown}' -- nothing will renew the certificate"
fi


head_ "loaded configuration"
loaded=$(section LOADED | grep -c "conf.d/")
site_loaded=$(section LOADED | grep -c "conf.d/$CONF_NAME")
[[ $site_loaded == 1 ]] && ok "conf.d/$CONF_NAME is loaded" || bad "conf.d/$CONF_NAME is NOT loaded"
if [[ $loaded -le 1 ]]; then
  ok "no other conf.d file is loaded"
else
  bad "$loaded files loaded from conf.d — duplicate server blocks are likely:"
  section LOADED | grep "conf.d/" | sed 's/^/          /'
fi
strays=$(section CONFD | grep -v "^$CONF_NAME$" || true)
if [[ -z $strays ]]; then
  ok "conf.d holds nothing else"
else
  warn "conf.d also holds (not loaded, but one rename from being loaded):"
  sed 's/^/          /' <<<"$strays"
fi

# --- 3. live config vs repo ------------------------------------------------
head_ "config matches this repo"
if "${SSH[@]}" "sudo cat /etc/nginx/conf.d/$CONF_NAME" 2>/dev/null \
   | diff -q - "$REPO/nginx/$CONF_NAME" >/dev/null; then
  ok "live config is byte-identical to nginx/$CONF_NAME"
else
  bad "live config DIFFERS from nginx/$CONF_NAME:"
  "${SSH[@]}" "sudo cat /etc/nginx/conf.d/$CONF_NAME" 2>/dev/null \
    | diff -u - "$REPO/nginx/$CONF_NAME" | head -40 | sed 's/^/          /'
fi

# --- 4. served tree vs built tree ------------------------------------------
head_ "content matches site/"
if [[ -d $REPO/site ]]; then
  # LC_ALL=C on both sides: locale collation orders '-' and '/' differently, so
  # an en_US sort here against a C sort there makes identical trees look like
  # they differ (record-harm/... vs record/...).
  local_manifest=$(cd "$REPO/site" && find . -type f -printf '%P %s\n' | LC_ALL=C sort)
  remote_manifest=$("${SSH[@]}" "cd $WEBROOT && find . -type f -printf '%P %s\n' | LC_ALL=C sort" 2>/dev/null)
  if [[ $local_manifest == "$remote_manifest" ]]; then
    ok "$(wc -l <<<"$local_manifest") files, all present at the same size"
  else
    bad "served tree differs from site/ (name or size):"
    diff <(echo "$local_manifest") <(echo "$remote_manifest") \
      | grep -E '^[<>]' | head -20 | sed 's/^</          only local: /; s/^>/          only live:  /'
    echo "          run: make deploy"
  fi
else
  warn "site/ is not built locally — skipping (run: make build)"
fi

# --- 5. behaviour, probed on the server ------------------------------------
head_ "dereferencing"
probe=$("${SSH[@]}" '
  R="--resolve epistemic-ontology.net:443:127.0.0.1"
  B="https://epistemic-ontology.net"
  for p in / /blog/ /record/ /arith/ /record-harm/ /using/ /about/ /feed.xml /sitemap.xml; do
    echo "CODE $p $(curl -s $R -o /dev/null -w "%{http_code}" $B$p)"
  done
  for p in /record /record-harm /arith; do
    echo "NEG $p $(curl -sI $R -H "Accept: text/turtle" $B$p | tr -d "\r" | awk "/^HTTP/{c=\$2} /^[Ll]ocation:/{l=\$2} END{print c\" \"l}")"
  done
  echo "CORS $(curl -sI $R -H "Accept: text/turtle" -H "Origin: https://example.com" $B/record \
          | tr -d "\r" | grep -ci "access-control-allow-origin")"
  echo "VARY $(curl -sI $R -H "Accept: text/turtle" $B/record | tr -d "\r" | grep -ci "^vary")"
  echo "CTYPE $(curl -sI $R $B/record/record-ontology.ttl | tr -d "\r" | grep -i "^content-type" | cut -d" " -f2-)"
  echo "HTMLCC $(curl -sI $R $B/ | tr -d "\r" | grep -i "^cache-control" | cut -d" " -f2- | tr -d " ")"
  echo "CSSREF $(curl -s $R $B/ | grep -o "href=\"/style[^\"]*\"" | head -1 | sed "s/href=.//; s/.$//")"
  echo "EXAMPLE $(curl -sI $R $B/record/examples/saccheri | head -1 | tr -d "\r" | awk "{print \$2}")"
  echo "MOVED $(curl -sI $R $B/record/cogito.ttl | head -1 | tr -d "\r" | awk "{print \$2}")"
' 2>"$MUX/cmd.err")
[[ -n $probe ]] || lost "dereferencing probe"

while read -r _ path code; do
  [[ $code == 200 ]] && ok "$path -> 200" || bad "$path -> $code"
done < <(grep '^CODE ' <<<"$probe")

while read -r _ path code loc; do
  if [[ $code == 303 && $loc == *.ttl ]]; then ok "$path negotiates -> 303 $loc"
  else bad "$path -> $code $loc (expected 303 to a .ttl)"; fi
done < <(grep '^NEG ' <<<"$probe")

[[ $(grep '^CORS '  <<<"$probe" | awk '{print $2}') -ge 1 ]] \
  && ok "CORS present on the 303 (cross-origin fetch of the IRI works)" \
  || bad "no Access-Control-Allow-Origin on the 303 — browser fetch of the namespace IRI fails"
[[ $(grep '^VARY '  <<<"$probe" | awk '{print $2}') -ge 1 ]] \
  && ok "Vary: Accept on the negotiated response" \
  || bad "no Vary: Accept — caches may serve the wrong representation"
ctype=$(grep '^CTYPE ' <<<"$probe" | cut -d' ' -f2-)
[[ $ctype == *"text/turtle"* && $ctype == *"charset=utf-8"* ]] \
  && ok "Turtle served as $ctype" \
  || bad "Turtle content-type is '$ctype' (expected text/turtle; charset=utf-8)"
htmlcc=$(grep '^HTMLCC ' <<<"$probe" | cut -d' ' -f2-)
[[ $htmlcc == *"no-cache"* ]] \
  && ok "HTML sends Cache-Control: $htmlcc" \
  || bad "HTML Cache-Control is '${htmlcc:-none}' — browsers may heuristically serve stale pages, which breaks the fingerprinted stylesheet"
cssref=$(grep '^CSSREF ' <<<"$probe" | cut -d' ' -f2-)
# An empty $cssref would probe the home page itself, get 200, and pass.
[[ -n $cssref ]] || cssref="/(home page links to no stylesheet)"
cssrefcode=$("${SSH[@]}" "curl -s --resolve epistemic-ontology.net:443:127.0.0.1 -o /dev/null -w '%{http_code}' https://epistemic-ontology.net$cssref" 2>/dev/null)
[[ $cssrefcode == 200 ]] \
  && ok "the stylesheet the page links to resolves ($cssref)" \
  || bad "the page links to $cssref which returns $cssrefcode — the site will render unstyled"
[[ $(grep '^EXAMPLE ' <<<"$probe" | awk '{print $2}') == 303 ]] \
  && ok "example IRIs dereference" || bad "bare example IRI did not 303"
[[ $(grep '^MOVED ' <<<"$probe" | awk '{print $2}') == 301 ]] \
  && ok "moved files still redirect" || bad "the /record/cogito.ttl compatibility redirect is gone"

# --- 6. OpenPGP Web Key Directory -------------------------------------------
# From HERE, over the public network, exactly as a mail client does it -- so
# this exercises DNS, the certificate and the served bytes together. Every key
# in site/ must be served, byte-identical, by both methods.
head_ "web key directory"
WKD_HU="$REPO/site/.well-known/openpgpkey/epistemic-ontology.net/hu"
if compgen -G "$WKD_HU/*" >/dev/null; then
  declare -A WKD_BASE=(
    [direct]=https://epistemic-ontology.net/.well-known/openpgpkey
    [advanced]=https://openpgpkey.epistemic-ontology.net/.well-known/openpgpkey/epistemic-ontology.net
  )
  methods=(direct)
  if [[ -z $(dig +short openpgpkey.epistemic-ontology.net 2>/dev/null) ]]; then
    warn "openpgpkey.epistemic-ontology.net does not resolve -- clients use the direct method only"
  else
    methods+=(advanced)
  fi
  got=$(mktemp)
  for m in "${methods[@]}"; do
    res=$(curl -s -o /dev/null -w '%{http_code}' "${WKD_BASE[$m]}/policy")
    [[ $res == 200 ]] && ok "$m: policy -> 200" \
      || bad "$m: policy -> $res$([[ $m == advanced ]] && echo ' (000 = TLS failure; clients will NOT fall back to direct)')"
    for f in "$WKD_HU"/*; do
      h=$(basename "$f")
      res=$(curl -s -o "$got" -w '%{http_code} %{content_type}' "${WKD_BASE[$m]}/hu/$h")
      if [[ $res == "200 application/octet-stream" ]] && cmp -s "$f" "$got"; then
        ok "$m: hu/$h served, identical to site/"
      elif [[ $res == 200* ]]; then
        bad "$m: hu/$h -> $res, but the bytes differ from site/ (deploy is behind?)"
      else
        bad "$m: hu/$h -> $res"
      fi
    done
  done
  rm -f "$got"
else
  warn "no keys in site/.well-known -- nothing to check (./wkd-key.sh, then make build)"
fi

# --- summary ---------------------------------------------------------------
echo
if [[ $fails -eq 0 ]]; then
  echo "server healthy — config, content and dereferencing all as expected."
else
  echo "$fails problem(s) found on $HOST."
fi
exit $(( fails > 0 ))
