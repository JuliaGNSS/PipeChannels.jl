using Test
using PipeChannels

@testset "PipeChannels.jl" begin

    @testset "Basic Operations" begin
        ch = PipeChannel{Int}(16)

        @test isopen(ch)
        @test isempty(ch)
        @test !isready(ch)
        @test !isfull(ch)
        @test Base.n_avail(ch) == 0
        @test eltype(ch) == Int

        put!(ch, 42)
        @test !isempty(ch)
        @test isready(ch)
        @test Base.n_avail(ch) == 1

        val = take!(ch)
        @test val == 42
        @test isempty(ch)
        @test Base.n_avail(ch) == 0

        close(ch)
        @test !isopen(ch)
    end

    @testset "Multiple Values" begin
        ch = PipeChannel{Int}(16)

        for i in 1:10
            put!(ch, i)
        end
        @test Base.n_avail(ch) == 10

        for i in 1:10
            @test take!(ch) == i
        end
        @test isempty(ch)

        close(ch)
    end

    @testset "Fill to Capacity" begin
        capacity = 8
        ch = PipeChannel{Int}(capacity)

        # Fill the buffer
        for i in 1:capacity
            put!(ch, i)
        end
        @test isfull(ch)
        @test Base.n_avail(ch) == capacity

        # Drain it
        for i in 1:capacity
            @test take!(ch) == i
        end
        @test isempty(ch)
        @test !isfull(ch)

        close(ch)
    end

    @testset "Iteration" begin
        ch = PipeChannel{Int}(16)

        for i in 1:5
            put!(ch, i)
        end
        close(ch)

        collected = collect(ch)
        @test collected == [1, 2, 3, 4, 5]
    end

    @testset "Closed Channel Throws" begin
        ch = PipeChannel{Int}(16)
        close(ch)

        @test_throws InvalidStateException put!(ch, 1)
        @test_throws InvalidStateException take!(ch)
    end

    @testset "Take from Closed with Data" begin
        ch = PipeChannel{Int}(16)
        put!(ch, 1)
        put!(ch, 2)
        close(ch)

        # Should still be able to take existing data
        @test take!(ch) == 1
        @test take!(ch) == 2

        # Now should throw
        @test_throws InvalidStateException take!(ch)
    end

    @testset "eltype" begin
        @test eltype(PipeChannel{Int}) == Int
        @test eltype(PipeChannel{String}) == String
        @test eltype(PipeChannel{ComplexF64}) == ComplexF64

        ch = PipeChannel{Float32}(8)
        @test eltype(ch) == Float32
        close(ch)
    end

    @testset "Capacity Validation" begin
        @test_throws ArgumentError PipeChannel{Int}(0)
        @test_throws ArgumentError PipeChannel{Int}(-1)

        # Capacity 1 should work
        ch = PipeChannel{Int}(1)
        put!(ch, 42)
        @test take!(ch) == 42
        close(ch)
    end

    @testset "wait Function" begin
        ch = PipeChannel{Int}(16)

        # Start a task that will put data after a short delay
        task = @async begin
            sleep(0.01)
            put!(ch, 42)
        end

        # wait should return once data is available
        wait(ch)
        @test isready(ch)
        @test take!(ch) == 42

        wait(task)
        close(ch)
    end

    @testset "wait on Closed Empty Channel Throws" begin
        ch = PipeChannel{Int}(16)
        close(ch)

        @test_throws InvalidStateException wait(ch)
    end

    @testset "bind Task Success" begin
        ch = PipeChannel{Int}(16)

        task = @async begin
            for i in 1:5
                put!(ch, i)
            end
            close(ch)
        end
        bind(ch, task)

        collected = collect(ch)
        @test collected == [1, 2, 3, 4, 5]
        @test !isopen(ch)
    end

    @testset "bind Task Failure" begin
        ch = PipeChannel{Int}(16)

        task = @async begin
            put!(ch, 1)
            error("Task failed!")
        end
        bind(ch, task)

        # First value should be available
        @test take!(ch) == 1

        # Give the async task time to fail and close the channel
        sleep(0.1)

        # Subsequent operations should throw TaskFailedException
        @test_throws TaskFailedException take!(ch)
    end

    @testset "Threaded Producer-Consumer" begin
        if Threads.nthreads() >= 2
            ch = PipeChannel{Int}(64)
            n_items = 1000

            producer = Threads.@spawn begin
                for i in 1:n_items
                    put!(ch, i)
                end
                close(ch)
            end

            results = Int[]
            consumer = Threads.@spawn begin
                for val in ch
                    push!(results, val)
                end
            end

            wait(producer)
            wait(consumer)

            @test length(results) == n_items
            @test results == collect(1:n_items)
        else
            @info "Skipping threaded test (need at least 2 threads)"
        end
    end

    @testset "Batch put!" begin
        ch = PipeChannel{Int}(16)

        # Write a batch
        data = [1, 2, 3, 4, 5]
        result = put!(ch, data)
        @test result === data  # Returns the input vector
        @test Base.n_avail(ch) == 5

        # Read back and verify
        for i in 1:5
            @test take!(ch) == i
        end

        close(ch)
    end

    @testset "Batch put! blocking" begin
        # Test that batch put! blocks when buffer is full
        ch = PipeChannel{Int}(4)

        # This should block until consumer drains some items
        producer = @async put!(ch, collect(1:10))

        # Give producer time to start
        sleep(0.01)

        # Drain items - this should unblock the producer
        results = Int[]
        for _ in 1:10
            push!(results, take!(ch))
        end

        wait(producer)
        @test results == collect(1:10)

        close(ch)
    end

    @testset "Batch take! with count" begin
        ch = PipeChannel{Int}(16)

        # Fill channel
        for i in 1:10
            put!(ch, i)
        end

        # Take a batch
        result = take!(ch, 5)
        @test result == [1, 2, 3, 4, 5]
        @test Base.n_avail(ch) == 5

        # Take remaining
        result = take!(ch, 5)
        @test result == [6, 7, 8, 9, 10]

        close(ch)
    end

    @testset "Batch take! blocking" begin
        # Test that batch take! blocks when not enough data
        ch = PipeChannel{Int}(16)

        # Start consumer that wants 10 items
        consumer = @async take!(ch, 10)

        # Give consumer time to start
        sleep(0.01)

        # Producer sends items - this should unblock the consumer
        for i in 1:10
            put!(ch, i)
        end

        result = fetch(consumer)
        @test result == collect(1:10)

        close(ch)
    end

    @testset "Batch take! with output buffer" begin
        ch = PipeChannel{Int}(16)

        # Fill channel
        for i in 1:10
            put!(ch, i)
        end

        # Take into pre-allocated buffer
        buffer = Vector{Int}(undef, 5)
        n = take!(ch, buffer)
        @test n == 5
        @test buffer == [1, 2, 3, 4, 5]

        # Take remaining
        buffer = Vector{Int}(undef, 5)
        n = take!(ch, buffer)
        @test n == 5
        @test buffer == [6, 7, 8, 9, 10]

        close(ch)
    end

    @testset "Batch operations wraparound" begin
        # Test that batch operations work correctly when buffer wraps around
        ch = PipeChannel{Int}(8)

        # Fill partially, then drain
        for i in 1:5
            put!(ch, i)
        end
        for _ in 1:5
            take!(ch)
        end

        # Now head and tail are at position 6
        # Write a batch that will wrap around
        data = collect(1:6)
        put!(ch, data)
        @test Base.n_avail(ch) == 6

        # Take as batch
        result = take!(ch, 6)
        @test result == [1, 2, 3, 4, 5, 6]

        close(ch)
    end

    @testset "Batch on closed channel" begin
        ch = PipeChannel{Int}(16)
        close(ch)

        # put! on closed channel should throw
        @test_throws InvalidStateException put!(ch, [1, 2, 3])

        # take! on closed empty channel should throw
        @test_throws InvalidStateException take!(ch, 5)
        buffer = Vector{Int}(undef, 5)
        @test_throws InvalidStateException take!(ch, buffer)
    end

    @testset "Batch larger than buffer capacity" begin
        # Test batch operations where batch size exceeds buffer capacity
        # This tests the blocking/resuming logic for race conditions
        capacity = 4
        batch_size = 20  # 5x larger than capacity

        ch = PipeChannel{Int}(capacity)

        # Test put! with batch larger than buffer
        data = collect(1:batch_size)
        producer = @async put!(ch, data)

        # Consumer drains one at a time
        results = Int[]
        for _ in 1:batch_size
            push!(results, take!(ch))
        end

        wait(producer)
        @test results == data

        close(ch)
    end

    @testset "Batch larger than buffer - take!" begin
        capacity = 4
        batch_size = 20

        ch = PipeChannel{Int}(capacity)

        # Producer feeds one at a time
        producer = @async begin
            for i in 1:batch_size
                put!(ch, i)
            end
        end

        # Consumer takes entire batch at once
        result = take!(ch, batch_size)

        wait(producer)
        @test result == collect(1:batch_size)

        close(ch)
    end

    @testset "Batch larger than buffer - concurrent stress test" begin
        # Run multiple iterations to catch race conditions
        capacity = 8
        batch_size = 100
        num_iterations = 10

        for iter in 1:num_iterations
            ch = PipeChannel{Int}(capacity)

            producer = @async begin
                data = collect(1:batch_size)
                put!(ch, data)
                close(ch)
            end

            buffer = Vector{Int}(undef, batch_size)
            take!(ch, buffer)

            wait(producer)
            @test buffer == collect(1:batch_size)
        end
    end

    @testset "Threaded batch larger than buffer" begin
        if Threads.nthreads() >= 2
            capacity = 8
            batch_size = 1000
            num_iterations = 5

            for iter in 1:num_iterations
                ch = PipeChannel{Int}(capacity)

                producer = Threads.@spawn begin
                    data = collect(1:batch_size)
                    put!(ch, data)
                    close(ch)
                end

                consumer = Threads.@spawn begin
                    buffer = Vector{Int}(undef, batch_size)
                    take!(ch, buffer)
                    buffer
                end

                wait(producer)
                result = fetch(consumer)
                @test result == collect(1:batch_size)
            end
        else
            @info "Skipping threaded batch test (need at least 2 threads)"
        end
    end

    @testset "iterate does not drop items when close races with final put!" begin
        # Regression test: previously `iterate` guarded `take!` with
        # `isopen(ch) || isready(ch)`, which could observe the channel as
        # closed-and-empty and drop the last item(s) when a producer's final
        # `put!` became visible only after its `close()`. Stress the window by
        # producing on one thread and consuming (iterating) on another over many
        # trials.
        if Threads.nthreads() >= 2
            n = 3
            failures = 0
            for _ in 1:5000
                ch = PipeChannel{Int}(16)
                producer = Threads.@spawn begin
                    for i in 1:n
                        put!(ch, i)
                    end
                    close(ch)
                end
                got = Int[]
                for v in ch
                    push!(got, v)
                end
                wait(producer)
                got == collect(1:n) || (failures += 1)
            end
            @test failures == 0
        else
            @info "Skipping iterate/close race test (need at least 2 threads)"
        end
    end

    # Poll `cond` until it holds or `timeout` seconds pass.
    function wait_for(cond; timeout=10.0)
        t0 = time()
        while !cond()
            time() - t0 > timeout && return false
            sleep(0.001)
        end
        return true
    end

    # A task that waits longer than the bounded spin must block on the
    # channel's condition (registering in `waiters`) instead of spinning.
    is_blocked(ch) = ch.waiters[] > 0

    @testset "Blocking" begin
        @testset "take! blocks when empty and wakes on put!" begin
            ch = PipeChannel{Int}(4)
            consumer = Threads.@spawn take!(ch)
            @test wait_for(() -> is_blocked(ch))
            put!(ch, 7)
            @test fetch(consumer) == 7
            @test !is_blocked(ch)
        end

        @testset "wait blocks when empty and wakes on put!" begin
            ch = PipeChannel{Int}(4)
            waiter = Threads.@spawn wait(ch)
            @test wait_for(() -> is_blocked(ch))
            put!(ch, 1)
            wait(waiter)
            @test take!(ch) == 1
        end

        @testset "put! blocks when full and wakes on take!" begin
            ch = PipeChannel{Int}(2)
            put!(ch, 1)
            put!(ch, 2)
            producer = Threads.@spawn put!(ch, 3)
            @test wait_for(() -> is_blocked(ch))
            @test take!(ch) == 1
            wait(producer)
            @test take!(ch) == 2
            @test take!(ch) == 3
        end

        @testset "A blocked producer resumes once one slot is free" begin
            # Request/reply: the consumer can free only as many request slots
            # as it can send replies, so a producer that waited for more than
            # one free slot would deadlock here.
            n = 1000
            req = PipeChannel{Int}(8)
            rep = PipeChannel{Int}(2)
            producer = Threads.@spawn begin
                s = 0
                for i in 1:n
                    put!(req, i)
                    while isready(rep)
                        s += take!(rep)
                    end
                end
                close(req)
                for r in rep
                    s += r
                end
                s
            end
            consumer = Threads.@spawn begin
                for r in req
                    Libc.systemsleep(20e-6)
                    put!(rep, r)
                end
                close(rep)
            end
            done = timedwait(() -> istaskdone(producer) && istaskdone(consumer), 30.0) === :ok
            done || (close(req); close(rep))
            @test done
            done && @test fetch(producer) == n * (n + 1) ÷ 2
        end

        @testset "Batch operations block and wake" begin
            ch = PipeChannel{Int}(2)
            consumer = Threads.@spawn take!(ch, 3)
            @test wait_for(() -> is_blocked(ch))
            put!(ch, [1, 2, 3])
            @test fetch(consumer) == [1, 2, 3]

            put!(ch, [1, 2])
            producer = Threads.@spawn put!(ch, [3, 4])
            @test wait_for(() -> is_blocked(ch))
            @test take!(ch, 4) == [1, 2, 3, 4]
            wait(producer)
        end

        @testset "close wakes blocked tasks" begin
            ch = PipeChannel{Int}(2)
            consumer = Threads.@spawn take!(ch)
            @test wait_for(() -> is_blocked(ch))
            close(ch)
            @test_throws TaskFailedException wait(consumer)
            @test consumer.result isa InvalidStateException

            ch = PipeChannel{Int}(2)
            waiter = Threads.@spawn wait(ch)
            @test wait_for(() -> is_blocked(ch))
            close(ch)
            @test_throws TaskFailedException wait(waiter)
            @test waiter.result isa InvalidStateException

            ch = PipeChannel{Int}(1)
            put!(ch, 1)
            producer = Threads.@spawn put!(ch, 2)
            @test wait_for(() -> is_blocked(ch))
            close(ch)
            @test_throws TaskFailedException wait(producer)
            @test producer.result isa InvalidStateException

            # A bound task's failure reaches a blocked consumer
            ch = PipeChannel{Int}(2)
            consumer = Threads.@spawn take!(ch)
            @test wait_for(() -> is_blocked(ch))
            failing = @async (sleep(0.01); error("producer failed"))
            bind(ch, failing)
            @test_throws TaskFailedException wait(consumer)
            @test consumer.result isa TaskFailedException
        end

        @testset "No lost wake-ups under frequent blocking" begin
            # Pace the producer so that the consumer runs out of spins and blocks
            # on many hand-offs, then check every item arrives. A lost wake-up
            # would hang, so give up after a timeout instead of waiting forever.
            # The race it guards against needs at least 2 threads, but the test
            # also runs on 1 thread so that the blocking paths are always covered.
            for (capacity, n) in ((1, 2000), (4, 2000))
                ch = PipeChannel{Int}(capacity)
                producer = Threads.@spawn begin
                    for i in 1:n
                        i % 8 == 0 && Libc.systemsleep(20e-6)
                        put!(ch, i)
                    end
                    close(ch)
                end
                consumer = Threads.@spawn begin
                    s = 0
                    for (j, v) in enumerate(ch)
                        j % 16 == 0 && Libc.systemsleep(20e-6)
                        s += v
                    end
                    s
                end
                @test timedwait(() -> istaskdone(consumer), 60.0) === :ok
                @test fetch(consumer) == n * (n + 1) ÷ 2
                wait(producer)
            end
        end

        @testset "No lost wake-ups with a slow consumer" begin
            # A producer that outpaces the consumer finds the buffer full on
            # almost every `put!` and blocks, which races the consumer's
            # decision whether to wake it. Run with and without spinning, and
            # with single and batched `put!`.
            pause = PipeChannels.PAUSE_ITERATIONS[]
            yield_its = PipeChannels.YIELD_ITERATIONS[]
            try
                for spin in (true, false), capacity in (1, 4), batched in (false, true)
                    PipeChannels.PAUSE_ITERATIONS[] = spin ? pause : 0
                    PipeChannels.YIELD_ITERATIONS[] = spin ? yield_its : 0
                    n = 1000
                    ch = PipeChannel{Int}(capacity)
                    producer = Threads.@spawn begin
                        if batched
                            for i in 1:2:n
                                put!(ch, [i, i + 1])
                            end
                        else
                            for i in 1:n
                                put!(ch, i)
                            end
                        end
                        close(ch)
                    end
                    consumer = Threads.@spawn begin
                        s = 0
                        for v in ch
                            Libc.systemsleep(10e-6)
                            s += v
                        end
                        s
                    end
                    done = timedwait(() -> istaskdone(producer) && istaskdone(consumer), 30.0) === :ok
                    done || close(ch)
                    @test done
                    done && @test fetch(consumer) == n * (n + 1) ÷ 2
                end
            finally
                PipeChannels.PAUSE_ITERATIONS[] = pause
                PipeChannels.YIELD_ITERATIONS[] = yield_its
            end
        end

        @testset "@async pair on one thread hands off without pausing" begin
            # `@async` tasks are sticky, so the other side runs only when this
            # one yields. With a huge pause budget, a sticky task that paused
            # would take about 13 ms per hand-off; yielding keeps 1000
            # hand-offs well under 5 s.
            pause = PipeChannels.PAUSE_ITERATIONS[]
            PipeChannels.PAUSE_ITERATIONS[] = 1_000_000
            try
                n = 1000
                runner = Threads.@spawn begin
                    a = PipeChannel{Int}(1)
                    b = PipeChannel{Int}(1)
                    echo = @async for _ in 1:n
                        put!(b, take!(a))
                    end
                    s = 0
                    for i in 1:n
                        put!(a, i)
                        s += take!(b)
                    end
                    wait(echo)
                    s
                end
                @test timedwait(() -> istaskdone(runner), 5.0) === :ok
                istaskdone(runner) && @test fetch(runner) == n * (n + 1) ÷ 2
            finally
                PipeChannels.PAUSE_ITERATIONS[] = pause
            end
        end

        @testset "No lost wake-ups when every wait blocks" begin
            # With spinning disabled every empty or full check blocks, so the
            # waiter's registration races the notifier's index update on almost
            # every hand-off. Without a correct fence pair this hangs within a
            # few thousand hand-offs. On a hang, close the channels so that the
            # stuck tasks exit, and fail.
            yield_its = PipeChannels.YIELD_ITERATIONS[]
            pause = PipeChannels.PAUSE_ITERATIONS[]
            PipeChannels.YIELD_ITERATIONS[] = 0
            PipeChannels.PAUSE_ITERATIONS[] = 0
            try
                n = 20_000
                for trial in 1:4
                    ch = PipeChannel{Int}(1)
                    batched = iseven(trial)
                    producer = Threads.@spawn begin
                        if batched
                            for i in 1:2:n
                                put!(ch, [i, i + 1])
                            end
                        else
                            for i in 1:n
                                put!(ch, i)
                            end
                        end
                        close(ch)
                    end
                    consumer = Threads.@spawn begin
                        s = 0
                        if batched
                            out = Vector{Int}(undef, 2)
                            for _ in 1:(n ÷ 2)
                                take!(ch, out)
                                s += sum(out)
                            end
                        else
                            for v in ch
                                s += v
                            end
                        end
                        s
                    end
                    done = timedwait(() -> istaskdone(producer) && istaskdone(consumer), 30.0) === :ok
                    done || close(ch)
                    @test done
                    done && @test fetch(consumer) == n * (n + 1) ÷ 2
                    done || break
                end
            finally
                PipeChannels.YIELD_ITERATIONS[] = yield_its
                PipeChannels.PAUSE_ITERATIONS[] = pause
            end
        end
    end

end
