//! Semantics of comptime values (shared by type inference and the comptime interpreter): integer
//! arithmetic at the bit width of the type, equality of values and types, coercion of values to
//! types, and detection of comptime-only types.
//!
//! Equality returns `?bool`: it is null when it cannot be decided for abstract parameters, unknown
//! values, or generic instances whose identity depends on captured values, so the caller selects
//! no branch instead of giving a possibly wrong result.
//!
//! Target-dependent sizes and bit widths (usize, pointers, integer alignment, floats and C types)
//! are computed from the target parameters (`InternPool.Target`); when the parameters are unknown
//! (the targets of the modules disagree) these values are unknown.

const std = @import("std");
const Allocator = std.mem.Allocator;
const InternPool = @import("InternPool.zig");
const Index = InternPool.Index;
const SyntaxKind = @import("../syntax/kind.zig").SyntaxKind;
const bigint = @import("bigint.zig");

// ── Integers ─────────────────────────────────────────────────────────

pub const IntInfo = bigint.IntType;

/// Signedness and bit width of a fixed-width integer type (usize and C integer types per the
/// target); null for comptime_int and when the bit width or signedness is unknown
pub fn intInfo(ip: *InternPool, t: Index) ?IntInfo {
    return switch (ip.key(t)) {
        .int_type => |i| .{ .signed = i.signedness == .signed, .bits = i.bits },
        .simple_type => |s| switch (s) {
            .usize => .{ .signed = false, .bits = ip.pointerBits() orelse return null },
            .isize => .{ .signed = true, .bits = ip.pointerBits() orelse return null },
            .c_char => .{ .signed = (ip.scalarAbi().c_char_signedness orelse return null) == .signed, .bits = (scalarAbiOf(ip, s) orelse return null).bits },
            .c_short, .c_int, .c_long, .c_longlong => .{ .signed = true, .bits = (scalarAbiOf(ip, s) orelse return null).bits },
            .c_ushort, .c_uint, .c_ulong, .c_ulonglong => .{ .signed = false, .bits = (scalarAbiOf(ip, s) orelse return null).bits },
            else => null,
        },
        else => null,
    };
}

/// Signedness and bit width of a fixed-width integer type wider than 128 bits. Values of these
/// types are computed with arbitrary precision (`bigint`); a value outside the range of i128 is
/// interned as `big_int`. Null for other types.
pub fn wideIntType(ip: *InternPool, t: Index) ?IntInfo {
    const info = intInfo(ip, t) orelse return null;
    return if (info.bits > 128) info else null;
}

/// Whether integer values of the type are computed with arbitrary precision when they are
/// outside the range of i128: comptime_int and fixed-width types wider than 128 bits
pub fn isBigIntType(ip: *InternPool, t: Index) bool {
    return t == .comptime_int_type or wideIntType(ip, t) != null;
}

/// Result type of `@abs` (matches the compiler's `zirAbs` and `Type.toUnsigned`): signed integer
/// types map to their unsigned counterparts (`isize` to `usize`, `c_int` to `c_uint`, other
/// widths to `uN`), vectors element-wise; every other type is its own result. Null when the
/// signedness or bit width needed for the mapping is unknown.
pub fn absType(ip: *InternPool, t: Index) Allocator.Error!?Index {
    return switch (ip.key(t)) {
        .simple_type => |s| switch (s) {
            .isize => try ip.get(.{ .simple_type = .usize }),
            .c_short => try ip.get(.{ .simple_type = .c_ushort }),
            .c_int => try ip.get(.{ .simple_type = .c_uint }),
            .c_long => try ip.get(.{ .simple_type = .c_ulong }),
            .c_longlong => try ip.get(.{ .simple_type = .c_ulonglong }),
            .c_char => {
                const info = intInfo(ip, t) orelse return null;
                return if (info.signed) try ip.intType(.unsigned, info.bits) else t;
            },
            else => t,
        },
        .int_type => |i| if (i.signedness == .signed) try ip.intType(.unsigned, i.bits) else t,
        .vector_type => |v| {
            const child = try absType(ip, v.child) orelse return null;
            return if (child == v.child) t else try ip.get(.{ .vector_type = .{ .len = v.len, .child = child } });
        },
        else => t,
    };
}

/// `Log2Int(T)`, the result type of the right operand of `<<` / `>>` / `<<=` / `>>=` /
/// `@shlExact` / `@shrExact` (matches the compiler's `Sema.log2IntType`): comptime_int for
/// comptime_int, the unsigned integer of `log2_int_ceil(bits)` bits for a fixed-width integer,
/// vectors element-wise. Null for other types (a compile error) and when the bit width is
/// unknown.
pub fn log2IntType(ip: *InternPool, t: Index) Allocator.Error!?Index {
    if (t == .comptime_int_type) return .comptime_int_type;
    switch (ip.key(t)) {
        .vector_type => |v| {
            const child = try log2IntType(ip, v.child) orelse return null;
            return try ip.get(.{ .vector_type = .{ .len = v.len, .child = child } });
        },
        else => {},
    }
    const info = intInfo(ip, t) orelse return null;
    return try ip.intType(.unsigned, if (info.bits == 0) 0 else std.math.log2_int_ceil(u16, info.bits));
}

/// Intermediate result of arithmetic: holds both the product of two i128 values and shift results
const Wide = i256;

const Bounds = struct { min: Wide, max: Wide };

/// Null when the bit width exceeds 128: such types are computed by `bigint`
fn bounds(info: IntInfo) ?Bounds {
    if (info.bits > 128) return null;
    if (info.bits == 0) return .{ .min = 0, .max = 0 };
    if (info.signed) {
        const half = @as(Wide, 1) << @intCast(info.bits - 1);
        return .{ .min = -half, .max = half - 1 };
    }
    return .{ .min = 0, .max = (@as(Wide, 1) << @intCast(info.bits)) - 1 };
}

/// Truncates to the bit width of `info` in two's complement
fn truncate(info: IntInfo, v: Wide) Wide {
    if (info.bits == 0) return 0;
    const m = @as(Wide, 1) << @intCast(info.bits);
    var r = @mod(v, m);
    if (info.signed and r >= @divExact(m, 2)) r -= m;
    return r;
}

const Overflow = enum { check, wrap, saturate };

/// Whether unsigned values of `info` above the range of i128 are stored as the two's complement
/// bit pattern in the i128 field
fn wideStorage(info: IntInfo) bool {
    return !info.signed and info.bits == 128;
}

/// The numeric value of the stored bit pattern `a`
fn toWide(info: IntInfo, a: i128) Wide {
    return if (wideStorage(info)) @as(u128, @bitCast(a)) else a;
}

/// The storage of the numeric value `v`; null when it is out of the range of the type
fn fromWide(info: IntInfo, v: Wide) ?i128 {
    if (wideStorage(info)) {
        if (v < 0 or v > std.math.maxInt(u128)) return null;
        return @bitCast(@as(u128, @intCast(v)));
    }
    return std.math.cast(i128, v);
}

/// Whether the type is an unsigned 128-bit integer
pub fn isUnsigned128(ip: *InternPool, t: Index) bool {
    const info = intInfo(ip, t) orelse return false;
    return wideStorage(info);
}

/// Fits an arithmetic result into type `ty` (comptime_int or a fixed-width integer). When it is
/// out of range: plain operations give null (the compiler reports an error), wrapping operations
/// truncate, and saturating operations clamp to the bound.
fn fit(ip: *InternPool, ty: Index, v: Wide, mode: Overflow) ?i128 {
    if (ty == .comptime_int_type) return std.math.cast(i128, v);
    const info = intInfo(ip, ty) orelse return null;
    const b = bounds(info) orelse return null;
    const r: Wide = if (v >= b.min and v <= b.max) v else switch (mode) {
        .check => return null,
        .wrap => truncate(info, v),
        .saturate => if (v < b.min) b.min else b.max,
    };
    return fromWide(info, r);
}

/// Comparison of two integer values of the given types: unsigned 128-bit values above i128's
/// range are stored as the bit pattern, so each side is first read as the number it stores
pub fn compareInts(ip: *InternPool, op: SyntaxKind, a_ty: Index, b_ty: Index, a: i128, b: i128) bool {
    const x: Wide = if (isUnsigned128(ip, a_ty)) @as(u128, @bitCast(a)) else a;
    const y: Wide = if (isUnsigned128(ip, b_ty)) @as(u128, @bitCast(b)) else b;
    return switch (op) {
        .equal_equal => x == y,
        .bang_equal => x != y,
        .angle_bracket_left => x < y,
        .angle_bracket_right => x > y,
        .angle_bracket_left_equal => x <= y,
        else => x >= y,
    };
}

/// Result type of a binary integer operation at comptime (`ty` is the result type); null when the
/// result is not determined or the compiler would report an error. Types wider than 128 bits
/// give null: they are computed by `bigint.binaryTyped`.
pub fn binaryInt(ip: *InternPool, op: SyntaxKind, ty: Index, a: i128, b: i128) ?i128 {
    const info: ?IntInfo = if (ty == .comptime_int_type) null else intInfo(ip, ty) orelse return null;
    const x: Wide = if (info) |i| toWide(i, a) else a;
    const y: Wide = if (info) |i| toWide(i, b) else b;
    return switch (op) {
        .plus => fit(ip, ty, x + y, .check),
        .plus_percent => fit(ip, ty, x + y, .wrap),
        .plus_pipe => fit(ip, ty, x + y, .saturate),
        .minus => fit(ip, ty, x - y, .check),
        .minus_percent => fit(ip, ty, x - y, .wrap),
        .minus_pipe => fit(ip, ty, x - y, .saturate),
        .asterisk => mul(ip, ty, x, y, .check),
        .asterisk_percent => mul(ip, ty, x, y, .wrap),
        .asterisk_pipe => mul(ip, ty, x, y, .saturate),
        // `/` truncates toward zero for every sign. `%` with a negative operand is rejected by
        // the compiler unless the remainder is zero.
        .slash => if (y == 0) null else fit(ip, ty, @divTrunc(x, y), .check),
        .percent => if (y == 0) null else if (@rem(x, y) == 0) 0 else if (y < 0 or x < 0) null else fit(ip, ty, @rem(x, y), .check),
        .ampersand => fit(ip, ty, x & y, .check),
        .pipe => fit(ip, ty, x | y, .check),
        .caret => fit(ip, ty, x ^ y, .check),
        .angle_bracket_angle_bracket_left => shl(ip, ty, x, y, false),
        .angle_bracket_angle_bracket_left_pipe => shl(ip, ty, x, y, true),
        .angle_bracket_angle_bracket_right => shr(ip, ty, x, y),
        else => null,
    };
}

/// `*` and its wrapping and saturating forms: the product of two u128 values does not fit the
/// intermediate type
fn mul(ip: *InternPool, ty: Index, x: Wide, y: Wide, mode: Overflow) ?i128 {
    const r, const overflow = @mulWithOverflow(x, y);
    if (overflow == 0) return fit(ip, ty, r, mode);
    return switch (mode) {
        .check => null,
        .wrap => fit(ip, ty, x *% y, .wrap),
        .saturate => blk: {
            if (ty == .comptime_int_type) break :blk null;
            const info = intInfo(ip, ty) orelse return null;
            const b = bounds(info) orelse return null;
            break :blk fromWide(info, if ((x < 0) != (y < 0)) b.min else b.max);
        },
    };
}

/// `<<`: bits shifted out of a fixed-width integer are discarded (the shift amount must be less
/// than the bit width); `<<|` saturates. As in the compiler, a shift by zero is the left operand
/// for every width, u0 included (its shift amount type `Log2Int(u0)` is u0).
fn shl(ip: *InternPool, ty: Index, x: Wide, y: Wide, saturate: bool) ?i128 {
    if (y < 0) return null;
    if (ty == .comptime_int_type) {
        if (y > 127) return if (x == 0) 0 else null;
        return fit(ip, ty, x << @intCast(y), .check);
    }
    const info = intInfo(ip, ty) orelse return null;
    if (info.bits > 128) return null;
    if (y != 0 and y >= info.bits) {
        if (!saturate) return null;
        if (x == 0) return 0;
        const b = bounds(info).?;
        return fromWide(info, if (x < 0) b.min else b.max);
    }
    return fit(ip, ty, x << @intCast(y), if (saturate) .saturate else .wrap);
}

fn shr(ip: *InternPool, ty: Index, x: Wide, y: Wide) ?i128 {
    if (y < 0) return null;
    if (ty == .comptime_int_type) return fit(ip, ty, x >> @intCast(@min(y, 255)), .check);
    const info = intInfo(ip, ty) orelse return null;
    // Values are stored as i128 (or as the bit pattern for u128), so results wider than 128 bits
    // cannot be represented; return null early so that the @intCast of the shift amount cannot
    // overflow
    if (info.bits > 128) return null;
    if (y != 0 and y >= info.bits) return null;
    return fit(ip, ty, x >> @intCast(y), .check);
}

pub const OverflowOp = enum { add, sub, mul, shl };

/// Integer arithmetic with an overflow bit (`@addWithOverflow` etc.): the result wrapped to `ty`
/// and whether it overflowed. `ty` must be a fixed-width integer; the shift amount must be less
/// than the bit width (in the compiler the right operand has type `Log2Int(T)`); null when it
/// cannot be computed.
pub fn overflowInt(ip: *InternPool, op: OverflowOp, ty: Index, a: i128, b: i128) ?struct { i128, bool } {
    const info = intInfo(ip, ty) orelse return null;
    if (ty == .comptime_int_type or info.bits > 128) return null;
    const x: Wide = toWide(info, a);
    const y: Wide = toWide(info, b);
    const r: Wide = switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => blk: {
            // The product of two u128 values does not fit the intermediate type; the low 128
            // bits are still the wrapped result
            const m = @mulWithOverflow(x, y);
            if (m[1] != 0) return .{ fit(ip, ty, x *% y, .wrap) orelse return null, true };
            break :blk m[0];
        },
        .shl => if (y < 0 or (y != 0 and y >= info.bits)) return null else x << @intCast(y),
    };
    const wrapped = fit(ip, ty, r, .wrap) orelse return null;
    return .{ wrapped, fit(ip, ty, r, .check) == null };
}

/// `@shlExact` / `@shrExact`: null when the compiler reports an error, i.e. when a left shift
/// overflows or a right shift shifts out a 1 bit
pub fn exactShift(ip: *InternPool, left: bool, ty: Index, a: i128, b: i128) ?i128 {
    if (b < 0) return null;
    if (ty == .comptime_int_type) {
        if (b > 127) return if (a == 0) 0 else null;
        const n: u8 = @intCast(b);
        if (left) return fit(ip, ty, @as(Wide, a) << n, .check);
        if (a & ((@as(Wide, 1) << n) - 1) != 0) return null;
        return fit(ip, ty, @as(Wide, a) >> n, .check);
    }
    const info = intInfo(ip, ty) orelse return null;
    if (info.bits > 128 or (b != 0 and b >= info.bits)) return null;
    const x = toWide(info, a);
    const n: u8 = @intCast(b);
    if (left) return fit(ip, ty, x << n, .check);
    if (x & ((@as(Wide, 1) << n) - 1) != 0) return null;
    return fit(ip, ty, x >> n, .check);
}

