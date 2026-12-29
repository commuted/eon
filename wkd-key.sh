#!/usr/bin/env bash
# Publish (or refresh) OpenPGP public keys in the site's Web Key Directory.
#
# WKD lets a mail client find the key for an address from the address alone:
# GnuPG, Thunderbird, Proton and others fetch
#
#   https://openpgpkey.epistemic-ontology.net/.well-known/openpgpkey/epistemic-ontology.net/hu/<hash>
#                                                     (the "advanced" method; tried first)
#   https://epistemic-ontology.net/.well-known/openpgpkey/hu/<hash>
#                                                     (the "direct" method; fallback)
#
# where <hash> is the z-base-32 SHA-1 of the lower-cased local part. Both URLs
# are served from the one tree this script writes, under static/ so build.py
# copies it into site/ -- see the WKD section of nginx/epistemic-ontology.net.conf.
#
# The keys are taken from the LOCAL public keyring. These addresses are hosted
# at Proton, which holds the secret keys, so the workflow after Proton creates
# or rotates a key is: export the public key from Proton (Settings ->
# Encryption and keys -> Export public key), `gpg --import` it, re-run this.
#
# Every key in the keyring whose user ID is exactly <addr> goes into the one
# file -- WKD allows several, and after a Proton rotation the old key should
# stay published until mail encrypted to it is no longer expected. Delete a key
# from the keyring first if it should stop being published.
#
# Usage:
#     ./wkd-key.sh commuted@epistemic-ontology.net [more@epistemic-ontology.net ...]
#     make build          # then rebuild, so site/ carries the change
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DOMAIN="epistemic-ontology.net"
DEST="$HERE/static/.well-known/openpgpkey/$DOMAIN"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ $# -gt 0 ] || { sed -n '2,29p' "$0"; exit 2; }
command -v gpg >/dev/null            || die "gpg not found"
command -v gpg-wks-client >/dev/null \
  || [ -x /usr/lib/gnupg/gpg-wks-client ] || die "gpg-wks-client not found (part of GnuPG)"
WKS=$(command -v gpg-wks-client || echo /usr/lib/gnupg/gpg-wks-client)

mkdir -p "$DEST/hu"
# The policy file MUST exist for the advanced method to be recognised; empty
# (or comments only) means "no special policy".
[ -f "$DEST/policy" ] || printf '# Policy flags for domain %s\n' "$DOMAIN" > "$DEST/policy"

for addr in "$@"; do
  addr=$(printf '%s' "$addr" | tr '[:upper:]' '[:lower:]')
  case "$addr" in
    *@"$DOMAIN") ;;
    *) die "$addr is not an address at $DOMAIN -- WKD for it is served elsewhere" ;;
  esac

  # `<addr>` is GnuPG's exact-mailbox match, so foo@ does not pick up xfoo@.
  fprs=$(gpg --with-colons --list-keys "<$addr>" 2>/dev/null \
           | awk -F: '$1=="pub"{want=1} $1=="fpr"&&want{print $10; want=0}')
  [ -n "$fprs" ] || die "no public key for <$addr> in the keyring (gpg --import it first)"

  hash=$("$WKS" --print-wkd-hash "$addr" | awk '{print $1}')
  out="$DEST/hu/$hash"
  tmp="$out.tmp"
  # Binary, not armored: WKD serves raw OpenPGP packets. export-minimal drops
  # third-party signatures; keep-uid drops any user ID that is not this address,
  # so a key carrying several addresses does not advertise the others here.
  # shellcheck disable=SC2086
  gpg --export --export-options export-minimal \
      --export-filter "keep-uid=mbox = $addr" $fprs > "$tmp"
  [ -s "$tmp" ] || { rm -f "$tmp"; die "export for <$addr> came out empty"; }
  mv "$tmp" "$out"

  printf '%s -> %s\n' "$addr" "${out#"$HERE"/}"
  gpg --show-keys --with-colons "$out" \
    | awk -F: '$1=="pub"{want=1} $1=="fpr"&&want{print "    " $10; want=0}'
done

echo
echo "now: make build   (copies static/.well-known into site/)"
