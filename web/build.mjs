import {readFileSync,writeFileSync} from "node:fs";
import {art,logo} from "./art.mjs";
import assert from "node:assert/strict";
const read = path => readFileSync(path,"utf8");
const binary = path => readFileSync(path).toString("base64");
const repo="https://github.com/pmarreck/blip_mp/blob/yolo/docs/plan_context/";
const resident=[...JSON.parse(read("resident.json")),...JSON.parse(read("resident-wins.json"))];
const residentSeries=(key,name,dimension,competitor,note,caseName,blipMethod,gmpMethod,ratioField,expectedCount,primary)=>{
  const points=resident.filter(r=>r.case===caseName).map(r=>{
    const cpu=m=>{
      const matches=r.selected_components.filter(c=>c.method===m);
      assert.equal(matches.length,1);
      const ns=matches[0].cpu_ns;
      assert(Number.isFinite(ns)&&ns>0);
      return ns;
    };
    return {size:r.size_bytes,blip:cpu(blipMethod),gmp:cpu(gmpMethod),ratio:r[ratioField].paired_median,verdict:r.verdict};
  });
  assert.equal(points.length,expectedCount);
  assert(points.every((p,i)=>Number.isFinite(p.ratio)&&p.ratio>0&&p.size>(points[i-1]?.size??0)&&["INCONCLUSIVE","UNBASELINED"].includes(p.verdict)));
  return {key,name,dimension,competitor,note,source:repo+"resident-arithmetic.md#verified-december-2026-results-de80dec-vs-b10c691-baseline",date:"December 2026",primary,points};
};
const legacySpecs=[
  ["small","Short divisor","Dividend","GMP (asm)","Historical October 2026 unsigned kernel with a one-byte divisor. Both paths check the quotient and remainder.","performance-follow-up.md#variable-small-divisor-results","small.json","dividend_bytes","current",r=>r.current_to_gmp],
  ["fft","Forced FFT","Each operand","GMP (asm)","Historical October 2026 forced Goldilocks FFT comparison before the 24-bit SIMD ShiftedGold path.","performance-follow-up.md#goldilocks-crossover-results","fft.json","operand_bytes","selected_fft",r=>r.comparisons.find(c=>c.numerator==="selected_fft" && c.denominator==="gmp")]
];
// @big_o {"function":"build.series","id":"project","n":"source records","work":"records inspected","model":"O(n)"}
const legacySeries=legacySpecs.map(([key,name,dimension,competitor,note,anchor,file,field,method,comparison])=>{
  const points=JSON.parse(read(file)).filter(r=>r.cores===1 && (key!=="small"||r.divisor_bytes===1))
    .map(r=>{
      const cpu=name=>{
        const matches=r.selected_components.filter(c=>(c.method??c.layout)===name);
        assert.equal(matches.length,1);
        const ns=matches[0].cpu_ns;
        assert(Number.isFinite(ns)&&ns>0);
        return ns;
      };
      return {size:r[field],blip:cpu(method),gmp:cpu("gmp"),ratio:comparison(r).paired_median,verdict:r.verdict};
    });
  assert.equal(points.length,key==="fft"?8:12);
  assert(points.every((p,i)=>Number.isFinite(p.ratio)&&p.ratio>0&&p.size>(points[i-1]?.size??0)&&["INCONCLUSIVE","UNBASELINED"].includes(p.verdict)));
  return {key,name,dimension,competitor,note,source:repo+anchor,date:"October 2026",primary:false,points};
});
const series=[
  residentSeries("mul-c","vs C GMP","Each operand","GMP (C)","Portable Zig on byte-granular BLIP vs portable C GMP (--disable-assembly). Beats C GMP across 16 B–16 KB (down to 0.34×) with zero stored limb arrays.","resident_mul_noasm_1core","blip_native","gmp_native","native_to_gmp",15,true),
  residentSeries("wire","Wire multiply","Each operand","GMP (asm)","Full BLIP wire round-trip vs hand-written x86-64 assembly GMP: load two BLIP integers, multiply, and emit canonical BLIP. Wins 8 B–256 B (down to 0.35×).","resident_mul_1core","blip_wire","gmp_wire","wire_to_gmp",15,true),
  residentSeries("inv","Modular inverse","Modulus","GMP (asm)","Resident native invMod vs hand-written x86-64 assembly GMP (128–2048 bits). Beats GMP-asm at 128-bit (0.57×) and 192-bit (0.98×), and tracks within 1.03×–1.09× through 2048-bit.","resident_inv_1core","blip_native","gmp_native","native_to_gmp",9,true),
  residentSeries("div-wire","Wire division","Divisor","GMP (asm)","Full BLIP wire round-trip division with remainder vs hand-written assembly GMP (2:1 dividend:divisor). Wins 8 B–64 B (down to 0.48×) and ties at 128 B.","resident_div_1core","blip_wire","gmp_wire","wire_to_gmp",12,true),
  residentSeries("mul","Native multiply","Each operand","GMP (asm)","Resident native multiplication vs hand-written x86-64 assembly GMP. Uses addmul_4, Karatsuba, Toom-3 and 4-wide AVX2 ShiftedGold FFT (1.42×–3.44×).","resident_mul_1core","blip_native","gmp_native","native_to_gmp",15,true),
  residentSeries("public","Native division","Divisor","GMP (asm)","Resident native division with remainder vs hand-written assembly GMP. Uses Moller-Granlund divModU256, Knuth and guarded Burnikel-Ziegler (1.59×–3.34×).","resident_div_1core","blip_native","gmp_native","native_to_gmp",12,true),
  ...legacySeries
];
const quick=read("guide.md").split("```bash\n")[1].split("\n```")[0];
const safe=data=>JSON.stringify(data).replaceAll("<","\\u003c");
const tokens={
  CSS:read("style.css").replace("@@FONT@@",binary("font.woff2")),
  LOGO:logo,ART:art,ELM:read("elm.min.js"),ENGINE:read("engine.mjs").replace("export async","async"),
  META:safe({schema:1,kind:"demo",project:"blip_mp",sources:series.map(s=>s.source)}),
  DATA:safe(series),WASM:binary("demo.wasm"),QUICK:quick,EXAMPLE:quick.split("\n").at(-2),ANSWER:quick.split("# ").at(-1),
  ROWS:series[0].points.map(p=>`<tr><td>${p.size}</td><td>${p.blip.toFixed(2)}</td><td>${p.gmp.toFixed(2)}</td></tr>`).join("")
};
const html=read("README.html").replace(/@@(\w+)@@/g,(_,k)=>{assert(k in tokens);return tokens[k]});
writeFileSync("site/README.html",html);
writeFileSync("site/index.html",html);
writeFileSync("icon.svg",logo.replace('viewBox="0 0 40 40"','viewBox="-5 -5 50 50"'));
writeFileSync("preview.svg",`<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630"><rect width="1200" height="630" fill="#f6f8fc"/><g font-family="DejaVu Sans" font-weight="bold" fill="#112345"><text x="72" y="160" font-size="36">blip_mp</text><text x="68" y="300" font-size="68" letter-spacing="-4">Big integers,</text><text x="68" y="385" font-size="68" letter-spacing="-4" fill="#2656ed">byte by byte.</text><text x="72" y="490" font-size="24">Beats C GMP up to 2.9× · Beats asm GMP on BLIP wire &amp; invMod</text></g><g transform="translate(545 72)">${art.replace("<svg ","<svg width='650' height='455' ")}</g></svg>`);
