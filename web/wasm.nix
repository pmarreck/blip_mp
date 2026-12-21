{ pkgs, zig }:
pkgs.runCommand "blip-mp-browser-kernels" {
  nativeBuildInputs = [ zig pkgs.nodejs ];
} ''
  export HOME="$TMPDIR"
  cp -R ${../src} src
  cp ${./demo.zig} demo.zig
  mkdir "$out"
  zig build-exe demo.zig -target wasm32-freestanding -O ReleaseSmall -fno-entry -rdynamic --export-memory -femit-bin="$out/demo.wasm"
  cp ${./engine.mjs} engine.mjs
  cp ${./check.mjs} check.mjs
  node check.mjs "$out/demo.wasm"
''
