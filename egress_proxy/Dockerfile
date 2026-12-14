# Egress proxy for downloads of user-supplied URLs (SSRF defense in depth).
# Smokescreen (https://github.com/stripe/smokescreen) resolves each destination itself and
# refuses private, loopback, link-local and other non-public addresses, so a URL that slipped
# past OutboundUrlGuard still cannot reach the Docker network, the host or the local intranet.
FROM golang:1.26-alpine AS build
ARG SMOKESCREEN_VERSION=v1.0.1
RUN CGO_ENABLED=0 GOBIN=/out go install -tags=smokescreen_no_prometheus \
      github.com/stripe/smokescreen@${SMOKESCREEN_VERSION}

FROM alpine:3.22
RUN apk add --no-cache ca-certificates && adduser -D -H -s /sbin/nologin smokescreen
COPY --from=build /out/smokescreen /usr/local/bin/smokescreen
COPY entrypoint.sh /usr/local/bin/egress-proxy-entrypoint
COPY smokescreen.yaml /etc/smokescreen/smokescreen.yaml
USER smokescreen
EXPOSE 4750
ENTRYPOINT ["/usr/local/bin/egress-proxy-entrypoint"]
