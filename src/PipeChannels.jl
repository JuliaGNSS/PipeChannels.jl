module PipeChannels

export PipeChannel

"""
    PipeChannel{T}

A single-producer single-consumer channel using a ring buffer.

This implementation uses atomic operations for the head and tail indices,
so that while neither side has to wait, one thread writes and another reads
without taking any locks. This eliminates allocations in the hot path that
would otherwise occur with Julia's Channel type.

When `put!` finds the buffer full, or `take!`/`wait` find it empty, the task
spins for a short, bounded time and then blocks on a condition variable until
the other side makes progress or the channel is closed. A blocked task
therefore uses no CPU. The lock is only taken on this slow path, and by the
other side only while a task is blocked.

The API matches Julia's `Channel`:
- `put!` blocks when full, throws `InvalidStateException` when closed
- `take!` blocks when empty, throws `InvalidStateException` when closed and empty
- Iteration works with `for x in ch` syntax
- `bind` connects a task to the channel for error propagation

# Type Parameters
- `T`: Element type stored in the channel

# Fields
- `buffer::Vector{T}`: Pre-allocated storage
- `capacity::Int`: Maximum number of elements (one slot reserved for full/empty detection)
- `head::Threads.Atomic{Int}`: Write position (modified only by producer)
- `tail::Threads.Atomic{Int}`: Read position (modified only by consumer)
- `cond::Threads.Condition`: Signalled when `head` or `tail` advances while a task is
  blocked, and on `close`
- `waiters::Threads.Atomic{Int}`: Number of tasks blocked (or about to block) on `cond`

# Thread Safety
- Exactly ONE producer thread may call `put!`
- Exactly ONE consumer thread may call `take!`
- Multiple producers or consumers will cause data races

# Examples
```julia
ch = PipeChannel{Int}(16)

# Producer thread
put!(ch, 42)
close(ch)

# Consumer thread
value = take!(ch)  # Returns 42
take!(ch)  # Throws InvalidStateException (closed and empty)
```
"""
mutable struct PipeChannel{T} <: AbstractChannel{T}
    buffer::Vector{T}
    capacity::Int
    head::Threads.Atomic{Int}  # Write position (producer only)
    tail::Threads.Atomic{Int}  # Read position (consumer only)
    closed::Threads.Atomic{Bool}
    excp::Union{Exception,Nothing}  # Exception from bound task
    cond::Threads.Condition  # Blocked producer/consumer wait here
    waiters::Threads.Atomic{Int}  # Tasks registered to wait on `cond`

    function PipeChannel{T}(capacity::Integer) where {T}
        capacity > 0 || throw(ArgumentError("Capacity must be positive"))
        # Allocate one extra slot to distinguish full from empty
        buffer = Vector{T}(undef, capacity + 1)
        return new{T}(
            buffer, capacity + 1, Threads.Atomic{Int}(1), Threads.Atomic{Int}(1),
            Threads.Atomic{Bool}(false), nothing, Threads.Condition(), Threads.Atomic{Int}(0),
        )
    end
end

# ============================================================================
# Blocking
# ============================================================================

# How long a task waits actively before it blocks. Waiting actively keeps the
# hand-off latency low when the other side is about to make progress; blocking
# afterwards keeps a waiting task from occupying a thread.
#
# A task that can migrate between threads spins on the CPU's pause instruction
# (`PAUSE_ITERATIONS`). It must not spin on `yield()`: every `yield()` from such
# a task wakes idle worker threads, which then spin in the scheduler looking for
# work, so a waiting task would keep nearly every thread busy.
#
# A sticky task (pinned to its thread, as `@async` tasks and the main task are)
# and any task on a single thread spin on `yield()` instead
# (`YIELD_ITERATIONS`): the other side may be queued on the same thread, and
# pausing would keep it from running. Yielding from a sticky task re-queues it
# on its own thread and wakes no other thread.
#
# `Ref`s so that tests can set them to 0, making every wait block. They are
# only read on the slow path.
const PAUSE_ITERATIONS = Ref(1000)
const YIELD_ITERATIONS = Ref(100)

