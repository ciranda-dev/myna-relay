# syntax=docker/dockerfile:1
# The Myna relay: kolo-node's relay command and a small entrypoint that prints the line to paste in Myna.
# Multi-arch (linux/amd64, linux/arm64), static, non-root, on distroless.

FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:373193bcdbf03ded14f4fce730caddd5fd877bebf719d7829c50a75589e45c8d AS build
ARG TARGETOS TARGETARCH
ARG KOLO_NODE_VERSION=v0.1.1
ENV CGO_ENABLED=0 GOFLAGS=-trimpath
WORKDIR /src
COPY go.mod ./
COPY cmd ./cmd
RUN GOOS=$TARGETOS GOARCH=$TARGETARCH go build -o /out/entrypoint ./cmd/entrypoint
# go install puts a cross-compiled binary in bin/<os>_<arch>/, a native one in bin/.
RUN GOOS=$TARGETOS GOARCH=$TARGETARCH go install github.com/ciranda-dev/kolo-node/cmd/kolo-node@$KOLO_NODE_VERSION \
 && find "$(go env GOPATH)/bin" -type f -name kolo-node -exec cp {} /out/kolo-node \; \
 && test -x /out/kolo-node \
 && mkdir /out/data

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
LABEL org.opencontainers.image.source=https://github.com/ciranda-dev/myna-relay \
      org.opencontainers.image.description="A relay for your own Myna devices" \
      org.opencontainers.image.licenses=AGPL-3.0-only
COPY --from=build /out/kolo-node /out/entrypoint /usr/local/bin/
COPY --from=build --chown=nonroot:nonroot --chmod=0700 /out/data /data
ENV GOMEMLIMIT=660MiB
VOLUME /data
EXPOSE 443/udp
ENTRYPOINT ["/usr/local/bin/entrypoint"]
