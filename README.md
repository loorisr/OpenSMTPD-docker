# OpenSMTPD-docker

Docker image for running [OpenSMTPD](https://www.opensmtpd.org/) as an outgoing SMTP relay **with a queue**. It accepts mail on port 2500 and forwards it to an upstream SMTP server. If that server or DNS is unavailable, mail waits on disk and is retried automatically.

It is lightweight (about 23 MB) and available for `linux/amd64` and `linux/arm64`. Each build is scanned with [Trivy](https://trivy.dev/) and is not published if a fixable high or critical vulnerability is found.

It uses the same port and main variables as [msmtpd-docker](https://github.com/loorisr/msmtpd-docker), which is simpler but has no queue.

> [!WARNING]
> The relay accepts mail from any client without authentication. Only attach it to private Docker networks, and never publish port 2500 on a public interface.

## Quick start

```sh
mkdir -p secrets
printf '%s' 'your-password' > secrets/smtp_password.txt
chmod 600 secrets/smtp_password.txt
```

```yaml
# docker-compose.yml
services:
  opensmtpd:
    image: ghcr.io/loorisr/opensmtpd-docker:latest
    container_name: opensmtpd
    hostname: opensmtpd
    restart: unless-stopped
    read_only: true
    tmpfs:
      - /tmp
      - /run
    volumes:
      - spool:/var/spool/smtpd
    cap_drop:
      - ALL
    cap_add:
      - CHOWN
      - DAC_READ_SEARCH
      - FOWNER
      - SETGID
      - SETUID
      - SYS_CHROOT
    security_opt:
      - no-new-privileges:true
    secrets:
      - smtp_password
    environment:
      - TZ=UTC
      - SMTP_HOST=smtp.example.com
      - SMTP_PORT=465
      - SMTP_STARTTLS=off
      - SMTP_AUTH=on
      - SMTP_USER=your-email@example.com
      - SMTP_PASSWORD_FILE=/run/secrets/smtp_password
      - SMTP_FROM=your-email@example.com

volumes:
  spool:

secrets:
  smtp_password:
    file: ./secrets/smtp_password.txt
```

Applications on the same Docker network can then send mail via `opensmtpd:2500`, without TLS or credentials.

## Environment variables

| Variable | Default | Description |
| --- | --- | --- |
| `SMTP_HOST` | (required) | Upstream SMTP server, host name or IPv4 address |
| `SMTP_PORT` | `587` | Upstream SMTP server port |
| `SMTP_TLS` | `on` | `on` / `off`. Use TLS; delivery fails rather than falling back to plain text |
| `SMTP_STARTTLS` | `on` | `on` / `off`. With TLS, use STARTTLS (`on`) or connect directly in TLS (`off`, usually port 465) |
| `SMTP_TLS_CHECKCERT` | `on` | `on` / `off`. Verify the TLS certificate |
| `SMTP_AUTH` | `off` | `on` / `off`. Log in to the upstream server; requires `SMTP_TLS=on` |
| `SMTP_USER` | | Username, without colons or spaces |
| `SMTP_PASSWORD` | | Password; it cannot end with a space |
| `SMTP_FROM` | | If set, replaces the envelope sender, unless it is empty (see [Sender](#sender)). The `From` header is not changed |
| `SMTP_DOMAIN` | container hostname | Name announced to clients and to the upstream server |
| `TZ` | `UTC` | Container timezone (e.g. `Europe/Paris`) |

All `SMTP_*` variables support the `_FILE` suffix to read the value from a file, such as a Docker secret. The container refuses to start if a value is invalid, or if a variable and its `_FILE` counterpart are both set.

## Sender

**Applications must set their own sender.** Unlike msmtpd, OpenSMTPD does not add a missing `From` header, and `SMTP_FROM` does not replace an empty envelope sender (`from=<>` in the logs). The upstream server may accept such a mail, which is then likely to be rejected or marked as spam later, without any error in the relay logs.

For example, the Node-RED e-mail node without authentication sends no sender at all: set `msg.from` before it, with a change node.

## Queue

A `250` reply means that the mail is in the queue, not that it has been delivered: delivery errors appear in the container logs, not in the application. Mail that cannot be delivered is returned to its envelope sender, through the same upstream server.

Keep `/var/spool/smtpd` on a named volume, otherwise queued mail is lost when the container is recreated.

The first retry happens after about 7 minutes, then less and less often. After 4 days, OpenSMTPD gives up and returns the mail to its sender. Recreating the container does not reset the delay. To inspect the queue or retry immediately:

```sh
docker exec -u 0:smtpq opensmtpd smtpctl show queue     # list queued mail
docker exec -u 0:smtpq opensmtpd smtpctl schedule all   # retry now
```

`-u 0:smtpq` is needed because `no-new-privileges` disables the setgid bit of `smtpctl`.

The healthcheck only verifies that port 2500 is open: the container stays `healthy` while the upstream server is down.

## Security

- `smtpd` starts as root, then runs its network and queue processes as unprivileged users, in a chroot. It cannot be started with `user:`.
- It runs read-only, with a tmpfs on `/tmp` and `/run` and only the capabilities listed above.
- Credentials are stored only in `/tmp/secrets` inside the container (chmod 600). **A secret passed directly as a variable remains readable** with `docker inspect`; use the `_FILE` convention to avoid this.

## Image tags

| Tag | Content |
| --- | --- |
| `latest`, `main` | Latest build of the `main` branch, rebuilt weekly with the latest Alpine packages |
| `X.Y.Z`, `X.Y` | Latest build with that OpenSMTPD version |
| `vX.Y.Z` | Build of that git tag of this repository |
| `YYYYMMDD`, `<commit sha>` | Weekly and per-commit builds, deleted after 90 days |

## Tests

```sh
docker build -t opensmtpd-docker:test .
bash tests/smoke.sh opensmtpd-docker:test
```

## License

AGPL-3.0 — see [LICENSE](LICENSE).