# `wait_until(ready, ch)`:
#
# Return once `ready()` is `true`. `ready` must also return `true` once the
# channel is closed, so that a blocked task wakes up on `close`.
#
# Waits actively for a bounded time, then blocks on `ch.cond`. The other side
# calls `notify_waiters` after every index update.
#
# No wake-up can be lost: the waiter increments `waiters` and then re-checks
# `ready()`, while the notifier publishes its index and then reads `waiters`.
# A full fence on each side between its store and its load ensures that at
# least one of them sees the other's write. If the notifier sees the waiter, it
# takes the lock, which the waiter holds from registering until `wait` releases
# it, so the notification cannot fall between the waiter's check and its `wait`.
@inline function wait_until(ready::F, ch::PipeChannel) where {F}
    if Threads.maxthreadid() > 1 && !current_task().sticky
        for _ in 1:PAUSE_ITERATIONS[]
            ready() && return nothing
            ccall(:jl_cpu_pause, Cvoid, ())
        end
    else
        for _ in 1:YIELD_ITERATIONS[]
            ready() && return nothing
            yield()
        end
    end
    ready() && return nothing
    block_until(ready, ch)
    return nothing
end

@noinline function block_until(ready::F, ch::PipeChannel) where {F}
    lock(ch.cond)
    try
        Threads.atomic_add!(ch.waiters, 1)
        try
            Threads.atomic_fence()
            while !ready()
                wait(ch.cond)
            end
        finally
            Threads.atomic_sub!(ch.waiters, 1)
        end
    finally
        unlock(ch.cond)
    end
    return nothing
end

# Called after advancing `head` or `tail`. Takes the lock only if a task is
# blocked (or about to block), so the uncontended path stays lock-free.
@inline function notify_waiters(ch::PipeChannel)
    Threads.atomic_fence()
    if ch.waiters[] > 0
        wake_waiters(ch)
    end
    return nothing
end

@noinline function wake_waiters(ch::PipeChannel)
    lock(ch.cond)
    try
        notify(ch.cond)
    finally
        unlock(ch.cond)
    end
    return nothing
end

"""
    isopen(ch::PipeChannel) -> Bool

Check if the channel is still open for operations.
"""
Base.isopen(ch::PipeChannel) = !ch.closed[]

"""
    close(ch::PipeChannel, excp::Exception=closed_exception())

Close the channel. After closing:
- `put!` will throw `InvalidStateException` (or the bound task's exception)
- `take!` will return remaining elements, then throw `InvalidStateException` (or the bound task's exception)

If `excp` is provided, it will be stored and thrown on subsequent operations.
"""
function Base.close(ch::PipeChannel, excp::Exception=Base.closed_exception())
    ch.excp = excp
    ch.closed[] = true
    # Wake blocked tasks so they observe `closed`. Unconditional: the lock
    # orders this after any waiter's check, so no fence is needed.
    wake_waiters(ch)
    return nothing
end

# Helper to throw the appropriate exception
function check_closed_and_throw(ch::PipeChannel)
    if ch.excp !== nothing && !isa(ch.excp, InvalidStateException)
        throw(ch.excp)
    end
    throw(InvalidStateException("PipeChannel is closed.", :closed))
end

"""
    bind(ch::PipeChannel, task::Task)

Bind a task to the channel. When the task terminates:
- The channel is automatically closed
- If the task failed with an exception, that exception will be thrown
  on subsequent `put!` or `take!` operations

This is useful for propagating errors from producer/consumer tasks.

# Examples
```julia
ch = PipeChannel{Int}(16)
task = @async begin
    for i in 1:10
        put!(ch, i)
    end
    close(ch)
end
bind(ch, task)

# If task fails, the exception propagates to consumers
for x in ch
    println(x)
end
```
"""
function Base.bind(ch::PipeChannel, task::Task)
    # Register a callback that runs when the task completes
    @async begin
        try
            wait(task)
        catch
            # Task failed - will be handled below
        end
        # Close the buffer when task completes
        if istaskfailed(task)
            close(ch, TaskFailedException(task))
        elseif !ch.closed[]
            close(ch)
        end
    end
    return nothing
end

