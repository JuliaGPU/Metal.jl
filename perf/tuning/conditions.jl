# The conditions that a suite is timed in, for the scripts of this directory: the thermal state
# of the machine and Low Power Mode, which both slow the GPU down. Every row has them as its
# last two columns, and nothing is timed while the thermal state is serious or critical.
using ObjectiveC, ObjectiveC.Foundation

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
# and says for how long in a comment. The clocks of the GPU are down after that, so `busy`,
# which runs what is timed next and waits for it, is then called for 0.3 s to bring them back
# up, as the scripts do before a round. Low Power Mode doesn't pass by itself, so it is only
# recorded.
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
    t0 = time()
    while time() - t0 < 0.3
        busy()
    end
end