/// `@byteSwap` (`bytes`) / `@bitReverse`: takes the two's complement representation at the bit
/// width of `ty`, then swaps the bytes or reverses the bits. The bit width for `@byteSwap` must
/// be a multiple of 8.
pub fn reverseBits(ip: *InternPool, bytes: bool, ty: Index, a: i128) ?i128 {
    if (ty == .comptime_int_type) return null;
    const info = intInfo(ip, ty) orelse return null;
    if (info.bits > 128 or (bytes and info.bits % 8 != 0)) return null;
    if (info.bits == 0) return 0;
    const mask: u128 = if (info.bits == 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(info.bits)) - 1;
    const src: u128 = @as(u128, @bitCast(a)) & mask;
    var out: u128 = 0;
    if (bytes) {
        const n = info.bits / 8;
        for (0..n) |i| out |= ((src >> @intCast(8 * i)) & 0xff) << @intCast(8 * (n - 1 - i));
    } else {
        for (0..info.bits) |i| out |= ((src >> @intCast(i)) & 1) << @intCast(info.bits - 1 - i);
    }
    return fromWide(info, truncate(info, out));
}

/// `-x` / `-%x`
pub fn negate(ip: *InternPool, ty: Index, a: i128, wrapping: bool) ?i128 {
    const x: Wide = if (ty == .comptime_int_type) a else toWide(intInfo(ip, ty) orelse return null, a);
    return fit(ip, ty, -x, if (wrapping) .wrap else .check);
}

/// `~x`: defined only for fixed-width integers of at most 128 bits (wider ones are computed by
/// `bigint.bitNotTyped`)
pub fn bitNot(ip: *InternPool, ty: Index, a: i128) ?i128 {
    const info = intInfo(ip, ty) orelse return null;
    if (info.bits > 128) return null;
    return fit(ip, ty, truncate(info, ~toWide(info, a)), .check);
}

/// Type of a comptime value itself (for values interned without a type, such as the arguments of
/// a comptime call)
pub fn typeOfValue(ip: *InternPool, v: Index) Index {
    return switch (ip.key(v)) {
        .int_value => |i| i.ty,
        .big_int => |b| b.ty,
        .enum_literal => .enum_literal_type,
        .enum_tag => |t| t.ty,
        .enum_unnamed => |u| u.ty,
        .simple_value => |s| switch (s) {
            .true, .false => .bool_type,
            .void => .void_type,
            .null => .null_type,
            .undefined => .undefined_type,
        },
        .fn_value => |f| f.ty,
        .float_value => |f| f.ty,
        .aggregate => |a| a.ty,
        .bytes => |b| b.ty,
        .union_value => |u| u.ty,
        .ptr_value => |p| p.ty,
        .ptr_int => |p| p.ty,
        .opt_payload => |o| o.ty,
        else => |k| if (isTypeKey(k)) .type_type else .unknown,
    };
}

/// Peer type of two integer types: with comptime_int, the other side; with the same signedness,
/// the wider one; an unsigned type fits into a wider signed one; null for other combinations
/// (compile errors)
pub fn peerIntType(ip: *InternPool, a: Index, b: Index) ?Index {
    if (a == b) return a;
    if (a == .comptime_int_type and ip.isInt(b)) return b;
    if (b == .comptime_int_type and ip.isInt(a)) return a;
    const x = intInfo(ip, a) orelse return null;
    const y = intInfo(ip, b) orelse return null;
    if (x.signed == y.signed) return if (x.bits >= y.bits) a else b;
    const s = if (x.signed) x else y;
    const u = if (x.signed) y else x;
    if (u.bits < s.bits) return if (x.signed) a else b;
    return null;
}

/// Whether the value is in the range of the integer type (always true for comptime_int)
pub fn intFits(ip: *InternPool, ty: Index, v: i128) bool {
    if (ty == .comptime_int_type) return true;
    const info = intInfo(ip, ty) orelse return false;
    // Every i128 value is in the range of a signed type wider than 128 bits, and every
    // nonnegative one in the range of an unsigned one
    const b = bounds(info) orelse return info.signed or v >= 0;
    return v >= b.min and v <= b.max;
}

/// Whether the value, stored as a value of type `from`, is in the range of the integer type `to`
/// and stored there as the same i128 (a u128 value above i128's range is a `big_int` in wider
/// types; see `convertInt`)
pub fn intFitsFrom(ip: *InternPool, from: Index, to: Index, v: i128) bool {
    if (from == .comptime_int_type) return intFits(ip, to, v);
    const info = intInfo(ip, from) orelse return intFits(ip, to, v);
    if (!wideStorage(info) or v >= 0) return intFits(ip, to, v);
    return fit(ip, to, toWide(info, v), .check) != null;
}

/// The integer value `v`, stored as a value of type `from` (an integer type or comptime_int),
/// converted to the integer type `to`; null when it is out of range
pub fn convertInt(ip: *InternPool, from: Index, to: Index, v: i128) Allocator.Error!?Index {
    if (intFitsFrom(ip, from, to, v)) return try ip.get(.{ .int_value = .{ .ty = to, .value = v } });
    // A u128 value above i128's range: the bit pattern is a negative i128
    if (!isUnsigned128(ip, from) or !isBigIntType(ip, to)) return null;
    var limbs: [2]std.math.big.Limb = undefined;
    var m: std.math.big.int.Mutable = .init(&limbs, @as(u128, @bitCast(v)));
    var buf: [64]u8 = undefined;
    return try internBigWith(ip, to, m.toConst(), std.fmt.bufPrint(&buf, "{d}", .{@as(u128, @bitCast(v))}) catch unreachable);
}

/// Result type of `@min` / `@max` with integer operands (matches the compiler's `analyzeMinMax`):
/// the ranges of the operands (the value when it is known, otherwise the range of the type) are
/// combined by `@min` / `@max`, and the result is the smallest integer type that holds the
/// combined range; comptime_int when all operands are comptime_int. Vector operands (all of the
/// same length) give a vector of that type, the range of a known vector value spanning its
/// elements. Null when an operand is not an integer (or a vector of integers) or a range cannot
/// be computed.
pub fn minMaxIntType(ip: *InternPool, allocator: Allocator, is_min: bool, operands: []const InternPool.TypedValue) Allocator.Error!?Index {
    const vector_len: ?u32 = switch (ip.key(operands[0].ty)) {
        .vector_type => |v| v.len,
        else => null,
    };
    // Types wider than 128 bits, values outside i128's range, and u128 (whose values above
    // i128's range are stored as the bit pattern) need arbitrary precision
    for (operands) |o| {
        const scalar = switch (ip.key(o.ty)) {
            .vector_type => |v| v.child,
            else => o.ty,
        };
        if (wideIntType(ip, scalar) != null or isUnsigned128(ip, scalar) or (o.val != null and hasBigInt(ip, o.val.?))) return minMaxIntTypeBig(ip, allocator, is_min, operands, vector_len);
    }
    var result: Bounds = undefined;
    var all_comptime = true;
    for (operands, 0..) |o, i| {
        const scalar = switch (ip.key(o.ty)) {
            .vector_type => |v| if (v.len == vector_len) v.child else return null,
            else => if (vector_len == null) o.ty else return null,
        };
        const r: Bounds = if (vector_len != null) (elemBounds(ip, o.val) orelse
            bounds(intInfo(ip, scalar) orelse return null) orelse return null) else if (intOf(ip, o.val)) |x| .{ .min = x, .max = x } else if (scalar == .comptime_int_type)
            return null
        else
            bounds(intInfo(ip, scalar) orelse return null) orelse return null;
        if (scalar != .comptime_int_type) all_comptime = false;
        result = if (i == 0) r else if (is_min)
            .{ .min = @min(result.min, r.min), .max = @min(result.max, r.max) }
        else
            .{ .min = @max(result.min, r.min), .max = @max(result.max, r.max) };
    }
    // Same as the compiler's `intFittingRange`
    const signed = result.min < 0;
    const scalar = if (all_comptime) .comptime_int_type else try ip.intType(if (signed) .signed else .unsigned, @max(bitsFor(result.min, signed), bitsFor(result.max, signed)));
    return if (vector_len) |len| try ip.get(.{ .vector_type = .{ .len = len, .child = scalar } }) else scalar;
}

/// Whether the value or one of its elements is a `big_int`
fn hasBigInt(ip: *InternPool, v: Index) bool {
    return switch (ip.key(v)) {
        .big_int => true,
        .aggregate => |a| for (a.elems) |e| {
            if (ip.key(e) == .big_int) break true;
        } else false,
        else => false,
    };
}

/// `minMaxIntType` at arbitrary precision
fn minMaxIntTypeBig(ip: *InternPool, allocator: Allocator, is_min: bool, operands: []const InternPool.TypedValue, vector_len: ?u32) Allocator.Error!?Index {
    const Range = struct { min: bigint.Big, max: bigint.Big };
    var result: Range = undefined;
    var all_comptime = true;
    for (operands, 0..) |o, i| {
        const scalar = switch (ip.key(o.ty)) {
            .vector_type => |v| if (v.len == vector_len) v.child else return null,
            else => if (vector_len == null) o.ty else return null,
        };
        const known: ?Range = if (vector_len != null) blk: {
            const elems = switch (ip.key(o.val orelse break :blk null)) {
                .aggregate => |a| a.elems,
                else => break :blk null,
            };
            if (elems.len == 0) break :blk null;
            var r: Range = undefined;
            for (elems, 0..) |e, j| {
                const x = try bigValueOf(ip, allocator, e) orelse break :blk null;
                r = if (j == 0) .{ .min = x, .max = x } else .{
                    .min = if (bigint.order(x, r.min) == .lt) x else r.min,
                    .max = if (bigint.order(x, r.max) == .gt) x else r.max,
                };
            }
            break :blk r;
        } else if (try bigValueOf(ip, allocator, o.val)) |x| .{ .min = x, .max = x } else null;
        const r: Range = known orelse blk: {
            if (scalar == .comptime_int_type) return null;
            const t = intInfo(ip, scalar) orelse return null;
            break :blk .{ .min = try bigint.limit(allocator, t, false), .max = try bigint.limit(allocator, t, true) };
        };
        if (scalar != .comptime_int_type) all_comptime = false;
        result = if (i == 0) r else .{
            .min = pick(is_min, result.min, r.min),
            .max = pick(is_min, result.max, r.max),
        };
    }
    // Same as the compiler's `intFittingRange`
    const signed = !result.min.positive;
    const bits = @max(bigBitsFor(result.min, signed), bigBitsFor(result.max, signed));
    const scalar = if (all_comptime) .comptime_int_type else try ip.intType(if (signed) .signed else .unsigned, std.math.cast(u16, bits) orelse return null);
    return if (vector_len) |len| try ip.get(.{ .vector_type = .{ .len = len, .child = scalar } }) else scalar;
}

/// The smaller (`is_min`) or larger of two values
fn pick(is_min: bool, a: bigint.Big, b: bigint.Big) bigint.Big {
    const a_greater = bigint.order(a, b) == .gt;
    return if (is_min == a_greater) b else a;
}

/// `bitsFor` at arbitrary precision
fn bigBitsFor(x: bigint.Big, signed: bool) usize {
    return if (signed) x.bitCountTwosCompForSignedness(.signed) else x.bitCountAbs();
}

/// Smallest and largest element of a known vector value of integers
fn elemBounds(ip: *InternPool, v: ?Index) ?Bounds {
    var r: Bounds = .{ .min = std.math.maxInt(Wide), .max = std.math.minInt(Wide) };
    const elems = switch (ip.key(v orelse return null)) {
        .aggregate => |a| a.elems,
        .bytes => |b| {
            if (b.bytes.len == 0) return null;
            for (b.bytes) |x| r = .{ .min = @min(r.min, x), .max = @max(r.max, x) };
            return r;
        },
        else => return null,
    };
    if (elems.len == 0) return null;
    for (elems) |e| {
        const x = intOf(ip, e) orelse return null;
        r = .{ .min = @min(r.min, x), .max = @max(r.max, x) };
    }
    return r;
}

/// Bit width needed to hold `x`, including the sign bit when `signed` (`signed` is true when `x`
/// is negative)
fn bitsFor(x: Wide, signed: bool) u16 {
    const magnitude: u256 = @intCast(if (x >= 0) x else -(x + 1));
    return @as(u16, @intCast(256 - @clz(magnitude))) + @intFromBool(signed);
}

/// Result type of `@min` / `@max` with float operands: the float type with the largest bit width,
/// or comptime_float when all operands are comptime numbers
pub fn minMaxFloatType(ip: *InternPool, types: []const Index) ?Index {
    var best: ?Index = null;
    var best_bits: u16 = 0;
    for (types) |t| {
        if (t == .comptime_float_type or ip.isInt(t)) continue;
        if (!ip.isFloat(t)) return null;
        const bits = floatBits(ip, t) orelse return null;
        if (bits > best_bits) {
            best = t;
            best_bits = @intCast(bits);
        }
    }
    return best orelse .comptime_float_type;
}

// ── Floating point ───────────────────────────────────────────────────

pub fn floatOf(ip: *InternPool, v: ?Index) ?f128 {
    return switch (ip.key(v orelse return null)) {
        .float_value => |f| @bitCast(f.bits),
        .int_value => |i| if (isUnsigned128(ip, i.ty)) @floatFromInt(@as(u128, @bitCast(i.value))) else @floatFromInt(i.value),
        .big_int => |i| bigint.toFloat(.{ .limbs = i.limbs, .positive = i.positive }),
        else => null,
    };
}

/// Rounds to the precision of the float type; null when it is not a float type or is
/// c_longdouble on an unknown target
fn roundTo(ip: *InternPool, ty: Index, x: f128) ?f128 {
    return switch (floatKind(ip, ty) orelse return null) {
        .f16 => @as(f16, @floatCast(x)),
        .f32 => @as(f32, @floatCast(x)),
        .f64 => @as(f64, @floatCast(x)),
        .f80 => @as(f80, @floatCast(x)),
        else => x,
    };
}

/// A value of the float type `ty`
pub fn floatValue(ip: *InternPool, ty: Index, x: f128) Allocator.Error!?Index {
    const r = roundTo(ip, ty, x) orelse return null;
    return try ip.get(.{ .float_value = .{ .ty = ty, .bits = @bitCast(r) } });
}

