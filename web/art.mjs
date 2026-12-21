export const logo = '<svg width="36" height="36" viewBox="0 0 40 40" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><path fill="#2454eb" d="M2 12 20 3 38 12 20 21Z M2 17 20 26 38 17V23L20 32 2 23Z"/><path fill="#132c7b" d="M2 27 20 36 38 27V31L20 40 2 31Z"/></svg>';
// The illustrated integer is the calculator's default. Each slab is a byte.
function slab(code,index) {
  const prefix=index===0;
  const x=prefix?52:105+index*86;
  const y=253-(x-52)*0.43;
  const color=prefix?"orange":"blue";
  const bits=parseInt(code,16).toString(2).padStart(8,"0");
  return `<g transform="translate(${x} ${y})">
  <g stroke-linejoin="round" stroke-width="1.3">
  <path d="M0 0 65 -28 159 14 94 42Z" fill="url(#${color}Top)" stroke="#fff"/>
  <path d="M0 0 94 42V149L0 107Z" fill="url(#${color}Face)" stroke="#fff"/>
  <path d="M94 42 159 14V121L94 149Z" fill="url(#${color}Side)" stroke="#fff"/>
  <path d="M5 7 89 45V141L5 103Z M99 45 154 21V118L99 142Z" stroke="white" opacity=".27" fill="none"/>
  <path d="M10 0 65 -23 148 14 94 37Z" fill="none" stroke="white" opacity=".6"/>
  </g>
  <g transform="matrix(1 -.43 0 1 94 42)" fill="white">
    <text x="32" y="64" font-family="Berkeley Mono,ui-monospace,monospace" font-size="30" letter-spacing="-1" text-anchor="middle">${code}</text>
    ${[...bits].map((v,i)=>`<rect x="${10+i*5.8}" y="81" width="3.5" height="7" opacity="${v==="1"?1:.24}"/>`).join("")}
  </g>
  <g transform="matrix(1 .447 0 1 0 0)" fill="white" opacity=".85">${prefix?'<path d="M24 35h46v8H24zM24 50h30v8H24zM24 65h17v8H24z"/>':""}</g></g>`;
}
export const art = `<svg viewBox="0 0 690 455" role="img" aria-label="Hex encoding of 305,419,896. Orange prefix 84 followed by blue payload bytes 78, 56, 34, 12." xmlns="http://www.w3.org/2000/svg">
<defs>
${Object.entries({blueTop:["#c7e2ff","#7aa7ff","#4275ff"],blueFace:["#78aeff","#3269ff","#1648dc"],blueSide:["#356eff","#1646e7","#112f9b"],orangeTop:["#ffe2aa","#ffba68","#ff9e47"],orangeFace:["#ffb14a","#ff8c2b","#fc6e11"],orangeSide:["#ff8429","#ed5d07","#cf4302"]}).map(([id,colors])=>`<linearGradient id="${id}" x2=".85" y2="1">${colors.map((c,i)=>`<stop offset="${i/2}" stop-color="${c}"/>`).join("")}</linearGradient>`).join("")}
<filter id="shade" x="-50%" y="-60%" width="200%" height="240%"><feGaussianBlur stdDeviation="15"/></filter>
<pattern id="dots" width="17" height="17" patternUnits="userSpaceOnUse"><circle cx="1.6" cy="1.6" r="1.15" fill="#9cb0d3"/></pattern>
<radialGradient id="fade"><stop offset=".5" stop-color="white"/><stop offset="1" stop-color="white" stop-opacity="0"/></radialGradient><mask id="fadeMask"><rect width="690" height="455" fill="url(#fade)"/></mask>
</defs>
<rect width="690" height="455" fill="url(#dots)" opacity=".68" mask="url(#fadeMask)"/>
<g stroke="#9bb0d3" stroke-width="1" opacity=".57" fill="none"><path d="M12 377 602 123 M84 429 674 175 M25 265 605 15 M108 318 680 72" stroke-dasharray="5 5"/><path d="m29 350 179 80m239-266 192 86m-161-120 174 78"/><path d="M55 129h14m-7-7v14M598 321h14m-7-7v14M309 411h14m-7-7v14M253 50h14m-7-7v14"/></g>
<path d="M52 362 504 167 634 219 163 418Z" filter="url(#shade)" fill="#3f66b5" opacity=".26"/>
${["84","78","56","34","12"].map(slab).reverse().join("")}
<g font-family="Berkeley Mono,ui-monospace,monospace" font-size="15" fill="#405171">
<path d="M130 245v-74l-28-28" fill="none" stroke="#d16b14" stroke-width="1.4"/><circle cx="130" cy="245" r="4" fill="#fb781c" stroke="white"/>
<text x="65" y="130">Prefix</text>
<path d="M443 267v46l31 31h39" fill="none" stroke="#325fe4" stroke-width="1.4"/><circle cx="443" cy="267" r="4" fill="#204ee0" stroke="white"/>
<text x="524" y="349">Payload</text>
</g></svg>`;
