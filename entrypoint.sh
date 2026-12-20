#!/bin/sh
# shellcheck disable=SC2153,SC2154 # variables are assigned dynamically by file_env
set -e

CONFIG_FILE="/tmp/smtpd.conf"
SECRETS_FILE="/tmp/secrets"

# The secrets file holds credentials: it must never exist with wider permissions.
umask 077

NEWLINE='
'
CARRIAGE_RETURN="$(printf '\r')"

die() {
  echo >&2 "error: $*"
  exit 1
}

file_env() {
  var="$1"
  fileVar="${var}_FILE"
  def="${2:-}"

  eval "var_val=\${$var:-}"
  eval "file_var_val=\${$fileVar:-}"

  if [ -n "$var_val" ] && [ -n "$file_var_val" ]; then
    die "both $var and $fileVar are set (but are exclusive)"
  fi

  val="$def"
  if [ -n "$var_val" ]; then
    val="$var_val"
  elif [ -n "$file_var_val" ]; then
    [ -f "$file_var_val" ] || die "file $file_var_val does not exist"
    val="$(cat "$file_var_val")"
  fi

  # Both generated files are line-based: a line break would inject another entry.
  case "$val" in
    *"$NEWLINE"* | *"$CARRIAGE_RETURN"*) die "$var must not contain line breaks" ;;
  esac

  eval "$var=\$val"
  unset "$fileVar"
}

on_off() {
  eval "value=\$$1"
  case "$value" in
    on | off) ;;
    *) die "$1 must be on or off" ;;
  esac
}

file_env SMTP_HOST
file_env SMTP_PORT 587
file_env SMTP_TLS on
file_env SMTP_STARTTLS on
file_env SMTP_TLS_CHECKCERT on
file_env SMTP_AUTH off
file_env SMTP_USER
file_env SMTP_PASSWORD
file_env SMTP_FROM
file_env SMTP_DOMAIN "$(hostname)"

[ -n "$SMTP_HOST" ] || die "SMTP_HOST must be defined"
for var in SMTP_TLS SMTP_STARTTLS SMTP_TLS_CHECKCERT SMTP_AUTH; do
  on_off "$var"
done

# These values are written inside quotes in smtpd.conf.
case "$SMTP_HOST$SMTP_DOMAIN" in
  *[!A-Za-z0-9._-]*) die "SMTP_HOST and SMTP_DOMAIN must be host names or IPv4 addresses" ;;
esac
case "$SMTP_PORT" in
  *[!0-9]*) die "SMTP_PORT must be a number" ;;
esac
case "$SMTP_FROM" in
  *[\"\\\$[:space:]]*) die "SMTP_FROM must be a plain email address" ;;
esac

if [ "$SMTP_TLS" = off ]; then
  scheme="smtp+notls"
elif [ "$SMTP_STARTTLS" = on ]; then
  scheme="smtp+tls"
else
  scheme="smtps"
fi

options=""
label=""
: > "$SECRETS_FILE"
if [ "$SMTP_AUTH" = on ]; then
  if [ -z "$SMTP_USER" ] || [ -z "$SMTP_PASSWORD" ]; then
    die "SMTP_AUTH=on requires SMTP_USER and SMTP_PASSWORD"
  fi
  [ "$SMTP_TLS" = on ] || die "SMTP_AUTH=on requires SMTP_TLS=on: OpenSMTPD never sends credentials unencrypted"
  case "$SMTP_USER" in
    *:* | *[[:space:]]*) die "SMTP_USER must not contain colons or spaces" ;;
  esac
  # OpenSMTPD would silently strip it and authentication would fail.
  case "$SMTP_PASSWORD" in
    *[[:space:]]) die "SMTP_PASSWORD must not end with a space" ;;
  esac
  printf 'relay %s:%s\n' "$SMTP_USER" "$SMTP_PASSWORD" > "$SECRETS_FILE"
  label="relay@"
  options="$options auth <secrets>"
fi
if [ "$SMTP_TLS" = on ] && [ "$SMTP_TLS_CHECKCERT" = off ]; then
  options="$options tls no-verify"
fi
if [ -n "$SMTP_FROM" ]; then
  options="$options mail-from \"$SMTP_FROM\""
fi

cat > "$CONFIG_FILE" <<EOL
table secrets file:$SECRETS_FILE
listen on 0.0.0.0 port 2500 hostname "$SMTP_DOMAIN"
action "relay" relay host "$scheme://$label$SMTP_HOST:$SMTP_PORT" helo "$SMTP_DOMAIN"$options
match from any for any action "relay"
EOL

unset SMTP_HOST SMTP_PORT SMTP_TLS SMTP_STARTTLS SMTP_TLS_CHECKCERT SMTP_AUTH \
  SMTP_USER SMTP_PASSWORD SMTP_FROM SMTP_DOMAIN val var_val value

# The spool may be a fresh bind mount.
chmod 711 /var/spool/smtpd

echo "Starting: $*"
exec "$@"