/// Binary float operation (`ty` is the float type of the result); null when the result is not
/// determined
pub fn binaryFloat(ip: *InternPool, op: SyntaxKind, ty: Index, a: f128, b: f128) Allocator.Error!?Index {
    const r: f128 = switch (op) {
        .plus => a + b,
        .minus => a - b,
        .asterisk => a * b,
        .slash => if (b == 0) return null else a / b,
        // `%` is `@rem`; when an operand may be negative (or is NaN) and the remainder is not
        // zero, `@rem` and `@mod` differ and the compiler reports an error (`Sema.zirModRem`)
        .percent => blk: {
            if (b == 0) return null;
            const r = @rem(a, b);
            if (!(a >= 0 and b >= 0) and r != 0) return null;
            break :blk r;
        },
        else => return null,
    };
    return floatValue(ip, ty, r);
}

/// The Zig type corresponding to a float type (comptime_float is computed as f128, matching the
/// compiler)
fn FloatOf(comptime k: InternPool.Simple) type {
    return switch (k) {
        .f16 => f16,
        .f32 => f32,
        .f64 => f64,
        .f80 => f80,
        else => f128,
    };
}

/// The bit pattern of float `x` in float type `ty` (what `@bitCast` to an integer gives); null
/// for comptime_float and c_longdouble, which have no fixed representation here
pub fn floatToBits(ip: *InternPool, ty: Index, x: f128) ?u128 {
    return switch (ip.key(ty)) {
        .simple_type => |s| switch (s) {
            .f16 => @as(u16, @bitCast(@as(f16, @floatCast(x)))),
            .f32 => @as(u32, @bitCast(@as(f32, @floatCast(x)))),
            .f64 => @as(u64, @bitCast(@as(f64, @floatCast(x)))),
            .f80 => @as(u80, @bitCast(@as(f80, @floatCast(x)))),
            .f128 => @as(u128, @bitCast(x)),
            else => null,
        },
        else => null,
    };
}

/// The float of type `ty` with bit pattern `bits` (`@bitCast` from an integer); null as for
/// `floatToBits`
pub fn floatFromBits(ip: *InternPool, ty: Index, bits: u128) ?f128 {
    return switch (ip.key(ty)) {
        .simple_type => |s| switch (s) {
            .f16 => @as(f16, @bitCast(@as(u16, @truncate(bits)))),
            .f32 => @as(f32, @bitCast(@as(u32, @truncate(bits)))),
            .f64 => @as(f64, @bitCast(@as(u64, @truncate(bits)))),
            .f80 => @as(f80, @bitCast(@as(u80, @truncate(bits)))),
            .f128 => @as(f128, @bitCast(bits)),
            else => null,
        },
        else => null,
    };
}

/// Bit width of a float type (independent of the layout); c_longdouble depends on the target and
/// is null when the target is unknown
pub fn floatBits(ip: *InternPool, t: Index) ?u16 {
    return switch (ip.key(t)) {
        .simple_type => |s| switch (s) {
            .f16 => 16,
            .f32 => 32,
            .f64 => 64,
            .f80 => 80,
            .f128 => 128,
            .c_longdouble => (scalarAbiOf(ip, s) orelse return null).bits,
            else => null,
        },
        else => null,
    };
}

/// The float type whose arithmetic values of `ty` use: c_longdouble computes as the IEEE type of
/// its target bit width (as the compiler's `Value` does via `Type.floatBits`); null when `ty` is
/// not a float type or is c_longdouble on an unknown target
fn isSimple(ip: *InternPool, t: Index, s: InternPool.Simple) bool {
    return switch (ip.key(t)) {
        .simple_type => |x| x == s,
        else => false,
    };
}

/// The fixed-width float type of `bits` bits (f16, f32, f64, f80 or f128)
pub fn fixedFloatType(ip: *InternPool, bits: u16) Allocator.Error!?Index {
    const s: InternPool.Simple = switch (bits) {
        16 => .f16,
        32 => .f32,
        64 => .f64,
        80 => .f80,
        128 => .f128,
        else => return null,
    };
    return try ip.get(.{ .simple_type = s });
}

fn floatKind(ip: *InternPool, ty: Index) ?InternPool.Simple {
    return switch (ip.key(ty)) {
        .simple_type => |s| switch (s) {
            .f16, .f32, .f64, .f80, .f128, .comptime_float => s,
            .c_longdouble => switch (floatBits(ip, ty) orelse return null) {
                16 => .f16,
                32 => .f32,
                64 => .f64,
                80 => .f80,
                128 => .f128,
                else => null,
            },
            else => null,
        },
        else => null,
    };
}

/// `t` with error unions and optionals removed, however deeply nested (the compiler's
/// `Type.optEuBaseType`)
pub fn optEuBaseType(ip: *InternPool, t: Index) Index {
    var cur = t;
    while (true) cur = switch (ip.key(cur)) {
        .optional_type => |child| child,
        .error_union_type => |eu| eu.payload,
        else => return cur,
    };
}

/// Result type of the operand of a float math builtin (`@sqrt`, `@floor`, ...) whose call has the
/// result type `t` (matches the compiler's `zirFloatOpResultType` / `zirRoundOpType`): `t` without
/// error unions and optionals when that is a float or a vector of floats, otherwise null
pub fn floatOperandType(ip: *InternPool, t: Index) ?Index {
    const base = optEuBaseType(ip, t);
    const scalar = switch (ip.key(base)) {
        .vector_type => |v| v.child,
        else => base,
    };
    return if (ip.isFloat(scalar)) base else null;
}

/// Unary float builtins
pub const FloatFn = enum { sqrt, sin, cos, tan, exp, exp2, log, log2, log10, abs, floor, ceil, trunc, round };

/// Value of a unary float builtin (`@sqrt` etc.), computed at the precision of the type; null
/// when it is not a float type
pub fn floatUnary(ip: *InternPool, f: FloatFn, ty: Index, x: f128) Allocator.Error!?Index {
    const r: f128 = switch (floatKind(ip, ty) orelse return null) {
        inline .f16, .f32, .f64, .f80, .f128, .comptime_float => |k| unary(FloatOf(k), f, @floatCast(x)),
        else => unreachable,
    };
    return floatValue(ip, ty, r);
}

fn unary(comptime T: type, f: FloatFn, x: T) T {
    return switch (f) {
        .sqrt => @sqrt(x),
        .sin => @sin(x),
        .cos => @cos(x),
        .tan => @tan(x),
        .exp => @exp(x),
        .exp2 => @exp2(x),
        .log => @log(x),
        .log2 => @log2(x),
        .log10 => @log10(x),
        .abs => @abs(x),
        .floor => @floor(x),
        .ceil => @ceil(x),
        .trunc => @trunc(x),
        .round => @round(x),
    };
}

/// Binary float builtins
pub const FloatBinFn = enum { min, max, mod, rem, div_trunc, div_floor, div_ceil, div_exact };

/// Value of a binary float builtin (`@mod`, `@min` etc.), computed at the precision of the type;
/// null when it cannot be computed (division by zero, inexact division, and so on)
pub fn floatBinary(ip: *InternPool, f: FloatBinFn, ty: Index, a: f128, b: f128) Allocator.Error!?Index {
    const r: f128 = switch (floatKind(ip, ty) orelse return null) {
        inline .f16, .f32, .f64, .f80, .f128, .comptime_float => |k| binary(FloatOf(k), f, @floatCast(a), @floatCast(b)) orelse return null,
        else => unreachable,
    };
    return floatValue(ip, ty, r);
}

fn binary(comptime T: type, f: FloatBinFn, a: T, b: T) ?T {
    switch (f) {
        .min => return @min(a, b),
        .max => return @max(a, b),
        else => {},
    }
    if (b == 0) return null;
    // At comptime the compiler calls its own builtin of the same name; a release build of the
    // compiler is compiled by LLVM, which expands it into the forms below. Computing with the same
    // expansion keeps the result independent of the backend zig-analyzer itself is compiled with.
    // `@mod` adjusts only by the sign of the dividend, so with a negative divisor it differs from
    // the mathematical definition (7 mod -3 in f64 gives 1 rather than -2).
    return switch (f) {
        .mod => if (a < 0) @rem(@rem(a, b) + b, b) else @rem(a, b),
        .rem => @rem(a, b),
        .div_trunc => @trunc(a / b),
        .div_floor => @floor(a / b),
        .div_ceil => @ceil(a / b),
        .div_exact => if (@rem(a, b) != 0) null else a / b,
        .min, .max => unreachable,
    };
}

/// `@mulAdd(T, a, b, c)`: `a * b + c` rounded only once
pub fn floatMulAdd(ip: *InternPool, ty: Index, a: f128, b: f128, c: f128) Allocator.Error!?Index {
    const r: f128 = switch (floatKind(ip, ty) orelse return null) {
        inline .f16, .f32, .f64, .f80, .f128, .comptime_float => |k| @mulAdd(FloatOf(k), @floatCast(a), @floatCast(b), @floatCast(c)),
        else => unreachable,
    };
    return floatValue(ip, ty, r);
}

pub fn intOf(ip: *InternPool, v: ?Index) ?i128 {
    return switch (ip.key(v orelse return null)) {
        .int_value => |i| i.value,
        else => null,
    };
}

/// The arbitrary-precision value of an interned integer value (of any integer type)
pub fn bigValueOf(ip: *InternPool, allocator: Allocator, v: ?Index) Allocator.Error!?bigint.Big {
    return switch (ip.key(v orelse return null)) {
        .big_int => |b| .{ .limbs = b.limbs, .positive = b.positive },
        .int_value => |i| try bigOfInt(ip, allocator, i.ty, i.value),
        else => null,
    };
}

/// The number stored as `v` in a value of the integer type `ty` (or comptime_int)
pub fn bigOfInt(ip: *InternPool, allocator: Allocator, ty: Index, v: i128) Allocator.Error!bigint.Big {
    if (v < 0 and isUnsigned128(ip, ty)) return bigint.fromUnsigned128(allocator, @bitCast(v));
    return bigint.fromInt(allocator, v);
}

/// Binary integer operation at arbitrary precision with result type `ty` (see `isBigIntType`;
/// for shifts, the type of the left side); null when it is not such a type or the result is not
/// defined
pub fn binaryBig(ip: *InternPool, allocator: Allocator, op: SyntaxKind, ty: Index, a: bigint.Big, b: bigint.Big) Allocator.Error!?bigint.Big {
    if (ty == .comptime_int_type) return bigint.binary(allocator, op, a, b);
    return bigint.binaryTyped(allocator, op, wideIntType(ip, ty) orelse return null, a, b);
}

/// `-x` / `-%x` / `~x` at arbitrary precision on a value of type `ty` (see `isBigIntType`); null
/// when it is not such a type or the result is not defined
pub fn unaryBig(ip: *InternPool, allocator: Allocator, op: SyntaxKind, ty: Index, a: bigint.Big) Allocator.Error!?bigint.Big {
    // Only `-` is folded for comptime_int (`~` is not defined for it)
    if (ty == .comptime_int_type) return if (op == .minus) bigint.negate(a) else null;
    const t = wideIntType(ip, ty) orelse return null;
    return switch (op) {
        .minus => bigint.negateTyped(allocator, t, a, false),
        .minus_percent => bigint.negateTyped(allocator, t, a, true),
        .tilde => bigint.bitNotTyped(allocator, t, a),
        else => null,
    };
}

/// Interns the value `b` of type `ty` (comptime_int, or a fixed-width integer type whose range
/// holds `b`): as `int_value` when it is in the range of i128 (for u128, the range of u128),
/// otherwise as `big_int`
pub fn internInt(ip: *InternPool, allocator: Allocator, ty: Index, b: bigint.Big) Allocator.Error!Index {
    if (bigint.toInt(b)) |x| return ip.get(.{ .int_value = .{ .ty = ty, .value = x } });
    if (isUnsigned128(ip, ty)) if (b.toInt(u128)) |x| return ip.get(.{ .int_value = .{ .ty = ty, .value = @bitCast(x) } }) else |_| {};
    return internBigWith(ip, ty, b, try bigint.decimalAlloc(allocator, b));
}

/// Interns `b`, which is outside i128's range, as a `big_int` of type `ty`; `decimal` holds the
/// digits of its magnitude
fn internBigWith(ip: *InternPool, ty: Index, b: bigint.Big, decimal: []const u8) Allocator.Error!Index {
    return ip.get(.{ .big_int = .{ .ty = ty, .positive = b.positive, .limbs = b.limbs, .decimal = decimal } });
}

// ── Size and alignment ───────────────────────────────────────────────

pub const Layout = struct {
    size: u64,
    alignment: u64,
    /// `@bitSizeOf`; null for types without a bit representation (slices, optionals of
    /// non-pointers, error unions, non-packed containers, etc.)
    bits: ?u64,
};

/// Error codes: the integer layout of their bit width (set by the error limit)
fn errorLayout(ip: *InternPool) ?Layout {
    return intLayout(ip, ip.errorBits() orelse return null);
}

/// Size, alignment and bit width of a type (`@sizeOf` / `@alignOf` / `@bitSizeOf`) by the rules
/// of the target (`InternPool.Target`). Handles only types that contain no containers (containers
/// are handled by `eval.typeLayout`); null for the rest.
pub fn typeLayout(ip: *InternPool, t: Index) ?Layout {
    const pointer_bits: u64 = ip.pointerBits() orelse 0;
    const ptr_bytes: u64 = pointer_bits / 8;
    return switch (ip.key(t)) {
        .int_type => |i| intLayout(ip, i.bits),
        .simple_type => |s| switch (s) {
            .bool => .{ .size = 1, .alignment = 1, .bits = 1 },
            .void => .{ .size = 0, .alignment = 1, .bits = 0 },
            .usize, .isize => if (pointer_bits == 0) null else intLayout(ip, @intCast(pointer_bits)),
            // Represented as u16
            .f16 => intLayout(ip, 16),
            .anyerror => errorLayout(ip),
            else => if (scalarAbiOf(ip, s)) |l| .{ .size = l.size, .alignment = l.alignment, .bits = l.bits } else null,
        },
        .error_set_type, .inferred_error_set => errorLayout(ip),
        .ptr_type => |p| if (pointer_bits == 0) null else blk: {
            // `Type.ptrAbiAlignment`: the byte size in Zig 0.17.0 (1 for a size that is not a power
            // of 2), and the alignment of the integer of the same width from 0.17.1 on
            const alignment = switch (ip.dialect()) {
                .zig_0_17_0 => if (std.math.isPowerOfTwo(ptr_bytes)) ptr_bytes else 1,
                .zig_0_17_1 => (intLayout(ip, @intCast(pointer_bits)) orelse return null).alignment,
            };
            break :blk if (p.size == .slice)
                .{ .size = 2 * ptr_bytes, .alignment = alignment, .bits = null }
            else
                .{ .size = ptr_bytes, .alignment = alignment, .bits = pointer_bits };
        },
        .optional_type => |c| if (c == .noreturn_type) optional_noreturn_layout else optionalLayout(ip, c, typeLayout(ip, c) orelse return null),
        .array_type => |a| arrayLayout(typeLayout(ip, a.child) orelse return null, a, hasBitRepr(ip, a.child)),
        .error_union_type => |eu| errorUnionLayout(ip, typeLayout(ip, eu.payload) orelse return null),
        .vector_type => |v| vectorLayout(ip, v.len, v.child),
        else => null,
    };
}

