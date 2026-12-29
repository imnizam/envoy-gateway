# Builds libredis_ratelimit.so for linux/amd64 and packages it in a scratch
# image with the .so at the root, ready to mount as a Kubernetes image volume.
#
# The module must be built against the same Envoy version the proxy runs:
# the dynamic module ABI is checked at load time.
ARG ENVOY_VERSION=v1.40.2

FROM rust:1-bookworm AS build
ARG ENVOY_VERSION
RUN apt-get update && apt-get install -y --no-install-recommends clang libclang-dev git && rm -rf /var/lib/apt/lists/*
WORKDIR /src
# Only the dynamic module SDK + ABI from the Envoy repo, not the whole tree.
RUN git clone --depth 1 --branch ${ENVOY_VERSION} --filter=blob:none --sparse https://github.com/envoyproxy/envoy.git envoy \
 && git -C envoy sparse-checkout set source/extensions/dynamic_modules
COPY Cargo.toml ./
COPY src ./src
# The distroless Envoy image has glibc but not libgcc_s, which Rust's std links
# dynamically. Ship libgcc_s.so.1 next to the module and set RPATH=$ORIGIN so
# the dynamic loader finds it there when Envoy dlopen()s the module.
RUN RUSTFLAGS='-C link-arg=-Wl,-rpath,$ORIGIN' cargo build --release \
 && mkdir /out && cp target/release/libredis_ratelimit.so /out/ \
 && cp "$(gcc -print-file-name=libgcc_s.so.1)" /out/ \
 && echo "Needed libraries:" && readelf -d /out/libredis_ratelimit.so | grep -E 'NEEDED|RUNPATH|RPATH'

FROM scratch
COPY --from=build /out/ /
