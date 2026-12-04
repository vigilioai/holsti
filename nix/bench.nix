# Everything the GPU jobs run besides the two models and the Python layer:
# Node 22, the esbuild bundles, the embedding runtime with its model, the
# gateway, the skills, the runbooks, the retrieval index and the job runner.
# The same content as deploy/gpu/bench.Dockerfile, built by Nix instead of
# Docker, so the jobs under Slurm need no container at all.
#
# Each piece is its own derivation with only its own inputs: a change to a
# runbook rebuilds nothing but the last step, and an unchanged tree gives
# the same store path, which is what the result cache of the jobs keys on.
{
  lib,
  stdenvNoCC,
  stdenv,
  fetchurl,
  importNpmLock,
  nodejs_22,
  python3,
  rustPlatform,
  autoPatchelfHook,
  makeWrapper,
  bash,
  coreutils,
  gnugrep,
  gnused,
  procps,
  uv,
  version,
}:

let
  fs = lib.fileset;
  root = ../.;
  # The tree a step may see, and nothing else.
  source = paths: fs.toSource { inherit root; fileset = fs.unions paths; };

  # Every npm package the TypeScript build uses, from package-lock.json; the
  # lock's integrity hashes make each download a fixed-output derivation.
  # Install scripts are skipped: esbuild finds its binary in its platform
  # package, and nothing else here needs one at build time.
  tsModules = importNpmLock.buildNodeModules {
    npmRoot = ../ts;
    nodejs = nodejs_22;
    derivationArgs.npmRebuildFlags = [ "--ignore-scripts" ];
  };

  bundles = stdenvNoCC.mkDerivation {
    pname = "holsti-bundles";
    inherit version;
    src = source [
      ../ts/package.json
      ../ts/esbuild.mjs
      ../ts/src
    ];
    nativeBuildInputs = [ nodejs_22 ];
    buildPhase = ''
      runHook preBuild
      cd ts
      ln -s ${tsModules}/node_modules node_modules
      node esbuild.mjs
      runHook postBuild
    '';
    installPhase = ''
      mkdir -p $out
      cp -r dist/bundle $out/bundle
    '';
  };

  # The embedding model at a fixed revision, in the layout of the runtime's
  # own cache, so that nothing is downloaded when a job runs.
  modelRev = "751bff37182d3f1213fa05d7196b954e230abad9";
  modelFile = name: hash: fetchurl {
    url = "https://huggingface.co/Xenova/all-MiniLM-L6-v2/resolve/${modelRev}/${name}";
    inherit hash;
  };
  model = {
    "config.json" = modelFile "config.json" "sha256-cTUUn3z/oaVzRmxuTYQj7XO2L9IzLFdb9zig0DP3Dfc=";
    "tokenizer.json" = modelFile "tokenizer.json" "sha256-2g55kzue1ReYo64niT08X6SiARJs73VYYpbfm00sYqA=";
    "tokenizer_config.json" = modelFile "tokenizer_config.json" "sha256-kmHn15tEyBlcHK2itFPlWwCuuB6QemZkl0tNd3YXKrM=";
    "onnx/model_quantized.onnx" = modelFile "onnx/model_quantized.onnx" "sha256-r9tvGg5FtxXQu5sRdy8DLDmbq9I7/DH+0cFwr8hIvbE=";
  };

  # The one dependency the bundles leave outside. As in build.sh, only this
  # machine's CPU build of onnxruntime is kept; autoPatchelf then points the
  # native libraries at Nix's C++ runtime instead of the distribution's.
  runtime = importNpmLock.buildNodeModules {
    npmRoot = ./runtime;
    nodejs = nodejs_22;
    derivationArgs = {
      npmRebuildFlags = [ "--ignore-scripts" ];
      nativeBuildInputs = [ autoPatchelfHook ];
      buildInputs = [ stdenv.cc.cc.lib ];
      postInstall = ''
        ORT=$out/node_modules/onnxruntime-node/bin/napi-v6
        KEEP="$ORT/linux/x64"
        find "$ORT" -mindepth 2 -maxdepth 2 -type d ! -path "$KEEP" -exec rm -rf {} +
        rm -f "$KEEP"/libonnxruntime_providers_cuda.so "$KEEP"/libonnxruntime_providers_tensorrt.so
        find $out/node_modules/onnxruntime-web \( -name '*.wasm' -o -name '*.map' \) -delete
        # sharp, which the runtime imports for images and this code never
        # uses, crashes Node at import when its prebuilt libvips is loaded
        # beside Nix's C++ runtime. Without the native builds it loads its
        # WebAssembly build instead, which has no native code at all.
        rm -rf $out/node_modules/@img/sharp-linux* $out/node_modules/@img/sharp-libvips-linux*
        cache=$out/node_modules/@huggingface/transformers/.cache/Xenova/all-MiniLM-L6-v2
        mkdir -p $cache/onnx
        ${lib.concatStrings (lib.mapAttrsToList (name: file: ''
          cp ${file} $cache/${name}
        '') model)}
      '';
    };
  };

  # The gateway in front of vLLM, from the workspace's own lock file.
  gate = rustPlatform.buildRustPackage {
    pname = "vllm-gate";
    inherit version;
    src = source [
      ../rust/Cargo.toml
      ../rust/Cargo.lock
      ../rust/crates
    ];
    sourceRoot = "source/rust";
    cargoLock.lockFile = ../rust/Cargo.lock;
    cargoBuildFlags = [ "-p" "vllm-gate" ];
    doCheck = false;
  };

  data = source [
    ../ts/skills
    ../ts/index.json
    ../runbooks
    ../fixtures
    ../scripts/63-bench-vllm-prefix.sh
    ../bench/gpu
  ];
in
stdenvNoCC.mkDerivation {
  pname = "holsti-bench";
  inherit version;
  dontUnpack = true;
  nativeBuildInputs = [ makeWrapper ];
  # The same layout as /app in the bench image, so bench/gpu/job.sh runs
  # unchanged in both.
  installPhase = ''
    mkdir -p $out/app/scripts $out/bin
    # Copied, not linked: Node looks for node_modules beside the real path
    # of the importing file, which has to be this directory.
    cp -r ${bundles}/bundle $out/app/bundle
    ln -s ${runtime}/node_modules $out/app/node_modules
    cp -r ${data}/ts/skills $out/app/skills
    cp ${data}/ts/index.json $out/app/index.json
    cp -r ${data}/runbooks $out/app/runbooks
    cp -r ${data}/fixtures $out/app/fixtures
    cp ${data}/scripts/63-bench-vllm-prefix.sh $out/app/scripts/
    cp -r ${data}/bench/gpu $out/app/gpu
    chmod -R u+w $out/app
    patchShebangs $out/app
    # The distribution's directories come last: nvidia-smi and the driver
    # belong to the host, not to this closure.
    for name in job phase; do
      makeWrapper ${bash}/bin/bash $out/bin/holsti-$name \
        --add-flags $out/app/gpu/$name.sh \
        --prefix PATH : ${lib.makeBinPath [ nodejs_22 python3 gate coreutils gnugrep gnused procps bash ]} \
        --suffix PATH : /usr/local/bin:/usr/bin:/bin \
        --set HOLSTI_APP $out/app \
        --set INDEX_PATH $out/app/index.json \
        --set SKILLS_DIR $out/app/skills
    done
    ln -s ${uv}/bin/uv $out/bin/uv
    ln -s ${gate}/bin/vllm-gate $out/bin/vllm-gate
  '';
  passthru = { inherit bundles runtime gate tsModules; };
  meta.description = "The Holsti GPU jobs without the models";
}