/// Layout of C types and f32, f64, f80, f128 (`InternPool.ScalarAbi`); null for other types and
/// when the target leaves it undefined
fn scalarAbiOf(ip: *InternPool, s: InternPool.Simple) ?InternPool.ScalarAbi.Scalar {
    const k: InternPool.ScalarAbi.Type = switch (s) {
        .c_char => .c_char,
        .c_short, .c_ushort => .c_short,
        .c_int, .c_uint => .c_int,
        .c_long, .c_ulong => .c_long,
        .c_longlong, .c_ulonglong => .c_longlong,
        .c_longdouble => .c_longdouble,
        .f32 => .f32,
        .f64 => .f64,
        .f80 => .f80,
        .f128 => .f128,
        else => return null,
    };
    return ip.scalarAbi().types.get(k);
}

/// `@Vector(len, T)` (the vector branch of `Type.abiAlignment` / `abiSize`): the rules depend on
/// the compiler backend and CPU features (`InternPool.VectorAbi`). Null for f80 and f128 elements,
/// since whether they use soft float depends on the target's long double.
fn vectorLayout(ip: *InternPool, len: u32, child: Index) ?Layout {
    const abi = ip.vectorAbi();
    if (abi == .unknown) return null;
    switch (ip.key(child)) {
        .simple_type => |s| switch (s) {
            .f80, .f128, .c_longdouble => return null,
            else => {},
        },
        else => {},
    }
    const elem = typeLayout(ip, child) orelse return null;
    const elem_bits = elem.bits orelse return null;
    const bits = std.math.mul(u64, elem_bits, len) catch return null;
    if (len == 0) return .{ .size = 0, .alignment = 1, .bits = 0 };
    const alignment: u64, const bytes: u64 = switch (abi) {
        .unknown => unreachable,
        .llvm, .llvm_stack_align_8, .llvm_stack_align_16 => blk: {
            if (elem_bits == 0) break :blk .{ 1, 0 };
            const bytes = (bits + 7) / 8;
            const rounded = std.math.ceilPowerOfTwo(u64, bytes) catch return null;
            // 32-bit ARM, aarch64 and s390x: the alignment is no larger than the stack alignment.
            // The size is the byte size rounded up to a power of 2 also where the alignment is
            // smaller; in Zig 0.17.0 it is only padded to the alignment.
            const size = switch (ip.dialect()) {
                .zig_0_17_0 => bytes,
                .zig_0_17_1 => rounded,
            };
            break :blk .{ if (abi.maxAlignment()) |max| @min(rounded, max) else rounded, size };
        },
        .x86_64, .x86_64_avx, .x86_64_avx512 => blk: {
            const avx = abi != .x86_64;
            const avx512 = abi == .x86_64_avx512;
            if (child == .bool_type) {
                const bytes = (@as(u64, len) + 7) / 8;
                const alignment: u64 = if (len > 256 and avx512) 64 else if (len > 128 and avx) 32 else if (len > 64) 16 else std.math.ceilPowerOfTwo(u64, bytes) catch return null;
                break :blk .{ alignment, bytes };
            }
            const bytes = std.math.mul(u64, elem.size, len) catch return null;
            if (elem.size == 0) break :blk .{ 1, bytes };
            break :blk .{ if (bytes > 32 and avx512) 64 else if (bytes > 16 and avx) 32 else 16, bytes };
        },
        .elem => .{ elem.alignment, std.math.mul(u64, elem.size, len) catch return null },
    };
    return .{ .size = alignForward(bytes, alignment) orelse return null, .alignment = alignment, .bits = if (hasBitRepr(ip, child)) bits else null };
}

/// Aligns up to `alignment` (a power of 2); null on overflow, since an oversized type in the
/// source must not crash the host
pub fn alignForward(x: u64, alignment: u64) ?u64 {
    const sum = std.math.add(u64, x, alignment - 1) catch return null;
    return sum & ~(alignment - 1);
}

/// Converts a byte offset to a bit offset; null on overflow
pub fn bitsOf(bytes: u64) ?u64 {
    return std.math.mul(u64, bytes, 8) catch null;
}

/// Layout (`std.zig.target.intAlignment` / `intByteSize`) of a fixed-width integer type,
/// including the backing integer of a packed container and the tag of an enum: the alignment is
/// the byte size rounded up to a power of 2, but no larger than the target's maximum integer
/// alignment; the same rule applies to every bit width. Null when the maximum alignment differs
/// between modules and affects the alignment of this bit width.
pub fn intLayout(ip: *InternPool, bits: u16) ?Layout {
    if (bits == 0) return .{ .size = 0, .alignment = 1, .bits = 0 };
    const bytes: u64 = (@as(u64, bits) + 7) / 8;
    const natural = std.math.ceilPowerOfTwoAssert(u64, bytes);
    const max_align = ip.scalarAbi().max_int_align;
    const alignment = @min(natural, max_align.min);
    if (@min(natural, max_align.max) != alignment) return null;
    return .{ .size = std.mem.alignForward(u64, bytes, alignment), .alignment = alignment, .bits = bits };
}

/// `?noreturn`: it can only hold `null`, so it stores nothing, although `noreturn` itself has no
/// layout; like other optionals of non-pointers it has no bit representation
pub const optional_noreturn_layout: Layout = .{ .size = 0, .alignment = 1, .bits = null };

/// `?T`: non-C pointers (including slices) and error sets represent null as zero and have the
/// size of the payload; the rest add a flag after the payload, padded to the payload's alignment.
/// Only optionals of single-item and many-item pointers have a bit representation.
pub fn optionalLayout(ip: *InternPool, child: Index, payload: Layout) ?Layout {
    switch (ip.key(child)) {
        .ptr_type => |p| if (p.size != .c) return .{ .size = payload.size, .alignment = payload.alignment, .bits = if (p.size == .slice) null else payload.bits },
        .error_set_type, .inferred_error_set => return .{ .size = payload.size, .alignment = payload.alignment, .bits = null },
        .simple_type => |s| if (s == .anyerror) return .{ .size = payload.size, .alignment = payload.alignment, .bits = null },
        else => {},
    }
    return .{ .size = std.math.add(u64, payload.size, payload.alignment) catch return null, .alignment = payload.alignment, .bits = null };
}

/// Arrays (the length includes the sentinel). `elem_bit_repr`: an array has a bit width only
/// when its elements have a bit representation (error sets and enums without an explicit tag type
/// have a `@bitSizeOf` but no bit representation).
pub fn arrayLayout(elem: Layout, a: @FieldType(InternPool.Key, "array_type"), elem_bit_repr: bool) ?Layout {
    const n = std.math.add(u64, a.len, @intFromBool(a.sentinel != null)) catch return null;
    const size = std.math.mul(u64, elem.size, n) catch return null;
    const bits: ?u64 = if (elem_bit_repr) (if (elem.bits) |b| std.math.mul(u64, b, n) catch null else null) else null;
    return .{ .size = size, .alignment = elem.alignment, .bits = bits };
}

/// `E!T`: the error code and the payload, padded to the larger of their alignments
pub fn errorUnionLayout(ip: *InternPool, payload: Layout) ?Layout {
    const err = errorLayout(ip) orelse return null;
    const alignment = @max(err.alignment, payload.alignment);
    const size = std.math.add(u64, err.size, payload.size) catch return null;
    return .{ .size = alignForward(size, alignment) orelse return null, .alignment = alignment, .bits = null };
}

/// Whether a type without containers has a bit representation (error sets do not)
fn hasBitRepr(ip: *InternPool, t: Index) bool {
    return switch (ip.key(t)) {
        .error_set_type, .inferred_error_set => false,
        .simple_type => |s| s != .anyerror,
        .array_type => |a| hasBitRepr(ip, a.child),
        else => true,
    };
}

// ── Type classification ──────────────────────────────────────────────

pub fn isTypeKey(k: InternPool.Key) bool {
    return switch (k) {
        .simple_type, .int_type, .ptr_type, .array_type, .optional_type, .error_union_type, .error_set_type, .fn_type, .container_type, .opaque_param => true,
        .tuple_type, .vector_type, .anon_struct_type, .reified_type, .union_tag_type, .inferred_error_set, .abstract_array_type => true,
        else => false,
    };
}

/// Enum types (enums in the source, constructed enums, the tag enum of a union(enum))
pub fn isEnumType(ip: *InternPool, t: Index) bool {
    return switch (ip.key(t)) {
        .container_type => |c| c.kind == .@"enum",
        .reified_type => |r| r.kind == .@"enum",
        .union_tag_type => true,
        else => false,
    };
}

/// `@hasField` on slices (`ptr` and `len`) and arrays (`len`); null for other types
pub fn sliceArrayHasField(ip: *InternPool, t: Index, name: []const u8) ?bool {
    return switch (ip.key(t)) {
        .ptr_type => |p| if (p.size == .slice) std.mem.eql(u8, name, "ptr") or std.mem.eql(u8, name, "len") else null,
        .array_type, .abstract_array_type => std.mem.eql(u8, name, "len"),
        else => null,
    };
}

/// Types that can exist only at comptime: a parameter of such a type is a comptime parameter even
/// without `comptime`
pub fn isComptimeOnly(ip: *InternPool, t: Index) bool {
    return switch (ip.key(t)) {
        .simple_type => |s| switch (s) {
            .type, .comptime_int, .comptime_float, .enum_literal, .null, .undefined => true,
            else => false,
        },
        .fn_type => true,
        // Function pointers are runtime values; only pointers to other comptime-only types are
        // comptime-only
        .ptr_type => |p| ip.key(p.child) != .fn_type and isComptimeOnly(ip, p.child),
        .array_type => |a| isComptimeOnly(ip, a.child),
        .abstract_array_type => |a| isComptimeOnly(ip, a.child),
        .optional_type => |c| isComptimeOnly(ip, c),
        .error_union_type => |e| isComptimeOnly(ip, e.payload),
        .tuple_type => |tt| anyRuntimeComptimeOnly(ip, tt.types, tt.values),
        .anon_struct_type => |a| anyRuntimeComptimeOnly(ip, a.types, a.values),
        .reified_type => |r| r.kind != .@"enum" and for (r.types, 0..) |field_ty, i| {
            const is_comptime = i < r.comptime_fields.len and r.comptime_fields[i];
            if (!is_comptime and isComptimeOnly(ip, field_ty)) break true;
        } else false,
        else => false,
    };
}

/// The value of a tuple or anonymous struct type whose fields are all comptime fields (the type
/// of `.{ 1, "a" }`): it is the only value of the type, so it is known at comptime even when it
/// is passed to a runtime parameter. Null for other types.
pub fn comptimeFieldsValue(ip: *InternPool, gpa: Allocator, t: Index) Allocator.Error!?Index {
    const types, const values = switch (ip.key(t)) {
        .tuple_type => |tt| .{ tt.types, tt.values },
        .anon_struct_type => |a| .{ a.types, a.values },
        else => return null,
    };
    for (0..types.len) |i| switch (InternPool.fieldValue(values, i)) {
        .runtime, .unknown => return null,
        else => {},
    };
    return try aggregate(ip, gpa, t, values);
}

fn anyRuntimeComptimeOnly(ip: *InternPool, types: []const Index, values: []const Index) bool {
    for (types, 0..) |t, i| {
        const v = InternPool.fieldValue(values, i);
        if ((v == .runtime or v == .unknown) and isComptimeOnly(ip, t)) return true;
    }
    return false;
}

// ── Equality ─────────────────────────────────────────────────────────

/// Contains no unknown parts: the same Index always denotes the same value. An abstract
/// parameter can be compared with itself (`T == T`), but an unknown comptime argument
/// (`List(_)`) cannot: `_` at different call sites may be different values.
pub fn isPrecise(ip: *InternPool, v: Index) bool {
    if (v == .unknown) return false;
    return switch (ip.key(v)) {
        .unknown, .abstract_array_type => false,
        .ptr_type => |p| p.attrs.isKnown() and isPrecise(ip, p.child) and (p.sentinel == null or isPrecise(ip, p.sentinel.?)),
        .array_type => |a| isPrecise(ip, a.child) and (a.sentinel == null or isPrecise(ip, a.sentinel.?)),
        .optional_type => |c| isPrecise(ip, c),
        .error_union_type => |e| isPrecise(ip, e.err) and isPrecise(ip, e.payload),
        // Generic parameter and return types are not part of the identity of a function type
        .fn_type => |f| blk: {
            if (!f.cc.isKnown()) break :blk false;
            for (f.params, 0..) |p, i| if (!InternPool.FnType.paramBit(f.generic_bits, i) and !isPrecise(ip, p)) break :blk false;
            if (f.generic_ret) break :blk if (f.genericRetErrorSet(ip)) |es| isPrecise(ip, es) else true;
            break :blk isPrecise(ip, f.ret);
        },
        .container_type => |c| c.inst == null or isPrecise(ip, c.inst.?),
        .tuple_type => |t| allPrecise(ip, t.types) and allPrecise(ip, t.values),
        .vector_type => |vec| isPrecise(ip, vec.child),
        .anon_struct_type => |a| allPrecise(ip, a.types) and allPrecise(ip, a.values),
        .reified_type => |r| allPrecise(ip, r.types) and (r.tag == null or isPrecise(ip, r.tag.?)) and (r.inst == null or isPrecise(ip, r.inst.?)),
        .union_tag_type => |u| isPrecise(ip, u),
        .aggregate => |agg| allPrecise(ip, agg.elems),
        .union_value => |u| isPrecise(ip, u.payload),
        .ptr_value => |p| isPrecise(ip, p.pointee),
        .ptr_int => |p| isPrecise(ip, p.ty),
        .opt_payload => |o| isPrecise(ip, o.payload),
        .fn_value => |f| f.inst == null or isPrecise(ip, f.inst.?),
        .enum_tag => |t| isPrecise(ip, t.ty),
        .enum_unnamed => |u| isPrecise(ip, u.ty),
        .instance => |i| blk: {
            for (i.args) |a| if (!isPrecise(ip, a)) break :blk false;
            if (!allPrecise(ip, i.arg_types)) break :blk false;
            for (i.captured) |c| if (!isPrecise(ip, c.ty) or !isPrecise(ip, c.val)) break :blk false;
            break :blk i.parent == null or isPrecise(ip, i.parent.?);
        },
        else => true,
    };
}

