### MLX creates its Metal library from the bytes the provider hashed

- The provider reads the runtime `mlx.metallib` once into read-only memory
  that it owns, hashes those bytes, and MLX creates its default Metal library
  from the same bytes (`newLibraryWithData:error:`) instead of reading a file
  later. The reported `mlx_metallib` digest is therefore the digest of the
  kernels Metal runs; a later change to the file cannot change them.
- The cluster worker binds the `mlx.metallib` beside it the same way, before
  any GPU work; the GLM qualification receipt names the bound digest.
- If Metal refuses the bytes, MLX loads no file. A first bind after MLX
  created its library is refused. `TMPDIR` no longer takes part: no temporary
  snapshot file is written.
- Metal keeps the bytes for the life of the library, so the provider and each
  worker hold the whole metallib (about 220 MB) as resident anonymous memory.
