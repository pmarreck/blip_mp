{ pkgs, zig, gmp ? pkgs.gmp, name ? "blip-mp-resident-probe" }:
pkgs.runCommand name {
  nativeBuildInputs = [ zig pkgs.jq ];
} ''
  export HOME="$TMPDIR"
  cp -R ${../src} src
  cp -R ${../tests/benchmark} bench
  args=(-lc -lgmp -I${gmp.dev}/include -L${gmp}/lib bench/resident_gmp.c --dep blip_mp -Mroot=bench/resident.zig -Mblip_mp=src/blip_mp.zig)
  zig test -OReleaseSafe "''${args[@]}" --test-filter "resident:"
  mkdir -p "$out/bin"
  probe="$out/bin/blip-mp-resident"
  zig build-exe -OReleaseFast "''${args[@]}" -femit-bin="$probe"
  for op in div mul; do
    "$probe" "$op" 8,16,23 > report
    jq -e '.correct and (.rows|length==3) and all(.rows[]; (.components | length==9) and all(.components[]; (.cpu_ns|length==9) and all(.cpu_ns[]; .>0)))' report
  done
  for op in inv inv_fresh; do
    "$probe" "$op" 16,24 > report
    jq -e '.correct and (.rows|length==2) and all(.rows[]; (.components | length==9) and all(.components[]; (.cpu_ns|length==9) and all(.cpu_ns[]; .>0)))' report
  done
  if "$probe" div 0 >out 2>err; then exit 1; fi
  grep -q InvalidArguments err
''
