//! The attack descriptor the matcher uses, live and when loading resident
//! attacks. Lane B's `dsp.attackVector` when it exists, else the labelled
//! stand-in. Both have the same signature.

const dsp = @import("dsp");
const standin = @import("standin.zig");

pub const from_dsp = @hasDecl(dsp, "attackVector");
pub const attackVector = if (from_dsp) dsp.attackVector else standin.attackVector;
pub const name = if (from_dsp) "dsp.attackVector" else "audio.standin.attackVector";

test {
    _ = standin;
}
