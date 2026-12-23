import {readFileSync,writeFileSync} from "node:fs";
import {art,logo} from "./art.mjs";
import assert from "node:assert/strict";
const read = path => readFileSync(path,"utf8");
const binary = path => readFileSync(path).toString("base64");
const repo="https://github.com/pmarreck/blip_mp/blob/yolo/docs/plan_context/";
const audit=JSON.parse(read("audit.json"));
const auditAnchor="resident-arithmetic.md#verified-december-23-2026-audit-cd7de1b";

const groupLabels={
  immediate_1_127:"1–127 (i64)",
  l2_128_32k:"128–32k (i64)",
  l3_100k_8m:"100k–8M (i64)",
  l4_10m_1b:"10M–1B (i64)",
  signed32:"signed32 (i64)",
  wide63:"wide63 (i64)",
  edges_i64:"i64 edges",
  signed40:"promo 40b (i128)",
  signed48:"promo 48b (i128)",
  edges_promoted:"promo edges (i128)"
};

const smallSeries=()=>{
  const fit=audit.filter(r=>r.case==="small_signed_mul_many_1core");
  const promo=audit.filter(r=>r.case==="small_signed_mul_promoted_many_1core");
  assert.equal(fit.length,7);
  assert.equal(promo.length,4);
  const all=[...fit,...promo];
  const points=all.map((r,idx)=>{
    const lbl=r.case.includes("promoted")&&r.group==="wide63"?"promo 63b (i128)":(groupLabels[r.group]??r.group);
    const rr=r.blip_to_gmp;
    return {
      size:idx+1,
      label:lbl,
      blip:r.component_medians.blip,
      gmp:r.component_medians.gmp,
      ratio:rr.paired_median,
      ratioMin:rr.process_min,
      ratioMax:rr.process_max,
      verdict:r.verdict
    };
  });
  return {
    key:"small-i64",
    name:"Small i64",
    dimension:"Signed multiply cohort (i64-fitting vs promoted i128)",
    competitor:"GMP (asm)",
    note:"Reused Mp vs mpz_t public calls (256 pairs × 4,096 repeats). Wins 5/5 processes on all 7 i64-fitting groups (0.56×–0.59×; add wins 0.51×–0.59×, sub 0.79×–0.98×); GMP leads when products promote past i64 into i128 (1.07×–1.34×).",
    source:repo+auditAnchor,
    meta:"commit cd7de1b · 1 CPU · Threadripper 3990X · Zig 0.16.0 · GMP 6.3.0 (asm) · 2026-12-23",
    linear:true,
    primary:true,
    points
  };
};

const auditSeries=(key,name,dimension,competitor,note,caseName,blipMethod,gmpMethod,ratioField,expectedCount,primary,gmpTag)=>{
  const rows=audit.filter(r=>r.case===caseName);
  assert.equal(rows.length,expectedCount);
  const points=rows.map(r=>{
    const blip=r.component_medians[blipMethod];
    const gmp=r.component_medians[gmpMethod];
    const rr=r[ratioField];
    assert(Number.isFinite(blip)&&blip>0&&Number.isFinite(gmp)&&gmp>0);
    assert(Number.isFinite(rr.paired_median)&&rr.paired_median>0);
    return {
      size:r.size,
      label:`${r.size} bytes`,
      blip,
      gmp,
      ratio:rr.paired_median,
      ratioMin:rr.process_min,
      ratioMax:rr.process_max,
      verdict:r.verdict
    };
  });
  assert(points.every((p,i)=>!i||p.size>points[i-1].size));
  return {
    key,name,dimension,competitor,note,
    source:repo+auditAnchor,
    meta:`commit cd7de1b · 1 CPU · Threadripper 3990X · Zig 0.16.0 · GMP 6.3.0 (${gmpTag}) · 2026-12-23`,
    linear:false,
    primary,
    points
  };
};

const legacySpecs=[
  ["small","Short divisor","Dividend","GMP (asm)","Historical October 2026 unsigned kernel with a one-byte divisor. Both paths check quotient and remainder after timing.","performance-follow-up.md#variable-small-divisor-results","small.json","dividend_bytes","current",r=>r.current_to_gmp],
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
      const comp=comparison(r);
      const ratio=comp.paired_median;
      return {
        size:r[field],
        label:`${r[field]} bytes`,
        blip:cpu(method),
        gmp:cpu("gmp"),
        ratio,
        ratioMin:comp.process_min??ratio,
        ratioMax:comp.process_max??ratio,
        verdict:r.verdict
      };
    });
  assert.equal(points.length,key==="fft"?8:12);
  assert(points.every((p,i)=>Number.isFinite(p.ratio)&&p.ratio>0&&p.size>(points[i-1]?.size??0)&&["INCONCLUSIVE","UNBASELINED"].includes(p.verdict)));
  return {
    key,name,dimension,competitor,note,
    source:repo+anchor,
    meta:"October 2026 historical baseline · 1 CPU · Threadripper 3990X · Zig 0.16.0 · GMP 6.3.0 (asm)",
    linear:false,
    primary:false,
    points
  };
});

