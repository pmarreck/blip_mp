{ pkgs, site }:
let
  published = pkgs.lib.fileset.toSource {
    root = ../docs;
    fileset = pkgs.lib.fileset.unions [
      ../docs/.nojekyll ../docs/README.html ../docs/index.html
      ../docs/DM-Sans-LICENSE.txt ../docs/icon.png ../docs/preview.png
    ];
  };
in
pkgs.runCommand "blip-mp-browser-check" {
  PLAYWRIGHT_CORE = pkgs.playwright-driver;
  PLAYWRIGHT_BROWSERS_PATH = pkgs.playwright-driver.browsers-chromium;
  FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
} ''
  export HOME="$TMPDIR"
  # Compare on the publishing architecture. Rasterization can differ elsewhere.
  ${pkgs.lib.optionalString (pkgs.stdenv.hostPlatform.system == "x86_64-linux") ''
    diff -qr ${site} ${published} || {
      echo "Refresh docs/ from nix build .#pages before publishing." >&2
      exit 1
    }
  ''}
  ${pkgs.nodejs}/bin/node ${./browser.cjs} file://${site}/README.html
  touch "$out"
''
