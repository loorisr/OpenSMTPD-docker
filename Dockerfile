FROM alpine:3.25

# Security fixes reach the Alpine repositories before the base image.
RUN apk upgrade --no-cache && apk add --no-cache \
    opensmtpd \
    tzdata

COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh

EXPOSE 2500

VOLUME /var/spool/smtpd

# Looks at the socket instead of connecting: each connection would add log lines.
HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD netstat -ltn | grep -q ':2500 '

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

CMD ["smtpd", "-d", "-f", "/tmp/smtpd.conf"]
