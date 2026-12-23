{ pkgs, zig, gmp ? pkgs.gmp, name ? "blip-mp-small-signed-probe" }:
pkgs.runCommand name {
  nativeBuildInputs = [ zig pkgs.jq ];
} ''
  export HOME="$TMPDIR"
  cp -R ${../src} src
  cp -R ${../tests/benchmark} bench
  args=(-lc -lgmp -I${gmp.dev}/include -L${gmp}/lib --dep blip_mp -Mroot=bench/small_signed.zig -Mblip_mp=src/blip_mp.zig)
  zig test -OReleaseSafe "''${args[@]}" --test-filter "small-signed:"
  mkdir -p "$out/bin"
  probe="$out/bin/blip-mp-small-signed"
  zig build-exe -OReleaseFast "''${args[@]}" -femit-bin="$probe"
  for op in add sub mul; do
    "$probe" "$op" many 1,5,7 > report
    jq -e '.correct and (.rows|length==3) and all(.rows[]; (.components|length==2) and all(.components[]; (.cpu_ns|length==8) and all(.cpu_ns[]; .>0)))' report
  done
  "$probe" mul_promoted many 1,4 > report
  jq -e '.correct and (.rows|length==2) and all(.rows[]; (.components|length==2) and all(.components[]; (.cpu_ns|length==8) and all(.cpu_ns[]; .>0)))' report
  if "$probe" add many 0 >out 2>err; then exit 1; fi
  grep -q InvalidArguments err
''
