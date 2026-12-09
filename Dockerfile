# redis-node-finder is built from source on GitHub, pinned to a commit, until a release
# carries the distributed Redis (DC-DR) changes (kubedb/redis-node-finder#57). Override
# NODE_FINDER_REF with another commit, branch, tag or refs/pull/<n>/head to build that one.
FROM --platform=$BUILDPLATFORM golang:1.25-alpine AS node-finder

ARG TARGETOS
ARG TARGETARCH
ARG NODE_FINDER_REPO=https://github.com/kubedb/redis-node-finder.git
ARG NODE_FINDER_REF=4f068ec63e376ca67d60e67889b2b086e967cb9e

RUN set -x \
    && apk add --no-cache git \
    && git init -q /src \
    && cd /src \
    && git remote add origin "${NODE_FINDER_REPO}" \
    && git fetch --depth 1 origin "${NODE_FINDER_REF}" \
    && git checkout -q --detach FETCH_HEAD \
    && CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -mod=vendor -trimpath \
        -ldflags "-s -w -X main.Version=${NODE_FINDER_REF} -X main.CommitHash=$(git rev-parse HEAD) -X main.Platform=${TARGETOS}/${TARGETARCH}" \
        -o /redis-node-finder .



FROM alpine

LABEL org.opencontainers.image.source=https://github.com/kubedb/redis-init-docker

RUN apk add --no-cache bash

COPY scripts /tmp/scripts
COPY init_scripts /init_scripts
COPY --from=node-finder /redis-node-finder /tmp/scripts/redis-node-finder

ENTRYPOINT ["/init_scripts/run.sh"]
