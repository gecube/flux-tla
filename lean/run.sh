#!/bin/sh
# Run a command in the go2lean container, in this directory:
#   ./run.sh go tool go2lean check ./...
# The Lean toolchain and the Go module cache stay in two docker volumes.
set -eu
cd "$(dirname "$0")"
docker build -q -t flux-go2lean . >/dev/null
exec docker run --rm -v "$PWD":/work \
  -v flux-go2lean-elan:/root/.elan/toolchains \
  -v flux-go2lean-gomod:/go/pkg/mod \
  -e GOFLAGS=-mod=mod -e GOTOOLCHAIN=local \
  flux-go2lean "$@"
