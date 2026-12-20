using BenchmarkTools
using PipeChannels

const SUITE = BenchmarkGroup()

# Push `num_items` through `ch` with producer and consumer started with `@async`
# from one task, so both are pinned to the same thread and hand off by yielding
# to each other. Exercises the case where the other side can only make progress
# if the waiting side yields its thread.
function run_async_benchmark!(ch::AbstractChannel{Int}, num_items::Int)
    runner = Threads.@spawn begin
        producer = @async begin
            for i in 1:num_items
                put!(ch, i)
            end
            close(ch)
        end
        consumer = @async begin
            for _ in ch
                # discard
            end
        end
        wait(producer)
        wait(consumer)
    end
    wait(runner)
    return nothing
end

# Include individual benchmark files
include("pipechannel_benchmarks.jl")
include("channel_benchmarks.jl")
include("batch_benchmarks.jl")
