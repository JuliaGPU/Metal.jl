# Matmul tuning

Metal.jl selects how to run a matrix product from rules that were fitted to timings on a
handful of Macs. These scripts take those timings, so that the rules can be checked and fitted
on other GPUs. They are not part of the benchmark suite in `perf/`.

| Suites | Script | What is timed | Rule it is for |
|---|---|---|---|
| `tiles-sweep`, `tiles-trans`, `tiles-valid` | `tiles.jl` | the tiles that `matmul2d` accepts, next to MPSGraph | `gemm_tensor_tiles` |
| `tiles-types` (only when named) | `tiles.jl` | the same tiles for `BFloat16`, `Int8` and mixed inputs, next to `Float32` and `Float16` | which of its two classes a type belongs in |
| `splits` | `tiles.jl` | the number of slices of a long contraction, next to MPSGraph | `gemm_tensor_splits` |
| `tiles-joint` | `tiles.jl` | tiles and numbers of slices together, next to MPSGraph, for the products that `splits` found the tensor kernel behind it for with any number of slices, so it needs the results of `splits` | both of them |
| `gemv-n`, `gemv-t` | `gemv.jl` | the launch parameters of the matrix-vector kernels, next to the GEMM kernels and MPSGraph | `gemv_config` |
| `auto-*` | `auto.jl` | `mul!` with the native kernels and with MPSGraph, for the products that the suites above don't time next to it, and for the quick ones | `mpsgraph_matmul_faster` |

The comment at the top of each script has the columns of what it prints.

## What a run records

Nothing is sent anywhere: a run only writes the files under [Results](#results), for you to
share. The timings in them are of products of random matrices. Next to those, they have this
about the machine:

- the name of the GPU (such as "Apple M2 Max"), its architecture, core count and family;
- the versions of macOS and of Julia;
- the commit of Metal.jl, marked `-dirty` when tracked files differ from it;
- when the run and each of its suites started (UTC), and how long each suite took;
- the thermal state and whether Low Power Mode was on, at the start and for every timing;
- whether the Mac was on its battery at the start, and whether the run kept it awake;
- the load average before each shape.

Neither the name of the host nor that of the user is recorded, with one exception: the CSV of
a suite that failed has the error and its stack trace, and the paths in it include your home
directory. `run.jl` says which suites failed, and so does `run.log`: look at their CSVs before
you share the results.

## Running

From the root of a checkout of Metal.jl, on a Mac whose GPU supports Metal 4 (macOS 26 or
later):

```sh
julia --project -e 'using Pkg; Pkg.instantiate()'
julia perf/tuning/run.jl
```

The commands here are all meant for the root of the checkout. `run.jl` itself finds the
checkout from where it is, so it can be started from any directory by its path.

Leave the machine otherwise idle and on power while it runs, with Low Power Mode off: other
work on the GPU, and its low-power states, change the timings. All of the suites take about an
hour on an M2 Max, and longer on smaller chips.

A run keeps the Mac awake by itself. `run.jl` starts `caffeinate -i`, the tool that macOS has
for this, which holds off the sleep of an idle Mac while it runs, and ends it when the run
ends, whether that is because it is done, it failed or you interrupted it. No setting is
changed, and nothing stays behind once the run is over. The display may still turn off, which
is fine. What it can't prevent is a laptop going to sleep when its lid is closed, so leave the
lid open.

A machine that gets hot is throttled, so a suite stops timing while the thermal state that
macOS reports is serious or critical, and continues by itself once it is back at fair or
nominal. `run.jl` says how long a suite waited for that.

`run.jl` takes the names of suites, or of the groups `tiles`, `gemv` and `auto`, to run only
those:

```sh
julia perf/tuning/run.jl splits gemv
```

`tiles-types` is the one suite that a run leaves out unless it is named: it takes about a
fifth of the time of all the others, and the two classes of element types have held up on
every Mac so far. `default` stands for the suites that run by default, to run it along with
them:

```sh
julia perf/tuning/run.jl default tiles-types
```

From the REPL, `tune` has more options, such as the element types, the number of rounds, and
resuming a run that was interrupted:

```julia
include("perf/tuning/run.jl")
tune(; suites = ["splits"], types = ["Float32"], rounds = 1)
tune(; resume = true)
```

Most suites run once for each of `Float32` and `Float16`; `types = ["BFloat16"]` runs them for
`BFloat16` instead.

Every suite runs in a process of its own, so one that fails only loses its own results;
`run.jl` says which did.

A run doesn't need to finish for its results to be of use. `results.tar.gz` is brought up to
date after every suite, so a run that is cut short still leaves an archive of the suites that
it got to. Ctrl-C stops a run and also packs what the suite in progress had timed;
`tune(; resume = true)` continues it later.

## Results

The timings end up in `perf/tuning/out/`, one CSV per suite and element type, and packed in
`perf/tuning/results.tar.gz`. With them are:

- `info.txt`: the GPU, the versions of macOS and Julia, the commit of Metal.jl, the thermal
  state and Low Power Mode at the start, when the run started, whether the Mac was on power
  or on its battery then (`power`), and whether the run kept it awake (`awake`);
- `run.log`: for each suite whether it completed (`ok`, `failed` or `interrupted`), when it
  started (UTC), how many seconds it took, the thermal states that its rows were timed in,
  whether any was timed in Low Power Mode, and how many seconds it waited for the machine to
  cool down.

Every row of a CSV ends with the thermal state that it was timed in (`fair→serious` when that
changed meanwhile) and whether Low Power Mode was on, so that such rows can be left out. The
CSVs also have the load average of the machine before each shape.
