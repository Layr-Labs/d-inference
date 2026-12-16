### MLX creates its Metal library from the bytes the provider hashed

- The provider reads the runtime `mlx.metallib` once into read-only memory
  that it owns, hashes those bytes, and MLX creates its default Metal library
  from the same bytes (`newLibraryWithData:error:`) instead of reading a file
  later. The reported `mlx_metallib` digest is therefore the digest of the
  kernels Metal runs; a later change to the file cannot change them.
- The cluster worker binds the `mlx.metallib` beside it the same way, before
  any GPU work; the GLM qualification receipt names the bound digest.
- The installed owner passes the worker the digest of the library it verified
  (`--metallib-sha256`), which under a pair member must equal the digest the
  member checked and registers. The worker refuses to start when its bound
  bytes have another digest, and a release-signed worker refuses to start
  without one.
- The paged-attention kernels and the native Qwen4 kernel preambles are
  compiled from Metal sources built into each binary; no process reads a
  kernel source from a file or searches development directories for one. The
  worker refuses to start unless its built-in paged-attention source has the
  digest its owner passes (`--resource-library-sha256`), which under a pair
  member equals the member's registered `resource_library_sha256`.
- A release provider refuses to launch an installed cluster worker that cannot
  compare both digests, such as the worker of an earlier release.
- If Metal refuses the bytes, MLX loads no file. A first bind after MLX
  created its library is refused. `TMPDIR` no longer takes part: no temporary
  snapshot file is written.
- Metal keeps the bytes for the life of the library, so the provider and each
  worker hold the whole metallib (about 220 MB) as resident anonymous memory.
