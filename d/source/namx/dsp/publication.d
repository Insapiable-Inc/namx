/// Handing objects built on the control thread (a NAM model, an IR, the engine's settings) to
/// the audio thread without locks, and freeing the old ones only once the audio thread can no
/// longer hold them.
module namx.dsp.publication;

import core.atomic : MemoryOrder, atomicLoad, atomicOp, atomicStore;

/// One publisher (the control thread) and one reader (the audio thread).
///
/// The reader calls `acquire` for the latest object and `endBlock` at the end of every block,
/// whether it acquired or not. What it acquires stays valid until its next `endBlock`: it may
/// acquire again in between (a reset, a latency report), but holds nothing across one.
///
/// The publisher's calls (`publish`, `reclaim`, `dispose`, `published`) are serialized by the
/// caller. A replaced object is retired with the count of blocks ended when it was replaced,
/// and freed (its `dispose()` called, if `T` has one) once the reader has ended a later block:
/// a block that ended after the swap became visible, so nothing holds the old object. The
/// retired list also keeps the objects reachable for the GC until then. Nothing is freed on the
/// reader's thread.
struct Publication(T)
{
    @disable this(this); // one publisher, one reader: never two copies

    private shared(T*) active;
    private shared ulong blocks; // ended by the reader
    private T* owned; // the publisher's latest, `active` as it sees it

    private struct Retired
    {
        T* value;
        ulong tag; // `blocks` when it was replaced: free it once more have ended
    }

    private Retired[] retired;

    /// The reader's: the latest published object (null if none), valid until its `endBlock`.
    T* acquire() nothrow @nogc {
        // The reader may change the object (a model's state); only the swap is shared.
        return cast(T*) atomicLoad!(MemoryOrder.seq)(active);
    }

    /// The reader's: the end of a block — nothing acquired before it is used after it.
    void endBlock() nothrow @nogc {
        atomicOp!"+="(blocks, 1UL);
    }

    /// The publisher's view: what it last published (never freed until it publishes again).
    inout(T)* published() inout nothrow @nogc {
        return owned;
    }

    /// Replaces the reader's object with `next` (null: none), retiring the old one, and frees
    /// what the reader can no longer hold. Allocates.
    void publish(T* next)
    in (next is null || next !is owned, "republishing the live object would retire it") {
        // Room in the list first: an allocation failure must not lose the old object.
        if (owned) {
            retired ~= Retired(owned, ulong.max);
        }
        // Sequentially consistent, both: the tag must be read after the store is visible (a
        // store then a load, which acquire/release ordering alone may reorder), else a block
        // ending before the reader sees the swap could free an object it acquires next.
        atomicStore!(MemoryOrder.seq)(active, cast(shared(T*)) next);
        if (owned) {
            retired[$ - 1].tag = atomicLoad!(MemoryOrder.seq)(blocks);
        }
        owned = next;
        reclaim(false);
    }

    /// Frees the retired objects the reader can no longer hold, or every one if the stream is
    /// `stopped` (the reader runs no more blocks).
    void reclaim(bool stopped) {
        const ended = atomicLoad!(MemoryOrder.seq)(blocks);
        size_t keep = 0;
        foreach (entry; retired) {
            if (!stopped && ended <= entry.tag) {
                retired[keep++] = entry;
            } else {
                static if (__traits(hasMember, T, "dispose")) {
                    entry.value.dispose();
                }
            }
        }
        retired[keep .. $] = Retired.init; // no stale roots for the GC
        retired.length = keep;
        retired.assumeSafeAppend(); // the next publish reuses the room instead of reallocating
    }

    /// Unpublishes and frees everything: the stream is stopped.
    void dispose() {
        publish(null);
        reclaim(true);
    }
}

unittest {
    import core.exception : AssertError;
    import std.exception : assertThrown;

    static struct Item
    {
        bool disposed;

        void dispose() {
            disposed = true;
        }
    }

    // A replaced object is freed only once the reader has ended a block after the swap.
    auto slot = new Publication!Item;
    auto first = new Item;
    auto second = new Item;
    slot.publish(first);
    assert(slot.acquire() is first && slot.published is first);
    slot.publish(second);
    slot.reclaim(false);
    assert(!first.disposed); // the reader may still hold it
    slot.endBlock();
    slot.reclaim(false);
    assert(first.disposed && !second.disposed);

    // Republishing the live object would retire it while in use.
    assertThrown!AssertError(slot.publish(second));

    // Stopped, everything goes.
    slot.dispose();
    assert(second.disposed && slot.acquire() is null);
}
