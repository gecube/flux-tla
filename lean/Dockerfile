# go2lean and Lean run here, not on the host.
FROM golang:1.27-bookworm
RUN apt-get update && apt-get install -y --no-install-recommends curl git ca-certificates && rm -rf /var/lib/apt/lists/*
RUN curl -sSfL https://elan.lean-lang.org/elan-init.sh | sh -s -- -y --default-toolchain none --no-modify-path
ENV PATH=/root/.elan/bin:$PATH
WORKDIR /work
