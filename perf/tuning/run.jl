# Runs the matmul tuning suites of this directory on this Mac: the tile and split sweeps
# (`tiles.jl`), the parameters of the matrix-vector kernels (`gemv.jl`), and the native kernels
# against MPSGraph (`auto.jl`). From a checkout of Metal.jl whose environment is instantiated:
#
#   julia perf/tuning/run.jl [SUITE...]
#
# or, from the REPL, `include("perf/tuning/run.jl"); tune()`. Leave the machine otherwise idle
# and on power while it runs; all of the suites take about an hour on an M2 Max. A run keeps
# the Mac from going to sleep by itself until it ends (see `keep_awake`). The timings end
# up in `out/`, one CSV per suite, and in `results.tar.gz` next to it, with `info.txt` (the
# GPU, the commit of Metal.jl, the version of Julia, when the run started, and whether the Mac
# was on its battery) and `run.log`
# (the status of each suite, when it started in UTC, how many seconds it took, and the
# conditions that it was timed in). A suite waits while the machine is too hot, see
# `conditions.jl`. The archive is brought up to date after every suite, so a run that is cut
# short leaves one too, and interrupting it (Ctrl-C) also keeps what the suite in progress had
# timed.

using Dates

const ROOT = normpath(joinpath(@__DIR__, "..", ".."))

# `name` is also that of the CSV, followed by the element type for the suites that run once
# per type (`typed`). `tune()` runs them all, but the `apple10` ones only on M5 and
# later GPUs, as earlier ones ignore relaxed precision, and the `optin` ones only when they
# are named: they take long for what they add to a run on one more GPU.
suite(name, script, arg; typed = true, apple10 = false, optin = false) =
    (; name, script, arg, typed, apple10, optin)
const SUITES = [
    suite("tiles-sweep", "tiles.jl", "sweep"),
    suite("tiles-trans", "tiles.jl", "trans"),
    suite("tiles-valid", "tiles.jl", "valid"),
    suite("tiles-types", "tiles.jl", "types"; typed = false, optin = true),
    suite("splits", "tiles.jl", "splits"),
    suite("tiles-joint", "tiles.jl", "joint"),
    suite("gemv-n", "gemv.jl", "n"),
    suite("gemv-t", "gemv.jl", "t"),
    suite("auto-squares", "auto.jl", "squares"),
    suite("auto-shapes", "auto.jl", "shapes"),
    suite("auto-trans", "auto.jl", "trans"),
    suite("auto-matvec", "auto.jl", "matvec"),
    suite("auto-fewcols", "auto.jl", "fewcols"),
    suite("auto-longk", "auto.jl", "longk"),
    suite("auto-mixed", "auto.jl", "mixed"; typed = false),
    suite("auto-relaxed", "auto.jl", "relaxed"; typed = false, apple10 = true),
    suite("auto-relaxedregion", "auto.jl", "relaxedregion"; typed = false, apple10 = true),
]

const DEVICE_INFO = """
    using Metal
    include(ARGS[1])
    dev = Metal.device()
    print("device=", dev.name, " arch=", dev.architecture.name, " cores=", Metal.num_gpu_cores(),
          " family=", Metal.gemm_tensor_family(), " macos=", Metal.macos_version(),
          " thermal=", thermal_state(), " low_power=", low_power())
    """

is_group(s, name) = startswith(s.name, name * "-")

stamp(t::DateTime) = Dates.format(t, dateformat"yyyy-mm-ddTHH:MM:SS") * "Z"

# Keeps the Mac from going to sleep by itself, for a run that takes an hour or two and that
# nobody needs to sit at: `caffeinate`, which is part of macOS, holds off idle sleep for as
# long as it runs. `tune` ends it when the run does, and it ends by itself if this process is
# gone before that (`-w`). It changes no setting. The display may still turn off, and a laptop
# still goes to sleep when its lid is closed. Returns the process, or `nothing` if it couldn't
# be started.
function keep_awake()
    caffeinate = Sys.which("caffeinate")
    caffeinate === nothing && return nothing
    return try
        run(`$caffeinate -i -w $(getpid())`; wait = false)
    catch
        nothing
    end
end

# what the Mac draws its power from, as `pmset` has it: `ac`, `battery`, or `unknown`
function power_source()
    m = try
        match(r"drawing from '([^']*)'", read(`pmset -g batt`, String))
    catch
        nothing
    end
    m === nothing && return "unknown"
    return m[1] == "AC Power" ? "ac" : m[1] == "Battery Power" ? "battery" :
           replace(lowercase(m[1]), ' ' => '-')
end

