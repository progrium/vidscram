//! SHA-256 of every generated fixture file. These pin the generator: a
//! change here is a fixture version change and must be called out to all
//! lanes. Regenerate with `zig build fixtures-golden`.

pub const tiny = [_][2][]const u8{
    .{ "src0.wav", "32711ea046b284701ef5211fcd06efd5c0415ff9b9b57c6c1c3dba6269e632f9" },
    .{ "src0.rgb", "27c57c7e5a873c6aa16125f937a0586c5a753dbc37d1860353836491afe4222f" },
    .{ "src1.wav", "3a00ae846252634726c2ee66e13fa8f9a8b0513e12c7bf48afbf8be16b136a2f" },
    .{ "src1.rgb", "bae891431b8a287bde022e7902137610f83371ffe2c4fc01857b000003958d0f" },
    .{ "collection/manifest.json", "6b0af369adae6c701eeee5aea9d90f436e69fb8c10b87f217a0ab5b1279e2a7a" },
    .{ "collection/audio.pcm", "fbde7130055681c25adddf49ac5a234481e04e5cd90ed5681b24d6e7e558d05d" },
    .{ "collection/frames.pack", "de944d8c48e228bedf068b6256131c8659172b24c69245e823042868034546fa" },
    .{ "collection/fragments.jsonl", "f8f16fbb3d89d1c8a33e60709afcf2dbb3197bb56260f5ad9017d0e02e44116d" },
    .{ "performance.wav", "5d82e4242e38677c1ef9083b82dec9f1ce70659fa31666d66ebf4dbdc4f39108" },
    .{ "queries.jsonl", "e981938f2acd9f0bc0f4902a5cef26aea7c438f49ebc420fa56930498b82ac38" },
    .{ "selections.jsonl", "d93dff852ffc79e0589f84e1196d8beb99717750c5cb1af2f2cb7d5673257b20" },
    .{ "expected.json", "be40e9c705e568e49d7702b00205e7c15395cec4536883e5940e5ec97bc32230" },
};
