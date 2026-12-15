//! SHA-256 of every generated fixture file. These pin the generator: a
//! change here is a fixture version change and must be called out to all
//! lanes. Regenerate with `zig build fixtures-golden`.

pub const tiny = [_][2][]const u8{
    .{ "src0.wav", "32711ea046b284701ef5211fcd06efd5c0415ff9b9b57c6c1c3dba6269e632f9" },
    .{ "src0.rgb", "27c57c7e5a873c6aa16125f937a0586c5a753dbc37d1860353836491afe4222f" },
    .{ "src1.wav", "3a00ae846252634726c2ee66e13fa8f9a8b0513e12c7bf48afbf8be16b136a2f" },
    .{ "src1.rgb", "bae891431b8a287bde022e7902137610f83371ffe2c4fc01857b000003958d0f" },
    .{ "collection/manifest.json", "e03cebd438cba05a3fb4cb93dc38f955131776057f1dbcc7fd65a339cfd0af18" },
    .{ "collection/audio.pcm", "fbde7130055681c25adddf49ac5a234481e04e5cd90ed5681b24d6e7e558d05d" },
    .{ "collection/frames.pack", "de944d8c48e228bedf068b6256131c8659172b24c69245e823042868034546fa" },
    .{ "collection/fragments.jsonl", "c93c73c723e4951fa2ef43749f9132ba9ab0346cc9be929063adbfa5ef29d05e" },
    .{ "performance.wav", "5d82e4242e38677c1ef9083b82dec9f1ce70659fa31666d66ebf4dbdc4f39108" },
    .{ "queries.jsonl", "e981938f2acd9f0bc0f4902a5cef26aea7c438f49ebc420fa56930498b82ac38" },
    .{ "selections.jsonl", "d93dff852ffc79e0589f84e1196d8beb99717750c5cb1af2f2cb7d5673257b20" },
    .{ "expected.json", "b27bb077692b1883041e5460f496d0b9b0bd77fef5fcc9d860242bb299d7c71e" },
};
