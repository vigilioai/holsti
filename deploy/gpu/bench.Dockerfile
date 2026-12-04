# Everything the GPU jobs run besides the two models, built from the
# repository on the GPU host. scripts/gpu/run.sh streams this checkout to
# the host's Docker over SSH, so the machine that starts the jobs needs no
# toolchain. The files this build may see are listed in
# bench.Dockerfile.dockerignore beside it.

FROM node:22-slim AS ts
WORKDIR /src/ts
COPY ts/package.json ts/package-lock.json ./
RUN npm ci --no-audit --no-fund --loglevel=error
COPY ts/ ./
RUN npx tsc && node esbuild.mjs

# The gateway, static like the one in the cluster's image, so it runs on
# whatever C library the final image has.
FROM rust:1-slim AS rust
RUN apt-get update && apt-get install -y --no-install-recommends musl-tools \
 && rm -rf /var/lib/apt/lists/* \
 && rustup target add x86_64-unknown-linux-musl
WORKDIR /src/rust
COPY rust/ ./
RUN cargo build --release --locked -p vllm-gate \
      --target x86_64-unknown-linux-musl

FROM node:22-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
# What the bundles leave outside, as in build.sh: the embedding runtime,
# with the embedding model cached at build time so a job needs no download,
# and the three packages @google/adk loads by name at run time. Only this
# machine's CPU build of onnxruntime is kept: the rest is other platforms,
# GPU providers and browser builds.
RUN npm init -y >/dev/null \
 && npm install --no-audit --no-fund --loglevel=error --omit=dev \
      @huggingface/transformers@4.3.2 express@5.3.0 @a2a-js/sdk@0.3.14 \
      @modelcontextprotocol/sdk@1.32.2 \
 && node --input-type=module -e ' \
      const t = await import("@huggingface/transformers"); \
      await t.pipeline("feature-extraction", "Xenova/all-MiniLM-L6-v2", \
        { dtype: "q8" });' \
 && ORT=node_modules/onnxruntime-node/bin/napi-v6 \
 && KEEP="$ORT/linux/$(node -p process.arch)" \
 && find "$ORT" -mindepth 2 -maxdepth 2 -type d ! -path "$KEEP" \
      -exec rm -rf {} + \
 && rm -f "$KEEP"/libonnxruntime_providers_cuda.so \
      "$KEEP"/libonnxruntime_providers_tensorrt.so \
 && find node_modules/onnxruntime-web \
      \( -name '*.wasm' -o -name '*.map' \) -delete
COPY --from=ts /src/ts/dist/bundle ./bundle
COPY --from=rust \
  /src/rust/target/x86_64-unknown-linux-musl/release/vllm-gate \
  /usr/local/bin/vllm-gate
COPY ts/skills ./skills
COPY runbooks ./runbooks
COPY ts/index.json ./index.json
COPY fixtures ./fixtures
COPY scripts/63-bench-vllm-prefix.sh ./scripts/
COPY bench/gpu ./gpu
ENV INDEX_PATH=/app/index.json SKILLS_DIR=/app/skills
ENTRYPOINT ["/app/gpu/job.sh"]
