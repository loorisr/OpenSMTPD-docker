#!/bin/bash
# The literal $, backticks and backslashes in test data are intentional.
# shellcheck disable=SC1003,SC2016
# Runtime tests against a built image: tests/smoke.sh IMAGE
# Uses a fake upstream SMTP server on a private Docker network without internet access.
set -u

IMAGE="${1:?usage: smoke.sh IMAGE}"
DIR="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
ID="opensmtpd-smoke-$$"
RELAY="$ID-relay"
UPSTREAM="$ID-upstream"
SPOOL="$ID-spool"
CAPS=(--cap-drop ALL --cap-add CHOWN --cap-add DAC_READ_SEARCH --cap-add FOWNER
  --cap-add SETGID --cap-add SETUID --cap-add SYS_CHROOT)
HARDENED=(--read-only --tmpfs /tmp --tmpfs /run "${CAPS[@]}" --security-opt no-new-privileges:true)
PLAIN=(-e SMTP_HOST=upstream -e SMTP_PORT=25 -e SMTP_TLS=off)
TLS=(-e SMTP_HOST=upstream -e SMTP_PORT=465 -e SMTP_STARTTLS=off)
LOGIN=(-e SMTP_AUTH=on -e SMTP_USER=user@x.example)
TRUST=(-v "$WORK/certs/cert.pem:/etc/ssl/cert.pem:ro")
failures=0
count=0

cleanup() {
  docker rm -fv "$RELAY" "$UPSTREAM" >/dev/null 2>&1
  docker volume rm "$SPOOL" >/dev/null 2>&1
  docker network rm "$ID" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1: expected [$2], got [$3]"
    docker logs "$RELAY" 2>&1 | tail -n 15
    failures=$((failures + 1))
  fi
}

wait_for() { # tenths of a second, command...
  local tries="$1"
  shift
  for _ in $(seq 1 "$tries"); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
}

listening() { docker exec "$RELAY" sh -c "netstat -ltn | grep -q ':2500 '"; }
relay_log() { docker logs "$RELAY" 2>&1 | grep -qa "$1"; }
upstream_log() { docker logs "$UPSTREAM" 2>&1; }
received() { upstream_log | grep -qa "RCPT TO:<$1>"; }

start_upstream() {
  docker run -d --init --name "$UPSTREAM" --network "$ID" --network-alias upstream --network-alias wrong-name \
    -v "$DIR:/tests:ro" -v "$WORK/certs:/certs:ro" python:3-alpine python3 -I /tests/fake_smtp.py >/dev/null
  wait_for 300 docker exec "$UPSTREAM" python3 -I -c "import socket;socket.create_connection(('127.0.0.1',587),1)" \
    || { echo "FAIL - the fake upstream server did not start"; exit 1; }
}

start() {
  docker rm -fv "$RELAY" >/dev/null 2>&1
  docker run -d --name "$RELAY" --network "$ID" "${HARDENED[@]}" "$@" >/dev/null
  if ! wait_for 300 listening; then
    echo "FAIL - container did not start listening"
    docker logs "$RELAY"
    failures=$((failures + 1))
  fi
}

# Sends from another container, like a real client. Sets CODE, and RCPT to a unique recipient.
send() {
  count=$((count + 1))
  RCPT="rcpt$count@x.example"
  CODE="$(docker run --rm --network "$ID" -v "$DIR:/tests:ro" python:3-alpine \
    python3 -I /tests/smtp_client.py "$RELAY" sender@client.example "$RCPT")"
}

delivers() { # description: sends a mail and expects it upstream
  send
  check "$1: accepted" 250 "$CODE"
  wait_for 200 received "$RCPT"
  check "$1: delivered" 0 $?
}

refused() { # description, expected error, docker arguments...
  local description="$1" message="$2" output
  shift 2
  if output="$(docker run --rm "$@" 2>&1)"; then output="started"; fi
  case "$output" in *"error: "*"$message"*) output="$message" ;; esac
  check "$description" "$message" "$output"
}

