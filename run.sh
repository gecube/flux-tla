#!/bin/sh
# Run TLC on one config: ./run.sh PartialApply
# Uses a local java if there is one, otherwise the eclipse-temurin image.
set -eu
cd "$(dirname "$0")"
cfg="${1:?config name}"
tools="${TLA_TOOLS_DIR:-$HOME/.cache/tla-tools}"
opts="-workers auto -metadir /tmp/tlc-states/$cfg"
if java -version >/dev/null 2>&1; then
  exec java -XX:+UseParallelGC -cp "$tools/tla2tools.jar" tlc2.TLC $opts \
    -config "$cfg.cfg" "${MODULE:-KustomizePrune}.tla"
fi
exec docker run --rm -v "$PWD":/spec:ro -v "$tools":/tools:ro -w /tmp \
  eclipse-temurin:21-jre java -XX:+UseParallelGC -cp /tools/tla2tools.jar tlc2.TLC $opts \
  -config "/spec/$cfg.cfg" "/spec/${MODULE:-KustomizePrune}.tla"