"""
    isfull(ch::PipeChannel) -> Bool

Check if the buffer is full.

# Thread Safety Note

This function is only guaranteed to be accurate when called from the **producer thread**.

The result can be a false positive (reports full when not full) if called from the consumer
thread, because the consumer may have advanced `tail` after we read it but before we compare.
This is safe - it just means the producer might unnecessarily wait.

However, if the producer calls this and it returns `false`, it is guaranteed that there is
space to write, because only the producer advances `head` and only the consumer advances `tail`
(which can only create more space, not less).
"""
function Base.isfull(ch::PipeChannel)
    head = ch.head[]
    tail = ch.tail[]
    next_head = head == ch.capacity ? 1 : head + 1
    return next_head == tail
end

"""
    isempty(ch::PipeChannel) -> Bool

Check if the buffer is empty.

# Thread Safety Note

This function is only guaranteed to be accurate when called from the **consumer thread**.

The result can be a false positive (reports empty when not empty) if called from the producer
thread, because the producer may have advanced `head` after we read it but before we compare.
This is safe - it just means the consumer might unnecessarily wait.

However, if the consumer calls this and it returns `false`, it is guaranteed that there is
data to read, because only the consumer advances `tail` and only the producer advances `head`
(which can only add more data, not remove it).
"""
function Base.isempty(ch::PipeChannel)
    return ch.head[] == ch.tail[]
end

"""
    isready(ch::PipeChannel) -> Bool

Check if data is available to read (i.e., buffer is not empty).

This is the opposite of `isempty` and matches the `Channel` API where
`isready(ch)` returns `true` when `take!` would not block.

# Thread Safety Note

Same as `isempty`: only guaranteed accurate from the consumer thread.
May return `false` even when data is available if called from the producer
thread (false negative is safe - just causes unnecessary waiting).
"""
Base.isready(ch::PipeChannel) = !isempty(ch)

"""
    wait(ch::PipeChannel)

Block until data is available in the buffer or the channel is closed.

Unlike `take!`, this does not consume the data - it just waits until
`isready(ch)` would return `true`, or throws if the channel is closed and empty.

# Throws
- `InvalidStateException`: If the channel is closed and empty
- The bound task's exception if the task failed

# Thread Safety
Should only be called from the consumer thread.
"""
function Base.wait(ch::PipeChannel)
    while true
        # Check if data is available
        if ch.head[] != ch.tail[]
            return nothing
        end
        # Check if closed and empty. Re-read the indices after observing `closed`
        # (see take!): close() is ordered after every put!, so a re-read here sees
        # any item published just before close(), avoiding a spurious throw.
        if ch.closed[] && ch.head[] == ch.tail[]
            check_closed_and_throw(ch)
        end
        # Spin briefly, then block until data arrives or the channel closes
        tail = ch.tail[]
        wait_until(() -> ch.head[] != tail || ch.closed[], ch)
    end
end

"""
    n_avail(ch::PipeChannel) -> Int

Return the number of elements available to read.

# Thread Safety Note

This is an approximation that may be slightly stale. The actual count may be higher
(if the producer added items after we read `head`) but never lower (the consumer is
the only one who can remove items by advancing `tail`).

Most accurate when called from the consumer thread.
"""
function Base.n_avail(ch::PipeChannel)
    head = ch.head[]
    tail = ch.tail[]
    if head >= tail
        return head - tail
    else
        return ch.capacity - tail + head
    end
end

"""
    put!(ch::PipeChannel{T}, value::T)

Add an element to the buffer. Blocks if the buffer is full.

# Throws
- `InvalidStateException`: If the channel is closed
- The bound task's exception if the task failed

# Thread Safety
Must only be called from a single producer thread.
"""
function Base.put!(ch::PipeChannel{T}, value::T) where {T}
    while true
        if ch.closed[]
            check_closed_and_throw(ch)
        end

        head = ch.head[]
        next_head = head == ch.capacity ? 1 : head + 1

        # Buffer is full: spin briefly, then block until the consumer frees a
        # slot or the channel closes
        if next_head == ch.tail[]
            wait_until(() -> ch.tail[] != next_head || ch.closed[], ch)
            continue
        end

        # Write the value
        @inbounds ch.buffer[head] = value

        # Publish the write by advancing head
        ch.head[] = next_head
        notify_waiters(ch)

        return value
    end
