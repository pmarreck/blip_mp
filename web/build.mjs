import {readFileSync,writeFileSync} from "node:fs";
import {art,logo} from "./art.mjs";
import assert from "node:assert/strict";
const read = path => readFileSync(path,"utf8");
const binary = path => readFileSync(path).toString("base64");
const repo="https://github.com/pmarreck/blip_mp/blob/yolo/docs/plan_context/performance-follow-up.md#";
const specs=[
  ["small","Short divisor","Dividend","Unsigned division by a one-byte value. Both kernels verify the quotient and remainder.","variable-small-divisor-results","small.json","dividend_bytes",r=>r.current_to_gmp],
  ["public","Public division","Divisor","Public division of positive integers. The dividend is twice the divisor’s byte length.","gmp-refresh-after-bounded-quotient-selection","large.json","divisor_bytes",r=>r.public_to_gmp],
  ["fft","Multiplication","Each operand","Equal-sized operands using the Goldilocks FFT kernel. GMP includes byte export.","goldilocks-crossover-results","fft.json","operand_bytes",r=>r.comparisons.find(c=>c.numerator==="selected_fft" && c.denominator==="gmp")]
];
// @big_o {"function":"build.series","id":"project","n":"source records","work":"records inspected","model":"O(n)"}
const series=specs.map(([key,name,dimension,note,anchor,file,field,comparison])=>{
  const points=JSON.parse(read(file)).filter(r=>r.cores===1 && (key!=="small"||r.divisor_bytes===1))
    .map(r=>({size:r[field],ratio:comparison(r).paired_median,verdict:r.verdict}));
  assert.equal(points.length,key==="fft"?8:12);
  assert(points.every((p,i)=>Number.isFinite(p.ratio)&&p.ratio>0&&p.size>(points[i-1]?.size??0)&&["INCONCLUSIVE","UNBASELINED"].includes(p.verdict)));
  return {key,name,dimension,note,source:repo+anchor,points};
});
const quick=read("guide.md").split("```bash\n")[1].split("\n```")[0];
const safe=data=>JSON.stringify(data).replaceAll("<","\\u003c");
const tokens={
  CSS:read("style.css").replace("@@FONT@@",binary("font.woff2")),
  LOGO:logo,ART:art,ELM:read("elm.min.js"),ENGINE:read("engine.mjs").replace("export async","async"),
  META:safe({schema:1,kind:"demo",project:"blip_mp",sources:series.map(s=>s.source)}),
  DATA:safe(series),WASM:binary("demo.wasm"),QUICK:quick,EXAMPLE:quick.split("\n").at(-2),ANSWER:quick.split("# ").at(-1),
  ROWS:series[0].points.map(p=>`<tr><td>${p.size}</td><td>${p.ratio.toFixed(2)}×</td></tr>`).join("")
};
const html=read("README.html").replace(/@@(\w+)@@/g,(_,k)=>{assert(k in tokens);return tokens[k]});
writeFileSync("site/README.html",html);
writeFileSync("site/index.html",html);
writeFileSync("icon.svg",logo.replace('viewBox="0 0 40 40"','viewBox="-5 -5 50 50"'));
writeFileSync("preview.svg",`<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630"><rect width="1200" height="630" fill="#f6f8fc"/><g font-family="DejaVu Sans" font-weight="bold" fill="#112345"><text x="72" y="160" font-size="36">blip_mp</text><text x="68" y="300" font-size="68" letter-spacing="-4">Big integers,</text><text x="68" y="385" font-size="68" letter-spacing="-4" fill="#2656ed">byte by byte.</text><text x="72" y="490" font-size="24">Interactive Zig demo · GMP benchmarks</text></g><g transform="translate(545 72)">${art.replace("<svg ","<svg width='650' height='455' ")}</g></svg>`);
