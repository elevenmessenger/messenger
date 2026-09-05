#!/usr/bin/env sh
# The payment page is stateless and uses the existing instance billing rail.
# Attach an isolated HTTPS hostname to an already deployed, always-on instance.
# Never replaces a route, writes a secret, or enables donations automatically.
set -eu
cmd="${1:-help}"
instance="${2:-}"
payment="${3:-}"
box="${4:-${LCHAT_CANARY_BOX:-elevendev-fi}}"
usage() {
  echo 'usage: ops payments status [box] | inspect <instance-host> [box] | configure <instance-host> <payment-host> [box] | verify <payment-host>'
}
valid_host() {
  printf '%s\n' "$1" | LC_ALL=C grep -Eq '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$' &&
    case "$1" in *..*|*.-*|*-.*) false ;; *.*) true ;; *) false ;; esac
}
remote() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$box" "$@"; }
case "$cmd" in
status)
  box="${2:-${LCHAT_CANARY_BOX:-elevendev-fi}}"
  remote 'sudo -n /opt/lchat/lchat instances'
  ;;
inspect)
  valid_host "$instance" || { usage >&2; exit 2; }
  box="${3:-${LCHAT_CANARY_BOX:-elevendev-fi}}"
  # Report presence/mode only. Never print keys, tokens, account details or
  # unrelated env values. Permission errors remain errors (no sudo fallback).
  remote "python3 - '$instance'" <<'PYREMOTE'
import pathlib,sys
for name in (sys.argv[1], 'cloud'):
    path=pathlib.Path('/data')/(name+'.env')
    try:
        pairs=dict(line.split('=',1) for line in path.read_text().splitlines() if '=' in line and not line.startswith('#'))
    except FileNotFoundError:
        print(name+': env absent'); continue
    except PermissionError:
        print(name+': env inspection unavailable to this operator'); continue
    print(name+':')
    for key in ('LCHAT_STRIPE_CONNECT_KEY','LCHAT_STRIPE_CONNECT_WEBHOOK_SECRET','LCHAT_STRIPE_CONNECT_PUBLISHABLE_KEY','LCHAT_STRIPE_MANAGED_KEY','LCHAT_STRIPE_MANAGED_PUBLISHABLE_KEY','LCHAT_STRIPE_SECRET_KEY','LCHAT_STRIPE_PUBLISHABLE_KEY','LCHAT_STRIPE_PUBLIC_KEY'):
        value=pairs.get(key,'').strip().strip(chr(34)).strip(chr(39))
        mode='absent' if not value else ('test' if value.startswith(('sk_test_','pk_test_','rk_test_')) else 'live' if value.startswith(('sk_live_','pk_live_','rk_live_')) else 'configured')
        print('  '+key+': '+mode)
PYREMOTE
  ;;
configure)
  valid_host "$instance" && valid_host "$payment" || { usage >&2; exit 2; }
  [ "$instance" != "$payment" ] || { echo 'The payment host must differ from the chat host.' >&2; exit 2; }
  routes="$(remote 'sudo -n /opt/lchat/lchat instances')"
  row="$(printf '%s\n' "$routes" | awk -v host="$instance" '$1==host {print}')"
  [ -n "$row" ] || { echo 'Instance is not registered.' >&2; exit 1; }
  # HOST KIND STATUS VERSION HIBERNATE CANARY REPLICATION SOCKET
  printf '%s\n' "$row" | awk '$2=="instance" && $3=="ready" && $5=="-" {ok=1} END {exit !ok}' || {
    echo 'Checkout needs a ready, always-on instance (a service alias cannot wake a sleeping instance).' >&2; exit 1;
  }
  socket="$(printf '%s\n' "$row" | awk '{print $NF}')"
  case "$socket" in /run/lchat/*.sock) ;; *) echo 'Unexpected instance socket.' >&2; exit 1 ;; esac
  # Only allow the socket shape derived from the validated hostname.
  [ "$socket" = "/run/lchat/$instance.sock" ] || { echo 'Unexpected instance socket.' >&2; exit 1; }
  existing="$(printf '%s\n' "$routes" | awk -v host="$payment" '$1==host {print}')"
  if [ -n "$existing" ]; then
    printf '%s\n' "$existing" | awk -v sock="$socket" '$2=="service" && $3=="ready" && $NF==sock {ok=1} END {exit !ok}' || {
      echo 'Payment hostname is already in use; refusing to replace its route.' >&2; exit 1;
    }
  fi
  # Refuse old builds BEFORE creating the public route. Host-scoped checkout
  # must be present or this alias could otherwise expose a second chat origin.
  result="$(remote "curl --silent --show-error --unix-socket '$socket' -H 'Host: $instance' http://localhost/static/donation-payment.js")"
  printf '%s' "$result" | grep -Fq 'stripe.confirmPayment' || {
    echo 'Deploy the Donations build to this instance before configuring checkout.' >&2; exit 1;
  }
  remote "sudo -n /opt/lchat/lchat env set '$instance' 'LCHAT_DONATION_PAYMENT_ORIGIN=https://$payment'"
  # Verify both the payment page and the absent chat/API routes on the socket
  # before exposing it through the router. env set reports failures as text.
  remote "curl --fail --silent --show-error --unix-socket '$socket' -H 'Host: $payment' http://localhost/donations/pay" | grep -Fq 'donation-payment.js'
  for path in / /api/version /static/shell.js /sw.js; do
    status="$(remote "curl --silent --output /dev/null --write-out '%{http_code}' --unix-socket '$socket' -H 'Host: $payment' 'http://localhost$path'")"
    [ "$status" = 404 ] || { echo "Payment isolation failed at $path ($status)." >&2; exit 1; }
  done
  if [ -z "$existing" ]; then
    remote "sudo -n /opt/lchat/lchat add-service '$payment' --socket '$socket'"
  fi
  echo "Checkout route ready: https://$payment/donations/pay"
  echo 'Donations remain disabled. Stripe credentials and account configuration are unchanged.'
  echo "Verify DNS/TLS with: ./deploy/ops payments verify $payment"
  ;;
verify)
  payment="${2:-}"
  valid_host "$payment" || { usage >&2; exit 2; }
  curl --fail --silent --show-error --max-time 30 "https://$payment/donations/pay" | grep -Fq 'donation-payment.js'
  for path in / /api/version /static/shell.js /sw.js; do
    status="$(curl --silent --show-error --max-time 20 --output /dev/null --write-out '%{http_code}' "https://$payment$path")"
    [ "$status" = 404 ] || { echo "Payment isolation failed at $path ($status)." >&2; exit 1; }
  done
  echo 'Payment HTML, public DNS/TLS, and chat/API isolation verified.'
  ;;
help|-h|--help) usage ;;
*) usage >&2; exit 2 ;;
esac