fn allPrecise(ip: *InternPool, items: []const Index) bool {
    for (items) |x| if (!isPrecise(ip, x)) return false;
    return true;
}

/// Whether `full` is `partial` with unknown parts filled in: every part that `partial` knows is
/// the same in `full`. The parts that can be filled in are `unknown` (as a type, a comptime field
/// value of a tuple or anonymous struct, or an argument of an instance), an array length that
/// cannot be evaluated (`InternPool.Key.abstract_array_type` without `len`), a pointer alignment,
/// an address space or a calling convention that cannot be evaluated, and an undetermined loop
/// iteration of an instance. A part that depends on an abstract parameter is known only as itself,
/// since no evaluation outside an instance determines it.
pub fn completes(ip: *InternPool, partial: Index, full: Index) bool {
    if (partial == full or partial == .unknown) return true;
    if (full == .unknown) return false;
    const kf = ip.key(full);
    return switch (ip.key(partial)) {
        .unknown => true,
        .abstract_array_type => |a| a.len == null and switch (kf) {
            .array_type => |b| completes(ip, a.child, b.child) and completesOptional(ip, a.sentinel, b.sentinel),
            .abstract_array_type => |b| b.len == null and completes(ip, a.child, b.child) and completesOptional(ip, a.sentinel, b.sentinel),
            else => false,
        },
        .array_type => |a| switch (kf) {
            .array_type => |b| a.len == b.len and completes(ip, a.child, b.child) and completesOptional(ip, a.sentinel, b.sentinel),
            else => false,
        },
        .ptr_type => |p| switch (kf) {
            .ptr_type => |q| p.size == q.size and p.is_const == q.is_const and completesPtrAttrs(p.attrs, q.attrs) and
                completes(ip, p.child, q.child) and completesOptional(ip, p.sentinel, q.sentinel),
            else => false,
        },
        .optional_type => |c| switch (kf) {
            .optional_type => |d| completes(ip, c, d),
            else => false,
        },
        .error_union_type => |e| switch (kf) {
            .error_union_type => |f| completes(ip, e.err, f.err) and completes(ip, e.payload, f.payload),
            else => false,
        },
        .fn_type => |f| switch (kf) {
            .fn_type => |g| completesFn(ip, f, g),
            else => false,
        },
        .container_type => |c| switch (kf) {
            .container_type => |d| c.file == d.file and c.ast_id == d.ast_id and c.kind == d.kind and completesOptional(ip, c.inst, d.inst),
            else => false,
        },
        .tuple_type => |t| switch (kf) {
            .tuple_type => |u| allComplete(ip, t.types, u.types) and completesFieldValues(ip, t.values, u.values, t.types.len),
            else => false,
        },
        .vector_type => |v| switch (kf) {
            .vector_type => |w| v.len == w.len and completes(ip, v.child, w.child),
            else => false,
        },
        .anon_struct_type => |t| switch (kf) {
            .anon_struct_type => |u| eqlNames(t.names, u.names) and eqlOrigins(t.origin, u.origin) and
                allComplete(ip, t.types, u.types) and completesFieldValues(ip, t.values, u.values, t.types.len),
            else => false,
        },
        .union_tag_type => |u| switch (kf) {
            .union_tag_type => |w| completes(ip, u, w),
            else => false,
        },
        .instance => |i| switch (kf) {
            .instance => |j| i.file == j.file and i.decl == j.decl and allComplete(ip, i.args, j.args) and
                allComplete(ip, i.arg_types, j.arg_types) and completesOptional(ip, i.parent, j.parent) and
                completesIteration(i.iteration, j.iteration) and completesCaptured(ip, i.captured, j.captured),
            else => false,
        },
        // Interning gives equal keys the same Index, so a known part that is not `full` differs
        // from it
        else => false,
    };
}

fn allComplete(ip: *InternPool, partial: []const Index, full: []const Index) bool {
    if (partial.len != full.len) return false;
    for (partial, full) |p, f| if (!completes(ip, p, f)) return false;
    return true;
}

/// Generic parameter and return types are not part of the identity of a function type (see
/// `InternPool.FnType.generic_bits`), so they need not complete each other; of a generic return
/// type only the inferred error set is
fn completesFn(ip: *InternPool, f: InternPool.FnType, g: InternPool.FnType) bool {
    if (f.params.len != g.params.len or f.varargs != g.varargs or f.is_noinline != g.is_noinline) return false;
    if (f.comptime_bits != g.comptime_bits or f.noalias_bits != g.noalias_bits or f.generic_bits != g.generic_bits or f.generic_ret != g.generic_ret) return false;
    if (f.cc.isKnown() and !std.meta.eql(f.cc, g.cc)) return false;
    for (f.params, g.params, 0..) |x, y, i| {
        if (!InternPool.FnType.paramBit(f.generic_bits, i) and !completes(ip, x, y)) return false;
    }
    if (!f.generic_ret) return completes(ip, f.ret, g.ret);
    const x = f.genericRetErrorSet(ip) orelse return g.genericRetErrorSet(ip) == null;
    return completes(ip, x, g.genericRetErrorSet(ip) orelse return false);
}

fn completesOptional(ip: *InternPool, partial: ?Index, full: ?Index) bool {
    if (partial == null or full == null) return partial == null and full == null;
    return completes(ip, partial.?, full.?);
}

/// A field whose comptime-ness cannot be determined (`unknown`) may become a runtime field or a
/// comptime field with any value
fn completesFieldValues(ip: *InternPool, partial: []const Index, full: []const Index, n: usize) bool {
    for (0..n) |i| if (!completes(ip, InternPool.fieldValue(partial, i), InternPool.fieldValue(full, i))) return false;
    return true;
}

fn completesPtrAttrs(partial: InternPool.PtrAttrs, full: InternPool.PtrAttrs) bool {
    if (partial.host_size != full.host_size or partial.bit_offset != full.bit_offset or partial.is_volatile != full.is_volatile or partial.is_allowzero != full.is_allowzero) return false;
    if (partial.alignment != .unknown and partial.alignment != full.alignment) return false;
    return partial.address_space == null or partial.address_space == full.address_space;
}

fn completesIteration(partial: ?InternPool.Instance.Iteration, full: ?InternPool.Instance.Iteration) bool {
    const p = partial orelse return full == null;
    const f = full orelse return false;
    if (p.binding != f.binding or p.abstract != f.abstract) return false;
    return p.index == InternPool.Instance.Iteration.unknown_index or p.index == f.index;
}

/// The values captured by the containers of an instance are part of its identity: `full`
/// captures the same locals, with types and values that complete those of `partial`. An empty
/// list states that nothing is captured, so a non-empty one does not complete it.
fn completesCaptured(ip: *InternPool, partial: []const InternPool.CapturedLocal, full: []const InternPool.CapturedLocal) bool {
    if (partial.len != full.len) return false;
    for (partial, full) |p, f| {
        if (p.binding != f.binding or !completes(ip, p.ty, f.ty) or !completes(ip, p.val, f.val)) return false;
    }
    return true;
}

/// A type without abstract parameters or unknown parts: it can be used outside the instance that
/// defines it (e.g. as the caller's expected type)
pub fn isConcrete(ip: *InternPool, t: Index) bool {
    return concrete(ip, t, false);
}

/// A type or instance without abstract parameters: inferring it under another instance gives the
/// same result. Unlike `isConcrete`, an array whose length cannot be evaluated but depends on no
/// abstract parameter (`InternPool.Key.abstract_array_type` without `len`) counts.
pub fn isSettled(ip: *InternPool, t: Index) bool {
    return concrete(ip, t, true);
}

fn concrete(ip: *InternPool, t: Index, unknown_len: bool) bool {
    if (t == .unknown) return false;
    return switch (ip.key(t)) {
        .unknown, .opaque_param => false,
        .abstract_array_type => |a| unknown_len and a.len == null and concrete(ip, a.child, true) and (a.sentinel == null or concrete(ip, a.sentinel.?, true)),
        .ptr_type => |p| p.attrs.isKnown() and concrete(ip, p.child, unknown_len),
        .array_type => |a| concrete(ip, a.child, unknown_len),
        .optional_type => |c| concrete(ip, c, unknown_len),
        .error_union_type => |e| concrete(ip, e.err, unknown_len) and concrete(ip, e.payload, unknown_len),
        .fn_type => |f| blk: {
            if (!f.cc.isKnown()) break :blk false;
            for (f.params, 0..) |p, i| if (!InternPool.FnType.paramBit(f.generic_bits, i) and !concrete(ip, p, unknown_len)) break :blk false;
            if (f.generic_ret) break :blk if (f.genericRetErrorSet(ip)) |es| concrete(ip, es, unknown_len) else true;
            break :blk concrete(ip, f.ret, unknown_len);
        },
        .container_type => |c| c.inst == null or concrete(ip, c.inst.?, unknown_len),
        .tuple_type => |tt| allConcrete(ip, tt.types, unknown_len) and allConcrete(ip, tt.values, unknown_len),
        .vector_type => |v| concrete(ip, v.child, unknown_len),
        .anon_struct_type => |a| allConcrete(ip, a.types, unknown_len) and allConcrete(ip, a.values, unknown_len),
        .reified_type => |r| allConcrete(ip, r.types, unknown_len) and (r.inst == null or concrete(ip, r.inst.?, unknown_len)),
        .union_tag_type => |u| concrete(ip, u, unknown_len),
        .instance => |i| blk: {
            if (i.iteration) |it| if (it.index == InternPool.Instance.Iteration.unknown_index) break :blk false;
            for (i.args) |a| if (a != .runtime and !concrete(ip, a, unknown_len)) break :blk false;
            if (!allConcrete(ip, i.arg_types, unknown_len)) break :blk false;
            for (i.captured) |c| if (!concrete(ip, c.ty, unknown_len) or !concrete(ip, c.val, unknown_len)) break :blk false;
            break :blk i.parent == null or concrete(ip, i.parent.?, unknown_len);
        },
        else => true,
    };
}

fn allConcrete(ip: *InternPool, items: []const Index, unknown_len: bool) bool {
    for (items) |x| if (!concrete(ip, x, unknown_len)) return false;
    return true;
}

/// Three-valued conjunction: false if any is false, otherwise null if any is unknown
fn all(results: []const ?bool) ?bool {
    var unknown = false;
    for (results) |r| {
        const v = r orelse {
            unknown = true;
            continue;
        };
        if (!v) return false;
    }
    return if (unknown) null else true;
}

/// Whether two types are the same
pub fn eqlTypes(ip: *InternPool, a: Index, b: Index) ?bool {
    if (a == b) return if (isPrecise(ip, a)) true else null;
    if (a == .unknown or b == .unknown) return null;
    const ka = ip.key(a);
    const kb = ip.key(b);
    // Whether an abstract type (a parameter, an array of unknown length) is the same as another
    // type depends on the instance
    if (ka == .opaque_param or kb == .opaque_param or ka == .unknown or kb == .unknown) return null;
    if (ka == .abstract_array_type or kb == .abstract_array_type) return null;
    if (std.meta.activeTag(ka) != std.meta.activeTag(kb)) return false;
    return switch (ka) {
        .ptr_type => |p| blk: {
            const q = kb.ptr_type;
            if (p.size != q.size or p.is_const != q.is_const) break :blk false;
            break :blk all(&.{ eqlTypes(ip, p.child, q.child), eqlSentinel(ip, p.sentinel, q.sentinel), eqlPtrAttrs(p.attrs, q.attrs) });
        },
        .array_type => |x| blk: {
            const y = kb.array_type;
            if (x.len != y.len) break :blk false;
            break :blk all(&.{ eqlTypes(ip, x.child, y.child), eqlSentinel(ip, x.sentinel, y.sentinel) });
        },
        .optional_type => |c| eqlTypes(ip, c, kb.optional_type),
        .error_union_type => |e| all(&.{ eqlTypes(ip, e.err, kb.error_union_type.err), eqlTypes(ip, e.payload, kb.error_union_type.payload) }),
        .fn_type => |f| blk: {
            const g = kb.fn_type;
            if (f.params.len != g.params.len or f.varargs != g.varargs or f.is_noinline != g.is_noinline) break :blk false;
            if (f.comptime_bits != g.comptime_bits or f.noalias_bits != g.noalias_bits or f.generic_bits != g.generic_bits or f.generic_ret != g.generic_ret) break :blk false;
            if (f.cc.isKnown() and g.cc.isKnown() and !std.meta.eql(f.cc, g.cc)) break :blk false;
            var unknown = !f.cc.isKnown() or !g.cc.isKnown();
            // Generic parameter and return types are `anytype` in both
            for (f.params, g.params, 0..) |x, y, i| {
                if (InternPool.FnType.paramBit(f.generic_bits, i)) continue;
                const r = eqlTypes(ip, x, y) orelse {
                    unknown = true;
                    continue;
                };
                if (!r) break :blk false;
            }
            const r = if (f.generic_ret) generic: {
                const x = f.genericRetErrorSet(ip) orelse break :generic g.genericRetErrorSet(ip) == null;
                break :generic eqlTypes(ip, x, g.genericRetErrorSet(ip) orelse break :blk false) orelse break :blk null;
            } else eqlTypes(ip, f.ret, g.ret) orelse break :blk null;
            break :blk if (!r) false else if (unknown) null else true;
        },
        // Containers defined at different locations always differ; whether containers defined at
        // the same location in different instances are the same depends on the values they capture
        .container_type => |c| if (c.file != kb.container_type.file or c.ast_id != kb.container_type.ast_id) false else null,
        .tuple_type => |x| all(&.{ eqlTypeLists(ip, x.types, kb.tuple_type.types), eqlFieldValues(ip, x.values, kb.tuple_type.values, x.types.len) }),
        .vector_type => |v| if (v.len != kb.vector_type.len) false else eqlTypes(ip, v.child, kb.vector_type.child),
        .anon_struct_type => |x| blk: {
            const y = kb.anon_struct_type;
            if (!eqlNames(x.names, y.names) or !eqlOrigins(x.origin, y.origin)) break :blk false;
            break :blk all(&.{ eqlTypeLists(ip, x.types, y.types), eqlFieldValues(ip, x.values, y.values, x.types.len) });
        },
        // Types constructed at the same location with the same contents are the same (the instance
        // at construction only affects display)
        .reified_type => |x| blk: {
            const y = kb.reified_type;
            if (x.file != y.file or x.owner != y.owner or x.expr != y.expr or x.kind != y.kind or x.layout != y.layout) break :blk false;
            if (x.nonexhaustive != y.nonexhaustive or !eqlNames(x.names, y.names) or !std.mem.eql(i128, x.values, y.values)) break :blk false;
            if (x.attrs_unknown != y.attrs_unknown or !std.mem.eql(u64, x.field_aligns, y.field_aligns) or !std.mem.eql(bool, x.comptime_fields, y.comptime_fields) or x.field_defaults.len != y.field_defaults.len) break :blk false;
            const tag: ?bool = if (x.tag == null or y.tag == null) x.tag == null and y.tag == null else eqlTypes(ip, x.tag.?, y.tag.?);
            break :blk all(&.{ tag, eqlTypeLists(ip, x.types, y.types), eqlDefaults(ip, x.field_defaults, y.field_defaults) });
        },
        .union_tag_type => |u| eqlTypes(ip, u, kb.union_tag_type),
        // Error sets inferred for different functions may happen to be the same
        .inferred_error_set => null,
        // Interning guarantees that equal simple types, integer types and error sets are the same
        // Index
        else => false,
    };
}

