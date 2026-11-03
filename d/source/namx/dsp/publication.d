module namx.dsp.publication;

import core.atomic : atomicLoad, atomicStore, atomicOp;

// Single publisher/single audio reader. Owner retains GC roots until a complete
// callback has passed retirement. Never destroy/dispose on the callback.
// T may provide dispose(); all publisher operations must be externally serialized.
final class Publication(T)
{
    private shared(T*) active;
    private shared ulong blocks = 0;
    private T* owned;
    private struct Retired
    {
        T* value;
        ulong tag;
    }

    private Retired[] retired;
    T* acquire() nothrow @nogc {
        return cast(T*) atomicLoad(active);
    }

    void endBlock() nothrow @nogc {
        atomicOp!"+="(blocks, 1UL);
    }

    void publish(T* next) {
        // Append before publishing: allocation failure cannot lose the old root.
        if (owned) {
            retired ~= Retired(owned, ulong.max);
        }
        atomicStore(active, cast(shared(T*)) next);
        if (owned) {
            retired[$ - 1].tag = atomicLoad(blocks);
        }
        owned = next;
        reclaim(false);
    }

    void reclaim(bool stopped) {
        const done = atomicLoad(blocks);
        size_t keep = 0;
        foreach (entry; retired) {
            if (!stopped && done <= entry.tag) {
                retired[keep++] = entry;
            } else {
                static if (__traits(hasMember, T, "dispose")) {
                    entry.value.dispose();
                }
            }
        }
        retired[keep .. $] = Retired.init;
        retired.length = keep;
    }

    void dispose() {
        publish(null);
        reclaim(true);
    }
}
