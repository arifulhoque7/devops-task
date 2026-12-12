# syntax=docker/dockerfile:1

# ---- build stage --------------------------------------------------------
# Runs on the CI runner's native platform and cross-compiles, so the arm64
# image builds without QEMU emulation.
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:116c17d8c68fa18fe4d06e6701246279c4640780f2b45d91282fa33b3bc8e3b1 AS build

WORKDIR /src

# Dependencies first: this layer stays cached until go.mod/go.sum change.
COPY app/go.mod app/go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download

COPY app/ ./

ARG TARGETOS TARGETARCH
ARG VERSION=dev
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath -ldflags="-s -w -X main.version=${VERSION}" -o /out/server .

# ---- runtime stage ------------------------------------------------------
# distroless/static: no shell, no package manager, ships CA certs and tzdata.
# The :nonroot variant runs as UID/GID 65532.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

ARG VERSION=dev
ARG REVISION=unknown
ARG CREATED=unknown
LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Hello service built, shipped and observed end to end" \
      org.opencontainers.image.source="https://github.com/arifulhoque7/devops-task" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}"

COPY --from=build /out/server /server

USER 65532:65532
ENV PORT=8080
EXPOSE 8080

# No curl in distroless: the binary probes its own /health endpoint.
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
    CMD ["/server", "-healthcheck"]

ENTRYPOINT ["/server"]