end

"""
    take!(ch::PipeChannel{T}) -> T

Remove and return an element from the buffer. Blocks if the buffer is empty.

# Throws
- `InvalidStateException`: If the channel is closed and empty
- The bound task's exception if the task failed

# Thread Safety
Must only be called from a single consumer thread.
"""
function Base.take!(ch::PipeChannel{T}) where {T}
    while true
        tail = ch.tail[]
        head = ch.head[]

        # Check if buffer is empty
        if tail == head
            # Re-read head after observing `closed`. `close()` is ordered after
            # every `put!`, so if the channel still looks empty here it is truly
            # drained. Without the re-read a `put!` made visible just before
            # `close()` could be skipped, dropping the last item(s).
            if ch.closed[] && tail == ch.head[]
                check_closed_and_throw(ch)
            end
            # Spin briefly, then block until data arrives or the channel closes
            wait_until(() -> ch.head[] != tail || ch.closed[], ch)
            continue
        end

        # Read the value
        @inbounds value = ch.buffer[tail]

        # Advance tail
        next_tail = tail == ch.capacity ? 1 : tail + 1
        ch.tail[] = next_tail
        notify_waiters(ch)

        return value
    end
end

"""
    iterate(ch::PipeChannel{T}, state=nothing)

Iterate over values in the channel until it's closed and empty.
Catches `InvalidStateException` to cleanly end iteration.
If a bound task failed, the `TaskFailedException` is propagated.

Note: The `@inline` annotation is critical for avoiding heap allocation of the
returned `(value, nothing)` tuple when `T` is not an isbits type.
"""
@inline function Base.iterate(ch::PipeChannel{T}, state=nothing) where {T}
    # Always attempt `take!` rather than guarding with `isopen(ch) || isready(ch)`.
    #
    # `take!` is race-free: it re-reads the head/tail indices in its own loop, so it
    # returns a still-buffered value even after the channel has been closed, and only
    # throws once the channel is both closed and drained. It also throws a bound
    # task's stored exception (via `check_closed_and_throw`) when one is present.
    #
    # The previous `isopen(ch) || isready(ch)` guard took a racy snapshot: if a
    # producer's final `put!` became visible to the consumer only after its `close()`,
    # the consumer could observe the channel as closed-and-empty and return `nothing`,
    # silently dropping the last item(s).
    try
        value = take!(ch)
        return (value, nothing)
    catch e
        # Plain closed-and-drained: end iteration. A bound task's real exception is
        # rethrown here (take! threw it directly), matching Julia's Channel behavior.
        e isa InvalidStateException || rethrow()
        return nothing
    end
end

"""
    IteratorSize(::Type{<:PipeChannel})

Returns `Base.SizeUnknown()` since the number of elements in a `PipeChannel`
cannot be determined in advance (depends on when the channel is closed).
"""
Base.IteratorSize(::Type{<:PipeChannel}) = Base.SizeUnknown()

"""
    eltype(::Type{PipeChannel{T}}) where T

Returns the element type `T` of the `PipeChannel{T}`.
"""
Base.eltype(::Type{PipeChannel{T}}) where {T} = T

# ============================================================================
# Batch Operations
# ============================================================================