# the commit of the checkout that the suites run, marked when tracked files differ from it
function metal_commit()
    git(args...) = readchomp(pipeline(`git -C $ROOT $args`; stderr = devnull))
    try
        commit = git("rev-parse", "HEAD")
        return isempty(git("status", "--porcelain", "--untracked-files=no")) ? commit : commit * "-dirty"
    catch
        return "unknown"
    end
end

# The suites that `names` select on a GPU of Apple family `family`: for `nothing`, the default
# ones, which are those that apply to it and aren't opt-in. A name selects its suite whether
# or not it is one of those, the name of a group (`tiles`, `gemv`, `auto`) the default ones of
# the group, and `default` all of them, to run opt-in suites along with the rest.
function select_suites(names, family::Integer)
    isdefault(s) = !s.optin && (!s.apple10 || family >= 10)
    names === nothing && return filter(isdefault, SUITES)
    return filter(s -> any(n -> s.name == n || (isdefault(s) && (n == "default" || is_group(s, n))), names), SUITES)
end

function check_suites(names)
    for n in names
        n == "default" || any(s -> s.name == n || is_group(s, n), SUITES) ||
            throw(ArgumentError("unknown suite `$n`; choose from $(join((s.name for s in SUITES), ", ")), the groups tiles, gemv and auto, or default"))
    end
end

# The conditions that the rows of a suite's CSV were timed in (see `conditions.jl`): the
# thermal states, coolest first, whether any was in Low Power Mode, and the seconds that the
# suite waited for the machine to cool down.
function suite_conditions(csv)
    states = Set{String}(); low_power = false; paused = 0
    for line in eachline(csv)
        f = split(line, ',')
        if f[1] in ("S", "G", "M") && f[end] in ("true", "false")
            union!(states, split(f[end - 1], '→'))
            low_power |= f[end] == "true"
        elseif startswith(line, "# resumed after ")
            paused += something(tryparse(Int, split(line)[4]), 0)
        end
    end
    order = ("nominal", "fair", "serious", "critical", "unknown")
    return (; thermal = join(filter(in(states), order), '|'), low_power, paused)
end

# Packs `info.txt`, `run.log` and the CSVs of the suites `names` into `results.tar.gz` next to
# `outdir`, in place of the one that is there.
function pack(outdir, names)
    tarball = joinpath(dirname(outdir), "results.tar.gz")
    files = filter(f -> isfile(joinpath(outdir, f)), ["info.txt", "run.log", (names .* ".csv")...])
    # (written elsewhere first, so that a run that is killed meanwhile keeps the previous one)
    partial = tarball * ".partial"
    run(`tar czf $partial -C $(dirname(outdir)) $(joinpath.(basename(outdir), files))`)
    mv(partial, tarball; force = true)
    return tarball
end

# the suites that a log says have completed
finished(log) = Set(String(f[1]) for f in split.(eachline(log), ',') if length(f) >= 2 && f[2] == "ok")

"""
    tune(; suites=nothing, types=("Float32", "Float16"), rounds=nothing,
           outdir=joinpath(@__DIR__, "out"), resume=false, archive=true)

Run the tuning suites and return `(; outdir, archive, failed)`: where the CSVs are, the
archive of them (`results.tar.gz` next to `outdir`, or `nothing`), and the names of the
suites that failed or were interrupted.

`suites` are names from `SUITES`, or the groups `"tiles"`, `"gemv"` and `"auto"`; by default, all that
apply to the GPU but `"tiles-types"`, which only runs when it is named. `"default"` stands
for the default ones, to run it along with them: `suites = ["default", "tiles-types"]`.
`types` are the element types that the suites with one are run for, and
`rounds` the number of fresh allocations per shape (3 unless `ENV["ROUNDS"]` says otherwise).
With `resume`, the suites that an earlier run into `outdir` completed are skipped.

Every suite runs in a Julia process of its own, with this checkout of Metal.jl as its
project, so that one that fails or aborts (as MPSGraph does for some shapes) only loses its
own results. The processes inherit the environment, for the other variables that the scripts
read (`REPS`, `SHAPES`, `VERIFY`, `JOINT_MOST`).

The archive is brought up to date after every suite, so a run that is cut short leaves one of
the suites that it got to. Interrupting the run (Ctrl-C) stops it after packing what the suite
in progress had timed, which the log has as `interrupted`; `resume` runs that suite again.

The Mac is kept from going to sleep by itself until the run ends, however it ends (see
`keep_awake`).
"""
function tune(; suites = nothing, types = ("Float32", "Float16"), rounds = nothing,
              outdir = joinpath(@__DIR__, "out"), resume::Bool = false, archive::Bool = true)
    awake = keep_awake()
    try
        return run_suites(; suites, types, rounds, outdir, resume, archive, awake = awake !== nothing)
    finally
        awake === nothing || kill(awake)
    end
