# What the scripts of this directory share, so that their suites are timed alike: the settings
# that they take from the environment, the first line of their output, the operands, and how
# the methods of a product are checked, warmed up, timed and reported.
#
# For a product and each of ROUNDS rounds, a script allocates the operands afresh (signed
# random values) and lists the methods to time on them as `name => f`, where `f()` starts the
# product without waiting for it. Then:
# - in the first round, `check` runs every method once and compares what it left with a
#   Float64 product on the CPU: the `relerr` of its row, NaN in the other rounds, when
#   `ENV["VERIFY"]` is 0, and for products of over 2^33 multiplications;
# - `time_methods` warms the methods up (`warm_up`), and times them in shuffled order
#   (`wall_ms`: the best of REPS samples of as many calls as take about 15 ms), each after
#   waiting for the machine to cool down if it has to (`cool_down`), and with the conditions
#   that it was timed in (`conditions`), which end its row;
# - `prune!` leaves the methods that were far behind in the first round out of the others.
using Metal, LinearAlgebra, Printf, Statistics, Random, BFloat16s
using ObjectiveC, ObjectiveC.Foundation
include(joinpath(@__DIR__, "shapes.jl"))

const REPS = parse(Int, get(ENV, "REPS", "5"))
const ROUNDS = parse(Int, get(ENV, "ROUNDS", "3"))
# the element type of the suites that run once per type
const T = eval(Symbol(get(ENV, "T", "Float32")))
const FILTER = get(ENV, "SHAPES", "")
const VERIFY = get(ENV, "VERIFY", "1") == "1"
const APPLE10 = Metal.gemm_tensor_family() >= 10

# the GPU, as `run.jl` has it in `info.txt` and every CSV in its first line
function device_info()
    dev = Metal.device()
    return "device=$(dev.name) arch=$(dev.architecture.name) cores=$(Metal.num_gpu_cores()) " *
           "family=$(Metal.gemm_tensor_family()) macos=$(Metal.macos_version())"
end

# the first line of a script's output; `extra` are settings of its own, as `name=value`
function header(suite, extra...)
    println(join(["# " * device_info(), "load=$(Sys.loadavg())", "suite=$suite", "T=$T",
                  "ROUNDS=$ROUNDS", "REPS=$REPS", extra...], ' '))
    flush(stdout)
end

# whether `ENV["SHAPES"]` selects the product with this label (any, when it isn't set)
selected(label) = isempty(FILTER) || occursin(FILTER, label)

# `MPSGraphs.matvecmul!` aborts the process on the M6 for `Float32` matrices with 65536 rows
matvec_aborts(::Type{E}, M) where {E} = APPLE10 && E === Float32 && M >= 65536

# signed values, whole ones for the integer types
random(::Type{E}, dims) where {E} =
    E <: Integer ? E.(rand(E <: Unsigned ? (0:6) : (-3:3), dims)) : E.(rand(Float32, dims) .- 0.5f0)

# The tile and the number of slices that `gemm_tensor!` runs an M×N×K product with, given the
# keywords `kw`: its rules select the tile sides and the slices that aren't given. `narrow`
# says that both inputs take at most 2 bytes per element, as `gemm_tensor!` tells its rules.
function tensor_plan(M, N, K, tA, narrow; kw...)
    p = Metal.gemm_tensor_plan(M, N, K; family = Metal.gemm_tensor_family(),
                               tier = Metal.gemm_tensor_tier(), cores = Metal.gemm_tensor_cores(),
                               narrow, trA = tA != 'N', kw...)
    return "$(p.tile[1])x$(p.tile[2])", p.slices
end

## conditions

# The conditions that a product is timed in: the thermal state of the machine and Low Power
# Mode, which both slow the GPU down. Every row has them as its last two columns, and nothing
# is timed while the thermal state is serious or critical.

# `NSProcessInfo.thermalState`, by name. Foundation keeps it up to date from a notification
# that it takes on a queue of its own, so this also changes in a process without a run loop.
function thermal_state()
    state = @objc [NSProcessInfo()::id{NSProcessInfo} thermalState]::NSInteger
    return get(("nominal", "fair", "serious", "critical"), state + 1, "unknown")
end

low_power() = @objc [NSProcessInfo()::id{NSProcessInfo} isLowPowerModeEnabled]::Bool

conditions() = (thermal_state(), low_power())

# The last two columns of a row that was timed since `before = conditions()`: the thermal
# state, as `fair→serious` when it changed meanwhile, and whether Low Power Mode was on at
# either end.
function conditions(before)
    (state0, low0), (state, low) = before, conditions()
    return state0 == state ? state : "$state0→$state", low0 || low
end