mkdir "$WORK/certs"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=upstream -addext subjectAltName=DNS:upstream \
  -keyout "$WORK/certs/key.pem" -out "$WORK/certs/cert.pem" 2>/dev/null
chmod 755 "$WORK" "$WORK/certs"
chmod 644 "$WORK"/certs/*
docker network create --internal "$ID" >/dev/null
start_upstream

echo "# plain relay with the hardened flags"
start "${PLAIN[@]}" "$IMAGE"
delivers "plain"
check "envelope sender is kept" 1 "$(upstream_log | grep -ac 'MAIL FROM:<sender@client.example>')"
check "generated files are private" "-rw------- -rw-------" \
  "$(docker exec "$RELAY" ls -l /tmp/secrets /tmp/smtpd.conf | cut -d' ' -f1 | xargs)"

echo "# TLS, authentication and forced sender"
start "${TLS[@]}" "${LOGIN[@]}" "${TRUST[@]}" -e SMTP_PASSWORD=simple -e SMTP_FROM=forced@x.example "$IMAGE"
delivers "TLS with a trusted certificate"
check "login over TLS" 1 "$(upstream_log | grep -acF 'LOGIN|tls|True|[user@x.example]|[simple]')"
check "envelope sender is forced" 1 "$(upstream_log | grep -ac 'MAIL FROM:<forced@x.example>')"
start -e SMTP_HOST=upstream "${LOGIN[@]}" "${TRUST[@]}" -e SMTP_PASSWORD=starttls "$IMAGE"
delivers "STARTTLS on the default port"
check "login after STARTTLS" 1 "$(upstream_log | grep -acF 'LOGIN|starttls|True|[user@x.example]|[starttls]')"
start -e SMTP_HOST=upstream -e SMTP_PORT=25 "${LOGIN[@]}" -e SMTP_PASSWORD=must-not-leak "$IMAGE"
send
wait_for 200 relay_log 'mta error'
check "STARTTLS cannot be downgraded: error" 0 $?
check "STARTTLS cannot be downgraded: no login" 0 "$(upstream_log | grep -acF must-not-leak)"

echo "# certificate verification"
start "${TLS[@]}" "$IMAGE"
send
wait_for 200 relay_log 'certificate verification failed'
check "untrusted certificate is refused" 0 $?
start -e SMTP_HOST=wrong-name -e SMTP_PORT=465 -e SMTP_STARTTLS=off "${TRUST[@]}" "$IMAGE"
send
wait_for 200 relay_log 'mta error'
check "certificate for another name is refused" 0 $?
received "$RCPT"
check "certificate for another name: nothing sent" 1 $?
start "${TLS[@]}" -e SMTP_TLS_CHECKCERT=off "$IMAGE"
delivers "SMTP_TLS_CHECKCERT=off"

echo "# passwords reach upstream unchanged"
for password in 'with space' '#start' 'qu"ote' 'end\' ' leading' '"wrapped"' "sq'uote" '$HOME`x`' 'a:b%c'; do
  start "${TLS[@]}" "${LOGIN[@]}" "${TRUST[@]}" -e "SMTP_PASSWORD=$password" "$IMAGE"
  send
  wait_for 200 received "$RCPT"
  check "password [$password]" 1 "$(upstream_log | grep -acF "|[$password]")"
done

echo "# secrets"
printf 'user@x.example\n' > "$WORK/user"
printf 'S3CRET-FILE\n' > "$WORK/password"
chmod 600 "$WORK/user" "$WORK/password" # owned by the host user, not by root
start "${TLS[@]}" "${TRUST[@]}" -e SMTP_AUTH=on -v "$WORK/user:/s/user:ro" -v "$WORK/password:/s/password:ro" \
  -e SMTP_USER_FILE=/s/user -e SMTP_PASSWORD_FILE=/s/password "$IMAGE"
delivers "_FILE variables"
check "_FILE secrets are used" 1 "$(upstream_log | grep -acF '[user@x.example]|[S3CRET-FILE]')"
check "smtpd keeps no SMTP_ variable" 0 \
  "$(docker exec "$RELAY" sh -c 'tr "\0" "\n" < /proc/1/environ' | grep -c '^SMTP_')"

echo "# the queue survives an outage and a new container"
docker rm -f "$UPSTREAM" >/dev/null
start "${PLAIN[@]}" -v "$SPOOL:/var/spool/smtpd" "$IMAGE"
send
check "mail is accepted while upstream is down" 250 "$CODE"
wait_for 300 relay_log 'result="TempFail"'
check "delivery is postponed" 0 $?
check "mail is listed in the queue" 1 "$(docker exec -u 0:smtpq "$RELAY" smtpctl show queue | grep -c "$RCPT")"
start_upstream
start "${PLAIN[@]}" -v "$SPOOL:/var/spool/smtpd" "$IMAGE"
docker exec -u 0:smtpq "$RELAY" smtpctl schedule all >/dev/null # do not wait for the next retry
wait_for 300 received "$RCPT"
check "queued mail is delivered by a new container" 0 $?

echo "# invalid configuration is refused"
refused "missing SMTP_HOST" "SMTP_HOST must be defined" "$IMAGE"
refused "login without TLS" "requires SMTP_TLS=on" "${PLAIN[@]}" "${LOGIN[@]}" -e SMTP_PASSWORD=p "$IMAGE"
refused "login without password" "requires SMTP_USER and SMTP_PASSWORD" "${TLS[@]}" "${LOGIN[@]}" "$IMAGE"
refused "password ending with a space" "must not end with a space" "${TLS[@]}" "${LOGIN[@]}" -e 'SMTP_PASSWORD=p ' "$IMAGE"
refused "colon in the user" "must not contain colons" "${TLS[@]}" -e SMTP_AUTH=on -e SMTP_USER=a:b -e SMTP_PASSWORD=p "$IMAGE"
refused "invalid on/off value" "SMTP_TLS must be on or off" -e SMTP_HOST=x -e SMTP_TLS=yes "$IMAGE"
refused "quote in SMTP_HOST" "must be host names" -e 'SMTP_HOST=x" tls no-verify' "$IMAGE"
refused "quote in SMTP_FROM" "plain email address" -e SMTP_HOST=x -e 'SMTP_FROM=a"b' "$IMAGE"
refused "invalid port" "must be a number" -e SMTP_HOST=x -e SMTP_PORT=smtp "$IMAGE"
refused "line break" "must not contain line breaks" -e SMTP_HOST=x -e "SMTP_PASSWORD=$(printf 'a\nb')" "$IMAGE"
refused "variable and _FILE both set" "are exclusive" -e SMTP_HOST=x -e SMTP_FROM=a -e SMTP_FROM_FILE=/x "$IMAGE"
refused "missing _FILE target" "does not exist" -e SMTP_HOST=x -e SMTP_PASSWORD_FILE=/nope "$IMAGE"

echo "# healthcheck and shutdown"
health() { [ "$(docker inspect "$RELAY" --format '{{.State.Health.Status}}')" = "$1" ]; }
start "${PLAIN[@]}" --health-interval=1s --health-start-period=0s "$IMAGE"
wait_for 200 health healthy
check "healthcheck turns healthy" 0 $?
docker stop -t 10 "$RELAY" >/dev/null
check "SIGTERM is handled" no "$([ "$(docker inspect "$RELAY" --format '{{.State.ExitCode}}')" = 137 ] && echo killed || echo no)"
docker rm -fv "$RELAY" >/dev/null 2>&1
docker run -d --name "$RELAY" --health-interval=1s --health-retries=2 --health-start-period=0s \
  --entrypoint sleep "$IMAGE" 60 >/dev/null
wait_for 200 health unhealthy
check "healthcheck detects a closed port" 0 $?

echo
if [ "$failures" -ne 0 ]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
