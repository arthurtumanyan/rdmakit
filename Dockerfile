# Image with arenakvd, its tools and kvpace, built with RDMA and TLS support.
#
#   docker build -t rdmakit .
#   docker run --rm -p 6379:6379 -p 11211:11211 -p 7600:7600 rdmakit
#
# README.md ("Run in a container") shows the load generator and RDMA use.
FROM ubuntu:24.04 AS build
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential libibverbs-dev librdmacm-dev libssl-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY . .
# The source tree has no .git here; REVISION names the build in --version and INFO.
ARG REVISION=unknown
RUN make -C arenakv TLS=1 GIT=$REVISION PREFIX=/opt/rdmakit install \
    && make -C kvpace TLS=1 GIT=$REVISION PREFIX=/opt/rdmakit install

FROM ubuntu:24.04
RUN apt-get update \
    && apt-get install -y --no-install-recommends libibverbs1 ibverbs-providers librdmacm1t64 libssl3t64 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --no-create-home rdmakit
COPY --from=build /opt/rdmakit/bin/ /usr/local/bin/
USER rdmakit
EXPOSE 7600 11211 6379
ENTRYPOINT ["arenakvd"]
CMD ["--memcached-port", "11211", "--resp-port", "6379"]