"""
    put!(ch::PipeChannel{T}, values::AbstractVector{T}) -> AbstractVector{T}

Add multiple elements to the buffer in a single batch operation.
Blocks until all items are written. Returns the input vector.

This is more efficient than calling `put!` repeatedly because:
- Fewer atomic writes (one per batch of items that fit)
- Reduced per-item overhead

# Behavior
- Writes as many items as possible, then blocks until space is available
- Continues until all items are written
- Returns the input vector (for consistency with single-item `put!`)

# Throws
- `InvalidStateException`: If the channel is closed

# Thread Safety
Must only be called from a single producer thread.

# Examples
```julia
ch = PipeChannel{Int}(100)
data = collect(1:50)
put!(ch, data)  # Blocks until all 50 items are written
```
"""
function Base.put!(ch::PipeChannel{T}, values::AbstractVector{T}) where {T}
    isempty(values) && return values

    offset = 0
    total = length(values)

    while offset < total
        if ch.closed[]
            check_closed_and_throw(ch)
        end

        head = ch.head[]
        tail = ch.tail[]

        # Calculate available space
        if head >= tail
            # Available space is split: from head to capacity, and from 1 to tail-1
            space_to_end = ch.capacity - head + 1
            space_at_start = tail - 1
            total_space = space_to_end + space_at_start - 1  # -1 because we can't fill completely
        else
            # Available space is contiguous: from head to tail-1
            total_space = tail - head - 1
        end

        # No space available: spin briefly, then block until the consumer frees
        # a slot or the channel closes
        if total_space <= 0
            wait_until(() -> ch.tail[] != tail || ch.closed[], ch)
            continue
        end

        # Write as many items as we can
        n_to_write = min(total - offset, total_space)

        pos = head
        @inbounds for i in 1:n_to_write
            ch.buffer[pos] = values[offset + i]
            pos = pos == ch.capacity ? 1 : pos + 1
        end

        # Single atomic update to publish all writes
        ch.head[] = pos
        notify_waiters(ch)
        offset += n_to_write
    end

    return values
end

"""
    take!(ch::PipeChannel{T}, n::Integer) -> Vector{T}

Remove and return exactly `n` elements from the buffer in a single batch operation.
Blocks until all `n` items are available.

This is more efficient than calling `take!` repeatedly because:
- Fewer atomic writes (one per batch of items available)
- Single allocation for the result vector
- Reduced per-item overhead

# Behavior
- Reads as many items as available, then blocks until more data arrives
- Continues until exactly `n` items are read
- Returns a vector of exactly `n` items

# Throws
- `InvalidStateException`: If the channel is closed before `n` items can be read

# Thread Safety
Must only be called from a single consumer thread.

# Examples
```julia
ch = PipeChannel{Int}(100)
# ... producer puts data ...
batch = take!(ch, 32)  # Blocks until exactly 32 items are available
```
"""
function Base.take!(ch::PipeChannel{T}, n::Integer) where {T}
    n <= 0 && return T[]
    result = Vector{T}(undef, n)
    take!(ch, result)
    return result
end

"""
    take!(ch::PipeChannel{T}, output::AbstractVector{T}) -> Int

Remove elements from the buffer into a pre-allocated output vector.
Blocks until the entire output buffer is filled. Returns `length(output)`.

This variant avoids allocation by writing into a provided buffer.

# Behavior
- Reads as many items as available, then blocks until more data arrives
- Continues until the entire output buffer is filled
- Returns `length(output)`

# Throws
- `InvalidStateException`: If the channel is closed before the buffer can be filled

# Thread Safety
Must only be called from a single consumer thread.

# Examples
```julia
ch = PipeChannel{Int}(100)
buffer = Vector{Int}(undef, 32)
take!(ch, buffer)  # Blocks until all 32 slots are filled
```
"""
function Base.take!(ch::PipeChannel{T}, output::AbstractVector{T}) where {T}
    isempty(output) && return 0

    total = length(output)
    offset = 0

    while offset < total
        tail = ch.tail[]
        head = ch.head[]

        # Check if buffer is empty
        if tail == head
            # Re-read head after observing `closed` (see single-item take!): this
            # avoids dropping items published just before close() became visible.
            if ch.closed[] && tail == ch.head[]
                check_closed_and_throw(ch)
            end
            # Spin briefly, then block until data arrives or the channel closes
            wait_until(() -> ch.head[] != tail || ch.closed[], ch)
            continue
        end

        # Calculate available items
        if head >= tail
            available = head - tail
        else
            available = ch.capacity - tail + head
        end

        # Read as many items as we can
        n_to_read = min(total - offset, available)

        pos = tail
        @inbounds for i in 1:n_to_read
            output[offset + i] = ch.buffer[pos]
            pos = pos == ch.capacity ? 1 : pos + 1
        end

        # Single atomic update to release all read slots
        ch.tail[] = pos
        notify_waiters(ch)
        offset += n_to_read
    end

    return total
end

end # module PipeChannels