# Waits while the thermal state is serious or critical, when the system throttles the machine,
# and says for how long in a comment. The clocks of the GPU are down after that, so `busy`
# is then called to bring them back up, with what is timed next (see `keep_busy`). Low Power
# Mode doesn't pass by itself, so it is only recorded.
function cool_down(busy)
    hot() = thermal_state() in ("serious", "critical")
    hot() || return
    println("# paused at thermal state $(thermal_state())")
    flush(stdout)
    t0 = time()
    while hot()
        sleep(5)
    end
    println("# resumed after $(round(Int, time() - t0)) s at thermal state $(thermal_state())")
    flush(stdout)
    busy()
end

## timing

# as many calls of `f` as take about 15 ms (at most 64), which is what a sample times
function calls_per_sample(f)
    t1 = @elapsed (f(); Metal.synchronize())
    return clamp(round(Int, 0.015 / t1), 1, 64), t1
end

# The time of a call of `f` in ms, and the calls per sample: the best of REPS samples, each of
# `calls_per_sample` calls and a synchronization. A call that takes over half a second is
# timed once.
function wall_ms(f)
    f(); Metal.synchronize()
    nc, t1 = calls_per_sample(f)
    t1 > 0.5 && return t1 * 1e3, 1
    best = Inf
    for _ in 1:REPS
        t = @elapsed begin
            for _ in 1:nc; f(); end
            Metal.synchronize()
        end
        best = min(best, t)
    end
    return best / nc * 1e3, nc
end

# one call and a synchronization, median: the latency of an isolated quick product
function latency_ms(f)
    f(); Metal.synchronize()
    ts = map(1:50) do _
        @elapsed begin f(); Metal.synchronize() end
    end
    return median(ts) * 1e3, 1
end

# Keeps the GPU busy with `f` for 0.3 s, so that its clocks are up for what is timed next, in
# bursts of calls as the samples are: one call at a time leaves it mostly idle for quick
# products, which were then timed slower.
function keep_busy(f)
    t0 = time()
    try
        nc, = calls_per_sample(f)
        while time() - t0 < 0.3
            for _ in 1:nc; f(); end
            Metal.synchronize()
        end
    catch
    end
end

# compiles every method, then keeps the GPU busy with the first
function warm_up(meths)
    for (_, f) in meths
        try f() catch end
    end
    Metal.synchronize()
    isempty(meths) || keep_busy(last(first(meths)))
end

# Times the methods `meths` (`name => f`) of a product in shuffled order, but for those in
# `slow`, and returns the wall time of each by its name. `sample(f)` times one and returns a
# tuple that starts with its wall time in ms, and `emit(name, sample, err, conds)` prints its
# row, where `err` is what `errs` has for it (NaN if nothing) and `conds` are the last two
# columns (see `conditions`). A method that fails gets an `ERR,<tag(name)>,<product>,…`
# line with the error instead.
function time_methods(emit, meths; errs = Dict(), slow = (), sample = wall_ms, product = "", tag = string)
    warm_up(meths)
    times = Dict{Any, Float64}()
    for (name, f) in shuffle(meths)
        name in slow && continue
        try
            cool_down(() -> keep_busy(f))
            before = conditions()
            s = sample(f)
            times[name] = first(s)
            emit(name, s, get(errs, name, NaN), conditions(before))
        catch e
            println("ERR,", tag(name), ",", product, ",", replace(first(sprint(showerror, e), 200), '\n' => ' '))
        end
        flush(stdout)
    end
    return times
end

# the methods that are timed in every round: what the others are set against
const BASELINES = ("rule", "mpsgraph")

# After the first round, adds the methods that took over 3 times as long as the fastest one
# to `slow`, to leave them out of the other rounds. The baselines stay, and don't count as
# the fastest either: MPSGraph may be that much faster than everything else.
function prune!(slow, times)
    best = minimum((v for (k, v) in times if k ∉ BASELINES); init = Inf)
    for (k, v) in times
        k ∉ BASELINES && v > 3best && push!(slow, k)
    end
    return slow
end

## checking the results

opm(c, X) = c == 'N' ? X : transpose(X)

# whether the results of a product of `mults` multiplications are checked in round `rnd`
checked(rnd, mults) = VERIFY && rnd == 1 && mults <= 2^33

# `op(A)·op(B)` on the CPU, in Float64
reference(A, B, tA = 'N', tB = 'N') = opm(tA, Float64.(Array(A))) * opm(tB, Float64.(Array(B)))

function relerr(C, ref)
    Ch = Float64.(Array(C))
    all(isfinite, Ch) || return Inf
    return norm(Ch .- ref) / norm(ref)
end

# The error of every method of `meths` against `ref`, by its name: each is run once into `C`,
# after `reset()`. This is done before anything is timed, rather than each right before its
# timing: after the product on the CPU, the timings of quick products were up to several
# times slower (on an M2 Max, 39% of those under 0.5 ms differed by over 1.2x between rounds).
function check(meths, C, ref; reset = () -> nothing)
    errs = Dict{Any, Float64}()
    for (name, f) in meths
        try
            reset(); f(); Metal.synchronize()
            errs[name] = relerr(C, ref)
        catch
        end
    end
    return errs
end
