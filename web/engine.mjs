// BigInt converts decimal text to and from signed little-endian bytes.
// Only the compiled Zig kernels evaluate the requested operation.
export async function calculator(binary) {
  const {instance:{exports:api}} = await WebAssembly.instantiate(binary,{});
  const memory = new Uint8Array(api.memory.buffer);
  // @big_o {"function":"engine.marshal","id":"marshal","n":"decimal digits","work":"fixed width writes","model":"O(n^2)"}
  function marshal(input, slot) {
    if (!/^[+-]?[0-9]{1,300}$/.test(input)) throw Error("Enter an integer with up to 300 digits.");
    let x = BigInt(input);
    const start = api.address(slot);
    let len=0;
    while (len < 128) {
      memory[start + len++] = Number(x & 255n);
      if (x >= -128n && x <= 127n) return len;
      x >>= 8n;
    }
    throw Error("Operand exceeds the demo buffer.");
  }
  // @big_o {"function":"engine.run","id":"run","n":"decimal digits","work":"byte operations","model":"O(n^2)"}
  return function run(a,b,op) {
    const len = api.calculate(marshal(a,0),marshal(b,1),op);
    if (!len) throw Error("Calculation failed.");
    const start = api.address(2);
    const bytes = Array.from(memory.subarray(start,start+len));
    const prefix = len === 1 ? 0 : (bytes[0] & 32) ? 2 : 1;
    let x = bytes[len-1] >= 128 ? -1n : 0n;
    for (let i=len-1;i>=prefix;i--) x = (x<<8n) | BigInt(bytes[i]);
    return {decimal:String(x),bytes,prefix};
  };
}
