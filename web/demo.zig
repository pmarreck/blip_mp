// The page only instantiates byte kernels. No heap, libc or full Mp dispatch.
const core = @import("src/tier3.zig");
var a: [128]u8 = undefined;
var b: [128]u8 = undefined;
var work: [257]u8 = undefined;
var result: [259]u8 = undefined;

export fn address(slot: u32) usize {
    return switch (slot) {
        0 => @intFromPtr(&a),
        1 => @intFromPtr(&b),
        else => @intFromPtr(&result),
    };
}

// @big_o {"function":"demo.calculate","id":"signed_bytes","n":"larger operand bytes","work":"byte products or additions","model":"O(n^2)"}
export fn calculate(left: usize, right: usize, op: u32) usize {
    if (left == 0 or right == 0 or left > a.len or right > b.len) return 0;
    const x = a[0..left];
    const y = b[0..right];
    const n = @max(left, right);
    const len = switch (op) {
        0 => core.addPayloads(x, y, n, &work),
        1 => core.subPayloads(x, y, n, &work),
        2 => blk: {
            const neg_a = core.signExtByte(x) != 0;
            const neg_b = core.signExtByte(y) != 0;
            if (neg_a) core.negateInPlace(x);
            if (neg_b) core.negateInPlace(y);
            const size = left + right;
            @memset(work[0 .. size + 1], 0);
            core.mulMagnitudes(x, y, &work);
            if (neg_a != neg_b) core.negateInPlace(work[0 .. size + 1]);
            break :blk size + 1;
        },
        else => return 0,
    };
    return core.writeBlip(work[0..core.canonicalLen(work[0..len])], &result) catch 0;
}