/// Whether two pointers have the same attributes; null when that depends on a part that cannot be
/// evaluated
fn eqlPtrAttrs(a: InternPool.PtrAttrs, b: InternPool.PtrAttrs) ?bool {
    if (a.host_size != b.host_size or a.bit_offset != b.bit_offset or a.is_volatile != b.is_volatile or a.is_allowzero != b.is_allowzero) return false;
    if (a.alignment != .unknown and b.alignment != .unknown and a.alignment != b.alignment) return false;
    if (a.address_space != null and b.address_space != null and a.address_space != b.address_space) return false;
    return if (a.isKnown() and b.isKnown()) true else null;
}

fn eqlTypeLists(ip: *InternPool, a: []const Index, b: []const Index) ?bool {
    if (a.len != b.len) return false;
    var unknown = false;
    for (a, b) |x, y| {
        const r = eqlTypes(ip, x, y) orelse {
            unknown = true;
            continue;
        };
        if (!r) return false;
    }
    return if (unknown) null else true;
}

/// Comptime values of the fields of tuples and anonymous structs: a runtime field differs from a
/// comptime field, and comptime fields are compared by value
fn eqlFieldValues(ip: *InternPool, a: []const Index, b: []const Index, n: usize) ?bool {
    var unknown = false;
    for (0..n) |i| {
        const x = InternPool.fieldValue(a, i);
        const y = InternPool.fieldValue(b, i);
        if (x == .unknown or y == .unknown) {
            unknown = true;
            continue;
        }
        if ((x == .runtime) != (y == .runtime)) return false;
        if (x == .runtime) continue;
        const eq = eqlValues(ip, x, y) orelse {
            unknown = true;
            continue;
        };
        if (!eq) return false;
    }
    return if (unknown) null else true;
}

/// Default values of the fields of two types constructed the same way: a type value is compared
/// as a type, so the same type reached through different instances stays equal
fn eqlDefaults(ip: *InternPool, a: []const Index, b: []const Index) ?bool {
    var unknown = false;
    for (a, b) |x, y| {
        if (x == y) continue;
        const r = eqlTypes(ip, x, y) orelse {
            unknown = true;
            continue;
        };
        if (!r) return false;
    }
    return if (unknown) null else true;
}

