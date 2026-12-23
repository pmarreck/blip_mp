import {readFileSync,writeFileSync} from "node:fs";
import {art,logo} from "./art.mjs";
import assert from "node:assert/strict";
const read = path => readFileSync(path,"utf8");
const binary = path => readFileSync(path).toString("base64");
const repo="https://github.com/pmarreck/blip_mp/blob/yolo/docs/plan_context/";
const resident=JSON.parse(read("resident.json"));
const residentSeries=(key,name,dimension,note,caseName,blipMethod,gmpMethod,ratioField)=>{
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
  assert.equal(points.length,caseName.includes("_mul_")?15:12);
  assert(points.every((p,i)=>Number.isFinite(p.ratio)&&p.ratio>0&&p.size>(points[i-1]?.size??0)&&["INCONCLUSIVE","UNBASELINED"].includes(p.verdict)));
  return {key,name,dimension,note,source:repo+"resident-arithmetic.md#verified-december-2026-results-de80dec-vs-b10c691-baseline",date:"December 2026",points};
};
const legacySpecs=[
  ["small","Short divisor","Dividend","Unsigned kernel with a one-byte divisor. Both paths check the quotient and remainder.","performance-follow-up.md#variable-small-divisor-results","small.json","dividend_bytes","current",r=>r.current_to_gmp],
  ["fft","Forced FFT","Each operand","Historical October 2026 forced Goldilocks FFT comparison before the 24-bit SIMD ShiftedGold path.","performance-follow-up.md#goldilocks-crossover-results","fft.json","operand_bytes","selected_fft",r=>r.comparisons.find(c=>c.numerator==="selected_fft" && c.denominator==="gmp")]
];
// @big_o {"function":"build.series","id":"project","n":"source records","work":"records inspected","model":"O(n)"}
const legacySeries=legacySpecs.map(([key,name,dimension,note,anchor,file,field,method,comparison])=>{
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
  return {key,name,dimension,note,source:repo+anchor,date:"October 2026",points};
});
const series=[
  residentSeries("mul","Public multiply","Each operand","Resident native multiplication on equal-width positive inputs. Uses addmul_4, Karatsuba, Toom-3 and 4-wide SIMD ShiftedGold FFT.","resident_mul_1core","blip_native","gmp_native","native_to_gmp"),
  residentSeries("wire","Wire multiply","Each operand","Full BLIP wire round-trip: load two BLIP integers, multiply, and emit canonical BLIP. Wins 8 B–256 B where GMP import/export dominates.","resident_mul_1core","blip_wire","gmp_wire","wire_to_gmp"),
  residentSeries("public","Public division","Divisor","Resident native division with remainder (dividend twice the divisor width). Uses Moller-Granlund divModU256, Knuth and guarded Burnikel-Ziegler.","resident_div_1core","blip_native","gmp_native","native_to_gmp"),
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
writeFileSync("preview.svg",`<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630"><rect width="1200" height="630" fill="#f6f8fc"/><g font-family="DejaVu Sans" font-weight="bold" fill="#112345"><text x="72" y="160" font-size="36">blip_mp</text><text x="68" y="300" font-size="68" letter-spacing="-4">Big integers,</text><text x="68" y="385" font-size="68" letter-spacing="-4" fill="#2656ed">byte by byte.</text><text x="72" y="490" font-size="24">Interactive Zig demo · GMP benchmarks</text></g><g transform="translate(545 72)">${art.replace("<svg ","<svg width='650' height='455' ")}</g></svg>`);
