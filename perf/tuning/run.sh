#!/bin/bash
# Times the native GEMM's tiles, and the native kernels against MPSGraph, on this Mac.
# Leave the machine otherwise idle and on power while it runs. Results: results.tar.gz.
set -e
cd "$(dirname "$0")"
julia --project=. -e 'using Pkg; Pkg.add(url="https://github.com/JuliaGPU/Metal.jl", rev="tb/auto-native"); Pkg.add("BFloat16s")'
mkdir -p out
run() { local out=$1; shift; echo "$(date +%T) $out"; env "$@" > out/$out.csv 2>&1 || echo "  (failed, see out/$out.csv)"; }
for T in Float32 Float16; do
  for s in sweep trans valid; do run tiles-$s-$T T=$T julia --project=. tiles.jl $s; done
done
for T in Float32 Float16; do
  for s in squares shapes trans matvec fewcols longk; do run auto-$s-$T T=$T julia --project=. auto.jl $s; done
done
run auto-mixed julia --project=. auto.jl mixed
tar czf results.tar.gz out
echo "done: $(pwd)/results.tar.gz"