const series=[
  smallSeries(),
  auditSeries("mul-c","vs C GMP","Each operand","GMP (C)","Portable Zig on BLIP bytes vs portable C GMP (--disable-assembly). Beats C GMP across 16 B–16 KB natively (down to 0.34× at 128 B). Note: disabling assembly also changes GMP kernels and tuning, not limb storage alone.","resident_mul_noasm_1core","blip_native","gmp_native","native_to_gmp",15,true,"portable C"),
  auditSeries("wire-limbs","Wire (limbs)","Each operand","GMP limbs (asm)","BLIP wire round-trip (borrowed slice of reused Mp) vs assembly GMP using public __gmpz_limbs_* copies into a caller buffer. Wins 8 B–32 B (0.67× at 16 B); GMP with limb copies leads from 64 B upward.","resident_mul_1core","blip_wire","gmp_limbs_wire","wire_to_gmp_limbs",15,true,"asm, limb-copy adapter"),
  auditSeries("wire","Wire (std)","Each operand","GMP imp/exp (asm)","Same BLIP wire round-trip vs assembly GMP using standard mpz_import / mpz_export. Wins 8 B–256 B (down to 0.40× at 16 B); compare side-by-side with Wire (limbs).","resident_mul_1core","blip_wire","gmp_wire","wire_to_gmp",15,true,"asm, mpz_import/export"),
  auditSeries("mul-edge","Off-grid","Each operand","GMP limbs (asm)","Sixteen non-power-of-two widths (9–384 B) on BLIP wire vs __gmpz_limbs_* after fixing the unaligned-tail cliff (23 B dropped 67.6→35.7 ns native). Wins every tested width 9 B–33 B (0.61×–0.98×); GMP leads 48 B+.","resident_mul_edge_1core","blip_wire","gmp_limbs_wire","wire_to_gmp_limbs",16,true,"asm, limb-copy adapter"),
  auditSeries("inv","InvMod","Modulus","GMP (asm)","Resident native invMod vs assembly GMP (32×32 pool). Beats GMP-asm at 128-bit (0.56×; still 0.68× on a 1,024-pair fresh pool). Larger moduli are CPU/build-sensitive: 0.95×–1.06× here, 1.04×–1.49× on Zen 4 tuned GMP.","resident_inv_1core","blip_native","gmp_native","native_to_gmp",9,true,"asm"),
  auditSeries("mul","Native mul","Each operand","GMP (asm)","Resident native multiplication vs assembly GMP (1.39×–3.37× across 8 B–128 KB). Uses addmul_4, Karatsuba, Toom-3 and 4-wide AVX2 ShiftedGold FFT.","resident_mul_1core","blip_native","gmp_native","native_to_gmp",15,true,"asm"),
  auditSeries("public","Native div","Divisor","GMP (asm)","Resident native 2:1 division with remainder vs assembly GMP (1.36×–3.33× across 8 B–16 KB). Uses Moller-Granlund divModU256, Knuth and guarded Burnikel-Ziegler.","resident_div_1core","blip_native","gmp_native","native_to_gmp",12,true,"asm"),
  auditSeries("div-wire","Wire div (limbs)","Divisor","GMP limbs (asm)","BLIP wire 2:1 division vs assembly GMP using __gmpz_limbs_* copies. Wins 8 B (0.70×) and 16 B (0.89×); GMP leads 32 B+. With mpz_import/export, wins 8–64 B and ties at 128 B (1.00×).","resident_div_1core","blip_wire","gmp_limbs_wire","wire_to_gmp_limbs",12,false,"asm, limb-copy adapter"),
  ...legacySeries
];

const quick=read("guide.md").split("```bash\n")[1].split("\n```")[0];
const safe=data=>JSON.stringify(data).replaceAll("<","\\u003c");
const tokens={
  CSS:read("style.css").replace("@@FONT@@",binary("font.woff2")),
  LOGO:logo,ART:art,ELM:read("elm.min.js"),ENGINE:read("engine.mjs").replace("export async","async"),
  META:safe({schema:1,kind:"demo",project:"blip_mp",commit:"cd7de1b",sources:series.map(s=>s.source)}),
  DATA:safe(series),WASM:binary("demo.wasm"),QUICK:quick,EXAMPLE:quick.split("\n").at(-2),ANSWER:quick.split("# ").at(-1),
  ROWS:series[0].points.map(p=>`<tr><td>${p.label}</td><td>${p.blip.toFixed(2)}</td><td>${p.gmp.toFixed(2)}</td><td>${p.ratio.toFixed(2)}× [${p.ratioMin.toFixed(2)}–${p.ratioMax.toFixed(2)}]</td></tr>`).join("")
};
const html=read("README.html").replace(/@@(\w+)@@/g,(_,k)=>{assert(k in tokens);return tokens[k]});
writeFileSync("site/README.html",html);
writeFileSync("site/index.html",html);
writeFileSync("icon.svg",logo.replace('viewBox="0 0 40 40"','viewBox="-5 -5 50 50"'));
writeFileSync("preview.svg",`<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630"><rect width="1200" height="630" fill="#f6f8fc"/><g font-family="DejaVu Sans" font-weight="bold" fill="#112345"><text x="72" y="160" font-size="36">blip_mp</text><text x="68" y="300" font-size="68" letter-spacing="-4">Big integers,</text><text x="68" y="385" font-size="68" letter-spacing="-4" fill="#2656ed">byte by byte.</text><text x="72" y="490" font-size="24">Small i64 wins · Portable C GMP wins · Side-by-side BLIP wire adapters</text></g><g transform="translate(545 72)">${art.replace("<svg ","<svg width='650' height='455' ")}</g></svg>`);
