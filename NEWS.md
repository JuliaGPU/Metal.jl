# Metal.jl release history

This document lists the noteworthy changes in every Metal.jl release since v1.0, newest
first. It is aimed at users; for the complete list of merged pull requests, see the
[GitHub releases](https://github.com/JuliaGPU/Metal.jl/releases).

Metal.jl follows [semantic versioning](https://semver.org), so intentional breaking changes
are reserved for major releases. Some minor releases nevertheless contain changes that are
technically breaking, such as stricter validation of previously invalid uses, corrections
to unsupported behavior, or changes to support floors; those are labeled separately below.
Patch releases are listed as subsections of the minor release they belong to.

## v1.14 (unreleased)

*New features*:

- Sparse vectors, and sparse matrices in CSR, CSC and COO format. They support products with
  dense and sparse arrays, broadcasting, reductions, indexing, and assembly from coordinates
  with `sparse(I, J, V, m, n)`. `mtl(A)` and `adapt(MtlArray, A)` now keep host sparse arrays
  sparse, where they used to return a dense array; `mtl` returns a `MtlSparseMatrixCSR` for a
  `SparseMatrixCSC`. Use `MtlArray{Float32}(A)` to get a dense array. Requires GPUArrays 13
  ([#982](https://github.com/JuliaGPU/Metal.jl/pull/982)).
- `Float64` arrays and kernels, by emulating double precision with integers. Results match the
  CPU for basic arithmetic, but it can be 50 to 100 times slower than `Float32`. Operations that
  used to throw now run: `a .* 2.0` on a `Float32` array returns a `Float64` array. `mtl` still
  converts `Float64` arrays to `Float32`. `Float64` atomics are not supported
  ([#955](https://github.com/JuliaGPU/Metal.jl/pull/955)).

## v1.13 (December 2026)

Matrix multiplication was reworked: Metal.jl's own kernels now handle every shape, transpose
and view, have tiles tuned per GPU family, split long contractions and gained dedicated
matrix-vector kernels, and on Metal 4 devices the default `:auto` algorithm now prefers them
over MPSGraph. Enzyme can differentiate Metal code, including kernels launched with
`@metal`. Requires GPUCompiler 2.25, GPUToolbox 3.7 and KernelInterface 0.4.7.

*Technically breaking changes*:

- On Metal 4 devices (macOS 26 and later), the default `Metal.matmul_alg` of `:auto`
  multiplies `Float32`, `Float16` and `BFloat16` matrices (and the other operand types of
  the `:tensor` kernel) with Metal.jl's native kernels instead of MPSGraph, except for
  shapes where MPSGraph was measured to be faster. Other types MPSGraph supports, such as
  complex matrices, still use it. Results can differ in the last bits;
  `with(Metal.matmul_alg => :MPSGraph) do ... end` restores the old behavior
  ([#1198](https://github.com/JuliaGPU/Metal.jl/pull/1198)).
- `MetalCompilerParams` no longer has fields, and the launch keywords of `@metal` are
  evaluated before the kernel is compiled rather than after.

*New features*:

- Enzyme can differentiate Metal code in forward and reverse mode: array operations,
  reductions, matrix products, KernelAbstractions kernels and kernels launched with
  `@metal` ([#1215](https://github.com/JuliaGPU/Metal.jl/pull/1215),
  [#1216](https://github.com/JuliaGPU/Metal.jl/pull/1216)). Only array arguments are
  differentiated, not scalars or arrays the kernel captures. Broadcasting, the device RNG,
  `@mtlprintf` and, in reverse mode, loops with a run-time trip count are not supported
  yet; see the manual for the full list.
- The Metal 4 tensor-ops matrix multiplication supports any shape (not only multiples of
  8), transposed and adjoint operands, views with contiguous columns, α and β, and
  `Float16`, `BFloat16`, `Float32`, `Int8` and `UInt8` inputs, including mixed
  floating-point and integer operands (`BFloat16` needs macOS 26.1, `UInt8` macOS 26.4).
  Strided and `Symmetric`/`Hermitian` views also use Metal.jl's matmul paths instead of
  GPUArrays' generic kernel ([#1137](https://github.com/JuliaGPU/Metal.jl/pull/1137),
  [#1144](https://github.com/JuliaGPU/Metal.jl/pull/1144),
  [#1165](https://github.com/JuliaGPU/Metal.jl/pull/1165)).
- The native matrix-multiplication kernels are faster than in v1.12: tiles are picked per
  GPU family and shape (a 4096³ `Float32` product takes 78 instead of 189 ms on an M1),
  long contractions of small products are split over the GPU, matrix-vector products have
  their own kernels that run at memory bandwidth, and the `:simd` kernel is 3-4× faster
  ([#1191](https://github.com/JuliaGPU/Metal.jl/pull/1191),
  [#1195](https://github.com/JuliaGPU/Metal.jl/pull/1195),
  [#1196](https://github.com/JuliaGPU/Metal.jl/pull/1196),
  [#1164](https://github.com/JuliaGPU/Metal.jl/pull/1164)).
- `with(Metal.matmul_precision => :relaxed) do ... end` lets `Float32` matrix products
  round their inputs to TF32-like precision, up to 2.4× faster on M5 and later GPUs
  (relative error about 7e-4) ([#1197](https://github.com/JuliaGPU/Metal.jl/pull/1197)).
- Device-side tensor operations gained static-size views and `MtlCooperativeTensor`, a
  `matmul2d` destination in thread-local memory
  ([#1166](https://github.com/JuliaGPU/Metal.jl/pull/1166)).
- `global_queue!(bq)` makes a `BatchedCommandQueue` the task's queue, so kernel launches,
  array operations and MPS are batched with work a package encodes itself
  ([#1168](https://github.com/JuliaGPU/Metal.jl/pull/1168)).
- Packages can reuse Metal.jl's compiler by subtyping `Metal.AbstractMetalCompilerParams`,
  launch kernels from indirect command buffers, and intercept `@metal` launches through
  the new public `kernel_pipeline`
  ([#1169](https://github.com/JuliaGPU/Metal.jl/pull/1169),
  [#1214](https://github.com/JuliaGPU/Metal.jl/pull/1214)).
- `MPSGraphExecutable(path)` loads an executable written by `serialize`, which now writes
  it correctly ([#1194](https://github.com/JuliaGPU/Metal.jl/pull/1194)).
- `JULIA_METAL_VERIFY_AIR=1` checks compiled kernels with Apple's AIR verifier, and
  `JULIA_METAL_BACKEND_CHECK` compiles them for other GPUs and macOS versions with Apple's
  offline back-end, to find crashes on hardware one doesn't have
  ([#1156](https://github.com/JuliaGPU/Metal.jl/pull/1156),
  [#1158](https://github.com/JuliaGPU/Metal.jl/pull/1158)).

*Bug fixes*:

- `A * x` with a `Float32` matrix and more than 32768 outputs aborted the process on M6
  GPUs ([#1200](https://github.com/JuliaGPU/Metal.jl/issues/1200)), and `synchronize`
  didn't report errors from command buffers MPSGraph committed itself
  ([#1203](https://github.com/JuliaGPU/Metal.jl/pull/1203)).
- `mul!` with strided views and α or β failed to compile.
- `sort!` and `sortperm!` threw for arrays MPSGraph can't handle or on devices without MPS,
  instead of falling back to GPUArrays
  ([#1187](https://github.com/JuliaGPU/Metal.jl/pull/1187)).
- Indexing a local array such as an `MVector` with bounds checks allocated it on the device
  heap, so large launches failed ([#1199](https://github.com/JuliaGPU/Metal.jl/pull/1199)).
- Under `--check-bounds=no`, kernels using threadgroup memory (every reduction) read a
  host pointer on the GPU ([#1213](https://github.com/JuliaGPU/Metal.jl/pull/1213)).
- Concurrent compilations of kernels using the device RNG could mix up their RNG
  initialization ([#1190](https://github.com/JuliaGPU/Metal.jl/pull/1190)), and kernels
  reading `grid_origin()` or `grid_size()` crashed Apple's back-end.
- On Julia 1.12 and 1.13, kernels converting numbers to `Bool` or computing integer
  powers were left out of package images and compiled again in every session
  ([#1185](https://github.com/JuliaGPU/Metal.jl/pull/1185)).

*Deprecations*:

- The `:scalar` matrix multiplication algorithm is deprecated in favor of `:GPUArrays`, the
  generic kernel that `:native` now also falls back to for unsupported element types.

## v1.12 (October 2026)

`MtlArray`s now use shared storage by default, so transfers and host access are much
cheaper, and any `Array` can be wrapped as an `MtlArray` without copying. Metal.jl
implements KernelInterface, and supports KernelAbstractions 0.10 instead of 0.9. Reductions,
scans, sorting and `findall` now come from GPUArrays 12. Kernels can be inspected in Xcode's
GPU frame capture and Instruments, with their Julia sources and per-line costs. An opt-in
back-end submits work through the Metal 4 command API.

Metal.jl now requires macOS 15 or later, GPUArrays 12.1, GPUCompiler 2.18, GPUToolbox 3.4,
LLVM.jl 10.4 and ObjectiveC.jl 7.1, and KernelAbstractions 0.10 when that is loaded.

*Technically breaking changes*:

- `MtlArray`s default to `Metal.SharedStorage` instead of `Metal.PrivateStorage`
  ([#822](https://github.com/JuliaGPU/Metal.jl/pull/822)). GPU performance is the same on
  Apple silicon, while small copies take under 1 µs instead of ~100 µs and large ones are
  1.3-1.7× faster. Scalar indexing of shared arrays is not subject to `allowscalar`; use
  `Metal.PrivateStorage` or the `default_storage = "private"` preference to make sure
  operations run on the GPU.
- KernelAbstractions 0.9 is no longer supported. `MetalBackend` implements
  KernelInterface, which KernelAbstractions 0.10 builds on and which can also be used on
  its own ([#994](https://github.com/JuliaGPU/Metal.jl/pull/994)). Kernels launch on a
  3-D grid with 32-bit `@index` when it fits, making a 3-D copy kernel 5-6× faster on an
  M1.
- Reductions, scans, sorting, `findall` and logical indexing use GPUArrays 12's generic
  implementations ([#1013](https://github.com/JuliaGPU/Metal.jl/pull/1013)); Metal.jl's
  own reduction kernels and the `Metal.reduce_alg` setting are gone. `sortperm` is now
  stable by default, as in Base.
- Memory orders of atomic operations must be compile-time constants, as in MSL. Relaxed
  atomic loads of device memory keep MSL's semantics: to wait for another threadgroup's
  store, use an acquire load.
- Complex division, complex integer powers and `hypot` follow Base's algorithms, so
  results match the CPU more closely and can change (e.g. `(1+0im)/(-1-0im)` is now
  `-1+0im`).
- `sin`, `cos` and `sincos` of `Float16` are computed in `Float32`, because Apple's
  versions were off by up to ~5000 ulp
  ([#985](https://github.com/JuliaGPU/Metal.jl/issues/985)). Compute-bound code can be up
  to 3.6× slower.
- Device-side views are Base's `SubArray`s, which fixes views of views and `view(a, :)`,
  which failed to compile, and step and reverse ranges, which accessed the wrong elements
  ([#1092](https://github.com/JuliaGPU/Metal.jl/issues/1092)).
- Kernel arguments are checked: a `reinterpret` of a misaligned view, by-value arguments
  larger than 4 KiB and bare GPU addresses for pointer parameters throw an
  `ArgumentError` instead of accessing the wrong memory, losing stores or aborting.
- The binary archive cache and its preferences are removed
  ([#1009](https://github.com/JuliaGPU/Metal.jl/pull/1009)); Metal's own shader cache
  serves the common case faster. Old archives can be deleted from
  `~/.julia/scratchspaces/dde4c033-4e86-420c-a63e-0dd931031962/binary_archives`.

*New features*:

- `unsafe_wrap(MtlArray, a)` wraps any `Array` without copying, not only page-aligned
  ones ([#991](https://github.com/JuliaGPU/Metal.jl/pull/991)): `x .= sin.(x) .* 2` on
  10^8 wrapped `Float32`s took 11 ms on an M3 Pro, against 109 ms when copying to an
  `MtlArray` and back.
- `MtlArray`s support isbits-union element types, like `Union{Missing,Bool}`
  ([#1108](https://github.com/JuliaGPU/Metal.jl/pull/1108)).
- `metalcall` launches a compute pipeline that Metal.jl didn't compile, e.g. from a
  precompiled Metal library, like CUDA.jl's `cudacall`
  ([#1084](https://github.com/JuliaGPU/Metal.jl/pull/1084)).
- `@metal` takes `maxthreads` and `minthreads`
  ([#1007](https://github.com/JuliaGPU/Metal.jl/pull/1007)), and `fastmath=true` to
  apply `@fastmath` semantics to the whole kernel.
- Ordered atomics, fences and threadgroup `Float32` atomic add work from MSL 3.2 instead
  of 4.1. `threadgroup_barrier` and `simdgroup_barrier` take a memory order (MSL 4.1)
  and a thread scope (MSL 3.2), and `simdgroup_barrier` now uses the SIMD-group scope
  from MSL 3.2 on.
- `Metal.Const` and KernelAbstractions' `@Const` emit invariant loads
  ([#901](https://github.com/JuliaGPU/Metal.jl/issues/901)), making table lookups 14-22%
  faster on an M1.
- An opt-in Metal 4 command back-end, selected with the `command_api = "metal4"`
  preference ([#1051](https://github.com/JuliaGPU/Metal.jl/pull/1051)). It requires
  macOS 26 and a Metal 4 GPU that isn't virtualized, and is currently slower than the
  default.
- Xcode's GPU frame capture shows kernels, arrays and dispatches under their Julia names,
  and the kernels' Julia sources with per-line costs
  ([#1058](https://github.com/JuliaGPU/Metal.jl/pull/1058),
  [#1059](https://github.com/JuliaGPU/Metal.jl/pull/1059)). `Metal.@capture` and
  `Metal.@profile external=true` return the trace's path, and the latter records an
  Instruments Metal System Trace with Metal.jl's signposts
  ([#1061](https://github.com/JuliaGPU/Metal.jl/pull/1061)). A new manual page covers
  the tools.
- Metal libraries can be read, edited and written with `Metal.MetalLib`, and a `metallib`
  command-line tool (`pkg> app add Metal` on Julia 1.12+) inspects, disassembles and
  validates them ([#1052](https://github.com/JuliaGPU/Metal.jl/pull/1052)).
- The MPSGraph array operations are documented public API with shorter names
  ([#1033](https://github.com/JuliaGPU/Metal.jl/pull/1033)); see the deprecations below.
- The Apple11 GPU family and MSL 4.1 are supported.
- `Rational` arithmetic now compiles in kernels
  ([#570](https://github.com/JuliaGPU/Metal.jl/issues/570)), as do `sind`/`cosd`,
  `sincospi`, `cispi`, `ComplexF32` division and `div`/`fld`/`cld` of `Float32` on Julia
  1.12+.

*Bug fixes*:

- Work done by a task that finished was not submitted until `device_synchronize()`, so
  after `wait(@async a .= 1)` `a` could hold old values. `synchronize()` now also submits
  and waits for the work of finished tasks, and host access to an array waits for the
  queue that last used it, also another task's
  ([#1001](https://github.com/JuliaGPU/Metal.jl/pull/1001)).
- MPSGraph operations ignored the offset of views, returning wrong results and
  overwriting memory before the view.
- `mul!` with a wrongly sized destination computed a partial product or aborted, and with
  `β = 0` propagated NaNs from `C`
  ([#1032](https://github.com/JuliaGPU/Metal.jl/issues/1032)). `lu`, `cholesky` and
  triangular solves of `Float16` matrices aborted the process; MPS only supports
  `Float32`, so they now use LinearAlgebra's generic code. A singular `lu` reports the
  first zero pivot, like LAPACK, instead of MPS's status code
  ([#1087](https://github.com/JuliaGPU/Metal.jl/pull/1087)).
- Miscompilations: a `Symbol` in an array compared unequal to itself, and closures
  capturing arrays and a dynamically indexed tuple were wrong
  ([#1017](https://github.com/JuliaGPU/Metal.jl/issues/1017),
  [#1018](https://github.com/JuliaGPU/Metal.jl/issues/1018)). Closures capturing
  `MtlArray`s read zeros under shader validation
  ([#990](https://github.com/JuliaGPU/Metal.jl/issues/990)).
- Ordered `Float32` atomic add and subtract crashed Apple's compiler on M5 GPUs with
  macOS 26
  ([#1024](https://github.com/JuliaGPU/Metal.jl/issues/1024)).
- `using Metal` failed with a Julia built against the macOS 27 SDK, and precompilation
  failed without a Metal device
  ([#996](https://github.com/JuliaGPU/Metal.jl/issues/996)).
- Every kernel launch drew from the host's task-local RNG, so seeded host code depended
  on how many kernels ran ([#1101](https://github.com/JuliaGPU/Metal.jl/issues/1101)).
- Running `lu` on one thread while compiling kernels on another could deadlock.

*Minor changes*:

- `synchronize()` no longer keeps a CPU core busy, and tasks waiting on different queues
  no longer serialize each other ([#995](https://github.com/JuliaGPU/Metal.jl/pull/995)).
- Uploads under 32 MiB no longer wait for queued GPU work
  ([#1071](https://github.com/JuliaGPU/Metal.jl/issues/1071)): a private `copyto!` with
  nothing queued takes 5 µs instead of ~150 µs.
- Less latency: the first `MtlArray([1]) .+ 1` takes ~14 ms instead of ~240 ms, a first
  custom kernel ~0.5 s instead of ~1.2 s, and `mtlfunction` lookups 17.5 ns instead of
  585 ns.
- Passing a CPU array to a kernel or broadcast throws an `ArgumentError` suggesting
  `MtlArray(x)` or `unsafe_wrap` ([#212](https://github.com/JuliaGPU/Metal.jl/issues/212)).
- When Apple's compiler service crashes on a kernel, the compilation error includes the
  reason from its crash report instead of only `XPC_ERROR_CONNECTION_INTERRUPTED`
  ([#1078](https://github.com/JuliaGPU/Metal.jl/pull/1078)).

*Deprecations*:

| Deprecated | Replacement |
|:--|:--|
| `MPSGraphs.graph_mapreducedim!` | `MPSGraphs.reduce!` |
| `MPSGraphs.graph_scan!(op, B, A; dim)` | `MPSGraphs.accumulate!(op, B, A; dims)` |
| `MPSGraphs.graph_sort!`, `graph_sortperm!` (`dim`) | `MPSGraphs.sort!`, `sortperm!` (`dims`) |
| `MPSGraphs.graph_matmul!`, `graph_matvecmul!` (positional flags) | `MPSGraphs.matmul!` (`tA`, `tB`), `matvecmul!` (`tA`) |
| `MPSGraphs.graph_softmax!`, `graph_conv!`, `graph_maxpool!`, ... | the same names without `graph_` |
| `MPS.matmul!` and `MPS.matvecmul!` with `Bool` transpose flags | `tA` (and `tB`) keywords taking `'N'` or `'T'` |

### v1.12.1 (November 2026)

Requires GPUCompiler 2.23.1 and GPUToolbox 3.6. KernelAbstractions is a regular
dependency again, which avoids invalidating precompiled code when it is loaded.

*New features*:

- Bounds-checked kernels run much faster (6.41 to 2.29 ms with 64 checked reads per
  thread), `KernelException` names the thread that threw, and messages are no longer
  truncated ([#1151](https://github.com/JuliaGPU/Metal.jl/pull/1151)).

*Bug fixes*:

- `transpose!` and `copy(transpose(A))` gave wrong results for 8-byte element types such
  as `Int64` and `ComplexF32`, due to an MPS bug. All transposes now use GPUArrays'
  kernel, which is also faster in most cases.
- `Float32` to `BFloat16` conversion in kernels could give wrong bits, so `sum` of
  `Complex{BFloat16}` arrays returned garbage.
- An MPS operation that threw while encoding made later work hang, and `lu` and the MPS
  solvers aborted on empty matrices.
- Kernels using Metal 4 tensor operations failed to compile on macOS 27.3. As in MSL, an
  `MtlInlineTensor` can no longer be passed to a function that isn't inlined or carried
  from one loop iteration to the next
  ([#1155](https://github.com/JuliaGPU/Metal.jl/pull/1155)). `:tensor` matrix products
  of `BFloat16` require macOS 26.1.
- Sorting, scans, MPSGraph operations and MPS `rand!` failed for isbits-union arrays.
- Odd-width integers like `i24` crashed Apple's compiler or overwrote neighboring bytes,
  and loops with many bounds checks hung the compiler or reported spurious exceptions
  ([#1125](https://github.com/JuliaGPU/Metal.jl/issues/1125),
  [#1127](https://github.com/JuliaGPU/Metal.jl/issues/1127)).
- On macOS 26, checked signed integer additions and subtractions threw spurious
  `OverflowError`s.
- Sysimages that include Metal.jl failed to load.

*Minor changes*:

- Less latency: `using Metal` is about 40 ms faster, and the first kernel launch of a
  session takes ~30 ms again instead of ~650 ms, fixing a regression in v1.12.0.

## v1.11 (September 2026)

Compiled kernels are now cached across sessions: Metal's native code is kept on disk in
binary archives, and kernels compiled during package precompilation are stored in the
package image. Metal.jl supports macOS 27 and Julia 1.13. Requires GPUCompiler 2.7,
GPUArrays 11.5.14 and LLVMDowngrader_jll 0.10.

*New features*:

- The native GPU code that the Metal driver compiles for a kernel is cached on disk in
  binary archives, so a later session on the same GPU and macOS build skips that step for
  every kernel compiled before, including kernels compiled at run time. The
  `binary_archives` preference disables the cache, and it is not used when shader
  validation is enabled. `Metal.versioninfo()` reports how many kernels it served
  ([#916](https://github.com/JuliaGPU/Metal.jl/pull/916),
  [#930](https://github.com/JuliaGPU/Metal.jl/pull/930)).
- On Julia 1.12 and later, kernels compiled in a package's precompile workload are stored
  in the package image, including kernels that reference Julia types or boxed values, so a
  fresh session can launch them without invoking the compiler
  ([#916](https://github.com/JuliaGPU/Metal.jl/pull/916)).
- macOS 27 is supported, and the Metal 4.1 additions to the Metal, MPS and MPSGraph APIs
  are wrapped ([#885](https://github.com/JuliaGPU/Metal.jl/pull/885)).
- Julia 1.13 is supported. Matrix-vector products use the GPU there; before, they ended up
  in CPU BLAS ([#948](https://github.com/JuliaGPU/Metal.jl/pull/948)).
- 64-bit atomic `min` and `max` are supported on `UInt64` elements in device memory, e.g.
  `Metal.@atomic a[i] = max(a[i], x)`, on Apple8 (M2) and newer GPUs. The new device
  function `apple_family()` returns the targeted Apple GPU family as a compile-time
  constant, and the `gpufamily` keyword of `@metal` and `mtlfunction` overrides it
  ([#866](https://github.com/JuliaGPU/Metal.jl/pull/866)).
- `cbrt(::Float32)` works in kernels; it threw an `InvalidIRError` because Base computes it
  in `Float64`. `@fastmath cbrt(x)` uses a faster, less accurate approximation (about 1.2×
  faster, at most 2.4 ulp instead of 0.5 ulp)
  ([#952](https://github.com/JuliaGPU/Metal.jl/issues/952),
  [#954](https://github.com/JuliaGPU/Metal.jl/pull/954)).
- `hypot` supports `BFloat16`, `ComplexF32`, `ComplexF16` and `Complex{BFloat16}`
  arguments in kernels, which makes `abs` of `Complex{BFloat16}` work too
  ([#932](https://github.com/JuliaGPU/Metal.jl/issues/932)).
- `mul!` into a view of an `MtlMatrix` uses Metal.jl's native matrix multiplication kernels
  instead of the generic GPUArrays fallback.

*Bug fixes*:

- `mul!` with an empty dimension aborted the Julia process with an MPS assertion, and
  matrix-vector `mul!` with an empty matrix threw a `DimensionMismatch`
  ([#937](https://github.com/JuliaGPU/Metal.jl/issues/937),
  [#938](https://github.com/JuliaGPU/Metal.jl/issues/938)).
- On macOS 27, matrix multiplication with the `:tensor` algorithm returned wrong results
  for `Float16` and `BFloat16` ([#927](https://github.com/JuliaGPU/Metal.jl/pull/927)).
- `Bool(x)` of a real number or a `Float16` in a kernel could fail to compile; a value
  other than 0 or 1 now raises an `InexactError` through the device exception mechanism.
- Matrix multiplication no longer throws in environments where the MPS framework is not
  available, such as virtual machines, but uses the native kernels.

*Minor changes*:

- `Metal.code_native` and `Metal.code_air` disassemble with the newer LLVM that
  LLVMDowngrader_jll 0.10 ships, so the output uses opaque pointers instead of LLVM 14's
  typed pointers. The bitcode passed to Metal is unchanged.
- Metal.jl loads on Julia 1.14 development builds.

### v1.11.1 (September 2026)

- On macOS 27, kernels using bare atomic fences (`Core.Intrinsics.atomic_fence`, e.g.
  KernelAbstractions' or UnsafeAtomics' `fence`) crashed Apple's compiler with
  `XPC_ERROR_CONNECTION_INTERRUPTED`
  ([#968](https://github.com/JuliaGPU/Metal.jl/issues/968)). Requires GPUCompiler 2.8.1
  and LLVMDowngrader_jll 0.11.

## v1.10 (July 2026)

Metal.jl now requires macOS 14 or later; on macOS 13 `Metal.functional()` returns `false`.
Kernels are compiled for the newest AIR, Metal Shading Language and metallib versions the
host supports, as Apple's offline compiler does, instead of a fixed AIR 2.5 baseline
([#808](https://github.com/JuliaGPU/Metal.jl/pull/808)). macOS 27 and Metal 4.1 are
recognized as compilation targets ([#818](https://github.com/JuliaGPU/Metal.jl/pull/818));
macOS 27 is officially supported from v1.11. Requires
ObjectiveC.jl 6, GPUArrays 11.5.6, GPUCompiler 1.22.5 and GPUToolbox 3.

The release adds Metal.jl's own matrix-multiplication kernels, linear solvers, FFTs,
BFloat16 arrays, sorting, device-side printing and exceptions, and an in-process profiler.
Kernel launches and copies are now submitted in batches, and synchronization no longer
blocks the calling thread.

*Technically breaking changes*:

- Exceptions thrown in a kernel, e.g. by an out-of-bounds access, are reported on the host
  as a `KernelException` at the next synchronization, instead of the faulting thread
  returning silently. Launch with `@metal debug_level=2` (or run Julia with `-g2`) for the
  faulting thread and a device stack trace
  ([#785](https://github.com/JuliaGPU/Metal.jl/pull/785),
  [#805](https://github.com/JuliaGPU/Metal.jl/pull/805)).
- `@metal` throws an `ArgumentError` when `threads` times `groups` exceeds
  `typemax(UInt32)` in any dimension, which was silently truncated before, and when a
  kernel uses more than 32 KiB of static threadgroup memory.
- The default random number generator, used by `Metal.rand`, `Metal.randn` and
  `rand!`/`randn!`, is GPUArrays' counter-based generator (`Metal.RNG`). It is faster than
  the MPS generator for most types, supports `Float16` and complex numbers, and does not
  produce the NaNs that MPS's `randn` could. The same seed gives different numbers than
  before; the MPS generator is available as `Metal.mps_rng()`
  ([#767](https://github.com/JuliaGPU/Metal.jl/pull/767)).
- `Metal.@profile` runs the new integrated profiler; recording an Instruments trace with
  `xctrace` needs `Metal.@profile external=true`.
- In kernels, floating-point `min` and `max` propagate NaN, `sign(NaN)` is NaN and `round`
  rounds halfway cases to even, as on the CPU
  ([#801](https://github.com/JuliaGPU/Metal.jl/pull/801)).
- Matrix multiplication uses MPSGraph when it supports the element types and Metal.jl's
  own kernels otherwise, no longer choosing MPS by matrix size or falling back to
  GPUArrays' generic kernel, so rounding can differ. `MPS.matmul!` and `MPS.matvecmul!`
  default to `beta=0`, as documented, instead of `beta=1`
  ([#723](https://github.com/JuliaGPU/Metal.jl/pull/723)).
- Kernel launches, copies and fills are encoded into a shared command buffer that is
  committed on synchronization, after 32 operations or 64 MiB of copies, or when another
  command buffer is committed to the queue; `global_queue(dev)` returns a
  `BatchedCommandQueue`. Code that expects every `@metal` call to be committed right away
  should call `synchronize()`, `Metal.flush!()`, or launch with `@metal submit=true`. The
  `command_batching` preference
  turns this off ([#847](https://github.com/JuliaGPU/Metal.jl/pull/847)).

*New features*:

- Native matrix-multiplication kernels, selected with the `Metal.matmul_alg` scoped value:
  `:scalar` for every element type, `:simd` using `simdgroup_matrix` operations for
  `Float16`, `Float32` and `BFloat16`, and `:tensor` using Metal 4 tensor operations on
  macOS 26. On an M3 Pro, `:tensor` reaches 1139 GFLOP/s for a 512×512 `Float32` product,
  twice MPS ([#815](https://github.com/JuliaGPU/Metal.jl/pull/815)). Matrix products also
  accept `Symmetric` and `Hermitian` operands and strided views, and MPSGraph handles
  `BFloat16` and complex numbers and caches its graphs
  ([#722](https://github.com/JuliaGPU/Metal.jl/pull/722)).
- Linear solvers for `Float32` matrices run on the GPU through MPS: `A \ b`,
  `LU` and `Cholesky` factorizations, triangular solves, `inv`, `det`, `logdet` and
  `logabsdet` ([#853](https://github.com/JuliaGPU/Metal.jl/pull/853)).
- `MtlArray`s of `BFloat16` are supported, natively on Julia 1.13 and later and emulated
  (slower) on older versions ([#821](https://github.com/JuliaGPU/Metal.jl/pull/821)).
- FFTs through the AbstractFFTs.jl interface, backed by MPSGraph, for `Float16`, `Float32`
  and their complex types. On an M2 Max, a 2048×2048 `ComplexF32` transform takes 0.59 ms,
  against
  20.8 ms for FFTW with AppleAccelerate
  ([#713](https://github.com/JuliaGPU/Metal.jl/pull/713)).
- `sort`, `sort!`, `sortperm` and `sortperm!` work for real element types, using
  MPSGraph. Reductions and scans use MPSGraph where it is faster
  ([#855](https://github.com/JuliaGPU/Metal.jl/pull/855),
  [#863](https://github.com/JuliaGPU/Metal.jl/pull/863)).
- MPSGraph's softmax, convolution and pooling operations are wrapped, with gradients, for
  use as NNlib.jl's Metal back-end ([#854](https://github.com/JuliaGPU/Metal.jl/pull/854)).
- Printing from kernels on macOS 15 and later with `@mtlprintf`, `@mtlprint`,
  `@mtlprintln` and `@mtlshow`; KernelAbstractions' `@print` works too
  ([#418](https://github.com/JuliaGPU/Metal.jl/pull/418)).
- An integrated profiler: `Metal.@profile` lists the Objective-C calls and GPU operations
  of the profiled code, without Xcode, and `Metal.@bprofile` reports aggregates over
  repeated runs. Work submitted by MPS and MPSGraph is not captured yet
  ([#842](https://github.com/JuliaGPU/Metal.jl/pull/842)).
- New device functionality: Metal 4 tensor operations (`MtlInlineTensor`,
  `TensorOpsMatmul2D`), a typed `MtlSimdgroupMatrix`, SIMD- and quad-group shuffle, ballot
  and vote intrinsics, and dynamic memory allocation in kernels, which lets code such as
  `a .= 1` on an `MtlArray{Bool}` compile
  ([#780](https://github.com/JuliaGPU/Metal.jl/pull/780),
  [#741](https://github.com/JuliaGPU/Metal.jl/pull/741),
  [#781](https://github.com/JuliaGPU/Metal.jl/pull/781)).
- `Metal.code_air` and `@device_code_air` show a kernel's IR after lowering to AIR
  ([#804](https://github.com/JuliaGPU/Metal.jl/pull/804)), and `@metal opt_level=n` sets
  a kernel's optimization level.
- `unsafe_wrap(MtlArray, pointer(a), dims)` creates a multi-dimensional `MtlArray` that
  shares memory with `a` ([#814](https://github.com/JuliaGPU/Metal.jl/pull/814)).
- Experimental support for paravirtualized GPUs in macOS 15 and later virtual machines
  ([#789](https://github.com/JuliaGPU/Metal.jl/pull/789)).
- Synchronization yields to other Julia tasks instead of blocking the thread, which avoids
  deadlocks with Metal callbacks that need the main thread, and is faster: a small kernel
  followed by `synchronize()` takes 149 µs instead of 359 µs
  ([#783](https://github.com/JuliaGPU/Metal.jl/pull/783)). Kernel launches have less
  overhead ([#843](https://github.com/JuliaGPU/Metal.jl/pull/843)).
- Julia's garbage collector runs when Metal's allocations exceed 75% of the recommended
  working set. Before, allocating many `MtlArray`s could fill memory until the system
  started paging and froze ([#852](https://github.com/JuliaGPU/Metal.jl/pull/852)).
- Copies of 32 MiB or more between shared-storage `MtlArray`s use a GPU blit: 2.8× faster
  at 64 MB and 3.6× at 1 GB on an M2 Max
  ([#716](https://github.com/JuliaGPU/Metal.jl/pull/716)).
- Shorter time to first kernel: a script running `@metal identity(nothing)` took 1.6 s
  instead of 2.7 s ([#747](https://github.com/JuliaGPU/Metal.jl/pull/747)).
- `mtl` also converts `Float64` inside element types, e.g. an array of `SVector{2,Float64}`
  becomes an `MtlArray` of `SVector{2,Float32}`; before, it threw an error
  ([#748](https://github.com/JuliaGPU/Metal.jl/pull/748)).

*Bug fixes*:

- Code that failed to compile in kernels: `ComplexF32` division (now using Smith's
  algorithm) and powers ([#762](https://github.com/JuliaGPU/Metal.jl/pull/762)), and
  atomic compare-and-exchange, which failed shader validation on macOS 26
  ([#794](https://github.com/JuliaGPU/Metal.jl/pull/794)).
- Reinterpreting a view whose offset is not a multiple of the new element size used a
  wrong offset ([#764](https://github.com/JuliaGPU/Metal.jl/pull/764)).
- Reductions of element types that can't use SIMD shuffles, such as `Complex{Int64}`,
  could access threadgroup memory out of bounds.
- Command-buffer completion handlers no longer run Julia code on Metal's threads, where it
  could crash ([#845](https://github.com/JuliaGPU/Metal.jl/pull/845)).

### v1.10.3 (August 2026)

- Fixed data races when Metal.jl is used from several threads
  ([#914](https://github.com/JuliaGPU/Metal.jl/pull/914)).
- The `precompile` preference turns off Metal.jl's precompilation workload, for faster
  installation ([#915](https://github.com/JuliaGPU/Metal.jl/pull/915)).

### v1.10.2 (August 2026)

- Native reductions with an operator that widens the element type, and native matrix
  multiplication of mixed element types such as `SVector{2,Float32}` and `Float32`, failed
  to compile ([#907](https://github.com/JuliaGPU/Metal.jl/issues/907),
  [#912](https://github.com/JuliaGPU/Metal.jl/pull/912)).

### v1.10.1 (August 2026)

Requires GPUCompiler 2.1.

- MPSGraph operations (matrix multiplication, reductions, sorting, FFTs, ...) are submitted
  without waiting for them to finish. 200 chained multiplications of 32×32 matrices take
  7.8 ms instead of 77 ms ([#872](https://github.com/JuliaGPU/Metal.jl/pull/872)).
- A failed command buffer, including one submitted by MPS, makes the next `synchronize`
  throw a `Metal.CommandBufferError`; such failures were only logged before
  ([#873](https://github.com/JuliaGPU/Metal.jl/pull/873)).
- `atomic_thread_fence` issues a memory fence in kernels (macOS 15 and later). The
  low-level atomic operations take a memory order (Metal 4.1), so KernelAbstractions'
  `@atomic` works on Metal 4.1 devices
  ([#875](https://github.com/JuliaGPU/Metal.jl/pull/875),
  [#889](https://github.com/JuliaGPU/Metal.jl/pull/889)).
- `mapreducedim!`, and so `sum!` and similar functions, returned a reshaped array instead
  of the output array ([#900](https://github.com/JuliaGPU/Metal.jl/pull/900)).

## v1.9 (October 2025)

Kernels can generate random numbers with `rand`, `randn` and `randexp`, and the indexing
intrinsics have dimension-less versions that return all three dimensions. Requires
GPUCompiler 1.7.1. Like v1.8.2, this release supports Julia 1.12.

*New features*:

- Random numbers can be generated in kernels: `rand`, `randn` and `randexp` use a
  Philox2x32 generator that is seeded automatically at every launch, and `Random.seed!`
  reseeds it from device code ([#657](https://github.com/JuliaGPU/Metal.jl/pull/657)).
- The indexing intrinsics have versions without a dimension suffix, e.g.
  `thread_position_in_grid()` and `threads_per_threadgroup()`, which return a named tuple
  with `x`, `y` and `z` fields. The `_1d`, `_2d` and `_3d` versions remain but are
  implemented on top of the 3-D intrinsics, so mixing them in one kernel compiles again
  ([#638](https://github.com/JuliaGPU/Metal.jl/issues/638)), and `_1d` intrinsics no
  longer fail under shader validation in kernels launched with a multi-dimensional grid
  ([#672](https://github.com/JuliaGPU/Metal.jl/pull/672)).

*Minor changes*:

- `rand` and `randn` (and their in-place versions) use MPS's generator for arrays of any
  size and offset, for the element types it supports. Before, arrays whose size or offset in
  bytes was not a multiple of 4 used GPUArrays' generator
  ([#349](https://github.com/JuliaGPU/Metal.jl/issues/349)).

### v1.9.3 (March 2026)

- Reductions into a reshaped view of an `MtlArray` threw a `MethodError` for
  `device(::ReshapedArray)` ([#756](https://github.com/JuliaGPU/Metal.jl/issues/756)).
- `SpecialFunctions.erf` and `erfc` work in kernels for `Float16` arguments, computing in
  `Float32`.

### v1.9.2 (January 2026)

- Broadcasting over arrays with more than `typemax(UInt32)` elements, or with 2-D and 3-D
  dimensions close to that size, computed wrong results
  ([#728](https://github.com/JuliaGPU/Metal.jl/pull/728)).
- Passing an invalid storage mode, e.g. `MtlArray{Int,1,2}(undef, 2)`, throws an error
  instead of aborting the Julia process
  ([#732](https://github.com/JuliaGPU/Metal.jl/issues/732)).

### v1.9.1 (December 2025)

- Copies between `MtlArray`s larger than 4 GiB silently left the data beyond 4 GiB
  unchanged, which also affected uploading large arrays with `MtlArray(x)`. Such copies
  are now split into chunks ([#710](https://github.com/JuliaGPU/Metal.jl/issues/710)).
- Reductions could fail to launch their second kernel because it was launched with more
  threads than it supports ([#616](https://github.com/JuliaGPU/Metal.jl/issues/616)).
- `rand(1:n)` with an `Int64` range failed to compile in kernels.

## v1.8 (September 2025)

Metal.jl supports macOS 26 (Tahoe), with the low-level wrappers updated to its SDK.
`MtlArray`s backed by managed storage are no longer supported.

*Technically breaking changes*:

- `MtlArray`s with `Metal.ManagedStorage` are no longer supported: copies to and from
  them no longer synchronize the CPU and GPU copies of the data, wrapping a managed
  buffer in an `MtlArray` warns, and the `default_storage` preference no longer accepts
  `"managed"`. All Apple silicon GPUs have unified memory, so use `SharedStorage` instead
  ([#649](https://github.com/JuliaGPU/Metal.jl/pull/649)). The `MTL` wrappers still
  support managed buffers.

*New features*:

- Faster reductions with many outputs and few elements per output, e.g. `sum(x; dims=3)`
  of a large array with a short third dimension.
- `simd_shuffle_and_fill_up` and `simd_shuffle_and_fill_down` intrinsics
  ([#555](https://github.com/JuliaGPU/Metal.jl/pull/555)).
- `MPSGraphs.compile` compiles an `MPSGraph` into an executable, and `MPSGraphs.serialize`
  writes it to a package that can be inspected in Xcode
  ([#624](https://github.com/JuliaGPU/Metal.jl/pull/624)).

*Bug fixes*:

- `transpose!` of an `MtlMatrix` with a zero-length dimension caused a Metal error
  ([#656](https://github.com/JuliaGPU/Metal.jl/issues/656)).
- `Metal.versioninfo()` reported 0 GPU cores on Julia 1.12.

### v1.8.2 (October 2025)

- Support for Julia 1.12 ([#576](https://github.com/JuliaGPU/Metal.jl/pull/576)).
- `KernelAbstractions.allocate` with a `MetalBackend` is type stable.
- Compatible with GPUToolbox 1 and BFloat16s 0.6.

### v1.8.1 (September 2025)

- Reductions that used the serial reduction kernel added in v1.8.0 returned wrong results,
  e.g. `sum(x; dims=3)` of a 10000×1×1 array
  ([#661](https://github.com/JuliaGPU/Metal.jl/issues/661)).

## v1.7 (July 2025)

*Technically breaking changes*:

- `Metal.atomic_fetch_op_explicit` returns the old value instead of the new one, like
  Metal's `atomic_fetch_add_explicit` and the other fetch-and-modify atomics. Atomix.jl
  relies on this ([#640](https://github.com/JuliaGPU/Metal.jl/pull/640)).

*New features*:

- KernelAbstractions' unified memory: `KA.allocate`, `KA.zeros` and `KA.ones` accept
  `unified=true` to allocate `SharedStorage` arrays, and `KA.supports_unified` returns
  `true` for `MetalBackend` ([#630](https://github.com/JuliaGPU/Metal.jl/pull/630)).
  Requires KernelAbstractions 0.9.38.
- `Metal.versioninfo()` reports the number of GPU cores
  ([#626](https://github.com/JuliaGPU/Metal.jl/pull/626)).

## v1.6 (May 2025)

Metal.jl now wraps Apple's MPSGraph framework and uses it for matrix multiplication, which
avoids the NaNs that MPS's matrix multiplication can produce on M1 and M2 GPUs. The
low-level wrappers of the Metal, MPS and MPSGraph frameworks are generated from Apple's
headers.

*Technically breaking changes*:

- The low-level wrappers in `MTL` and `MPS` are generated from the system headers
  ([#526](https://github.com/JuliaGPU/Metal.jl/pull/526)). Some properties that are
  methods in Objective-C became functions; for example, use `contents(buf)` instead of
  `buf.contents` for an `MTLBuffer`. Properties that the running macOS doesn't provide are
  not available ([#527](https://github.com/JuliaGPU/Metal.jl/pull/527)).
- `unsafe_wrap(Array{T}, A::MtlArray)` with a `T` other than `eltype(A)` throws a
  `MethodError` instead of returning a wrongly typed array.

*New features*:

- Initial support for MPSGraph in the `MPSGraphs` submodule
  ([#566](https://github.com/JuliaGPU/Metal.jl/pull/566)). Matrix-matrix and
  matrix-vector multiplication (`*`, `mul!`) use MPSGraph, which fixes NaNs in large
  products on M1 and M2 ([#381](https://github.com/JuliaGPU/Metal.jl/issues/381)).
  Small matrix-matrix products still use MPS when that is faster: integer matrices up to
  2000×2000, and on M3 and newer, floating-point matrices up to 6000×6000
  ([#580](https://github.com/JuliaGPU/Metal.jl/pull/580)). Arrays with an offset (views)
  use MPS. The scoped value `Metal.matmul_alg` (`:auto`, `:MPS`, `:MPSGraph` or
  `:GPUArrays`) selects an implementation.
- `x^n` with a `Float32` or `Float16` base and an integer exponent works in kernels;
  before, it used double precision and failed to compile
  ([#552](https://github.com/JuliaGPU/Metal.jl/issues/552)).
- More of Julia's math functions map to Metal intrinsics in kernels: `clamp`, `sign`,
  two-argument `atan`, three-argument `min` and `max`, `tanpi`, and for integers
  `leading_zeros`, `trailing_zeros` and `count_ones`. Two-argument `min` and `max` use
  Metal's intrinsics too. `Metal.nextafter` is new.
- `rand!` and `randn!` of a CPU array with Metal's MPS generator write directly into the
  array, without an extra copy, when its memory is page-aligned and a multiple of the page
  size.
- When a command buffer fails, its error is printed instead of being ignored
  ([#510](https://github.com/JuliaGPU/Metal.jl/issues/510)).

*Bug fixes*:

- Converting `π` and `ℯ` to `Float32` and `Float16` in kernels, e.g. in `x < pi`, failed
  to compile ([#551](https://github.com/JuliaGPU/Metal.jl/issues/551)).
- `sincos` of `Float16` failed to compile in kernels
  ([#530](https://github.com/JuliaGPU/Metal.jl/issues/530)).
- `SpecialFunctions.erf(::Float32)` returned wrong results in kernels for arguments with
  absolute value below 0.84375.
- `rand!` and `randn!` of a CPU array with Metal's MPS generator could copy the numbers
  before the GPU had finished generating them.
- `findall` returns an array with the storage mode of its input instead of the default
  storage mode ([#578](https://github.com/JuliaGPU/Metal.jl/issues/578)), and
  `findall(in(collection), A)` is no longer ambiguous.
- `Metal.@capture` and `Metal.@profile` synchronize before the trace ends, so it contains
  all the captured work.

*Minor changes*:

- BFloat16s.jl is a regular dependency instead of a package extension, so `BFloat16` MPS
  support is always available on macOS 14 and later.

### v1.6.4 (July 2025)

- Allocating and freeing arrays no longer emits OS signposts, which slowed down code
  doing many small allocations: in the example from
  [#621](https://github.com/JuliaGPU/Metal.jl/issues/621), from 4.9 s to 0.73 s.
- Atomic load, store, exchange and compare-and-exchange support `Float32` values in
  threadgroup memory ([#636](https://github.com/JuliaGPU/Metal.jl/pull/636)).

### v1.6.3 (July 2025)

- Metal.jl no longer warns that it hasn't been tested on macOS 26.
- Copying from an `MtlArray` with `ManagedStorage` to the CPU did not synchronize the
  buffer first, and could return stale data.

### v1.6.2 (June 2025)

- KernelAbstractions' `@synchronize` makes writes to device memory visible to the other
  threads in the workgroup, not just writes to threadgroup memory, as KernelAbstractions
  specifies ([#608](https://github.com/JuliaGPU/Metal.jl/issues/608)).
  `threadgroup_barrier` and `simdgroup_barrier` accept combined flags such as
  `MemoryFlagDevice | MemoryFlagThreadGroup`.
- Broadcasting arrays of different dimensionality and storage modes, e.g. a `SharedStorage`
  matrix with a `PrivateStorage` vector, failed with "conflicting broadcast rules
  defined" ([#605](https://github.com/JuliaGPU/Metal.jl/pull/605)).
- `Metal.metal_support()`, `Metal.air_support()` and `Metal.metallib_support()`
  recognize macOS 26.
- `MTL.dispatchThreads!` wraps the encoder method of the same name.

### v1.6.1 (June 2025)

- `KernelAbstractions.functional(MetalBackend())` is defined
  ([#598](https://github.com/JuliaGPU/Metal.jl/pull/598)).
- `findall` of an empty `MtlArray{Bool}` threw an error.
- Fixed errors with Julia built with the macOS 26 SDK.

## v1.5 (January 2025)

GPUArrays.jl 11 implements its array operations with KernelAbstractions.jl, which
Metal.jl now uses for kernels such as broadcasting and `fill!`
([#461](https://github.com/JuliaGPU/Metal.jl/pull/461)). Requires GPUArrays 11.1.

*Technically breaking changes*:

- `code_agx` and `@device_code_agx` have been removed: they did not support M3 and newer
  GPUs, and needed a heavy Python dependency that conflicted with PythonCall.jl
  ([#512](https://github.com/JuliaGPU/Metal.jl/pull/512)).

*New features*:

- Copies between CPU arrays and `SharedStorage` `MtlArray`s, and between two
  `SharedStorage` arrays, use a CPU `memcpy` instead of encoding a Metal blit command,
  avoiding its overhead ([#445](https://github.com/JuliaGPU/Metal.jl/pull/445)).
- `MTL.is_m4(dev)` returns whether a device is an M4 GPU, like the existing `is_m1`,
  `is_m2` and `is_m3`.
- Low-level wrappers for `MPSNDArray` in the `MPS` submodule
  ([#499](https://github.com/JuliaGPU/Metal.jl/pull/499)).
- When compilation fails, the error message lists more intermediate files to attach to a
  bug report.

*Bug fixes*:

- KernelAbstractions' `@index(Global, Linear)` returned the index along the first
  dimension instead of the linear index for multi-dimensional `ndrange`s
  ([#466](https://github.com/JuliaGPU/Metal.jl/issues/466)).
- `unsafe_wrap(Array, A)` of a view ignored the view's offset
  ([#451](https://github.com/JuliaGPU/Metal.jl/issues/451)).
- Some kernels with `phi` nodes failed to compile
  ([#488](https://github.com/JuliaGPU/Metal.jl/issues/488)).

*Minor changes*:

- The `MTL` and `MPS` structs and enums are generated from Apple's headers.

### v1.5.1 (January 2025)

- `MtlArray` allocations go through GPUArrays' allocation cache, so `GPUArrays.@cached`
  works with Metal.jl. Requires GPUArrays 11.2.1.
- `propertynames` of the Objective-C wrappers lists only the properties available on the
  running macOS version. Requires ObjectiveC 3.2.

## v1.4 (October 2024)

Random numbers can now come from Metal Performance Shaders, which `Metal.rand` and
`Metal.randn` use by default where possible.

*New features*:

- Wrappers for MPS's random number generators (`MPSMatrixRandom`), exposed as `MPS.RNG`
  with `MPS.default_rng()`. `Metal.rand`, `Metal.randn`, `rand!` and `randn!` use it for
  `Float32` and integer element types (normal numbers only for `Float32`), and fall back to
  GPUArrays' generator otherwise. MPS requires the byte offset and byte size of the
  destination array to be a multiple of 4; arrays that don't meet that use GPUArrays'
  generator too. `Metal.seed!` seeds both generators, and `Metal.rand()` and
  `Metal.randn()` without dimensions return a scalar
  ([#321](https://github.com/JuliaGPU/Metal.jl/pull/321)).
- `mtlfunction` and `@metal` accept the `macos`, `air` and `metal` keywords to override the
  macOS, AIR bitcode and Metal language versions a kernel is compiled for
  ([#430](https://github.com/JuliaGPU/Metal.jl/pull/430)).

*Bug fixes*:

- `@metal threads=... groups=...` with a tuple of mixed integer types, e.g.
  `threads=(Int64(1), Int32(1))`, threw a `MethodError`
  ([#424](https://github.com/JuliaGPU/Metal.jl/issues/424)).
- `lu` returned its factors in private memory regardless of the input's storage mode; they
  now have the storage mode of the input.

*Minor changes*:

- `lu` of a matrix in shared or managed memory reads the pivots and the status through
  unified memory instead of copying them back from the GPU.
- `Metal.versioninfo()` reports the versions of more of Metal.jl's dependencies.

### v1.4.2 (October 2024)

- Metal.jl failed to precompile on non-Apple platforms because it queried the page size at
  load time ([#457](https://github.com/JuliaGPU/Metal.jl/issues/457)).
- `Metal.functional()` returned `true` on macOS systems without a supported GPU, such as CI
  virtual machines. It now requires a GPU of the Apple7 and Metal3 families (M1 or newer)
  ([#458](https://github.com/JuliaGPU/Metal.jl/issues/458)).

### v1.4.1 (October 2024)

- Loading BFloat16s.jl next to Metal.jl on a non-Apple platform made the `BFloat16sExt`
  extension fail to precompile ([#453](https://github.com/JuliaGPU/Metal.jl/issues/453)).

## v1.3 (August 2024)

Metal.jl requires Julia 1.10 or later. This release also cleans up what `using Metal`
brings into scope: the contents of the `MTL` wrapper module are no longer re-exported, and
the storage modes are renamed.

*Technically breaking changes*:

- The storage modes `Shared`, `Managed` and `Private` are renamed to
  `Metal.SharedStorage`, `Metal.ManagedStorage` and `Metal.PrivateStorage`, and are no
  longer exported. Write e.g. `mtl(x; storage=Metal.SharedStorage)` or
  `MtlArray{Float32,2,Metal.SharedStorage}`. The values of the `default_storage`
  preference are now lower case: `"private"`, `"shared"` or `"managed"`
  ([#392](https://github.com/JuliaGPU/Metal.jl/pull/392)).
- `using Metal` no longer brings the names exported by the `MTL` module into scope (e.g.
  `MTLDevice`, `MTLBuffer`, `MTLCommandBuffer`, `devices`, `macos_version`,
  `supports_family`). Qualify them as `Metal.devices()`, `Metal.macos_version()` or
  `MTL.MTLDevice` ([#392](https://github.com/JuliaGPU/Metal.jl/pull/392)).
- `MPS.topk`, `MPS.topk!`, `MPS.blur`, `MPS.gaussianblur` and `MPS.boxblur` are no longer
  exported from `MPS` and are documented as experimental
  ([#400](https://github.com/JuliaGPU/Metal.jl/pull/400)).
- Julia 1.8 and 1.9 are no longer supported.

*New features*:

- `expm1` of `Float32` values, and `SpecialFunctions.erfinv` of `Float32` values with
  SpecialFunctions.jl loaded, can be used in kernels.

*Bug fixes*:

- `Metal.code_agx` and `@device_code_agx` failed on macOS 15
  ([#388](https://github.com/JuliaGPU/Metal.jl/issues/388)).

## v1.2 (July 2024)

Metal.jl now refuses to initialize on macOS versions older than 13, and has initial support
for macOS 15 (Sequoia).

*Technically breaking changes*:

- Metal.jl reports an error and is not functional on macOS 12 and older, instead of failing
  later during compilation. macOS 13 has been the documented minimum since before 1.0
  ([#375](https://github.com/JuliaGPU/Metal.jl/pull/375)).
- `SimpleVersion`, `@sv_str` and `AS` are no longer exported, and the exports of
  functions that did not exist (`contents`, `handle`, `set_bytes!`, `set_buffers!`,
  `dispatchThreads!`) were removed.
- The `commit!` and `commitAndContinue!` methods that take a do-block return the value of
  the block instead of the command buffer
  ([#345](https://github.com/JuliaGPU/Metal.jl/pull/345)).

*New features*:

- `accumulate`, `cumsum`, `cumprod` and friends are implemented for `MtlArray`s
  ([#377](https://github.com/JuliaGPU/Metal.jl/pull/377)), as is `findall`
  ([#382](https://github.com/JuliaGPU/Metal.jl/pull/382)).
- `sqrt` of complex numbers can be used in kernels
  ([#364](https://github.com/JuliaGPU/Metal.jl/issues/364)).
- Wrappers for `MPSMatrixSoftMax` and `MPSMatrixLogSoftMax`, and an `MPSMatrix`
  constructor that takes an `MtlVector`
  ([#333](https://github.com/JuliaGPU/Metal.jl/pull/333)).
- Initial support for macOS 15, including reading the metallib files it generates
  ([#365](https://github.com/JuliaGPU/Metal.jl/pull/365),
  [#367](https://github.com/JuliaGPU/Metal.jl/pull/367)).

*Bug fixes*:

- Indexing a `Base.ReshapedArray` in a kernel failed to compile with "unsupported use of
  i128 value" ([#332](https://github.com/JuliaGPU/Metal.jl/issues/332)).
- `reshape` and `reinterpret` of an `MtlDeviceArray` inside a kernel failed.
- `reshape` and other derived arrays of an `MtlArray` were not type-stable.
- Under Rosetta 2, Metal.jl segfaulted in Objective-C calls; this is fixed by ObjectiveC.jl
  3, although not everything works under Rosetta
  ([#338](https://github.com/JuliaGPU/Metal.jl/issues/338)).
- Kernels failed to compile with GPUCompiler 0.26.5 and LLVM.jl 7.1
  ([#350](https://github.com/JuliaGPU/Metal.jl/issues/350)).
- KernelAbstractions' `copyto!` between two `MtlArray`s threw an `UndefVarError`
  ([#336](https://github.com/JuliaGPU/Metal.jl/issues/336)).

*Minor changes*:

- The Metal Performance Shaders wrappers (matrix multiplication, `lu`, etc.) run in their
  own autorelease pool, so their Objective-C objects are freed without the caller having to
  manage memory ([#344](https://github.com/JuliaGPU/Metal.jl/pull/344)).
- The public API now has docstrings.
- Supports LLVM.jl 8 and ObjectiveC.jl 3.

*Deprecations*:

- `Metal.current_device()` is deprecated in favor of `Metal.device()`
  ([#366](https://github.com/JuliaGPU/Metal.jl/pull/366)).

## v1.1 (April 2024)

Arrays in shared memory can be accessed directly from the CPU, the default storage mode can
be configured, and CPU `Array`s can be wrapped as `MtlArray`s without copying. Metal
libraries are now generated in Julia instead of with the `Metal_LLVM_Tools_jll` tools, and
Julia 1.11 is supported.

*Technically breaking changes*:

- The storage-mode parameter of `MtlArray` is now one of the types `Shared`, `Managed` or
  `Private` instead of a `MTLResourceOptions` value, so arrays print as e.g.
  `MtlVector{Int64, Private}` ([#305](https://github.com/JuliaGPU/Metal.jl/pull/305)).
  Code that spelled out `Metal.MTL.MTLResourceStorageModePrivate` must use `Private`.
- `mtl` only converts `Float64` (and `ComplexF64`) to `Float32` (and `ComplexF32`). Other
  floating-point types such as `BigFloat` are no longer converted, and `ComplexF16` is no
  longer promoted to `ComplexF32`. The `mtl[1, 2, 3]` array literal syntax is removed
  ([#290](https://github.com/JuliaGPU/Metal.jl/pull/290),
  [#296](https://github.com/JuliaGPU/Metal.jl/pull/296)).
- Constructing an `MtlArray` with `Int128` or `UInt128` elements throws an error, as Metal
  does not support them ([#287](https://github.com/JuliaGPU/Metal.jl/issues/287)).
- The internal `Metal.MtlPointer` type is renamed to `Metal.MtlPtr`.

*New features*:

- Arrays in shared or managed memory can be read and written from the CPU: scalar
  indexing goes through unified memory, `pointer(a; storage=Shared)` returns a CPU pointer,
  and `unsafe_wrap(Array, a)` returns an `Array` backed by the same memory. `is_shared`,
  `is_managed` and `is_private` query an array's storage mode
  ([#305](https://github.com/JuliaGPU/Metal.jl/pull/305)).
- The `default_storage` preference (`"Private"`, `"Shared"` or `"Managed"`) sets the
  storage mode of arrays allocated without an explicit one.
- `unsafe_wrap(MtlArray{T,N}, a::Array)` creates an `MtlArray` that uses the memory of a
  page-aligned CPU array without copying it
  ([#320](https://github.com/JuliaGPU/Metal.jl/pull/320)). Copies
  between private `MtlArray`s and page-aligned CPU memory likewise avoid a staging copy.
- `resize!` of an `MtlVector` ([#279](https://github.com/JuliaGPU/Metal.jl/pull/279)).
- Initial support for textures (`MTLTexture`), with the MPS image filters
  `MPSImageGaussianBlur` and `MPSImageBox`
  ([#280](https://github.com/JuliaGPU/Metal.jl/pull/280)).
- MPS supports `BFloat16` matrices on macOS 14 and later when BFloat16s.jl is loaded.
- `lu!` accepts the `allowsingular` keyword on Julia 1.11.
- `Metal.@profile` traces include signposts. Code can add its own intervals with
  ObjectiveC.jl's `@signpost_interval`, and Metal.jl marks some of its own operations,
  such as allocations ([#300](https://github.com/JuliaGPU/Metal.jl/pull/300)).
- Support for Julia 1.11 ([#327](https://github.com/JuliaGPU/Metal.jl/pull/327)).

*Bug fixes*:

- Objective-C objects created by Metal.jl are released through autorelease pools, so
  programs no longer accumulate them
  ([#103](https://github.com/JuliaGPU/Metal.jl/issues/103)).
- Atomic operations on threadgroup memory failed to compile on M3 GPUs
  ([#282](https://github.com/JuliaGPU/Metal.jl/issues/282)).
- A Metal error rethrown by Metal.jl could be freed before it was displayed, crashing the
  session ([#301](https://github.com/JuliaGPU/Metal.jl/issues/301)).

*Minor changes*:

- Broadcasting over 2-D and 3-D arrays uses hardware 2-D and 3-D indices instead of integer
  divisions, making it up to 6× faster: copying a 16384×16384 `Float32` array went from
  31 GiB/s to 121 GiB/s on an M3 Pro
  ([#304](https://github.com/JuliaGPU/Metal.jl/pull/304)).
- Reductions no longer launch a redundant final kernel for large inputs
  ([#303](https://github.com/JuliaGPU/Metal.jl/pull/303)).
- Metal libraries (`.metallib` files) are now generated by Julia code, whose output closely
  matches that of Apple's compiler ([#284](https://github.com/JuliaGPU/Metal.jl/pull/284)).
- Requires ObjectiveC.jl 2 and GPUCompiler 0.26.

## v1.0 (January 2024)

Metal.jl 1.0 changes the profiling macros, preserves the storage mode of arrays when
broadcasting, and cuts the CPU overhead of kernel launches by more than half. It requires
GPUArrays 10 and Adapt 4, and officially supports macOS 13 (Ventura) and 14 (Sonoma) on
Julia 1.8 to 1.10.

*Breaking changes*:

- `Metal.@profile` now records an application trace with `xctrace`, which opens in
  Instruments, instead of a GPU frame capture. The frame capture functionality is now
  `Metal.@capture`, which still requires starting Julia with `METAL_CAPTURE_ENABLED=1`
  and produces a `.gputrace` for Xcode
  ([#267](https://github.com/JuliaGPU/Metal.jl/pull/267)).
- Broadcasting preserves the storage mode of its inputs: broadcasting over shared arrays
  returns a shared array. When inputs have different storage modes the result uses shared
  memory. Previously, results always used the default private storage
  ([#273](https://github.com/JuliaGPU/Metal.jl/pull/273)).
- `contents(::MTLBuffer)` is removed; convert the buffer (or an `MtlPointer`) to a CPU
  pointer with `convert(Ptr{T}, buf)` instead
  ([#268](https://github.com/JuliaGPU/Metal.jl/pull/268)).
- Requires GPUArrays 10 and Adapt 4.

*New features*:

- `@metal` accepts keyword arguments in the short form `@metal threads groups f(x)` when
  variables of the same name exist
  ([#269](https://github.com/JuliaGPU/Metal.jl/pull/269)).
- Support for Julia 1.10.

*Bug fixes*:

- `Metal.code_agx` could fail with an `ArgumentError` (seen on macOS 14.2) because it
  passed its output stream to the disassembler process
  ([#271](https://github.com/JuliaGPU/Metal.jl/pull/271)).

*Minor changes*:

- Kernel launches encode their arguments with generated code, which cuts the launch overhead
  from a median of 16.8 µs to 6.3 µs and the number of host allocations from 32 to 20
  ([#265](https://github.com/JuliaGPU/Metal.jl/pull/265)).

For releases before v1.0, see the
[GitHub releases](https://github.com/JuliaGPU/Metal.jl/releases).