fn eqlNames(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn eqlOrigins(a: InternPool.LiteralOrigin, b: InternPool.LiteralOrigin) bool {
    return switch (a) {
        .zon => |x| switch (b) {
            .zon => |y| x.file == y.file and std.mem.eql(u32, x.path, y.path),
            .zig => false,
        },
        .zig => |x| switch (b) {
            .zig => |y| x.file == y.file and x.owner == y.owner and x.expr == y.expr,
            .zon => false,
        },
    };
}

fn eqlSentinel(ip: *InternPool, a: ?Index, b: ?Index) ?bool {
    if (a == null or b == null) return a == null and b == null;
    return eqlValues(ip, a.?, b.?);
}

/// Whether two comptime values are equal (the semantics of `==`; types are compared by
/// `eqlTypes`, pointers by `eqlPointers`)
pub fn eqlValues(ip: *InternPool, a: Index, b: Index) ?bool {
    if (a == .unknown or b == .unknown) return null;
    const ka = ip.key(a);
    const kb = ip.key(b);
    if (isTypeKey(ka) or isTypeKey(kb)) {
        if (!isTypeKey(ka) or !isTypeKey(kb)) return null;
        return eqlTypes(ip, a, b);
    }
    // A non-null optional value is its payload (see `InternPool.Key.opt_payload`): compared with
    // null, it is unequal as soon as the other side is a known non-null value. Both sides are
    // values of the same type: a null of `?u8` and a `??u8` holding it are compared after
    // coercing to `??u8` (see `optionalCoercion`).
    if (a == .null_value or b == .null_value) {
        if (a == b) return true;
        const other = if (a == .null_value) kb else ka;
        return switch (other) {
            .simple_value => |s| if (s == .undefined) null else false,
            .unknown, .runtime => null,
            else => false,
        };
    }
    // A non-null optional with a null payload equals only another one with an equal payload
    if (ka == .opt_payload or kb == .opt_payload) {
        if (ka == .opt_payload and kb == .opt_payload) return eqlValues(ip, ka.opt_payload.payload, kb.opt_payload.payload);
        return switch (if (ka == .opt_payload) kb else ka) {
            .simple_value => |s| if (s == .undefined) null else false,
            .unknown, .runtime => null,
            else => false,
        };
    }
    if (isPointerValue(ip, ka) or isPointerValue(ip, kb)) return eqlPointers(ip, a, b);
    return switch (ka) {
        .int_value => |x| switch (kb) {
            .int_value => |y| x.value == y.value,
            // An integer that does not fit i128 is outside the range of every stored int_value
            // other than the bit patterns of u128
            .big_int => |y| eqlUnsigned128(ip, x, y),
            .float_value => |y| @as(f128, @floatFromInt(x.value)) == @as(f128, @bitCast(y.bits)),
            else => null,
        },
        .big_int => |x| switch (kb) {
            .big_int => |y| x.positive == y.positive and std.mem.eql(std.math.big.Limb, x.limbs, y.limbs),
            .int_value => |y| eqlUnsigned128(ip, y, x),
            .float_value => |y| bigint.toFloat(.{ .limbs = x.limbs, .positive = x.positive }) == @as(f128, @bitCast(y.bits)),
            else => null,
        },
        .float_value => |x| switch (kb) {
            .float_value, .int_value, .big_int => @as(f128, @bitCast(x.bits)) == floatOf(ip, b).?,
            else => null,
        },
        .simple_value => |x| switch (kb) {
            .simple_value => |y| if (x == .undefined or y == .undefined) null else x == y,
            else => null,
        },
        .enum_literal => |n| switch (kb) {
            .enum_literal => |m| std.mem.eql(u8, n, m),
            .enum_tag => |t| std.mem.eql(u8, n, t.name),
            // A literal names a member, which never has an unnamed value
            .enum_unnamed => false,
            // A tagged union compared with a tag
            .union_value => |u| std.mem.eql(u8, n, u.tag),
            else => null,
        },
        .enum_tag => |t| switch (kb) {
            .enum_literal => |m| std.mem.eql(u8, t.name, m),
            .enum_tag => |u| if (eqlTypes(ip, t.ty, u.ty) == true) std.mem.eql(u8, t.name, u.name) else null,
            .enum_unnamed => |u| if (eqlTypes(ip, t.ty, u.ty) == true) false else null,
            .union_value => |u| std.mem.eql(u8, t.name, u.tag),
            else => null,
        },
        .enum_unnamed => |x| switch (kb) {
            .enum_literal => false,
            .enum_tag => |t| if (eqlTypes(ip, x.ty, t.ty) == true) false else null,
            .enum_unnamed => |y| if (eqlTypes(ip, x.ty, y.ty) == true) eqlValues(ip, x.int, y.int) else null,
            else => null,
        },
        .union_value => |u| switch (kb) {
            .enum_literal => |m| std.mem.eql(u8, u.tag, m),
            .enum_tag => |t| std.mem.eql(u8, u.tag, t.name),
            .union_value => |w| if (!std.mem.eql(u8, u.tag, w.tag)) false else eqlValues(ip, u.payload, w.payload),
            else => null,
        },
        .aggregate, .bytes => eqlAggregates(ip, a, b),
        .error_value => |n| switch (kb) {
            .error_value => |m| std.mem.eql(u8, n, m),
            else => null,
        },
        .fn_value => |f| switch (kb) {
            .fn_value => |g| if (f.file != g.file or f.decl != g.decl) false else if (a == b and isPrecise(ip, a)) true else null,
            else => null,
        },
        else => null,
    };
}

/// Whether the stored u128 value `x` above i128's range equals `y`
fn eqlUnsigned128(ip: *InternPool, x: @FieldType(InternPool.Key, "int_value"), y: @FieldType(InternPool.Key, "big_int")) bool {
    if (x.value >= 0 or !y.positive or !isUnsigned128(ip, x.ty)) return false;
    const b: bigint.Big = .{ .limbs = y.limbs, .positive = y.positive };
    return (b.toInt(u128) catch return false) == @as(u128, @bitCast(x.value));
}

/// Whether an interned value is a pointer: a single-item pointer (`ptr_value`), or a slice or
/// pointer to several elements, represented by the elements it points to
fn isPointerValue(ip: *InternPool, k: InternPool.Key) bool {
    return switch (k) {
        .ptr_value, .ptr_int => true,
        .aggregate => |x| ip.key(x.ty) == .ptr_type,
        .bytes => |x| ip.key(x.ty) == .ptr_type,
        else => false,
    };
}

/// Whether two comptime pointers are equal, from their interned values alone. As in the
/// compiler, pointers are equal when they point to the same location, not when they point to
/// equal data, which may be stored in different places. The same interned value is the same
/// location when it records one (`base`, or the function a function pointer points to); without
/// it, it may stand for pointers to two declarations with equal values. Pointers through which
/// different data is visible point to different locations. Otherwise the result is unknown.
/// A pointer to an integer address (`InternPool.Key.ptr_int`) equals another one to the same
/// address, and no pointer into comptime memory.
fn eqlPointers(ip: *InternPool, a: Index, b: Index) ?bool {
    const ka = ip.key(a);
    const kb = ip.key(b);
    if (ka == .ptr_int or kb == .ptr_int) {
        if (ka == .ptr_int and kb == .ptr_int) return ka.ptr_int.addr == kb.ptr_int.addr;
        return if (isPointerValue(ip, if (ka == .ptr_int) kb else ka)) false else null;
    }
    if (a == b) return if (recordsPlace(ip, ka)) true else null;
    return if (pointeesDiffer(ip, ka, kb)) false else null;
}

/// Whether pointer value `k` records the location it points to. A function is the identity of
/// pointers to it once its instance is fully known.
fn recordsPlace(ip: *InternPool, k: InternPool.Key) bool {
    return switch (k) {
        .ptr_value => |p| p.base != null or (ip.key(p.pointee) == .fn_value and isPrecise(ip, p.pointee)),
        .aggregate => |x| x.base != null,
        .bytes => |x| x.base != null,
        else => false,
    };
}

/// The place pointer value `x` records (`InternPool.Key.ptr_base`); null when it records none
pub fn ptrBaseOf(ip: *InternPool, x: Index) ?InternPool.PtrBase {
    const base = switch (ip.key(x)) {
        .ptr_value => |p| p.base,
        .aggregate => |a| a.base,
        .bytes => |b| b.base,
        else => null,
    } orelse return null;
    return ip.key(base).ptr_base;
}

/// Pointer value `x` without the anonymous constant it records it points into
/// (`InternPool.PtrBase.Root.constant`); other values unchanged. Pointers to anonymous constants
/// made outside the interpreter (string literals) record no place, so this is the form that does
/// not depend on where the pointer was made.
pub fn withoutConstantBase(ip: *InternPool, x: Index) Allocator.Error!Index {
    const b = ptrBaseOf(ip, x) orelse return x;
    if (b.root != .constant) return x;
    return switch (ip.key(x)) {
        .ptr_value => |p| ip.get(.{ .ptr_value = .{ .ty = p.ty, .pointee = p.pointee } }),
        .aggregate => |a| ip.get(.{ .aggregate = .{ .ty = a.ty, .elems = a.elems } }),
        .bytes => |s| ip.get(.{ .bytes = .{ .ty = s.ty, .bytes = s.bytes } }),
        else => unreachable,
    };
}

/// Whether pointers `a` and `b` show different data at a position both of them reach
fn pointeesDiffer(ip: *InternPool, a: InternPool.Key, b: InternPool.Key) bool {
    switch (a) {
        .ptr_value => |x| switch (b) {
            .ptr_value => |y| return eqlValues(ip, x.pointee, y.pointee) == false,
            else => return false,
        },
        .bytes => |x| switch (b) {
            .bytes => |y| {
                if (ip.key(x.ty) != .ptr_type or ip.key(y.ty) != .ptr_type) return false;
                const n = @min(x.bytes.len, y.bytes.len);
                return !std.mem.eql(u8, x.bytes[0..n], y.bytes[0..n]);
            },
            else => return false,
        },
        .aggregate => |x| switch (b) {
            .aggregate => |y| {
                if (ip.key(x.ty) != .ptr_type or ip.key(y.ty) != .ptr_type) return false;
                const n = @min(x.elems.len, y.elems.len);
                for (x.elems[0..n], y.elems[0..n]) |p, q| if (eqlValues(ip, p, q) == false) return true;
                return false;
            },
            else => return false,
        },
        else => return false,
    }
}

/// Interns an aggregate value: when all elements are u8 integers it is represented as a string
/// (`bytes`), so each value has only one representation
pub fn aggregate(ip: *InternPool, gpa: Allocator, ty: Index, elems: []const Index) Allocator.Error!Index {
    if (elems.len > 0) bytes: {
        const out = try gpa.alloc(u8, elems.len);
        defer gpa.free(out);
        for (elems, out) |e, *o| switch (ip.key(e)) {
            .int_value => |i| {
                if (i.ty != .u8_type) break :bytes;
                o.* = @intCast(i.value);
            },
            else => break :bytes,
        };
        return ip.get(.{ .bytes = .{ .ty = ty, .bytes = out } });
    }
    return ip.get(.{ .aggregate = .{ .ty = ty, .elems = elems } });
}

fn eqlAggregates(ip: *InternPool, a: Index, b: Index) ?bool {
    const ka = ip.key(a);
    const kb = ip.key(b);
    if (ka == .bytes and kb == .bytes) return std.mem.eql(u8, ka.bytes.bytes, kb.bytes.bytes);
    const xs = switch (ka) {
        .aggregate => |x| x.elems,
        else => return null,
    };
    const ys = switch (kb) {
        .aggregate => |y| y.elems,
        else => return null,
    };
    if (xs.len != ys.len) return false;
    var unknown = false;
    for (xs, ys) |x, y| {
        const r = eqlValues(ip, x, y) orelse {
            unknown = true;
            continue;
        };
        if (!r) return false;
    }
    return if (unknown) null else true;
}

// ── Conversion ───────────────────────────────────────────────────────

/// Coerces a comptime value to a value of type `to` (result type semantics): an integer literal
/// takes the target integer type (null when out of range), an enum literal becomes the member of
/// the target enum, and an optional target first coerces to the payload type (a non-null optional
/// value is the payload value). Returns the value unchanged when no coercion is needed or
/// possible.
pub fn coerceValue(ip: *InternPool, v: Index, to: Index) Allocator.Error!?Index {
    if (to == .unknown or v == .unknown or v == .undefined_value) return v;
    switch (ip.key(to)) {
        .optional_type => |child| {
            if (v == .null_value) return v;
            // A non-null optional with a null payload carries its type
            if (ip.key(v) == .opt_payload) return coerceValueFrom(ip, v, ip.key(v).opt_payload.ty, to);
            return coerceValue(ip, v, child);
        },
        else => if (isEnumType(ip, to)) switch (ip.key(v)) {
            .enum_literal => |name| return try ip.get(.{ .enum_tag = .{ .ty = to, .name = name } }),
            else => {},
        },
    }
    if (ip.isFloat(to)) {
        // Where long double is 64 bits, zig 0.17 folds the coercion of a c_longdouble value to
        // f64 to 0, so the result is left unknown rather than disagree with the compiler
        if (isSimple(ip, to, .f64)) switch (ip.key(v)) {
            .float_value => |f| if (isSimple(ip, f.ty, .c_longdouble) and floatBits(ip, f.ty) == 64) return null,
            else => {},
        };
        const x = floatOf(ip, v) orelse return null;
        const r = try floatValue(ip, to, x) orelse return null;
        // An integer coerces only to a float that represents it exactly (the compiler reports
        // "type 'f32' cannot represent integer value")
        switch (ip.key(v)) {
            .int_value, .big_int => if (!try representsInt(ip, v, r)) return null,
            else => {},
        }
        return r;
    }
    // Floats with integer values (an integer-valued comptime_float can coerce to an integer
    // type)
    if (ip.isInt(to)) switch (ip.key(v)) {
        .float_value => |f| {
            const x: f128 = @bitCast(f.bits);
            if (@trunc(x) != x) return null;
            if (@abs(x) > 1e38) {
                if (!isBigIntType(ip, to)) return null;
                var arena: std.heap.ArenaAllocator = .init(ip.gpa);
                defer arena.deinit();
                const b = try bigint.fromFloat(arena.allocator(), x) orelse return null;
                if (wideIntType(ip, to)) |t| if (!bigint.fits(b, t)) return null;
                return try internInt(ip, arena.allocator(), to, b);
            }
            const i: i128 = @intFromFloat(x);
            if (!intFits(ip, to, i)) return null;
            return try ip.get(.{ .int_value = .{ .ty = to, .value = i } });
        },
        else => {},
    };
    if (ip.isInt(to)) switch (ip.key(v)) {
        .big_int => |b| {
            if (b.ty == to) return v;
            const big: bigint.Big = .{ .limbs = b.limbs, .positive = b.positive };
            if (to == .comptime_int_type) return try internBigWith(ip, to, big, b.decimal);
            const info = intInfo(ip, to) orelse return null;
            if (!bigint.fits(big, info)) return null;
            if (info.bits > 128) return try internBigWith(ip, to, big, b.decimal);
            const x: i128 = if (info.signed) big.toInt(i128) catch return null else @bitCast(big.toInt(u128) catch return null);
            return try ip.get(.{ .int_value = .{ .ty = to, .value = x } });
        },
        .int_value => |i| {
            if (i.ty == to) return v;
            return convertInt(ip, i.ty, to, i.value);
        },
        else => {},
    };
    return v;
}

/// Whether the float value `f` equals the integer value `v` exactly
fn representsInt(ip: *InternPool, v: Index, f: Index) Allocator.Error!bool {
    const x: f128 = @bitCast(ip.key(f).float_value.bits);
    if (@trunc(x) != x) return false;
    var arena: std.heap.ArenaAllocator = .init(ip.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fx = try bigint.fromFloat(a, x) orelse return false;
    const iv: bigint.Big = switch (ip.key(v)) {
        .int_value => |i| if (isUnsigned128(ip, i.ty)) try bigint.fromUnsigned128(a, @bitCast(i.value)) else try bigint.fromInt(a, i.value),
        .big_int => |b| .{ .limbs = b.limbs, .positive = b.positive },
        else => unreachable,
    };
    return bigint.eql(fx, iv);
}

/// `coerceValue` for a value of type `from` (unknown when it is not known): an optional payload
/// is told apart from the optional itself (see `optionalCoercion`), so a null of `?u8` coerced to
/// `??u8` is a non-null optional, while `null` itself is the null of every optional type. Null
/// when the coercion is not possible or cannot be decided.
pub fn coerceValueFrom(ip: *InternPool, v: Index, from: Index, to: Index) Allocator.Error!?Index {
    if (from == to or to == .unknown or v == .unknown or v == .undefined_value) return v;
    switch (ip.key(to)) {
        .optional_type => |child| {
            const route = optionalCoercion(ip, from, to) orelse {
                if (isNullRepr(ip, v)) return null;
                return coerceValue(ip, v, to);
            };
            switch (route) {
                .keep => {
                    const payload = optionalPayload(ip, v) orelse return .null_value;
                    const payload_ty = switch (ip.key(from)) {
                        .optional_type => |c| c,
                        else => from,
                    };
                    return try wrapOptional(ip, to, try coerceValueFrom(ip, payload, payload_ty, child) orelse return null);
                },
                .wrap => return try wrapOptional(ip, to, try coerceValueFrom(ip, v, from, child) orelse return null),
            }
        },
        .error_union_type => |eu| {
            if (ip.key(v) == .error_value) return v;
            const payload_ty = switch (ip.key(from)) {
                .error_union_type => |e| e.payload,
                else => from,
            };
            return coerceValueFrom(ip, v, payload_ty, eu.payload);
        },
        else => return coerceValue(ip, v, to),
    }
}

// ── Optionals ────────────────────────────────────────────────────────

/// Whether `v` is represented as null: `null_value`, or a non-null optional whose payload is
/// (`InternPool.Key.opt_payload`). Only such a payload makes a non-null optional an
/// `opt_payload`.
pub fn isNullRepr(ip: *InternPool, v: Index) bool {
    return v == .null_value or ip.key(v) == .opt_payload;
}

/// The value of a non-null optional of type `ty` with payload `payload`: the payload itself,
/// unless the payload is represented as null
pub fn wrapOptional(ip: *InternPool, ty: Index, payload: Index) Allocator.Error!Index {
    if (!isNullRepr(ip, payload)) return payload;
    return ip.get(.{ .opt_payload = .{ .ty = ty, .payload = payload } });
}

/// The payload of optional value `v`; null when `v` is null
pub fn optionalPayload(ip: *InternPool, v: Index) ?Index {
    if (v == .null_value) return null;
    return switch (ip.key(v)) {
        .opt_payload => |o| o.payload,
        else => v,
    };
}

/// Which operand of a comparison has the deeper optional type when both are optionals of
/// different depths (`??u8` and `?u8`): the other operand is compared after coercing to it, as
/// the compiler does with their peer type. A non-optional operand is never represented as null,
/// so it needs no coercion.
pub fn deeperOptional(ip: *InternPool, lhs: Index, rhs: Index) enum { lhs, rhs, neither } {
    const a = optionalDepth(ip, lhs);
    const b = optionalDepth(ip, rhs);
    if (a == 0 or b == 0 or a == b) return .neither;
    return if (a > b) .lhs else .rhs;
}

/// Number of optional types nested in `t` (`??u8` has 2)
fn optionalDepth(ip: *InternPool, t: Index) u32 {
    var n: u32 = 0;
    var x = t;
    while (true) switch (ip.key(x)) {
        .optional_type => |c| {
            n += 1;
            x = c;
        },
        else => return n,
    };
}

/// How a value of type `from` coerces to a different optional type `to`, matching the compiler's
/// `coerceExtra`. `keep`: `from` is `@TypeOf(null)` or an optional that coerces in memory (`?*T`
/// to `?*const T`), so null stays null. `wrap`: the whole value coerces to the payload type of
/// `to` (`?u8` to `??u8`, `E!?u8` to `?(E!?u8)`), so a null becomes a non-null optional with a
/// null payload. A null C pointer is also wrapped: the compiler represents it as a pointer to
/// address 0, which `InternPool.getCoerced` wraps as the payload of a non-null `?[*]T`. Null when
/// the types do not tell (unknown parts).
pub const OptionalCoercion = enum { keep, wrap };

pub fn optionalCoercion(ip: *InternPool, from: Index, to: Index) ?OptionalCoercion {
    const b = switch (ip.key(to)) {
        .optional_type => |c| c,
        else => return null,
    };
    if (from == .null_type) return .keep;
    const a = switch (ip.key(from)) {
        .optional_type => |c| c,
        .unknown => return null,
        else => return .wrap,
    };
    if (a == b) return .keep;
    return switch (ip.key(b)) {
        // `??u8` to `???u8`: wrapped as soon as the payload types wrap
        .optional_type => switch (ip.key(a)) {
            .optional_type => optionalCoercion(ip, a, b),
            .unknown => null,
            else => .wrap,
        },
        .error_union_type => switch (ip.key(a)) {
            .error_union_type => .keep,
            .unknown => null,
            else => .wrap,
        },
        .unknown => null,
        // Only payloads of the same optional representation coerce in memory: `?*T` stores null
        // as address 0, while `?[*c]T` and `?*allowzero T` need a separate flag, so `?*T` to
        // `?[*c]T` wraps (a non-null optional holding a null C pointer)
        else => if (a == .unknown) null else if (isPtrLikePayload(ip, a) != isPtrLikePayload(ip, b)) .wrap else .keep,
    };
}

/// Whether `t` can be the element type of a vector (`Sema.checkVectorElemType`): a runtime
/// integer, float or bool, a pointer other than a slice, or a pointer-like optional
pub fn isVectorElemType(ip: *InternPool, t: Index) bool {
    if (t == .comptime_int_type or t == .comptime_float_type) return false;
    if (t == .bool_type or ip.isInt(t) or ip.isFloat(t)) return true;
    return switch (ip.key(t)) {
        .ptr_type => |p| p.size != .slice,
        .optional_type => |child| isPtrLikePayload(ip, child) and ip.key(child).ptr_type.size != .slice,
        else => false,
    };
}

/// Whether an optional of payload type `t` stores null as address 0 (the compiler's pointer-like
/// optional): a pointer that is neither a C pointer nor `allowzero`
fn isPtrLikePayload(ip: *InternPool, t: Index) bool {
    return switch (ip.key(t)) {
        .ptr_type => |p| p.size != .c and !p.attrs.is_allowzero,
        else => false,
    };
}

/// The value of pointer-to-array `tv` coerced to slice type `to` (`*const [2]u16` to
/// `[]const u16`): both are represented by the elements, so only the type changes, and the slice
/// points to the same place. Null when it is not such a coercion (different element types, a
/// sentinel the array lacks, dropping `const`).
pub fn arrayPtrAsSlice(ip: *InternPool, tv: InternPool.TypedValue, to: Index) Allocator.Error!?Index {
    const v = tv.val orelse return null;
    const from = switch (ip.key(tv.ty)) {
        .ptr_type => |p| if (p.size == .one) p else return null,
        else => return null,
    };
    const slice = switch (ip.key(to)) {
        .ptr_type => |p| if (p.size == .slice) p else return null,
        else => return null,
    };
    const array = switch (ip.key(from.child)) {
        .array_type => |a| a,
        else => return null,
    };
    if (array.child != slice.child or (from.is_const and !slice.is_const)) return null;
    if (slice.sentinel) |s| if (array.sentinel != s) return null;
    return switch (ip.key(v)) {
        .aggregate => |agg| try ip.get(.{ .aggregate = .{ .ty = to, .elems = agg.elems, .base = agg.base } }),
        .bytes => |b| try ip.get(.{ .bytes = .{ .ty = to, .bytes = b.bytes, .base = b.base } }),
        else => null,
    };
}

const testing = std.testing;

test "integer folding follows the type's width" {
    var ip: InternPool = try .init(testing.allocator, testing.io);
    defer ip.deinit();
    const u8_t: Index = .u8_type;
    const i8_t = try ip.intType(.signed, 8);
    try testing.expectEqual(@as(?i128, 0), binaryInt(&ip, .plus_percent, u8_t, 255, 1));
    try testing.expectEqual(@as(?i128, 255), binaryInt(&ip, .minus_percent, u8_t, 0, 1));
    try testing.expectEqual(@as(?i128, 255), binaryInt(&ip, .plus_pipe, u8_t, 250, 10));
    try testing.expectEqual(@as(?i128, null), binaryInt(&ip, .plus, u8_t, 200, 100));
    try testing.expectEqual(@as(?i128, 0), binaryInt(&ip, .asterisk_percent, i8_t, -128, 2));
    try testing.expectEqual(@as(?i128, 2), binaryInt(&ip, .angle_bracket_angle_bracket_left, u8_t, 0x81, 1));
    try testing.expectEqual(@as(?i128, null), binaryInt(&ip, .angle_bracket_angle_bracket_left, u8_t, 1, 8));
    try testing.expectEqual(@as(?i128, 1 << 100), binaryInt(&ip, .angle_bracket_angle_bracket_left, .comptime_int_type, 1, 100));
    // Types wider than 128 bits are left to `binaryBig` (a shift amount above 255 does not fit
    // the u8 shift of the machine integer)
    const u1000_t = try ip.intType(.unsigned, 1000);
    try testing.expectEqual(@as(?i128, null), binaryInt(&ip, .angle_bracket_angle_bracket_right, u1000_t, 5, 300));
    try testing.expectEqual(@as(?i128, -2), binaryInt(&ip, .slash, i8_t, -4, 2));
    try testing.expectEqual(@as(?i128, null), binaryInt(&ip, .slash, i8_t, -128, -1));
    try testing.expectEqual(@as(?i128, 0), binaryInt(&ip, .percent, i8_t, -4, 2));
    try testing.expectEqual(@as(?i128, null), binaryInt(&ip, .percent, i8_t, -5, 2));
    try testing.expectEqual(@as(?i128, null), negate(&ip, i8_t, -128, false));
    try testing.expectEqual(@as(?i128, -128), negate(&ip, i8_t, -128, true));
    try testing.expectEqual(@as(?i128, 0xfe), bitNot(&ip, u8_t, 1));
    try testing.expectEqual(@as(?i128, null), bitNot(&ip, .comptime_int_type, 1));
    // u128 keeps its bit pattern above i128's range
    const u128_t = try ip.intType(.unsigned, 128);
    const high: i128 = @bitCast(@as(u128, 1) << 127);
    try testing.expectEqual(@as(?i128, high), binaryInt(&ip, .angle_bracket_angle_bracket_left, u128_t, 1, 127));
    try testing.expectEqual(@as(?i128, 2), binaryInt(&ip, .angle_bracket_angle_bracket_right, u128_t, high, 126));
    try testing.expectEqual(@as(?i128, std.math.maxInt(i128)), binaryInt(&ip, .minus, u128_t, high, 1));
    try testing.expectEqual(@as(?i128, 1 << 100), binaryInt(&ip, .slash, u128_t, high, @bitCast(@as(u128, 1) << 27)));
    try testing.expectEqual(@as(?i128, 0), binaryInt(&ip, .percent, u128_t, high, high));
    try testing.expectEqual(@as(?i128, 0), binaryInt(&ip, .plus_percent, u128_t, high, high));
    try testing.expectEqual(@as(?i128, null), binaryInt(&ip, .asterisk, u128_t, high, 2));
    try testing.expectEqual(@as(?i128, 0), binaryInt(&ip, .asterisk_percent, u128_t, high, 2));
    try testing.expectEqual(@as(?i128, -1), binaryInt(&ip, .asterisk_pipe, u128_t, high, 2));
    const product = overflowInt(&ip, .mul, u128_t, high, 2).?;
    try testing.expectEqual(@as(i128, 0), product[0]);
    try testing.expectEqual(true, product[1]);
    try testing.expectEqual(true, compareInts(&ip, .angle_bracket_right, u128_t, u128_t, high, 1));
    try testing.expectEqual(@as(?i128, high), negate(&ip, u128_t, high, true));
    try testing.expectEqual(@as(?bool, false), intFits(&ip, u128_t, high));
    try testing.expectEqual(@as(?bool, true), intFitsFrom(&ip, u128_t, u128_t, high));
}

test "reified types compare field attributes" {
    var ip: InternPool = try .init(testing.allocator, testing.io);
    defer ip.deinit();
    const base: InternPool.Reified = .{
        .kind = .@"struct",
        .file = @fromBackingInt(0),
        .owner = @fromBackingInt(0),
        .expr = 0,
        .names = &.{"x"},
        .types = &.{.u8_type},
    };
    const plain = try ip.get(.{ .reified_type = base });
    var aligned = base;
    aligned.field_aligns = &.{16};
    const aligned_t = try ip.get(.{ .reified_type = aligned });
    var comptime_field = base;
    comptime_field.comptime_fields = &.{true};
    const comptime_t = try ip.get(.{ .reified_type = comptime_field });
    var unknown = base;
    unknown.attrs_unknown = true;
    const unknown_t = try ip.get(.{ .reified_type = unknown });

    try testing.expectEqual(@as(?bool, true), eqlTypes(&ip, plain, plain));
    try testing.expectEqual(@as(?bool, false), eqlTypes(&ip, plain, aligned_t));
    try testing.expectEqual(@as(?bool, false), eqlTypes(&ip, plain, comptime_t));
    try testing.expectEqual(@as(?bool, false), eqlTypes(&ip, plain, unknown_t));
}

test "equality is unknown when identity depends on unknown parts" {
    var ip: InternPool = try .init(testing.allocator, testing.io);
    defer ip.deinit();
    const t = try ip.get(.{ .opaque_param = .{ .file = @fromBackingInt(0), .owner = @fromBackingInt(0), .binding = 0, .name = "T" } });
    const arr_t = try ip.get(.{ .array_type = .{ .len = 2, .child = t } });
    const arr_u8 = try ip.get(.{ .array_type = .{ .len = 2, .child = .u8_type } });
    try testing.expectEqual(@as(?bool, null), eqlTypes(&ip, arr_t, arr_u8));
    try testing.expectEqual(@as(?bool, true), eqlTypes(&ip, arr_t, arr_t));
    try testing.expectEqual(@as(?bool, false), eqlTypes(&ip, arr_u8, try ip.ptrTo(.u8_type, .slice, true)));
    const e = try ip.get(.{ .enum_literal = "a" });
    try testing.expectEqual(@as(?bool, true), eqlValues(&ip, e, e));
    try testing.expectEqual(@as(?bool, false), eqlValues(&ip, try ip.get(.{ .int_value = .{ .ty = .u8_type, .value = 3 } }), .null_value));
    try testing.expectEqual(@as(?bool, true), eqlValues(&ip, try ip.get(.{ .int_value = .{ .ty = .u8_type, .value = 3 } }), try ip.get(.{ .int_value = .{ .ty = .comptime_int_type, .value = 3 } })));
}

test "pointer values are equal by the place they point to, not by the data" {
    var ip: InternPool = try .init(testing.allocator, testing.io);
    defer ip.deinit();
    const many = try ip.ptrTo(.u8_type, .many, true);
    const data = try ip.get(.{ .bytes = .{ .ty = many, .bytes = "abc" } });
    const other = try ip.get(.{ .bytes = .{ .ty = many, .bytes = "abd" } });
    const prefix = try ip.get(.{ .bytes = .{ .ty = many, .bytes = "ab" } });
    const base = try ip.get(.{ .ptr_base = .{ .root = .{ .decl = .{ .file = @fromBackingInt(0), .item = 0, .inst = null } }, .path = &.{} } });
    const placed = try ip.get(.{ .bytes = .{ .ty = many, .bytes = "abc", .base = base } });
    // Without a recorded place, one value may stand for two declarations with equal data
    try testing.expectEqual(@as(?bool, null), eqlValues(&ip, data, data));
    try testing.expectEqual(@as(?bool, true), eqlValues(&ip, placed, placed));
    // Different data at a position both pointers reach
    try testing.expectEqual(@as(?bool, false), eqlValues(&ip, data, other));
    try testing.expectEqual(@as(?bool, false), eqlValues(&ip, placed, other));
    // The shorter data may be the start of the longer
    try testing.expectEqual(@as(?bool, null), eqlValues(&ip, data, prefix));
    const one = try ip.ptrTo(.u8_type, .one, true);
    const to3 = try ip.get(.{ .ptr_value = .{ .ty = one, .pointee = try ip.get(.{ .int_value = .{ .ty = .u8_type, .value = 3 } }) } });
    const to4 = try ip.get(.{ .ptr_value = .{ .ty = one, .pointee = try ip.get(.{ .int_value = .{ .ty = .u8_type, .value = 4 } }) } });
    try testing.expectEqual(@as(?bool, null), eqlValues(&ip, to3, to3));
    try testing.expectEqual(@as(?bool, false), eqlValues(&ip, to3, to4));
}

test "a type completes another only where that one has unknown parts" {
    var ip: InternPool = try .init(testing.allocator, testing.io);
    defer ip.deinit();
    const any_len = try ip.get(.{ .abstract_array_type = .{ .len = null, .child = .u8_type } });
    const three = try ip.get(.{ .array_type = .{ .len = 3, .child = .u8_type } });
    const two = try ip.get(.{ .array_type = .{ .len = 2, .child = .u8_type } });
    const three_u16 = try ip.get(.{ .array_type = .{ .len = 3, .child = try ip.intType(.unsigned, 16) } });
    const three_z = try ip.get(.{ .array_type = .{ .len = 3, .child = .u8_type, .sentinel = try ip.get(.{ .int_value = .{ .ty = .u8_type, .value = 0 } }) } });
    try testing.expect(completes(&ip, any_len, three));
    try testing.expect(completes(&ip, .unknown, three));
    try testing.expect(completes(&ip, three, three));
    try testing.expect(!completes(&ip, any_len, three_u16));
    try testing.expect(!completes(&ip, any_len, three_z));
    try testing.expect(!completes(&ip, two, three));
    try testing.expect(!completes(&ip, three, .unknown));
    // A length that depends on an abstract parameter is known only as itself
    const param_len = try ip.get(.{ .abstract_array_type = .{ .len = "n", .child = .u8_type } });
    try testing.expect(!completes(&ip, param_len, three));

    try testing.expect(completes(&ip, try ip.get(.{ .optional_type = any_len }), try ip.get(.{ .optional_type = three })));
    try testing.expect(!completes(&ip, try ip.get(.{ .optional_type = any_len }), three));
    try testing.expect(completes(&ip, try ip.ptrTo(any_len, .one, true), try ip.ptrTo(three, .one, true)));
    try testing.expect(!completes(&ip, try ip.ptrTo(any_len, .one, true), try ip.ptrTo(three, .one, false)));
    try testing.expect(completes(&ip, try ip.ptrTo(any_len, .slice, true), try ip.ptrTo(three, .slice, true)));
    try testing.expect(!completes(&ip, try ip.ptrTo(any_len, .slice, true), try ip.ptrTo(three, .many, true)));
    const nested = try ip.get(.{ .array_type = .{ .len = 2, .child = any_len } });
    try testing.expect(completes(&ip, nested, try ip.get(.{ .array_type = .{ .len = 2, .child = three } })));
    try testing.expect(!completes(&ip, nested, try ip.get(.{ .array_type = .{ .len = 3, .child = three } })));

    // A tuple field whose comptime-ness is unknown may become a comptime field; a runtime field
    // stays one
    const two_u8 = try ip.get(.{ .int_value = .{ .ty = .u8_type, .value = 2 } });
    const zeros = try ip.get(.{ .bytes = .{ .ty = three, .bytes = &.{ 0, 0, 0 } } });
    const partial_tuple = try ip.get(.{ .tuple_type = .{ .types = &.{ any_len, .u8_type }, .values = &.{ .unknown, two_u8 } } });
    try testing.expect(completes(&ip, partial_tuple, try ip.get(.{ .tuple_type = .{ .types = &.{ three, .u8_type }, .values = &.{ zeros, two_u8 } } })));
    try testing.expect(!completes(&ip, partial_tuple, try ip.get(.{ .tuple_type = .{ .types = &.{ three, .u8_type }, .values = &.{ zeros, .runtime } } })));
    const runtime_tuple = try ip.get(.{ .tuple_type = .{ .types = &.{any_len} } });
    try testing.expect(completes(&ip, runtime_tuple, try ip.get(.{ .tuple_type = .{ .types = &.{three} } })));
    try testing.expect(!completes(&ip, runtime_tuple, try ip.get(.{ .tuple_type = .{ .types = &.{three}, .values = &.{zeros} } })));

    // The type of a generic parameter is not part of the identity of a function type; the
    // parameter attributes and the other parameter types are
    const generic_fn = try ip.get(.{ .fn_type = .{ .params = &.{ .bool_type, any_len }, .ret = .void_type, .generic_bits = 1 } });
    try testing.expect(completes(&ip, generic_fn, try ip.get(.{ .fn_type = .{ .params = &.{ .u8_type, three }, .ret = .void_type, .generic_bits = 1 } })));
    try testing.expect(!completes(&ip, generic_fn, try ip.get(.{ .fn_type = .{ .params = &.{ .bool_type, three }, .ret = .void_type } })));
    try testing.expect(!completes(&ip, generic_fn, try ip.get(.{ .fn_type = .{ .params = &.{ .u8_type, three }, .ret = .void_type, .generic_bits = 1, .comptime_bits = 2 } })));
    try testing.expect(!completes(&ip, generic_fn, try ip.get(.{ .fn_type = .{ .params = &.{ .u8_type, three_u16 }, .ret = .void_type, .generic_bits = 1 } })));

    // Instances with the same arguments of different types are different instances
    const arg = try ip.get(.{ .int_value = .{ .ty = .comptime_int_type, .value = 3 } });
    const u16_type = try ip.intType(.unsigned, 16);
    const inst_any = try ip.get(.{ .instance = .{ .file = @fromBackingInt(@intCast(0)), .decl = @fromBackingInt(@intCast(0)), .args = &.{arg}, .arg_types = &.{.unknown} } });
    const inst_u8 = try ip.get(.{ .instance = .{ .file = @fromBackingInt(@intCast(0)), .decl = @fromBackingInt(@intCast(0)), .args = &.{arg}, .arg_types = &.{.u8_type} } });
    const inst_u16 = try ip.get(.{ .instance = .{ .file = @fromBackingInt(@intCast(0)), .decl = @fromBackingInt(@intCast(0)), .args = &.{arg}, .arg_types = &.{u16_type} } });
    try testing.expect(completes(&ip, inst_any, inst_u8));
    try testing.expect(!completes(&ip, inst_u8, inst_u16));

    // The values captured by the containers of an instance are part of its identity
    const cap_val3 = try ip.get(.{ .int_value = .{ .ty = .u8_type, .value = 3 } });
    const cap_val4 = try ip.get(.{ .int_value = .{ .ty = .u8_type, .value = 4 } });
    const cap_none = try ip.get(.{ .instance = .{ .file = @fromBackingInt(@intCast(0)), .decl = @fromBackingInt(@intCast(1)), .args = &.{} } });
    const cap_any = try ip.get(.{ .instance = .{ .file = @fromBackingInt(@intCast(0)), .decl = @fromBackingInt(@intCast(1)), .args = &.{}, .captured = &.{.{ .binding = 0, .ty = .u8_type, .val = .unknown }} } });
    const cap_3 = try ip.get(.{ .instance = .{ .file = @fromBackingInt(@intCast(0)), .decl = @fromBackingInt(@intCast(1)), .args = &.{}, .captured = &.{.{ .binding = 0, .ty = .u8_type, .val = cap_val3 }} } });
    const cap_4 = try ip.get(.{ .instance = .{ .file = @fromBackingInt(@intCast(0)), .decl = @fromBackingInt(@intCast(1)), .args = &.{}, .captured = &.{.{ .binding = 0, .ty = .u8_type, .val = cap_val4 }} } });
    const cap_other = try ip.get(.{ .instance = .{ .file = @fromBackingInt(@intCast(0)), .decl = @fromBackingInt(@intCast(1)), .args = &.{}, .captured = &.{.{ .binding = 1, .ty = .u8_type, .val = cap_val3 }} } });
    try testing.expect(completes(&ip, cap_any, cap_3));
    try testing.expect(!completes(&ip, cap_3, cap_4));
    try testing.expect(!completes(&ip, cap_any, cap_other));
    try testing.expect(!completes(&ip, cap_none, cap_3));
    try testing.expect(!completes(&ip, cap_3, cap_none));
}
