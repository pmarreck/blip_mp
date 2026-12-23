{ pkgs, app, wasm }:
let
  font = pkgs.fetchurl {
    url = "https://registry.npmjs.org/@fontsource-variable/dm-sans/-/dm-sans-5.3.1.tgz";
    hash = "sha256-X8OPKe8dFiYmHwMUjWYkn0MIKpc83HlKaYAqLxlbwso=";
  };
in pkgs.runCommand "blip-mp-pages" {
  nativeBuildInputs = [ pkgs.nodejs pkgs.librsvg ];
  FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
} ''
  set -eu
  export HOME="$TMPDIR"
  mkdir site
  cp ${./README.html} README.html
  cp ${./style.css} style.css
  cp ${./build.mjs} build.mjs
  cp ${./art.mjs} art.mjs
  cp ${./engine.mjs} engine.mjs
  cp ${../README.md} guide.md
  cp ${app}/elm.min.js .
  cp ${wasm}/demo.wasm .
  cp ${../docs/benchmarks/storage-aware/division-single-variable-summary.json} small.json
  cp ${../docs/benchmarks/storage-aware/division-bounded-competitors-summary.json} large.json
  cp ${../docs/benchmarks/goldilocks/crossover-summary.json} fft.json
  cp ${../docs/benchmarks/resident/resident-summary.json} resident.json
  cp ${../docs/benchmarks/resident/resident-wins-summary.json} resident-wins.json
  tar xzf ${font} package/files/dm-sans-latin-wght-normal.woff2 package/LICENSE
  cp package/LICENSE site/DM-Sans-LICENSE.txt
  cp package/files/dm-sans-latin-wght-normal.woff2 font.woff2
  node build.mjs
  rsvg-convert -w 180 -h 180 icon.svg > site/icon.png
  rsvg-convert preview.svg > site/preview.png
  touch site/.nojekyll
  mv site "$out"
''