end

function run_suites(; suites, types, rounds, outdir, resume, archive, awake)
    suites isa Union{AbstractString, Symbol} && (suites = (suites,))
    if suites !== nothing
        suites = string.(collect(suites))
        check_suites(suites)
    end
    outdir = abspath(outdir)
    isdirpath(outdir) && (outdir = dirname(outdir))

    # (the binary this was called with, not whichever `julia` is first in the PATH)
    julia = `$(Base.julia_cmd()) --project=$ROOT --startup-file=no`
    info = try
        readchomp(`$julia -e $DEVICE_INFO $(joinpath(@__DIR__, "conditions.jl"))`)
    catch
        error("could not load Metal.jl from $ROOT; instantiate its environment first (`julia --project=$ROOT -e 'using Pkg; Pkg.instantiate()'`)")
    end
    family = parse(Int, match(r"family=(\d+)", info)[1])
    jobs = [(; s.script, s.arg, T, name = T === nothing ? s.name : "$(s.name)-$T")
            for s in select_suites(suites, family)
            for T in (s.typed ? string.(collect(types)) : [nothing])]

    mkpath(outdir)
    log = joinpath(outdir, "run.log")
    done = resume && isfile(log) ? finished(log) : Set{String}()
    resume || rm(log; force = true)
    power = power_source()
    info *= "\nmetal=$(metal_commit())\njulia=$VERSION\nstart=$(stamp(now(UTC)))\npower=$power\nawake=$awake"
    # (a resumed run adds its own, as it may be of another commit)
    open(io -> println(io, info), joinpath(outdir, "info.txt"), resume ? "a" : "w")
    println(info)
    occursin("low_power=true", info) &&
        println("Low Power Mode is on and slows the GPU down; the rows that are timed in it say so")
    power == "battery" && println("this Mac is on its battery; the timings are meant to be taken on power")
    println(awake ? "keeping the Mac awake until the run ends (`caffeinate -i`); a laptop still sleeps when " *
                    "its lid is closed" :
            "could not start `caffeinate`: keep the Mac from going to sleep while this runs")

    failed = String[]
    packed = String[]
    tarball = nothing
    interrupted = false
    for job in jobs
        csv = joinpath(outdir, job.name * ".csv")
        push!(packed, job.name)
        if job.name in done && isfile(csv)
            println("         ", job.name, " (done)")
            continue
        end
        println(Dates.format(now(), "HH:MM:SS"), " ", job.name)
        # (`tiles-joint` takes its products from the results of `splits`)
        env = Dict{String, String}("OUTDIR" => outdir)
        job.T === nothing || (env["T"] = job.T)
        rounds === nothing || (env["ROUNDS"] = string(rounds))
        cmd = addenv(`$julia $(joinpath(@__DIR__, job.script)) $(job.arg)`, env)
        t0 = time(); start = stamp(now(UTC))
        status = open(csv, "w") do io
            suite = run(pipeline(cmd; stdout = io, stderr = io); wait = false)
            try
                success(suite) ? "ok" : "failed"
            catch e
                e isa InterruptException || rethrow()
                # (the terminal interrupts the suite as well, but nothing else does)
                kill(suite)
                wait(suite)
                "interrupted"
            end
        end
        seen = suite_conditions(csv)
        open(log, "a") do io
            println(io, job.name, ",", status, ",", start, ",", round(time() - t0; digits = 1),
                    ",", seen.thermal, ",", seen.low_power, ",", seen.paused)
        end
        notes = String[]
        seen.thermal in ("", "nominal") || push!(notes, "thermal state $(seen.thermal)")
        seen.low_power && push!(notes, "Low Power Mode")
        seen.paused > 0 && push!(notes, "waited $(seen.paused) s to cool down")
        isempty(notes) || println("  (", join(notes, ", "), ")")
        if status != "ok"
            push!(failed, job.name)
            println("  ($status, see $csv)")
        end
        archive && (tarball = pack(outdir, packed))
        interrupted = status == "interrupted"
        interrupted && break
    end

    # (a run that had nothing left to do still packs what was there)
    archive && tarball === nothing && (tarball = pack(outdir, packed))
    println(interrupted ? "stopped: " : "done: ", something(tarball, outdir))
    return (; outdir, archive = tarball, failed)
end

if abspath(PROGRAM_FILE) == @__FILE__
    # (so that Ctrl-C reaches `tune` as an exception, as in the REPL, rather than ending Julia)
    Base.exit_on_sigint(false)
    tune(; suites = isempty(ARGS) ? nothing : ARGS)
end
