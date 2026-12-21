import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {calculator} from "./engine.mjs";
const run = await calculator(readFileSync(process.argv[2]));
for (const n of [0n,1n,-1n,127n,128n,-128n,-129n,255n,256n,2n**63n,2n**247n,2n**255n,10n**299n]) {
  for(const m of [0n,1n,-7n,2n**65n-1n,-n]) {
    for (const [op,want] of [[0,n+m],[1,n-m],[2,n*m]]) {
      const got = run(String(n),String(m),op);
      assert.equal(got.decimal,String(want));
      let value = want, bytes=[];
      do {
        const low = Number(value & 255n);
        bytes.push(low);
        value >>= 8n;
        if (value === (low>=128 ? -1n : 0n)) break;
      } while(true);
      const len=bytes.length;
      const header=want>=0n && want<128n ? [] : len<32 ? [128+len] : [160+len%32,len>>5];
      assert.deepEqual(got.bytes,[...header,...bytes]);
      assert.equal(got.prefix,header.length);
    }
  }
}
assert.throws(()=>run("3.14","0",0));
assert.throws(()=>run("1","2",3));
assert.throws(()=>run("1".repeat(301),"0",0));
