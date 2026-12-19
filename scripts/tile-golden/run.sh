#!/usr/bin/env bash
# The Tile IR goldens: packages/tileir's recording handler, renderer and
# bytecode writer against the .mlir and .tilebc files beside this script, on
# both backends, then the bytecode through `tileiras`, with a live mutant per
# claim the goldens make.
#
#   ./scripts/tile-golden/run.sh                     # compare; tileiras from $TILEIRAS or PATH
#   ./scripts/tile-golden/run.sh --tileiras <bin>    # compare with this assembler
#   ./scripts/tile-golden/run.sh --without-tileiras  # layers 0 only; every layer-1 line says SKIP
#   ./scripts/tile-golden/run.sh --record            # re-record the .mlir and .tilebc files
#   ./scripts/tile-golden/run.sh --shard 1/3         # one round-robin slice of matrix.txt
#   ./scripts/tile-golden/run.sh --only <item>       # one kernel or one mutant, nothing else
#   ./scripts/tile-golden/run.sh --prepare <dir>    # build the shared runtime and clean native
#   ./scripts/tile-golden/run.sh --prebuilt <dir>   # verify and consume that build
#
#   ITEM_TIMES=<file> ./scripts/tile-golden/run.sh   # also append `<item> <seconds>`
#                                                    # per work item, for balancing the
#                                                    # shards (matrix.txt says how)
#
# Layers, as docs/tile-backend-design.md 6.2 numbers them:
#
#   0  the text and the bytes. They say whether the handler, the lowering,
#      the renderer and the writer changed, not whether what they emit is
#      right: both backends compile one Dawn source, so their agreement says
#      nothing about the spelling, and a golden re-recorded after a wrong
#      change is a wrong golden.
#   1  `tileiras --gpu-name <toolchain.txt gpu-name>` assembles each recorded
#      .tilebc into a cubin. Its exit code is the one verdict from outside
#      this repository: a misencoded operation, a type that is not a tile of
#      floats where addf wants one, an operand the flags promised and the
#      body did not carry, are all refused there and nowhere here. It is an
#      offline assembler (no GPU, no driver); install-tileiras.sh installs the
#      pinned one.
#
# Checks:
#
#   trace     -- kernels.dawn traces every kernel twice and panics if the two
#                records differ, before printing anything. The program
#                finishing is the assertion "a kernel traced twice is the same
#                program"; the goldens never see a non-deterministic trace.
#   golden    -- the rendered text of each kernel, on the JVM and natively,
#                equals <kernel>.mlir byte for byte.
#   bytecode  -- the encoded bytes of each kernel, on the JVM and natively,
#                equal <kernel>.tilebc byte for byte, and the version the
#                program writes into the header is toolchain.txt's.
#   assemble  -- tileiras is the version toolchain.txt pins and turns each
#                <kernel>.tilebc into an ELF cubin whose symbol table has a
#                global function named after the kernel.
#   mutant    -- one rule removed from a copy of the package, the kernels run
#                against that copy on both backends, and one named kernel
#                required to go red in the way the rule predicts:
#
#     drop-store-token       the renderer omits the store's token operand
#                            -> vadd's text differs from its golden, exit 0
#     load-dtype-f64         `load` hands the handler "f64" instead of the
#                            parameter's format -> vadd_f32 is refused at
#                            trace time, vadd is untouched
#     make-token-as-iota     the writer encodes make_token with iota's opcode
#                            -> the text is untouched, the bytes differ, and
#                            tileiras refuses them: a token is not a tile
#     store-token-unwritten  the writer's store still flags a token operand
#                            but no longer writes it -> the text is untouched,
#                            the bytes are one byte short, and tileiras
#                            refuses them. The text golden cannot see this
#                            and the byte golden would be re-recorded over
#                            it; only layer 1 says it is wrong
#     f64-tag-as-i64         the writer's type table gives f64 the i64 tag
#                            -> the text is untouched, the bytes are the same
#                            length and differ, and tileiras refuses them:
#                            addf wants a float tile
#     loop-token-not-carried the handler no longer resets the token after a
#                            loop (the one a loop that moves no token
#                            drops, or the loop's own result for one that
#                            does), so the store after sum's loop names
#                            the carried token the loop no longer has
#                            -> sum is refused when lowered (no earlier
#                            operation defined it), nothing rendered; vadd,
#                            which has no loop, is untouched
#     region-stack-pop       the handler pops the region stack the wrong way
#                            round: what the loop body issued stays outside
#                            and what came before it goes inside -> sum is
#                            refused when lowered (the body's load names the
#                            loop's carried token before the loop defines
#                            it), nothing rendered; vadd untouched
#     for-results-not-rolled-back
#                            the writer keeps counting after a loop's block
#                            instead of rolling the value index back before
#                            numbering the loop's results -> sum's text is
#                            untouched, its bytes are the same length and
#                            differ, and tileiras refuses them: the store
#                            after the loop names an index past the last
#                            value
#     addf-no-rounding       the renderer drops addf's `rounding<nearest_even>`
#                            -> vadd_bf16's text differs from its golden in
#                            the addf line and nowhere else, exit 0. The
#                            attribute is the theorem's precondition (docs
#                            3.2): without it the device's bf16 sum need not
#                            be narrow.round_bf16's. The writer's half of the
#                            same claim (the rounding flag) is not a mutant
#                            here: tileiras accepts every mode, so only the
#                            device (scripts/tile-gpu-diff) could see it
#     load-pad-flag-as-token the writer gives a masked load's padding value
#                            the token's flag bit, so the flags promise one
#                            operand and the body carries another -> the text
#                            is untouched, the bytes are the same length and
#                            differ, and tileiras loses the stream. The flag
#                            bits are the whole of what says which optional
#                            operands a memory operation carries
#     ftoi-rounds-instead-of-truncates
#                            the writer gives `ftoi` the nearest-even
#                            rounding mode -> int_ops's text is untouched,
#                            its bytes are the same length and differ, and
#                            tileiras names the operation: only
#                            `nearest_int_to_zero` is supported. Written as
#                            a layer-2 mutant and measured its way here
#     bf16-tag-as-i16        the writer's type table gives bf16 the i16 tag
#                            -> vadd_bf16's text is untouched, its bytes are
#                            the same length and differ, and tileiras refuses
#                            them: addf wants a float tile. The bf16 twin of
#                            f64-tag-as-i64; a tag one off the other way
#                            (f16, 5) would assemble and only the device
#                            could tell
#     trig-extra-flags       the writer gives `sin` a flags varint, which is
#                            one byte none of knife T1's seven operations
#                            has -> trig_sweep's text is untouched, its
#                            bytes are one byte LONGER, and tileiras cannot
#                            parse the body: every operand index after the
#                            extra byte is read one place out of step. This
#                            is the whole reason those seven are on
#                            `float_op_has_flags`'s exclusion list, and
#                            nothing below layer 1 can see the difference
#     i16-tag-as-bf16        the writer's type table gives i16 the bf16 tag
#                            -> dtype_i16's text is untouched, its bytes are
#                            the same length and differ, and tileiras
#                            refuses them: addi wants an integer tile. The
#                            i16 twin of f64-tag-as-i64 and bf16-tag-as-i16,
#                            and the tag it takes is the OTHER two-byte one,
#                            so the file cannot be refused for its length
#     i64-payload-four-bytes the writer lays an i64 constant down four bytes
#                            wide instead of eight -> dtype_i64's text is
#                            untouched (the renderer prints the value, not
#                            the blob) and the constant section is SHORT, so
#                            the reader measures the blob against the type
#                            and refuses it. This is the type table's other
#                            half: a tag says what a tile holds and a
#                            payload has to be that wide
#     e4m3-tag-as-i8         the writer's type table gives f8E4M3FN the i8
#                            tag, which is the same one byte -> dtype_e4m3's
#                            text is untouched, its bytes are the same
#                            length and differ, and tileiras refuses them:
#                            ftof wants a float tile. It is the one mutant
#                            of the three fp8 tags, and what it shows is
#                            that the tag table is load-bearing for them at
#                            all; f8E5M2's own tag cannot be told from
#                            f8E4M3FN's below layer 2 (measured: swapping
#                            the two assembles clean), and no device this
#                            tree can reach accepts either
#     e8m0-rounding-as-nearest-even
#                            the writer stops keying ftof's rounding mode on
#                            its target and writes nearest_even everywhere
#                            -> dtype_e8m0's bytes are the same length and
#                            differ, and tileiras names the format: only
#                            `zero` and `positive_inf` are supported for
#                            f8E8M0FNU
#     e8m0-tag-as-f8e5m2     the same sentence from the other side: the
#                            writer gives f8E8M0FNU the f8E5M2 tag, so a
#                            `rounding<zero>` that was legal for the one
#                            target is illegal for the other and tileiras
#                            says `Only 'nearest_even' is supported`. The
#                            two together are what makes ftof_rounding a
#                            claim rather than a table
#     loop-carried-not-rolled-back
#                            the writer keeps counting after a `loop`'s
#                            block instead of rolling the value index back
#                            before numbering the loop's results ->
#                            loop_count's text is untouched, its bytes are
#                            the same length and differ, and tileiras
#                            refuses them: the store after the loop names
#                            an index past the last value. The `loop` twin
#                            of for-results-not-rolled-back, and a SEPARATE
#                            anchor rather than the same one: the two
#                            regions are written by two arms, and a reader
#                            who copied `for`'s arm without its last line
#                            would pass that mutant and fail this one
#     break-values-missing   the writer gives `break` an operand count of
#                            zero and writes none -> loop_count's text is
#                            untouched, the file is the same length (the
#                            Func section lost two operand indices and the
#                            padding after it took them back) and tileiras
#                            refuses it by TYPE: a break's operands must
#                            correspond to the parent loop's results. What
#                            `break` carries IS the loop's answer, and this
#                            is the layer at which that is checkable
#     scan-result-drops-the-dim
#                            the writer gives a `scan` the result types a
#                            `reduce` would have, the scanned dimension
#                            dropped -> prefix_sum's text is untouched, its
#                            bytes are the same length and differ, and
#                            tileiras refuses them: a scan's result has the
#                            shape of its operand. That is the one thing
#                            that separates the two operations' encodings
#                            beyond the opcode and the `reverse` byte, and
#                            layer 0 cannot see it (the renderer prints the
#                            types it was handed)
#
#     atomic-rmw-claims-weak-ordering
#                            the writer gives an `atomic_rmw_tko` the `weak`
#                            memory ordering (0) instead of `relaxed` (1)
#                            -> histogram's text is untouched (the renderer
#                            spells `relaxed` from its own table), its bytes
#                            are the same length and differ, and tileiras
#                            refuses them: `weak` is the ONE variant the
#                            atomics do not accept (Ops.td's OnlyVariants).
#                            `weak` means "assume nobody else touches this
#                            location", which is the negation of what an
#                            atomic is for, and the dialect refuses to let a
#                            kernel say both
#     overflow-attr-not-written
#                            the writer stops writing the `overflow`
#                            attribute of the three assumptions knife T4
#                            added, so the reader takes the first operand
#                            index for the enum -> attr_overflow's text is
#                            untouched, its Func section is three bytes
#                            short, and tileiras answers `invalid integer
#                            value for enum type: 15`. The three values
#                            are assumptions the COMPILER may make and no
#                            corpus can see them, so this is where they
#                            are covered and the ledger says so
#     atomic-memory-attrs-swapped
#                            the writer swaps the memory ordering and the
#                            memory scope of the three suffixed atomic
#                            modes, which is the copy-paste error a table
#                            of triples invites -> attr_memsem's text is
#                            untouched (the renderer has its own table),
#                            its bytes are the same length and differ, and
#                            tileiras refuses them: 3 is not a memory
#                            scope. The same anchor carries all six values
#                            (three orderings, three scopes)
#     rmw-addf-as-add        the writer gives the `addf` atomic mode the
#                            integer `add`'s enum value -> attr_addf's
#                            text is untouched, its bytes are the same
#                            length and differ, and tileiras refuses them:
#                            `add` works only with i32 and i64. The two
#                            modes are one enum and neighbours in it, so
#                            this is the one byte between an integer sum
#                            and a float one
#     atomic-cas-writes-an-rmw-mode
#                            the writer gives `atomic_cas_tko` a `mode`
#                            byte, which is the copy of the read-modify-write
#                            block above that a reader of these two
#                            operations is one keystroke away from ->
#                            cas_swap's text is untouched, its bytes are ONE
#                            LONGER, and tileiras loses the stream: every
#                            operand after the mode is read one place out of
#                            step. The two atomics differ in exactly this
#                            attribute and in the operand count, and this is
#                            the half of that a byte golden would simply be
#                            re-recorded over
#     global-record-alignment-dropped
#                            the Global section's record loses its fourth
#                            varint (the alignment) -> global_table's text
#                            is untouched, its bytes are the same length
#                            and differ, and the reader refuses the section
#                            before reading a record: two globals do not
#                            fit in a payload that holds one
#     global-visibility-omitted-at-13-3
#                            the writer stops emitting the two fields the
#                            record grew at 13.3, `symbol_visibility` and
#                            `constant`, from a 13.3 file -> global_table's
#                            text is untouched, its bytes are the same
#                            length (the Func section's padding absorbs the
#                            four the record loses) and differ, and the
#                            reader runs off the end of the section.
#                            This is knife T7's
#                            global-visibility-written-at-13-2 mirrored:
#                            that one wrote six varints into a 13.2 file and
#                            became the correct shape when knife T8 moved
#                            the pin, so T8 retired it and put this in its
#                            place. Both are the same wall, from the two
#                            sides
#     exp-rounding-unwritten `exp` stops writing the `rounding_mode` that
#                            became a required attribute at 13.3 -> sigmoid's
#                            text is untouched, its Func section is one byte
#                            shorter, and the reader takes the source
#                            operand's index for the rounding mode
#     mmaf-flags-unwritten   `mmaf` stops writing the flags varint that
#                            exists from 13.3 on (its `fast_acc` bit) ->
#                            matmul's text is untouched, its Func section is
#                            one byte shorter, and the reader takes the first
#                            operand for the flags word
#     header-minor-still-2   the header says 13.2 while the body is written
#                            in the 13.3 shapes -> global_table's text is
#                            untouched, its bytes are the same length and
#                            differ in ONE byte, the tenth. It is the only
#                            mutant here that changes the reader's mind
#                            about the whole file rather than about one
#                            operation, and what it measures is that the
#                            version in the header is load bearing
#     get-global-symbol-not-written
#                            `get_global` stops writing its symbol, which
#                            is one varint (a FlatSymbolRefAttr is a string
#                            table index and nothing else) -> global_table's
#                            text is untouched, its bytes are the same
#                            length and differ, and the reader takes
#                            `reshape`'s opcode for the string index
#
#     alloca-flags-unwritten
#                            `alloca` stops writing its flags varint, which
#                            exists at every version because its one
#                            optional field is as old as the operation ->
#                            alloca_scratch's text is untouched, its Func
#                            section is one byte short (the FILE is the same
#                            length, section padding absorbs it) and the
#                            reader loses the stream from there
#     alloca-alignment-as-num-elem
#                            `alloca` writes its element count where its
#                            alignment belongs. Both are bare inline
#                            varints, so only the dialect's verifier can
#                            tell them apart, and only because ALLOCA_ELEMS
#                            is not a power of two -> alloca_scratch's text
#                            is untouched, its Func section is one byte
#                            longer, and tileiras names the alignment
#     mmaf-scaled-scale-operand-missing
#                            `mmaf_scaled` writes four operands instead of
#                            five -> mmaf_scaled_e4m3's text is untouched,
#                            its Func section is one byte short, and the
#                            reader hands the operation the next
#                            instruction's first varint as a scale tile.
#                            Nothing is variadic here, so no count in the
#                            stream repeats the arity
#     mmaf-scaled-writes-a-flags-word
#                            `mmaf_scaled` writes a flags varint it does
#                            not have. It is the mirror of
#                            mmaf-flags-unwritten and the sibling
#                            comparison that makes the absence load
#                            bearing: `mmaf` gained an optional field at
#                            13.3 and writes the word, `mmaf_scaled` has
#                            none at any version and does not ->
#                            mmaf_scaled_e4m3's Func section is one byte
#                            longer and every operand after the word is
#                            read one place out of step
#
#     ptr-flags-unwritten    the pointer type stops writing the bitfield
#                            word it has from 13.4 on (its optional
#                            `ptr_attr`) -> vadd's text is untouched, its
#                            Type section is one byte short and the file
#                            the same length, and the reader takes the
#                            pointee's index for the bitfield and runs out
#                            of entry before the pointee
#     ftoi-flags-unwritten   `ftoi` stops writing the flags varint it has
#                            from 13.4 on (its `saturating` bit) ->
#                            int_ops's text is untouched, its Func section
#                            is one byte short, and the reader takes the
#                            rounding mode (6) for the signedness
#     view-inbounds-unwritten
#                            `load_view_tko` and `store_view_tko` stop
#                            writing the `inbounds` array that is required
#                            from 13.4 on -> view_transpose's text is
#                            untouched, its Func section is six bytes short
#                            (two operations, a count and two elements
#                            each), and the reader takes the view for the
#                            count and loses the operand stream
#     view-inbounds-all-true
#                            the `inbounds` array is written all true
#                            whatever the kernel promised -> view_transpose's
#                            text is untouched and its bytes differ at the
#                            same length. 13.5 accepts them; the independent
#                            decoder must expose exactly two invented true
#                            promise arrays (the 13.4 refusal is historical,
#                            docs 6.32). Dawn's padding constraint remains.
#     view-inbounds-promise-dropped
#                            the array is written all false whatever the
#                            kernel promised -> view_inbounds's text is
#                            untouched, its bytes are the same length and
#                            differ, tileiras ACCEPTS them, and the cubin's
#                            code is the unpromised kernel's, byte for byte:
#                            the one claim here only the assembler's output
#                            can see
#     header-minor-still-3   the header says 13.3 while the body is written
#                            in the 13.4 shapes -> view_transpose's text is
#                            untouched, its bytes differ in the tenth byte
#                            only, and the reader takes the tensor view's
#                            bitfield word for its element type. On vadd the
#                            same lie is ACCEPTED: a 13.3 reader takes the
#                            pointer's bitfield word (0) for the pointee,
#                            which is f64 at index 0 there anyway
#
#     fpowi-exponent-as-float
#                            `fpowi` writes its base where its exponent
#                            belongs -> powi_sweep's text is untouched, the
#                            file the same length, and tileiras names the
#                            exponent: it is an i1, i8, i16 or i32 tile and
#                            an f64 one is not
#     fpowi-as-fpowf         `fpowi` is written with `fpowf`'s opcode. The
#                            two records have one shape (a result type and
#                            two operands, no attribute), so only the
#                            operand TYPES tell them apart -> the same
#                            length, and tileiras says `fpowf`'s exponent
#                            must be a float
#     insert-source-and-destination-swapped
#                            `insert` writes the destination before the
#                            subtile -> insert_tile's text is untouched, the
#                            file the same length, and the result type (the
#                            whole tile) no longer matches the operand in
#                            the destination's place
#     insert-index-dropped   `insert` writes one slice index fewer than the
#                            tile has dimensions, and says so in its operand
#                            count -> insert_tile's Func section is two bytes
#                            short (one an insert) and tileiras counts the
#                            indices
#     loop-return-as-break   every `return` is written with `break`'s opcode.
#                            The four terminators share one record shape, so
#                            the file is the same length; the first one the
#                            reader meets in loop_return is the early exit
#                            inside the loop, and a `break` with no operands
#                            does not match a loop that carries three values
#                            (the token is one of them)
#     ftof-zero-as-nearest-away
#                            `ftof` toward zero is written as ties away from
#                            zero -> attr_ftof's text is untouched, the file
#                            the same length, and tileiras cites bytecode
#                            13.4's table for the first pair that does not
#                            take the mode (f64 to f32)
#
#     fence-written-as-gdc-wait
#                            `memory_fence_alias_tko` is written with
#                            `gdc_wait_tko`'s opcode -> token_fences' text is
#                            untouched, the file the same length, and the
#                            fence's token index is read as the gdc record's
#                            flags word, so an operand index runs off the
#                            value table
#     gdc-token-flag-unwritten
#                            the `gdc_*` pair write a flags word of 0 and the
#                            token operand anyway -> the same length, and
#                            tileiras loses its place two operations later
#     gdc-operand-count-written
#                            the `gdc_*` pair write a count of one before
#                            their token -> token_fences' Func section is two
#                            bytes longer (one per signal), and tileiras
#                            refuses it the way it refuses the mutant above,
#                            one byte later
#     e5m3-tag-as-e8m0       the writer gives `f8E5M3FNU` the tag of
#                            `f8E8M0FNU` -> dtype_e5m3 is four bytes shorter
#                            and the first `ftof` is refused by its rounding
#                            mode
#     type-tag-written-as-one-byte
#                            the writer puts a type tag down as a byte and not
#                            a varint -> the two-byte tag 130 is mangled and
#                            the reader loses its place in the function
#     producer-index-off-by-one
#                            the writer points the Producer section one string
#                            early -> vadd_producer's text is untouched, its
#                            bytes are the same length and differ, tileiras
#                            still assembles them (it is a valid program), and
#                            the first line tileirdisasm prints is the entry
#                            name where the producer was
#     producer-under-13-2-header
#                            the pinned minor is 2, under which the Producer
#                            section does not exist -> the writer REFUSES
#                            vadd_producer (non-zero exit, the refusal on
#                            stderr, no file) on both backends, and still
#                            encodes vadd, which carries no producer
#     debug-line-off-by-one  every instruction's line in the Debug section moves
#                            down one -> vadd_debug's text is untouched, its
#                            bytes differ, tileiras assembles them, the
#                            tileirdisasm -g table and the --lineinfo
#                            .debug_line both move, and the default -O3 cubin
#                            is byte for byte the golden's
#     debug-count-short      the Debug section states one index entry too few
#                            -> same size, and tileiras and tileirdisasm both
#                            refuse the file
#
# Sharding: the work items are the kernels and the mutants in one list, which
# matrix.txt records. Both halves cost real time, so splitting by kind would
# leave one job carrying the slower half. The cost model, as measured
# 2026-10-03: a kernel is two JVM starts and two native runs, 6.5 to 11s on
# CI (the fast and the slow runner, about 1.5x apart) and about 6.5s here
# (knife T17's full run); a mutant is one `__emitc` and one cc of the whole
# program plus its runs, 39 to 50s on CI at -O2 and 33.6s here, 16.7s here
# at -O0 (mutant_project); each shard also pays one -O2 clean build and the
# JVM's first start, 25 to 48s on CI. `--shard I/N` takes every Nth item of
# the mixed list, which divides both halves at once and also spreads the
# outliers (`reverse` alone costs five average kernels).
#
# What is divided is the items, never a verdict. A kernel's four runs, its
# two goldens and its assembly all happen inside one shard, and a mutant's
# comparisons are against the recorded goldens on disk rather than against
# this shard's own kernel output -- so a mutant and the clean kernel it names
# may land in different shards and the conjunction still holds, as long as
# every item runs somewhere. That last clause is the one new way to be wrong,
# and it is the only thing a shard cannot vouch for about itself: each writes
# down what it ran and scripts/mutant-coverage/check.py holds the union to
# matrix.txt.
#
# The anchor each mutant rewrites is its entry in mutate.py and must match
# exactly once, so a refactor that moves it fails before any build instead of
# silently un-mutating: mutation-anchor-preflight.py checks every entry on
# every push, and mutate.py checks the one it applies here. Without tileiras
# the three writer mutants still assert their byte-level halves and print
# SKIP for the verdict.
# shellcheck disable=SC2016  # the refusals are Dawn source, quoted verbatim on purpose
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/tile-golden"
kernels=(
  dot_f16 lora_out ssm_scan geglu
  token_embed attn_scores sum_diff matmul_i8
  erf_sweep gae seg_scan compact
  sort_rank histogram scatter_perm f16_ops
  matmul_f16 lora_base reverse batched_matmul_f16
  max_subarray prefix_sum merge_rank lin_attn_s
  attn_bwd_mmt silu lora_hidden mse
  argmax lin_attn_out cas_swap conv2d
  reduce_sum softmax linrec vadd_tail
  xattn_scores matmul xattn_context ppo_loss
  monte_carlo jacobi rms_norm dot
  vadd_bf16 elemops dpo_loss copy
  mathops gqa_context matpow_step swiglu_down
  sigmoid relu kv_context kv_scores
  attn_bwd_ds invert grpo_row foldif
  ols_gram int_ops vadd fused_rms_norm
  kmeans_assign ols_beta gqa_scores ols_elim
  max_pool grpo_adv vadd_f32 leaky_relu
  subarray_sum layer_norm sum count_eq
  clip rgb_gray kmeans_centroid group_norm
  gaussian_blur transpose_tail attn_softmax conv3d
  depthwise_conv1d batched_matmul attn_context nearest_idx
  swiglu_proj batch_norm transpose rainbow
  swiglu_act agent_step matvec interleave
  attn_decay mha_context conv1d attn_causal
  cce_row cce_mean apsp_step mha_scores
  dequant attn_alibi subarray_sum2d attn_sinks
  swiglu_half subarray_sum3d attn_window
  gpt_ln gpt_qkv gpt_scores gpt_context
  gpt_dense gpt_fc gpt_gelu gpt_down
  llama_rms llama_qkv llama_rope llama_scores
  llama_out llama_ffn llama_down
  trig_sweep rope shape_ops grid_stride
  token_join ptr_roundtrip ptr_recast
  dtype_i16 dtype_i64 dtype_tf32 dtype_e4m3
  dtype_e5m2 dtype_e8m0 e8m0_source dtype_i4 dtype_e2m1
  pack_roundtrip
  loop_count loop_bound loop_until loop_none
  attr_round attr_nan attr_ftz attr_approx attr_exp2
  attr_overflow attr_memsem attr_addf attr_ucmp
  assert_pass assert_fail print_tile assume_divby
  assume_same assume_bounded
  global_table global_ctl global_scratch global_flags global_syms
  hint_entry hint_memory hint_view
  alloca_scratch alloca_two alloca_ctl mmaf_scaled_e4m3
  mmaf_scaled_e5m2 mmaf_scaled_fp4_e8m0_v16 mmaf_scaled_fp4_e8m0_v32 mmaf_scaled_fp4_e4m3_v16 mmaf_scaled_fp4_e5m3_v32
  mmaf_scaled_e5m2_acc mmaf_scaled_fp4_e8m0_v16_acc
  view_transpose view_max_pool view_conv2d view_padding view_pad_i32
  view_dyn_transpose view_tensor_shape view_index_space
  view_conv1d view_token_embed view_atomic view_atomic_bf16 view_stride_pad view_gather_pad
  insert_tile powi_sweep loop_return attr_sat attr_ftof attr_xchg token_fences
  view_inbounds view_inbounds_off view_inbounds_dim
  flash_attn idx_softmax carry_extent flash_attn_bf16 flash_attn_bf16_demo
  flash_bf16_sm90_d64 flash_bf16_sm90_d128 flash_bf16_sm100_d64 flash_bf16_sm100_d128
  flash_bf16_tail flash_bf16_tail_sm90_d64 flash_bf16_tail_sm90_d128 flash_bf16_tail_sm100_d64 flash_bf16_tail_sm100_d128
  matmul_sm90 matmul_sm100
  matmul_f16_sm90 matmul_f16_sm100 matmul_i8_sm90 matmul_i8_sm100
  gemm_f16 gemm_f16_sm90 gemm_f16_sm100 gemm_scale_f16 gemm_bias_relu_f16 gemm_f16_tail gemm_f16_tail_sm90 gemm_f16_tail_sm100 gemm_scale_f16_tail gemm_bias_relu_f16_tail gemm_f16_m_tail gemm_f16_n_tail gemm_f16_k_tail gemm_f16_short_k
  gemm_f32 gemm_f32_sm90 gemm_f32_sm100 gemm_scale_f32 gemm_bias_relu_f32 gemm_f32_tail gemm_f32_tail_sm90 gemm_f32_tail_sm100 gemm_scale_f32_tail gemm_bias_relu_f32_tail gemm_f32_m_tail gemm_f32_n_tail gemm_f32_k_tail gemm_f32_short_k
  rmsnorm_bf16 rmsnorm_bf16_tail rmsnorm_f16_tail rmsnorm_f32_large fused_rmsnorm_bf16_tail fused_rmsnorm_bf16_large fused_rmsnorm_f16_tail fused_rmsnorm_f32_large
  softmax_bf16 softmax_bf16_tail softmax_f16_tail softmax_f32_large causal_softmax_bf16_tail causal_softmax_bf16_large causal_softmax_f16_tail causal_softmax_f32_large
  rope_half_bf16 rope_half_bf16_narrow rope_half_f16_wide rope_half_f32_long rope_interleaved_bf16 rope_interleaved_bf16_narrow rope_interleaved_f16_wide rope_interleaved_f32_tail
  swiglu_bf16 swiglu_bf16_tail swiglu_f16_tail swiglu_f32_large swiglu_packed_bf16_odd swiglu_packed_bf16_tail swiglu_packed_f16_large swiglu_packed_f32_large
  gqa_fa_bf16_g4 gqa_fa_bf16_g3_tail gqa_fa_f16_mqa gqa_fa_bf16_decode causal_gqa_fa_bf16_g4 causal_gqa_fa_bf16_prefill causal_gqa_fa_f16_d128 causal_gqa_fa_bf16_mqa_dec
  split_kv_bf16_g4_s4_part split_kv_bf16_g4_s4_combine split_kv_bf16_g7_tail_s8_part split_kv_bf16_g7_tail_s8_combine split_kv_f16_g8_s16_part split_kv_f16_g8_s16_combine split_kv_bf16_g1_s1_part split_kv_bf16_g1_s1_combine
  ce_bf16_tail ce_bf16_v32k ce_bf16_v50257 ce_bf16_v128k ce_f16_v152k ce_f32_v32k ce_smooth_bf16_v50257 ce_reduce_mean
  layernorm_bf16_d768 layernorm_bf16_tail layernorm_f16_d1539 layernorm_f32_large layernorm_nobias_bf16 res_layernorm_bf16_tail res_layernorm_bf16_large res_layernorm_f16_d3072
  paged_kv_gqa_p16_d64_bf16 paged_kv_gqa_p16_d128_bf16 paged_kv_gqa_p32_d128_f32 paged_kv_gqa_p64_d128_bf16 paged_kv_p128_subblk_bf16 paged_kv_mqa_wide_g32_bf16 paged_kv_empty_splits_bf16 paged_kv_gqa_p16_d128_f16
  fp8_blk_gemm_sq_f32 fp8_blk_gemm_tn128_bf16 fp8_blk_gemm_tail_f32 fp8_blk_gemm_longk_f32 fp8_blk_gemm_llm_bf16 fp8_mxfp8_gemm_sq_f32 fp8_mxfp8_gemm_tail_f32 fp8_mxfp8_gemm_llm_bf16
  gemm_bf16 gemm_bf16_sm90 gemm_bf16_sm100 gemm_scale_bf16 gemm_bias_relu_bf16 gemm_bias_relu_bf16_sm100
  matmul_tail matmul_f16_tail matmul_f16_tail_sm90 matmul_f16_tail_sm100 matmul_i8_tail_sm100
  gemm_bf16_tail gemm_bf16_tail_sm90 gemm_bf16_tail_sm100 gemm_scale_bf16_tail gemm_bias_relu_bf16_tail gemm_bias_relu_bf16_tail_sm100
  scalar_scale scalar_len scalar_loop scalar_wide
  entry6_dynamic entry6_project1 entry6_project3
  read_layout_g3 read_layout_g1 read_layout_mqa read_repeat read_mask
  dtype_e5m3 mmaf_scaled_e5m3
  vadd_producer vadd_debug foldif_debug
  bitwise_i8 bitwise_i16 bitwise_i32 bitwise_i64 bitwise_mask
  shift_i8 shift_i16 shift_i32 shift_i64
  staged_unit staged_value staged_nested staged_one staged_load staged_store staged_for staged_atomic staged_asym staged_effect_nested)
cc_bin="${CC:-cc}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# shellcheck source=scripts/mutant-coverage/shard.sh
source "$root/scripts/mutant-coverage/shard.sh"
shard_parse "$@"
if [ "${#shard_rest[@]}" -gt 0 ]; then set -- "${shard_rest[@]}"; else set --; fi

mode=check
tileiras="${TILEIRAS:-}"
without_tileiras=no
only=
prepare=
prebuilt=
while [ $# -gt 0 ]; do
  case "$1" in
    --record) mode=record ;;
    --tileiras) tileiras="$2"; shift ;;
    --without-tileiras) without_tileiras=yes ;;
    --only) only="$2"; shift ;;
    --prepare) prepare="$2"; shift ;;
    --prebuilt) prebuilt="$2"; shift ;;
    *) echo "usage: run.sh [--record] [--shard I/N] [--only <item>] [--tileiras <bin> | --without-tileiras]" >&2; exit 2 ;;
  esac
  shift
done

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

if [ -n "$prepare" ]; then
  [ -z "$prebuilt" ] && [ -z "$only" ] && [ "$mode" = check ] && [ "$shard_total" = 1 ] ||
    fail "--prepare requires an unsharded clean build"
  mkdir -p "$prepare"
  prepare="$(cd "$prepare" && pwd)"
  without_tileiras=yes
fi
if [ -n "$prebuilt" ]; then
  [ "$mode" = check ] || fail "--prebuilt cannot record goldens"
  prebuilt="$(cd "$prebuilt" && pwd)"
  python3 -B "$root/scripts/tile-prep/full.py" native-verify "$prebuilt" ||
    fail "prebuilt runtime and clean native identity mismatch"
fi

# The executable work items, in run order: the kernels above, then the mutants
# in the order their blocks appear below. matrix.txt is the persistent record
# scripts/mutant-coverage/check.py reads; the two are held equal in both
# directions here, so an item added to one place cannot go missing from the
# other, and run_item holds the running order to it as well.
mutants=(
  e8m0-lower-no-magnitude
  drop-store-token
  load-dtype-f64
  make-token-as-iota
  store-token-unwritten
  f64-tag-as-i64
  loop-token-not-carried
  region-stack-pop
  for-results-not-rolled-back
  addf-no-rounding
  bf16-tag-as-i16
  load-pad-flag-as-token
  ftoi-rounds-instead-of-truncates
  scan-result-drops-the-dim
  atomic-rmw-claims-weak-ordering
  atomic-cas-writes-an-rmw-mode
  trig-extra-flags
  join-tokens-operand-count-wrong
  cat-dim-swapped
  int-to-ptr-as-ptr-to-int
  ptr-to-int-as-int-to-ptr
  ptr-to-ptr-as-bitcast
  i16-tag-as-bf16
  i64-payload-four-bytes
  e4m3-tag-as-i8
  e8m0-rounding-as-nearest-even
  e8m0-tag-as-f8e5m2
  loop-carried-not-rolled-back
  break-values-missing
  overflow-attr-not-written
  atomic-memory-attrs-swapped
  rmw-addf-as-add
  assert-message-tagged
  print-tko-token-unwritten
  assume-divby-tag-as-same-elements
  assume-same-elements-payload-four-bytes
  assume-bounded-bounds-swapped
  global-record-alignment-dropped
  global-visibility-omitted-at-13-3
  get-global-symbol-not-written
  visibility-private-written-as-public
  constant-flag-as-mutable
  hint-dictionary-count-wrong
  hint-tag-as-dictionary
  hint-flag-bit-misplaced
  hint-entry-flag-dropped
  hint-view-flag-bit-misplaced
  hint-view-after-inbounds
  hint-view-store-flag-dropped
  exp-rounding-unwritten
  mmaf-flags-unwritten
  header-minor-still-2
  alloca-flags-unwritten
  alloca-alignment-as-num-elem
  mmaf-scaled-scale-operand-missing
  mmaf-scaled-writes-a-flags-word
  i4-tag-as-i8
  e2m1-tag-as-i4
  unpack-as-pack
  pack-result-shape-unhalved
  tensor-view-tag-as-ptr
  partition-view-padding-inline-flag-at-13-3
  padding-nan-on-integer-elements
  dynamic-dim-written-static
  tensor-shape-as-index-space-shape
  index-space-shape-as-tensor-shape
  make-strided-view-as-partition-view
  make-gather-view-as-strided-view
  gather-sparse-dim-and-tensor-view-swapped
  atomic-red-scope-and-mode-swapped
  atomic-red-value-and-token-swapped
  ptr-flags-unwritten
  ftoi-flags-unwritten
  view-inbounds-unwritten
  header-minor-still-3
  fpowi-exponent-as-float
  fpowi-as-fpowf
  insert-source-and-destination-swapped
  insert-index-dropped
  loop-return-as-break
  ftof-zero-as-nearest-away
  out-along-twice-accepted
  scalar-param-as-ptr
  scalar-dtype-as-i32
  scalar-arg-index-shifted
  scale-baked-again
  view-inbounds-all-true
  view-inbounds-promise-dropped
  fence-written-as-gdc-wait
  gdc-token-flag-unwritten
  gdc-operand-count-written
  e5m3-tag-as-e8m0
  type-tag-written-as-one-byte
  producer-index-off-by-one
  producer-under-13-2-header
  debug-line-off-by-one
  debug-count-short
  mask-and-as-andi bits-witness-mismatch bits-type-rejections plan-type-rejections
  shift-count-unmasked shift-witness-mismatch
  staged-type-rejections staged-if-checks staged-rank-accepted staged-dtype-accepted staged-one-arm-accepted
  staged-eager-arm staged-invariance
  staged-token-checks staged-token-unmerged staged-token-join staged-fork-accepted staged-write-leaks
  flash-output-f64 flash-output-one-f64 flash-output-bf16
  flash-exp-swapped flash-exp-ftz-dropped flash-div-exact flash-div-ftz-dropped flash-l-rounded flash-p-unrounded
  flash-demo-scale-constant flash-demo-last-kv flash-demo-no-rescale
  f16gemm-type-rejections gemm-type-rejections f32gemm-type-rejections
  f16gemm-acc-f16 f16gemm-k-floor f16gemm-bias-after-convert f16gemm-relu-before-bias f16gemm-scale-dropped f16gemm-no-pad f16gemm-out-roundup f16gemm-bias-short
  f32gemm-narrow-a f32gemm-narrow-b f32gemm-narrow-both f32gemm-carry-narrowed f32gemm-carry-zeroed
  rmsnorm-type-rejections rmsnorm-div-padded-d rmsnorm-drop-eps rmsnorm-eps-outside-sqrt rmsnorm-narrow-acc rmsnorm-drop-gamma rmsnorm-early-narrow rmsnorm-drop-residual rmsnorm-out-roundup rmsnorm-pad-posinf rmsnorm-no-pad rmsnorm-use-rsqrt
  softmax-type-rejections softmax-no-max-subtract softmax-pad-zero softmax-pad-posinf softmax-no-pad softmax-online-drop-alpha softmax-online-zero-alpha softmax-causal-drop-mask softmax-causal-strict-lt softmax-causal-drop-offset softmax-narrow-acc softmax-out-roundup
  rope-type-rejections rope-sign-flip-y0 rope-sign-flip-y1 rope-swap-cos-sin rope-drop-pos-offset rope-offset-as-tile rope-half-as-interleaved rope-interleaved-as-half rope-narrow-rotate rope-out-roundup rope-trig-narrow-bf16 rope-drop-y1-store
  swiglu-type-rejections swiglu-drop-silu swiglu-swap-gate-up swiglu-exp-pos-sign swiglu-drop-one swiglu-drop-up swiglu-packed-pad-offset swiglu-packed-wrong-stride swiglu-narrow-silu swiglu-early-narrow-mul swiglu-narrow-trunc swiglu-out-roundup
  gqa-fa-type-rejections gqa-fa-drop-scale gqa-fa-drop-log2e gqa-fa-drop-prefix-mask gqa-fa-drop-causal-mask gqa-fa-causal-strict-lt gqa-fa-causal-drop-offset gqa-fa-causal-early-stop-short gqa-fa-drop-online-alpha gqa-fa-drop-v-rescale gqa-fa-ignore-kv-len gqa-fa-out-roundup
  splitkv-type-rejections splitkv-bad-kv-start splitkv-short-kv-end splitkv-drop-scale splitkv-drop-log2e splitkv-drop-tail-mask splitkv-ignore-kv-len splitkv-drop-empty-guard splitkv-part-drop-online-alpha splitkv-part-wrong-lse splitkv-combine-drop-lse-max splitkv-combine-unweighted-avg
  ce-type-rejections ce-drop-pad-neginf ce-drop-online-alpha ce-drop-shift-m ce-drop-target-sub ce-bad-tgt-block ce-drop-tgt-col-mask ce-drop-ignore-guard ce-hardcode-ignore-100 ce-lse-wrong-sign ce-smooth-drop-tail-mask ce-reduce-count-ignored
  ln-type-rejections ln-drop-mean ln-naive-ex2-var ln-drop-var-tail-mask ln-drop-welford-cross-term ln-div-padded-d ln-drop-eps ln-drop-gamma ln-drop-beta ln-drop-residual ln-use-rsqrt ln-out-roundup
  paged-kv-type-rejections paged-kv-bad-btable-group paged-kv-drop-btable paged-kv-v-reads-k paged-kv-wrong-hkv paged-kv-drop-tail-mask paged-kv-bad-subblk paged-kv-drop-empty-guard paged-kv-ignore-seq-len paged-kv-drop-log2e
  fp8-invalid-plan-reject fp8-mxfp8-bad-block fp8-arch-refuse-sm86 fp8-mxfp8-refuse-sm90 fp8-blk-drop-sa fp8-blk-drop-sb fp8-blk-no-reset-mma fp8-blk-bad-k-scale-idx fp8-blk-bad-sb-n-idx fp8-blk-swap-ab fp8-mxfp8-swap-scales fp8-mxfp8-bad-k-scale
  gemm-bias-after-convert gemm-relu-before-bias gemm-scale-dropped
  fa-tail-no-mask fa-tail-q-roundup fa-tail-extent-short
  mm-tail-k-floor mm-tail-no-pad mm-tail-out-roundup
  gemm-tail-no-pad gemm-tail-out-roundup gemm-tail-bias-extent-short
  entry6-type-rejections entry6-source-controls
  entry6-n-constant entry6-view-capacity entry6-loop-floor entry6-unmarked entry6-sixth-as-pointer entry6-erase-projection
  read-layout-type-rejections read-group-axis read-group-zero read-group-div2 read-group-shift read-n-constant read-loop-floor read-view-capacity read-live-stride read-no-mask
  scaled-mma-combinations
  combiner-contract-checks combiner-capture-check-dropped combiner-rank-check-dropped combiner-region-check-dropped
  dynamic-geometry-checks dynamic-extent-check-dropped dynamic-suffix-check-dropped dynamic-metadata-limited-to-i32
  idx-bounds-checks
  idx-check-dropped
  geometry-check-dropped
  pointer-check-dropped
  ceil-div-overflows
  suffix-check-dropped
  suffix-positive-wrap-accepted
  prefix-check-dropped
  row-major-check-dropped
  idx-lower-check-dropped
  pointer-lower-check-dropped
  metadata-limited-to-i32
  metadata-four-bytes
  i32-tag-as-f32
  i32-payload-two-bytes
  f32-tag-as-tf32
  f32-payload-two-bytes
  f16-tag-as-i16
  f16-payload-one-byte
  i1-tag-as-i8
  i1-payload-three-bytes
)
items=("${kernels[@]}" "${mutants[@]}")

printf '%s\n' "${items[@]}" > "$work/matrix.executable"
grep -v '^#' "$here/matrix.txt" | grep -v '^$' > "$work/matrix.recorded" || true
cmp -s "$work/matrix.executable" "$work/matrix.recorded" || {
  diff -u "$work/matrix.recorded" "$work/matrix.executable" >&2 || true
  fail "matrix.txt and the runner's executable item list disagree"
}

if [ -n "$only" ]; then
  printf '%s\n' "${items[@]}" | grep -xF "$only" >/dev/null || fail "no kernel or mutant named $only"
  # One item is not a shard's worth of coverage, so it must not be filed as one.
  MUTANT_COVERAGE_DIR=
fi
if [ "$mode" = record ] && [ "$shard_total" != 1 ]; then
  fail "--record re-records every golden, so it cannot run on one shard of the matrix"
fi

shard_begin tile-golden

# True when this shard -- and --only, if given -- is the one to run the named
# item. Called once per item in run order, which is also how the running order
# is held to matrix.txt: round-robin reads positions off that file, so a block
# moved without the list moving with it would silently change which shard runs
# it, and no PASS line would look any different.
item_position=0

# Per-item wall clock, when ITEM_TIMES names a file: the deal in matrix.txt is
# only as good as the costs it was computed from, and the last two knives
# balanced that table by eye and got it wrong. One tick per run_item plus one
# at the end, so each item's line is the time from its own start to the next
# one's. Off by default and free when off.
_last_item=""
_last_time=0
_item_tick() { # name-just-finished-or-empty
  [ -n "${ITEM_TIMES:-}" ] || return 0
  local now=${EPOCHREALTIME/,/.}
  if [ -n "$_last_item" ]; then
    awk -v n="$_last_item" -v a="$_last_time" -v b="$now" 'BEGIN{printf "%s %.2f\n", n, b-a}' >> "$ITEM_TIMES"
  fi
  _last_item="$1"
  _last_time=$now
}
run_item() { # name
  local name="$1" position=$item_position
  _item_tick "$name"
  item_position=$(( item_position + 1 ))
  [ "${items[$position]}" = "$name" ] ||
    fail "run order: matrix position $position is ${items[$position]}, the runner reached $name"
  if [ -n "$only" ]; then
    [ "$name" = "$only" ] || return 1
  elif shard_skips "$position"; then
    return 1
  fi
  shard_record "$name"
}

if command -v md5sum > /dev/null 2>&1; then
  digest() { md5sum "$1" | cut -d' ' -f1; }
else
  digest() { md5 -q "$1"; }
fi

toolchain_value() { # key
  awk -v k="$1" '$1 == k { print $2; exit }' "$here/toolchain.txt"
}
want_bytecode="$(toolchain_value bytecode)"
want_tileiras="$(toolchain_value tileiras)"
gpu_name="$(toolchain_value gpu-name)"
if [ -z "$want_bytecode" ] || [ -z "$want_tileiras" ] || [ -z "$gpu_name" ]; then
  fail "toolchain.txt must name bytecode, tileiras and gpu-name"
fi

# ---------------------------------------------------------------- tileiras

if [ "$without_tileiras" = yes ]; then
  tileiras=""
else
  [ -n "$tileiras" ] || tileiras="$(command -v tileiras || true)"
  [ -n "$tileiras" ] ||
    fail "no tileiras: run scripts/tile-golden/install-tileiras.sh <dir> and pass --tileiras <path> (or set TILEIRAS), or pass --without-tileiras to skip layer 1"
  [ -x "$tileiras" ] || fail "tileiras is not executable: $tileiras"
  "$tileiras" --version > "$work/tileiras.version" 2>&1 ||
    { cat "$work/tileiras.version" >&2; fail "tileiras --version failed"; }
  grep -q "V${want_tileiras}\b" "$work/tileiras.version" ||
    { cat "$work/tileiras.version" >&2; fail "tileiras is not the pinned ${want_tileiras} (toolchain.txt)"; }
  echo "PASS  tileiras: $tileiras is V${want_tileiras}"
fi

"$root/bin/dawn" --version > /dev/null

# The runtime is compiled once; every native build below links this object.
rt_obj="$work/dawn_rt.o"
if [ -n "$prebuilt" ]; then
  rt_obj="$prebuilt/dawn_rt.o"
else
"$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  -I "$root/runtime/c" -c -o "$rt_obj" "$root/runtime/c/dawn_rt.c" ||
  fail "the C runtime does not compile"
fi

# A project over a copy of (or the real) packages/tileir, and the real
# packages/tileref: kernels.dawn takes the static global tables the T7 and TG
# kernels bake in from the same functions the host references answer with.
# An optional third argument names a per-family kernel source
# (`scripts/tile-golden/families/<k>/kernels.dawn`), copying any sibling
# helper `.dawn` modules from that family directory into `src/`.
project() { # dir, package-dir[, kernel-source-rel]
  local dst="$1" pkg="$2" ksrc="${3:-scripts/tile-golden/kernels.dawn}"
  mkdir -p "$dst/src"
  cp "$root/$ksrc" "$dst/src/main.dawn"
  if [ "$ksrc" != "scripts/tile-golden/kernels.dawn" ]; then
    local fdir sib
    fdir="$(dirname "$root/$ksrc")"
    for sib in "$fdir"/*.dawn; do
      [ -f "$sib" ] || continue
      [ "$(basename "$sib")" = "kernels.dawn" ] && continue
      cp "$sib" "$dst/src/$(basename "$sib")"
    done
  fi
  cat > "$dst/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$pkg"
tileref = "$root/packages/tileref"
TOML
}

# Resolve which kernel source owns golden stem <k> from families.json
# (working tree so --record and sandbox runs work before commit).
kernel_source_for_stem() { # stem
  local manifest="$root/scripts/tile-gpu-diff/families.json"
  if [ ! -f "$manifest" ]; then
    echo "scripts/tile-golden/kernels.dawn"
    return 0
  fi
  python3 -B - "$manifest" "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
stem = sys.argv[2]
for _fam, entry in m.get("families", {}).items():
    if stem in entry.get("tilebc_stems", []):
        print(entry.get("kernel_source", "scripts/tile-golden/kernels.dawn"))
        raise SystemExit(0)
print("scripts/tile-golden/kernels.dawn")
PY
}

# Select (and lazily build once per family source) the clean project and
# native binary for <ksrc>. Sets clean_proj and clean_bin.
clean_project_for() { # kernel-source-rel
  local ksrc="$1"
  if [ "$ksrc" = "scripts/tile-golden/kernels.dawn" ]; then
    clean_proj="$work/clean"
    clean_bin="$work/clean.bin"
    return 0
  fi
  local slug
  slug="$(printf '%s' "$ksrc" | tr '/.' '__')"
  clean_proj="$work/clean-fam-$slug"
  clean_bin="$work/clean-fam-$slug.bin"
  if [ ! -x "$clean_bin" ]; then
    project "$clean_proj" "$root/packages/tileir" "$ksrc"
    build_native "$clean_proj" "$clean_bin"
  fi
}

fork_pkg() { # dst
  rm -rf "$1"
  cp -r "$root/packages/tileir" "$1"
}

run_jvm() { # project, out, args... ; returns the program's exit code
  local project="$1" out="$2"
  shift 2
  "$root/bin/dawn" run "$project" -- "$@" > "$out" 2> "$out.err"
}

# The clean build is -O2 and the goldens are compared against what it
# prints. A mutant's build is -O0 (mutant_project below says why); <opt> is
# that one difference.
build_native() { # project, bin[, opt]
  "$root/bin/dawn" __emitc "$1" -o "$2.c" > "$2.emit" 2>&1 ||
    { cat "$2.emit" >&2; fail "native emit failed for $1"; }
  "$cc_bin" -std=c11 "${3:--O2}" -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -I "$root/runtime/c" -o "$2" "$2.c" "$rt_obj" -lm > "$2.cc" 2>&1 ||
    { cat "$2.cc" >&2; fail "native compile failed for $1"; }
}

run_native() { # bin, out, args... ; returns the program's exit code
  local bin="$1" out="$2"
  shift 2
  "$bin" "$@" > "$out" 2> "$out.err"
}

is_elf() { # file
  [ "$(head -c 4 "$1" | od -An -tx1 | tr -d ' \n')" = 7f454c46 ]
}

# The cubin's symbol table has a GLOBAL FUNC named <name>: the kernel came
# out the other end under its own name. ELF64 little-endian, read directly
# so the check does not depend on binutils being installed.
has_global_func() { # cubin, name
  python3 - "$1" "$2" <<'PY'
import struct
import sys

data = open(sys.argv[1], "rb").read()
want = sys.argv[2].encode()
shoff = struct.unpack_from("<Q", data, 0x28)[0]
shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
for _name, kind, _flags, _addr, off, size, link, _info, _align, entsize in sections:
    if kind != 2:  # SHT_SYMTAB
        continue
    strtab_off = sections[link][4]
    for j in range(size // entsize):
        st_name, st_info, _other, _shndx, _value, _size = struct.unpack_from("<IBBHQQ", data, off + j * entsize)
        end = data.index(b"\0", strtab_off + st_name)
        if data[strtab_off + st_name:end] == want and st_info & 0xF == 2 and st_info >> 4 == 1:
            raise SystemExit(0)
raise SystemExit(1)
PY
}

# A digest of the code a cubin holds: the contents of every `.text.*` section,
# without the names. Two kernels that differ only in their name and in what
# they promise have different cubins whatever the promise did, so the cubins
# themselves say nothing about it; their code does.
cubin_text() { # cubin
  python3 - "$1" <<'PY'
import hashlib
import struct
import sys

data = open(sys.argv[1], "rb").read()
shoff = struct.unpack_from("<Q", data, 0x28)[0]
shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
names = sections[shstrndx][4]
h = hashlib.sha256()
n = 0
for name, _kind, _flags, _addr, off, size, _link, _info, _align, _entsize in sections:
    end = data.index(b"\0", names + name)
    if data[names + name:end].startswith(b".text."):
        h.update(data[off:off + size])
        n += 1
if n == 0:
    raise SystemExit("no .text section in " + sys.argv[1])
print(h.hexdigest())
PY
}

# One OBJECT symbol of the cubin, as `<binding> <size>`, or nothing when the
# name is not in the table. Binding is the ELF number: 0 LOCAL, 1 GLOBAL.
# This is what the dialect's `symbol_visibility` reaches -- `tileiras` gives
# a `private` global a LOCAL binding and a public one a GLOBAL one -- and it
# is the strongest thing this repository can say about that attribute, since
# the driver looks both up all the same (measured, knife TG; see
# docs/tile-backend-design.md 6.13).
object_sym() { # cubin, name
  python3 - "$1" "$2" <<'PY'
import struct
import sys

data = open(sys.argv[1], "rb").read()
want = sys.argv[2].encode()
shoff = struct.unpack_from("<Q", data, 0x28)[0]
shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
for _name, kind, _flags, _addr, off, size, link, _info, _align, entsize in sections:
    if kind != 2:  # SHT_SYMTAB
        continue
    strtab_off = sections[link][4]
    for j in range(size // entsize):
        st_name, st_info, _other, _shndx, _value, st_size = struct.unpack_from("<IBBHQQ", data, off + j * entsize)
        end = data.index(b"\0", strtab_off + st_name)
        if data[strtab_off + st_name:end] == want and st_info & 0xF == 1:  # STT_OBJECT
            print(f"{st_info >> 4} {st_size}")
            raise SystemExit(0)
raise SystemExit(1)
PY
}

# `global_syms`'s three globals, as the cubin's symbol table has them. This
# is knife TG's layer-1 judgement about `visibility.public` and
# `visibility.private`: `tileiras` understood the two values differently and
# said so in the ELF it wrote. The sizes are 128 f64 lanes each, which is
# the same claim `cuModuleGetGlobal` makes on the device
# (scripts/tile-gpu-diff/sym_diff.dawn).
check_global_syms_symbols() { # cubin
  local cubin="$1" got want name bind size
  for want in "shown 1 1024" "hidden 0 1024" "frozen 1 1024"; do
    name="${want%% *}"
    bind="$(printf '%s' "$want" | cut -d' ' -f2)"
    size="$(printf '%s' "$want" | cut -d' ' -f3)"
    got="$(object_sym "$cubin" "$name" 2>/dev/null || true)"
    [ "$got" = "$bind $size" ] ||
      fail "global_syms: the cubin's @$name is '${got:-absent}' and should be binding $bind of $size bytes"
  done
}

# The --gpu-name a kernel is assembled for. toolchain.txt's `gpu-name` is
# the machine's own (sm_86) and every kernel but four uses it.
#
# The first four are knife T3's three fp8 kernels and knife T9's fp4 one,
# and the number here is a MEASUREMENT: tileiras 13.3.36 refuses all three
# fp8 types and f4E2M1FN at sm_86 AND at sm_89 with
#
#   error: Incompatibility with architecture 'sm_86': unsupported type
#     'f8E4M3FN'
#   error: failed to compile Tile IR program
#
# and takes them from sm_100. So layer 1 for those three is
#
#   tileiras --gpu-name sm_100 -o <out> scripts/tile-golden/dtype_e4m3.tilebc
#
# which is what runs below, and layer 2 for them is impossible on this
# machine's RTX 3080 (scripts/tileir-features/types.txt carries the named
# exemption). Nothing about the BYTES differs: the .tilebc goldens are
# recorded and compared exactly as every other kernel's are, and only the
# assembler's target changes.
#
# The fourth is knife T10's mmaf_scaled_e4m3, and it is here for the same
# reason one level up: `mmaf_scaled`'s two matrix operands are confined by
# Ops.td to f8E4M3FN, f8E5M2 and f4E2M1FN, so there is no wide-operand form
# to fall back on the way `mmaf` has. sm_86 and sm_89 refuse it for
# f8E4M3FN and sm_90 refuses it for the f8E8M0FNU scale (measured 2026-09-06,
# `error: Incompatibility with architecture 'sm_90': unsupported type
# 'f8E8M0FNU'`), so the block-scaled family needs one architecture more than
# fp8 itself. scripts/tileir-features/features.txt carries that row's
# `architecture` exemption.
#
# The fifth is knife TA's view_atomic_bf16, and it is the only one here whose
# floor is neither this machine's nor sm_100. `atomic_red_view_tko`'s `addf`
# over a BF16 tile is refused below sm_89 and taken from sm_89 on (knife T13
# measured the whole ladder, and scripts/tileir-features/attrs.txt's
# `bf16-atomic-needs-ada` note has it), so this one is assembled for sm_89.
# It is the lowest architecture that accepts it, which is what a floor
# should be: assembling it for sm_100 would hide the two generations in
# between.
kernel_arch() { # kernel
  case "$1" in
    fp8_mxfp8_gemm_sq_f32|fp8_mxfp8_gemm_tail_f32|fp8_mxfp8_gemm_llm_bf16|gemm_f32_sm100|gemm_f32_tail_sm100|gemm_f16_sm100|gemm_f16_tail_sm100|flash_bf16_tail_sm100_d64|flash_bf16_tail_sm100_d128|gemm_bf16_sm100|gemm_bias_relu_bf16_sm100|gemm_bf16_tail_sm100|gemm_bias_relu_bf16_tail_sm100|matmul_f16_tail_sm100|matmul_i8_tail_sm100|matmul_f16_sm100|matmul_i8_sm100|matmul_sm100|flash_bf16_sm100_d64|flash_bf16_sm100_d128|dtype_e4m3|dtype_e5m2|dtype_e8m0|e8m0_source|dtype_e2m1|mmaf_scaled_e4m3|mmaf_scaled_e5m2|mmaf_scaled_fp4_e8m0_v16|mmaf_scaled_fp4_e8m0_v32|mmaf_scaled_fp4_e4m3_v16|mmaf_scaled_e5m2_acc|mmaf_scaled_fp4_e8m0_v16_acc) echo sm_100 ;;
    dtype_e5m3|mmaf_scaled_e5m3|mmaf_scaled_fp4_e5m3_v32) echo sm_107 ;;
    fp8_blk_gemm_sq_f32|fp8_blk_gemm_tn128_bf16|fp8_blk_gemm_tail_f32|fp8_blk_gemm_longk_f32|fp8_blk_gemm_llm_bf16|gemm_f32_sm90|gemm_f32_tail_sm90|gemm_f16_sm90|gemm_f16_tail_sm90|flash_bf16_tail_sm90_d64|flash_bf16_tail_sm90_d128|gemm_bf16_sm90|gemm_bf16_tail_sm90|matmul_f16_tail_sm90|matmul_f16_sm90|matmul_i8_sm90|matmul_sm90|flash_bf16_sm90_d64|flash_bf16_sm90_d128) echo sm_90 ;;
    view_atomic_bf16) echo sm_89 ;;
    *) echo "$gpu_name" ;;
  esac
}

# Assemble one bytecode file; its output is in <out>.log and the cubin (if
# any) in <out>.
#
# The verdict is the exit code AND an empty error stream. tileiras can exit
# 0 while refusing something: measured on knife 7b, a `tanh` carrying
# `rounding<nearest_even>` (a mode an f64 tanh does not accept) writes a
# cubin, exits 0 and prints `'cuda_tile.tanh' op invalid rounding mode
# specified, expect one of [approx, full]`. Reading only the exit code would
# have let that through, and layer 1 is the only place it could be seen.
assemble() { # tilebc, out, gpu-name
  "$tileiras" --gpu-name "$3" -o "$2" "$1" > "$2.log" 2>&1 || return 1
  ! grep -q '^error:' "$2.log"
}

# `tileirdisasm` ships beside `tileiras` in the pinned wheel (13.4 on) and
# prints the module as text; the Producer section is its first line. A tree
# of just tileiras, ptxas and libnvvm (toolchain.txt) has none, and then the
# producer items cannot be judged, which is a failure and not a skip.
need_disasm() {
  disasm="$(dirname "$tileiras")/tileirdisasm"
  [ -x "$disasm" ] || fail "no tileirdisasm beside $tileiras; the Producer section is judged by its first line"
}

# The same assembly with `--lineinfo`: the Debug section's locations reach the
# cubin's .debug_line. (`-g` needs -O0 and changes the code; this does not.)
assemble_lineinfo() { # tilebc, out, gpu-name
  "$tileiras" --gpu-name "$3" --lineinfo -o "$2" "$1" > "$2.log" 2>&1 || return 1
  ! grep -q '^error:' "$2.log"
}

disasm_first_line() { # tilebc
  "$disasm" "$1" 2>&1 | sed -n 1p
}

# The producer string vadd_producer carries: kernels.dawn's PRODUCER.
producer_want="$(sed -n 's/^const PRODUCER: String = "\(.*\)"$/\1/p' "$here/kernels.dawn")"
[ -n "$producer_want" ] || fail "kernels.dawn has no PRODUCER constant"

# ---------------------------------------------------------------- trace + golden

project "$work/clean" "$root/packages/tileir"
if [ -n "$prebuilt" ]; then
  cp "$prebuilt/clean.bin" "$work/clean.bin"
else
build_native "$work/clean" "$work/clean.bin"
fi
if [ -n "$prepare" ]; then
  cp "$rt_obj" "$prepare/dawn_rt.o"
  cp "$work/clean.bin" "$prepare/clean.bin"
  python3 -B "$root/scripts/tile-prep/full.py" native-seal "$prepare"
  echo "PASS  prepared runtime and clean native"
  exit 0
fi

run_jvm "$work/clean" "$work/version.jvm" --bytecode-version ||
  { cat "$work/version.jvm.err" >&2; fail "kernels --bytecode-version failed on the JVM"; }
[ "$(cat "$work/version.jvm")" = "$want_bytecode" ] ||
  fail "the writer says bytecode $(cat "$work/version.jvm") but toolchain.txt says $want_bytecode; the two move together"
echo "PASS  version: the writer and toolchain.txt agree on bytecode $want_bytecode"

for k in "${kernels[@]}"; do
  run_item "$k" || continue
  if [ "$k" = matmul ]; then
    run_jvm "$work/clean" "$work/mm-check.jvm" --mm-config-check ||
      { cat "$work/mm-check.jvm.err" >&2; fail "matmul recording filters failed on the JVM"; }
    run_native "$work/clean.bin" "$work/mm-check.native" --mm-config-check ||
      { cat "$work/mm-check.native.err" >&2; fail "matmul recording filters failed natively"; }
    cmp -s "$work/mm-check.jvm" "$work/mm-check.native" || fail "matmul recording checks disagree"
    cat "$work/mm-check.jvm"
    # Reuse these actual JVM/native builds, keeping tree-policy text only.
    run_jvm "$work/clean" "$work/config.jvm" --config-manifest ||
      { cat "$work/config.jvm.err" >&2; fail "selector manifest failed on the JVM"; }
    run_native "$work/clean.bin" "$work/config.native" --config-manifest ||
      { cat "$work/config.native.err" >&2; fail "selector manifest failed natively"; }
    cmp -s "$work/config.jvm" "$work/config.native" || fail "selector manifests disagree"
    python3 "$root/scripts/flash-config/check.py" --manifest "$work/config.jvm" --self-test ||
      fail "actual plans, IR wiring or historical evidence disagree"
  fi
  golden="$here/$k.mlir"
  bc_golden="$here/$k.tilebc"
  clean_project_for "$(kernel_source_for_stem "$k")"
  run_jvm "$clean_proj" "$work/$k.jvm" "$k" ||
    { cat "$work/$k.jvm.err" >&2; fail "$k did not trace and render on the JVM"; }
  run_native "$clean_bin" "$work/$k.native" "$k" ||
    { cat "$work/$k.native.err" >&2; fail "$k did not trace and render natively"; }
  [ -s "$work/$k.jvm" ] || fail "$k rendered nothing on the JVM"
  run_jvm "$clean_proj" "$work/$k.jvm.out" "$k" --bytecode "$work/$k.jvm.tilebc" ||
    { cat "$work/$k.jvm.out.err" >&2; fail "$k did not trace and encode on the JVM"; }
  run_native "$clean_bin" "$work/$k.native.out" "$k" --bytecode "$work/$k.native.tilebc" ||
    { cat "$work/$k.native.out.err" >&2; fail "$k did not trace and encode natively"; }
  [ -s "$work/$k.jvm.tilebc" ] || fail "$k encoded nothing on the JVM"
  echo "PASS  trace: $k traced twice is one program (both backends, text and bytecode)"

  if [ "$mode" = record ]; then
    cp "$work/$k.jvm" "$golden"
    cp "$work/$k.jvm.tilebc" "$bc_golden"
    echo "      recorded $k.mlir ($(wc -l < "$golden") lines) and $k.tilebc ($(wc -c < "$bc_golden") bytes)"
  fi
  [ -f "$golden" ] || fail "$k has no golden at $golden; run --record"
  [ -f "$bc_golden" ] || fail "$k has no bytecode golden at $bc_golden; run --record"
  cmp -s "$golden" "$work/$k.jvm" ||
    { diff -u "$golden" "$work/$k.jvm" >&2 || true; fail "$k: JVM text differs from $k.mlir"; }
  cmp -s "$golden" "$work/$k.native" ||
    { diff -u "$golden" "$work/$k.native" >&2 || true; fail "$k: native text differs from $k.mlir"; }
  echo "PASS  golden: $k.mlir matches on the JVM and natively ($(wc -l < "$golden") lines)"
  cmp -s "$bc_golden" "$work/$k.jvm.tilebc" ||
    { cmp "$bc_golden" "$work/$k.jvm.tilebc" >&2 || true; fail "$k: JVM bytecode differs from $k.tilebc"; }
  cmp -s "$bc_golden" "$work/$k.native.tilebc" ||
    { cmp "$bc_golden" "$work/$k.native.tilebc" >&2 || true; fail "$k: native bytecode differs from $k.tilebc"; }
  echo "PASS  bytecode: $k.tilebc matches on the JVM and natively ($(wc -c < "$bc_golden") bytes)"

  if [ -n "$tileiras" ]; then
    arch="$(kernel_arch "$k")"
    assemble "$bc_golden" "$work/$k.cubin" "$arch" ||
      { cat "$work/$k.cubin.log" >&2; fail "$k: tileiras refused $k.tilebc at $arch"; }
    if ! [ -s "$work/$k.cubin" ] || ! is_elf "$work/$k.cubin"; then
      fail "$k: tileiras exited 0 but wrote no ELF cubin"
    fi
    has_global_func "$work/$k.cubin" "$k" || fail "$k: the cubin has no GLOBAL FUNC named $k"
    echo "PASS  assemble: $k.tilebc -> cubin ($(wc -c < "$work/$k.cubin") bytes, FUNC GLOBAL $k, tileiras V$want_tileiras, $arch)"
    # The disassembly (knife T14c): tileirdisasm reads the bytes back into
    # text, and that text must be this kernel's .mlir after both go through
    # disasm-norm.py's closed rule table. This is the one check that says the
    # .mlir and the .tilebc are the same program, which the byte golden (the
    # bytes did not change) and the text golden (the text did not change) do
    # not. A difference no rule accounts for fails here with a diff.
    need_disasm
    "$disasm" "$bc_golden" > "$work/$k.dis.txt" 2> "$work/$k.dis.err" || { cat "$work/$k.dis.err" >&2; fail "$k: tileirdisasm refused $k.tilebc"; }
    [ ! -s "$work/$k.dis.err" ] || { cat "$work/$k.dis.err" >&2; fail "$k: tileirdisasm wrote to stderr"; }
    python3 -I "$here/disasm-norm.py" compare "$golden" "$work/$k.dis.txt" ||
      fail "$k: $k.mlir and tileirdisasm's reading of $k.tilebc differ after normalization (the diff is above)"
    echo "PASS  disasm: $k.mlir is what tileirdisasm reads back from $k.tilebc (normalized, $(wc -l < "$work/$k.dis.txt") lines)"
    if [ "$k" = vadd ]; then
      # The normalizer's own gate: every rule is live and every counterexample
      # (a semantic edit hidden in a rule's category) stays red.
      python3 -I "$here/disasm-norm.py" selftest "$here" "$disasm" > "$work/disasm-norm.selftest" 2>&1 ||
        { cat "$work/disasm-norm.selftest" >&2; fail "disasm-norm.py selftest failed"; }
      echo "PASS  disasm-norm: $(grep -c '^PASS' "$work/disasm-norm.selftest") checks, every rule live and every counterexample red"
    fi
    # A divisible static view may need no masking even without a promise.
    # The partial-view witness in view-inbounds-promise-dropped holds the
    # field's code generation effect without depending on that optimization.
    if [ "$k" = vadd_producer ]; then
      # The Producer section (knife T14a): the one place it shows is
      # tileirdisasm's first line, and the device never sees it, so the
      # cubin is the one the same program makes without the section.
      need_disasm
      got="$(disasm_first_line "$bc_golden")"
      [ "$got" = "// Producer: $producer_want" ] ||
        fail "vadd_producer: tileirdisasm's first line is '$got', expected '// Producer: $producer_want'"
      run_jvm "$work/clean" "$work/$k.bare.out" "$k" --bytecode-bare "$work/$k.bare.tilebc" ||
        { cat "$work/$k.bare.out.err" >&2; fail "$k did not encode without its producer"; }
      got="$(disasm_first_line "$work/$k.bare.tilebc")"
      case "$got" in
        "// Producer:"*) fail "vadd_producer: the program without a producer still disassembles with '$got'" ;;
      esac
      assemble "$work/$k.bare.tilebc" "$work/$k.bare.cubin" "$arch" ||
        { cat "$work/$k.bare.cubin.log" >&2; fail "$k: tileiras refused the copy without a producer"; }
      cmp -s "$work/$k.cubin" "$work/$k.bare.cubin" ||
        fail "vadd_producer: the cubin differs from the one the same program makes without the Producer section"
      echo "PASS  producer: tileirdisasm opens with '// Producer: $producer_want'; the cubin is byte for byte the one without the section"
    fi
    if [ "$k" = vadd_debug ] || [ "$k" = foldif_debug ]; then
      # The Debug section (knife T14b), judged three ways. (1) tileirdisasm -g
      # prints the location table, and it must equal the stored copy word for
      # word AND the table debug-check.py derives from the golden's own text
      # (the n-th instruction at the line and column it starts at). (2) The
      # default -O3 cubin is the one the same program makes without the
      # section: the device never sees it. (3) With --lineinfo the cubin's
      # .debug_line reads back the golden's lines. Without the section,
      # 13.5 emits only synthetic <unknown>:1 metadata and unchanged code.
      python3 "$here/debug-check.py" selftest || fail "debug line reader selftest failed"
      need_disasm
      "$disasm" -g "$bc_golden" > "$work/$k.disasm" 2>&1 || fail "$k: tileirdisasm -g refused $k.tilebc"
      if [ "$mode" = record ]; then cp "$work/$k.disasm" "$here/$k.disasm"; fi
      [ -f "$here/$k.disasm" ] || fail "$k has no disassembly golden at $here/$k.disasm; run --record"
      cmp -s "$here/$k.disasm" "$work/$k.disasm" ||
        { diff -u "$here/$k.disasm" "$work/$k.disasm" >&2 || true; fail "$k: tileirdisasm -g differs from $k.disasm"; }
      python3 "$here/debug-check.py" locs "$golden" "$work/$k.disasm" > "$work/$k.locs.out" 2>&1 ||
        { cat "$work/$k.locs.out" >&2; fail "$k: the location table is not the golden text's"; }
      run_jvm "$work/clean" "$work/$k.bare.out" "$k" --bytecode-bare "$work/$k.bare.tilebc" ||
        { cat "$work/$k.bare.out.err" >&2; fail "$k did not encode without its Debug section"; }
      "$disasm" -g "$work/$k.bare.tilebc" > "$work/$k.bare.disasm" 2>&1 || fail "$k: tileirdisasm refused the copy without a Debug section"
      ! grep -q 'di_loc\|di_file' "$work/$k.bare.disasm" || fail "$k: the program without a Debug section still disassembles with locations"
      assemble "$work/$k.bare.tilebc" "$work/$k.bare.cubin" "$arch" ||
        { cat "$work/$k.bare.cubin.log" >&2; fail "$k: tileiras refused the copy without a Debug section"; }
      cmp -s "$work/$k.cubin" "$work/$k.bare.cubin" ||
        fail "$k: the -O3 cubin differs from the one the same program makes without the Debug section"
      assemble_lineinfo "$bc_golden" "$work/$k.li.cubin" "$arch" ||
        { cat "$work/$k.li.cubin.log" >&2; fail "$k: tileiras --lineinfo refused $k.tilebc"; }
      python3 "$here/debug-check.py" lines "$work/$k.li.cubin" "$golden" > "$work/$k.lines" 2> "$work/$k.lines.err" ||
        { cat "$work/$k.lines.err" >&2; fail "$k: .debug_line does not read back the golden's lines"; }
      [ -s "$work/$k.lines" ] || fail "$k: --lineinfo wrote no .debug_line rows"
      if [ "$mode" = record ]; then cp "$work/$k.lines" "$here/$k.lines"; fi
      [ -f "$here/$k.lines" ] || fail "$k has no line golden at $here/$k.lines; run --record"
      cmp -s "$here/$k.lines" "$work/$k.lines" ||
        { diff -u "$here/$k.lines" "$work/$k.lines" >&2 || true; fail "$k: .debug_line lines differ from $k.lines"; }
      cmp -s "$work/$k.li.cubin" "$work/$k.cubin" && fail "$k: --lineinfo made no difference to the cubin, so the locations reach nothing"
      assemble_lineinfo "$work/$k.bare.tilebc" "$work/$k.bare.li.cubin" "$arch" ||
        { cat "$work/$k.bare.li.cubin.log" >&2; fail "$k: tileiras --lineinfo refused the copy without a Debug section"; }
      [ "$(cubin_text "$work/$k.bare.li.cubin")" = "$(cubin_text "$work/$k.bare.cubin")" ] ||
        fail "$k: --lineinfo changes device code without a Debug section"
      python3 "$here/debug-check.py" synthetic "$work/$k.bare.li.cubin" "$golden" > "$work/$k.synthetic" 2>&1 ||
        { cat "$work/$k.synthetic" >&2; fail "$k: unexpected source metadata without a Debug section"; }
      if python3 "$here/debug-check.py" synthetic "$work/$k.li.cubin" "$golden" > "$work/$k.synthetic-red" 2>&1; then
        fail "$k: real source locations were accepted as synthetic metadata"
      fi
      grep -Eq '^debug-check: (expected only synthetic line 1|synthetic source must be <unknown>)' "$work/$k.synthetic-red" ||
        fail "$k: the synthetic-source control failed for an unrelated reason"
      echo "PASS  debug: $k tileirdisasm -g matches $k.disasm and the golden's text ($(wc -l < "$work/$k.lines") distinct lines in .debug_line); the -O3 cubin is byte for byte the one without the section"
    fi
    if [ "$k" = global_syms ]; then
      check_global_syms_symbols "$work/$k.cubin"
      echo "PASS  symbols: global_syms's cubin has @shown and @frozen GLOBAL and @hidden LOCAL, 1024 bytes each"
    fi
  else
    echo "SKIP  assemble: $k.tilebc not handed to tileiras (--without-tileiras)"
  fi
done

# ---------------------------------------------------------------- mutants

# Undefined device behavior cannot prove that a negative source is safe.
# Kill this mutant with the dataflow proof on the actual lowered operand.
if run_item e8m0-lower-no-magnitude; then
  name=e8m0-lower-no-magnitude
  tree="$work/tree-$name"
  mkdir -p "$tree/packages"
  fork_pkg "$tree/packages/tileir"
  python3 "$here/mutate.py" "$name" "$tree"
  rc=0
  "$root/bin/dawn" test "$tree/packages/tileir" > "$work/$name.test" 2>&1 || rc=$?
  [ "$rc" = 1 ] &&
    grep -q '^FAIL  lower :: E8M0 default and zero never send signed bits to the unsigned conversion$' "$work/$name.test" &&
    grep -q 'assertion failed: sign_free_bits(k.body, bits)' "$work/$name.test" &&
    [ "$(grep -c '^FAIL ' "$work/$name.test")" = 1 ] || {
      cat "$work/$name.test" >&2; fail "$name: missing the specific sign-free operand proof failure"
    }
  echo "PASS  mutant: $name (the actual unsigned-conversion operand fails the sign-free dataflow proof)"
fi

# A mutant is a forked package with one anchor rewritten, built into its own
# project on both backends. The anchor is mutate.py's entry under the
# mutant's name (where mutation-anchor-preflight.py checks it before any
# build); the package is forked into a repository-shaped tree so that the
# registry's paths resolve in it as they do in the checkout. <module> names
# the file the entry edits, for the md5 line, and is held to it.
#
# The mutant's native build is -O0. A mutant's verdict is "red, and red in
# the named way", never the speed of the code, and the whole-program C file
# is one translation unit, so cc was most of every mutant's cost: measured
# 2026-10-03 on one tree, all 77 mutants, cc 21.73s a mutant at -O2, 13.29s
# at -O1 and 5.59s at -O0, the mutant stage 2617s, 1930s and 1316s. The
# level was taken only because what every mutant observed was the same file
# for file at all three: each kernel's exit code, stdout, stderr and
# bytecode on both backends, tileiras's log on the mutant's bytes, the
# emitted C, and the PASS line (1281 files, 0 differences). -O1 was as
# faithful and slower. The comparison caught a deliberately wrong red
# (`sum` crashing with SIGSEGV under a 16 KiB stack instead of refusing)
# that a loosened verdict let through. docs/tile-backend-design.md 6.5 has
# the table. A mutant added later is only ever built at -O0, and that is
# the right way round: a red that held at one level and not another would
# be a verdict about the C compiler, not about packages/tileir.
mutant_project() { # name, module
  local name="$1" module="$2"
  local tree="$work/tree-$name"
  local pkg="$tree/packages/tileir"
  mkdir -p "$tree/packages"
  fork_pkg "$pkg"
  local before after
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$name" "$tree"
  after=$(digest "$pkg/src/$module")
  [ "$before" != "$after" ] || fail "mutant $name: mutate.py left packages/tileir/src/$module as it was"
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"
  project "$work/m-$name" "$pkg"
  build_native "$work/m-$name" "$work/m-$name.bin" -O0
}

# A mutant of a KERNEL, not of packages/tileir: copies whichever kernel source
# file(s) mutate.py targets (either monolithic `scripts/tile-golden/kernels.dawn`
# or a standalone `scripts/tile-golden/families/<k>/*.dawn`), applies mutate.py,
# and builds the project over the unmodified package with the mutated file(s).
kernel_mutant_project() { # name
  local name="$1"
  local tree="$work/tree-$name"
  local rels ksrc="scripts/tile-golden/kernels.dawn" rel before after
  rels="$(python3 -B - "$here/mutate.py" "$name" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("_tg_mut", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
edits = mod.MUTATIONS.get(sys.argv[2])
if not edits:
    raise SystemExit(f"unknown mutation: {sys.argv[2]}")
seen = []
for rel, _old, _new in edits:
    if rel not in seen:
        seen.append(rel)
print("\n".join(seen))
PY
)" || fail "mutant $name: failed to resolve target paths in mutate.py"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    mkdir -p "$tree/$(dirname "$rel")"
    cp "$root/$rel" "$tree/$rel"
    case "$rel" in
      scripts/tile-golden/families/*/*.dawn)
        ksrc="$(dirname "$rel")/kernels.dawn" ;;
    esac
  done <<< "$rels"
  local primary
  primary="$(printf '%s\n' "$rels" | head -n 1)"
  before=$(digest "$tree/$primary")
  python3 "$here/mutate.py" "$name" "$tree"
  after=$(digest "$tree/$primary")
  [ "$before" != "$after" ] || fail "mutant $name: mutate.py left $primary as it was"
  echo "      $name: $(basename "$primary") md5 $before -> $after"
  project "$work/m-$name" "$root/packages/tileir" "$ksrc"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    if [ "$rel" = "$ksrc" ]; then
      cp "$tree/$rel" "$work/m-$name/src/main.dawn"
    else
      cp "$tree/$rel" "$work/m-$name/src/$(basename "$rel")"
    fi
  done <<< "$rels"
}

# Run one kernel's text under a mutant on both backends into
# $work/m-<name>.<kernel>.<backend>, recording each backend's exit code in
# $work/m-<name>.<kernel>.<backend>.rc.
mutant_run() { # name, kernel
  local name="$1" k="$2" rc
  rc=0; run_jvm "$work/m-$name" "$work/m-$name.$k.jvm" "$k" || rc=$?
  echo "$rc" > "$work/m-$name.$k.jvm.rc"
  rc=0; run_native "$work/m-$name.bin" "$work/m-$name.$k.native" "$k" || rc=$?
  echo "$rc" > "$work/m-$name.$k.native.rc"
}

# The same for the bytecode, into $work/m-<name>.<kernel>.<backend>.tilebc.
mutant_run_bytecode() { # name, kernel
  local name="$1" k="$2" rc
  rc=0; run_jvm "$work/m-$name" "$work/m-$name.$k.jvm.out" "$k" --bytecode "$work/m-$name.$k.jvm.tilebc" || rc=$?
  echo "$rc" > "$work/m-$name.$k.jvm.tilebc.rc"
  rc=0; run_native "$work/m-$name.bin" "$work/m-$name.$k.native.out" "$k" --bytecode "$work/m-$name.$k.native.tilebc" || rc=$?
  echo "$rc" > "$work/m-$name.$k.native.tilebc.rc"
}

# 1. The renderer drops the store's token operand. The kernel still traces
#    and renders (exit 0), and batch_norm's text differs from its golden on
#    both backends, in the store line and nowhere else. (Until tileir 0.8.0
#    this was vadd, whose output is a cell since then and is written by
#    `store_view_tko`; batch_norm's strided column is still a pointer store.)
#
#    The anchor moved once, at knife T15: `optimization_hints` is printed
#    between the token and the colon, so the store line now carries a
#    `${hints_attr(hints)}` the load line carries too. What keeps this
#    anchor unique is the `, ${ty(val_ty)}` after the pointer type, which
#    only a store has.
if run_item drop-store-token; then
  mutant_project drop-store-token render.dawn
  mutant_run drop-store-token batch_norm
  for backend in jvm native; do
    out="$work/m-drop-store-token.batch_norm.$backend"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$out.err" >&2; fail "drop-store-token: batch_norm did not run to completion on $backend"; }
    cmp -s "$here/batch_norm.mlir" "$out" && fail "drop-store-token mutant stayed green on $backend: batch_norm.mlir still matches"
    changed=$(diff "$here/batch_norm.mlir" "$out" | grep -c '^[<>]' || true)
    [ "$changed" = 2 ] || { diff "$here/batch_norm.mlir" "$out" >&2 || true; fail "drop-store-token: expected exactly the store line to move on $backend, got $changed changed line(s)"; }
    grep -q '^> .*store_ptr_tko weak' <(diff "$here/batch_norm.mlir" "$out") ||
      { diff "$here/batch_norm.mlir" "$out" >&2 || true; fail "drop-store-token: the moved line is not the store on $backend"; }
  done
  echo "PASS  mutant: drop-store-token (batch_norm.mlir red on both backends; exactly the store line moved)"
fi

# 2. `load` hands the handler a fixed "f64" instead of its parameter's format.
#    The f16 kernel's entry declares f16 and its first load now claims f64, so
#    the recording refuses it: non-zero exit, the refusal on stderr, nothing
#    rendered. batched_matmul, whose parameters are f64, is untouched on both
#    backends. (Until tileir 0.8.0 the pair was vadd_f32 and vadd; both read
#    their cells since then, which this anchor does not reach.)
if run_item load-dtype-f64; then
  mutant_project load-dtype-f64 dev.dawn
  mutant_run load-dtype-f64 batched_matmul_f16
  mutant_run load-dtype-f64 batched_matmul
  refusal='tileir: kernel `batched_matmul_f16`: parameter 0 is declared f16, but a load reads it as f64'
  for backend in jvm native; do
    out="$work/m-load-dtype-f64.batched_matmul_f16.$backend"
    [ "$(cat "$out.rc")" != 0 ] || { cat "$out" >&2; fail "load-dtype-f64 mutant stayed green on $backend: batched_matmul_f16 still renders (exit 0)"; }
    grep -Fq "$refusal" "$out.err" ||
      { cat "$out.err" >&2; fail "load-dtype-f64: batched_matmul_f16 failed on $backend for something other than the dtype refusal"; }
    [ ! -s "$out" ] || fail "load-dtype-f64: batched_matmul_f16 printed text before being refused on $backend"
    ctrl="$work/m-load-dtype-f64.batched_matmul.$backend"
    if [ "$(cat "$ctrl.rc")" != 0 ] || ! cmp -s "$here/batched_matmul.mlir" "$ctrl"; then
      cat "$ctrl.err" >&2
      fail "load-dtype-f64: batched_matmul (all f64) should be untouched on $backend"
    fi
  done
  echo "PASS  mutant: load-dtype-f64 (batched_matmul_f16 refused at trace time on both backends; batched_matmul untouched)"
fi

# The length varint of the Func section: it starts at byte 13, after the
# 12-byte header and the section id, and it is LEB128. One byte while the
# section is under 128 bytes, which the first kernels to use this were;
# knife T4's attr_overflow is 200 bytes of function, so the varint is
# decoded properly rather than read as one byte.
func_len() { # tilebc
  python3 - "$1" <<'PY'
import sys

data = open(sys.argv[1], "rb").read()
value = 0
shift = 0
i = 13
while True:
    byte = data[i]
    value |= (byte & 0x7F) << shift
    if byte < 0x80:
        break
    shift += 7
    i += 1
print(value)
PY
}

# A writer mutant: the text of <kernel> is untouched on both backends (the
# renderer was not edited), the bytes differ from <kernel>.tilebc on both
# and agree with each other, and tileiras refuses them with the given
# fragment in its output. <shape> says how the mutant's file relates to the
# golden's: `same-size` (the file is the same length: a value changed in
# place, or a Func section that lost bytes the padding after it took back),
# `func-<n>-short` / `func-<n>-long` (the function section lost or gained
# exactly n bytes; the file itself need not change by the same amount
# either way, the next section's alignment padding absorbs part of it) or
# `file-shorter` (the whole file lost bytes, which is what a constant BLOB
# written too narrow does: its section shrinks and no padding puts it
# back).
writer_mutant_checks() { # name, kernel, shape, fragment
  local name="$1" k="$2" shape="$3" fragment="$4" backend out golden_size mutant_size golden_func delta want
  mutant_run "$name" "$k"
  mutant_run_bytecode "$name" "$k"
  golden_size=$(wc -c < "$here/$k.tilebc")
  golden_func=$(func_len "$here/$k.tilebc")
  for backend in jvm native; do
    out="$work/m-$name.$k.$backend"
    if [ "$(cat "$out.rc")" != 0 ] || ! cmp -s "$here/$k.mlir" "$out"; then
      cat "$out.err" >&2
      fail "$name: the renderer was not edited, so $k.mlir should still match on $backend"
    fi
    out="$work/m-$name.$k.$backend.tilebc"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$work/m-$name.$k.$backend.out.err" >&2; fail "$name: $k did not encode on $backend"; }
    cmp -s "$here/$k.tilebc" "$out" && fail "$name mutant stayed green on $backend: $k.tilebc still matches"
    mutant_size=$(wc -c < "$out")
    case "$shape" in
      same-size)
        [ "$mutant_size" = "$golden_size" ] ||
          fail "$name: $k.tilebc is $golden_size bytes and the mutant's is $mutant_size on $backend; expected the same size" ;;
      func-*-short | func-*-long)
        delta="${shape#func-}"
        delta="${delta%-short}"
        delta="${delta%-long}"
        case "$delta" in
          one) delta=1 ;;
          two) delta=2 ;;
          three) delta=3 ;;
          six) delta=6 ;;
          *) fail "writer_mutant_checks: unknown byte count $delta in shape $shape" ;;
        esac
        case "$shape" in
          *-short) want=$((golden_func - delta)) ;;
          *) want=$((golden_func + delta)) ;;
        esac
        [ "$(func_len "$out")" = "$want" ] ||
          fail "$name: the golden's Func section is $golden_func bytes and the mutant's is $(func_len "$out") on $backend; expected $want" ;;
      file-shorter)
        [ "$mutant_size" -lt "$golden_size" ] ||
          fail "$name: $k.tilebc is $golden_size bytes and the mutant's is $mutant_size on $backend; expected a shorter file" ;;
      file-longer)
        [ "$mutant_size" -gt "$golden_size" ] ||
          fail "$name: $k.tilebc is $golden_size bytes and the mutant's is $mutant_size on $backend; expected a longer file" ;;
      *) fail "writer_mutant_checks: unknown shape $shape" ;;
    esac
  done
  cmp -s "$work/m-$name.$k.jvm.tilebc" "$work/m-$name.$k.native.tilebc" ||
    fail "$name: the two backends disagree on the mutant's bytes"
  if [ -n "$tileiras" ]; then
    if assemble "$work/m-$name.$k.jvm.tilebc" "$work/m-$name.cubin" "$(kernel_arch "$k")"; then
      fail "$name mutant stayed green: tileiras accepted the mutant's bytecode"
    fi
    grep -Fq "$fragment" "$work/m-$name.cubin.log" ||
      { cat "$work/m-$name.cubin.log" >&2; fail "$name: tileiras refused the bytecode for something other than: $fragment"; }
    echo "PASS  mutant: $name ($k.mlir untouched, $k.tilebc red on both backends; tileiras: $fragment)"
  else
    echo "PASS  mutant: $name ($k.mlir untouched, $k.tilebc red on both backends)"
    echo "SKIP  mutant: $name not handed to tileiras (--without-tileiras)"
  fi
}

# A lowering mutant that moves the text and the bytes together: <kernel>'s
# text and bytecode differ from the goldens on both backends and the two
# backends agree with each other, and tileiras refuses the mutant's bytes
# with <fragment> in its output.
lowering_mutant_checks() { # name, kernel, fragment
  local name="$1" k="$2" fragment="$3" backend out
  mutant_run "$name" "$k"
  mutant_run_bytecode "$name" "$k"
  for backend in jvm native; do
    out="$work/m-$name.$k.$backend"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$out.err" >&2; fail "$name: $k did not render on $backend"; }
    cmp -s "$here/$k.mlir" "$out" && fail "$name mutant stayed green on $backend: $k.mlir still matches"
    out="$work/m-$name.$k.$backend.tilebc"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$work/m-$name.$k.$backend.out.err" >&2; fail "$name: $k did not encode on $backend"; }
    cmp -s "$here/$k.tilebc" "$out" && fail "$name mutant stayed green on $backend: $k.tilebc still matches"
  done
  cmp -s "$work/m-$name.$k.jvm" "$work/m-$name.$k.native" ||
    fail "$name: the two backends disagree on the mutant's text"
  cmp -s "$work/m-$name.$k.jvm.tilebc" "$work/m-$name.$k.native.tilebc" ||
    fail "$name: the two backends disagree on the mutant's bytes"
  if [ -n "$tileiras" ]; then
    if assemble "$work/m-$name.$k.jvm.tilebc" "$work/m-$name.cubin" "$(kernel_arch "$k")"; then
      fail "$name mutant stayed green: tileiras accepted the mutant's bytecode"
    fi
    grep -Fq "$fragment" "$work/m-$name.cubin.log" ||
      { cat "$work/m-$name.cubin.log" >&2; fail "$name: tileiras refused the bytecode for something other than: $fragment"; }
    echo "PASS  mutant: $name ($k.mlir and $k.tilebc red on both backends; tileiras: $fragment)"
  else
    echo "PASS  mutant: $name ($k.mlir and $k.tilebc red on both backends)"
    echo "SKIP  mutant: $name not handed to tileiras (--without-tileiras)"
  fi
}

# A handler or lowering mutant that a loop kernel trips over before any text
# is rendered: <kernel> exits non-zero on both backends with <fragment> on
# stderr and nothing on stdout, while vadd, which has no loop, still renders
# its golden.
refused_mutant_checks() { # name, kernel, fragment
  local name="$1" k="$2" fragment="$3" backend out ctrl
  mutant_run "$name" "$k"
  mutant_run "$name" vadd
  for backend in jvm native; do
    out="$work/m-$name.$k.$backend"
    [ "$(cat "$out.rc")" != 0 ] || { cat "$out" >&2; fail "$name mutant stayed green on $backend: $k still renders (exit 0)"; }
    grep -Fq "$fragment" "$out.err" ||
      { cat "$out.err" >&2; fail "$name: $k failed on $backend for something other than: $fragment"; }
    [ ! -s "$out" ] || fail "$name: $k printed text before being refused on $backend"
    ctrl="$work/m-$name.vadd.$backend"
    if [ "$(cat "$ctrl.rc")" != 0 ] || ! cmp -s "$here/vadd.mlir" "$ctrl"; then
      cat "$ctrl.err" >&2
      fail "$name: vadd (no loop) should be untouched on $backend"
    fi
  done
  echo "PASS  mutant: $name ($k refused before rendering on both backends: $fragment; vadd untouched)"
}

# 3. The writer encodes make_token with iota's opcode. Same length, one byte
#    differs, and the verifier behind the reader says a token is not a tile.
if run_item make-token-as-iota; then
  mutant_project make-token-as-iota bytecode.dawn
  writer_mutant_checks make-token-as-iota vadd same-size \
    "'cuda_tile.iota' op result #0 must be tile of"
fi

# 4. The writer's store still sets the token-present flag but no longer
#    writes the operand. batch_norm has one pointer store and its token
#    index is one varint byte, so the function section is one byte short
#    (the file is not: the constant section's alignment padding grows by
#    one); the reader takes the next byte, `return`'s opcode 0x5C, for the
#    token's value index and refuses it: 92 is past the 55 values (4
#    parameters, 51 results). Until tileir 0.8.0 this was vadd, whose
#    output is a cell written by `store_view_tko` since then.
if run_item store-token-unwritten; then
  mutant_project store-token-unwritten bytecode.dawn
  writer_mutant_checks store-token-unwritten batch_norm func-one-short \
    "operand index 92 out of bounds (size=55) for token segment"
fi

# 5. The writer's type table gives f64 the i64 tag. Same length, the type
#    section differs, and the verifier refuses addf over an integer tile.
if run_item f64-tag-as-i64; then
  mutant_project f64-tag-as-i64 bytecode.dawn
  writer_mutant_checks f64-tag-as-i64 vadd same-size \
    "'cuda_tile.addf' op operand #0 must be tile of f16 or bf16 or f32 or f64 values, but got '!cuda_tile.tile<128xi64>'"
fi

# 6. The handler stops resetting the token after a loop: after `t_loop_end`
#    the token cell keeps the body's carried token instead of taking the
#    loop's result (or, for a loop that moved no token and so does not carry
#    one, the token that entered it). sum reads an In, so its loop carries
#    nothing since P2 and the store after it names the carried handle the
#    loop no longer has; the lowering refuses it by name. Nothing is
#    rendered; the text golden never sees a file.
if run_item loop-token-not-carried; then
  mutant_project loop-token-not-carried prog.dawn
  refused_mutant_checks loop-token-not-carried sum \
    'tileir: `store token` refers to handle 13, which no earlier operation defined'
fi

# 7. The handler pops the region stack the wrong way round: the operations
#    the loop body issued stay in the enclosing region and the ones issued
#    before the loop become the body. sum's first operation is then the
#    body's own read through x's cell view, which the loop made before it
#    and which therefore no earlier operation outside it has defined.
if run_item region-stack-pop; then
  mutant_project region-stack-pop prog.dawn
  refused_mutant_checks region-stack-pop sum \
    'tileir: `load_view view` refers to handle 5, which no earlier operation defined'
fi

# 8. The writer forgets the reader's rule that a block's value indices roll
#    back before the loop's own results are numbered. sum's result takes the
#    index after its body instead of the body's first, and everything after
#    the loop shifts with it; the file is the same length (every index is one
#    varint byte either way), the text is untouched, and the reader stops at
#    the first operand past the values it has: 22 where it knows 21 (tileir
#    0.18.1's sum, which reads its chunks through a cell view and stores
#    through one, and whose loop carries only the accumulator, since the
#    reads are of an In; 13.4.92 measured).
if run_item for-results-not-rolled-back; then
  mutant_project for-results-not-rolled-back bytecode.dawn
  writer_mutant_checks for-results-not-rolled-back sum same-size \
    "operand index 22 out of bounds (size=21) for operand 0"
fi

# 9. The renderer forgets addf's rounding attribute. Every kernel with an
#    addf moves, but the claim is bf16's: `rounding<nearest_even>` is what
#    makes the device's bf16 sum narrow.round_bf16's (docs 3.2). vadd_bf16
#    still renders (exit 0) and differs from its golden in the addf line
#    and nowhere else, on both backends.
if run_item addf-no-rounding; then
  mutant_project addf-no-rounding render.dawn
  mutant_run addf-no-rounding vadd_bf16
  for backend in jvm native; do
    out="$work/m-addf-no-rounding.vadd_bf16.$backend"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$out.err" >&2; fail "addf-no-rounding: vadd_bf16 did not run to completion on $backend"; }
    cmp -s "$here/vadd_bf16.mlir" "$out" && fail "addf-no-rounding mutant stayed green on $backend: vadd_bf16.mlir still matches"
    changed=$(diff "$here/vadd_bf16.mlir" "$out" | grep -c '^[<>]' || true)
    [ "$changed" = 2 ] || { diff "$here/vadd_bf16.mlir" "$out" >&2 || true; fail "addf-no-rounding: expected exactly the addf line to move on $backend, got $changed changed line(s)"; }
    grep -q '^< .*addf .* rounding<nearest_even> : tile<128xbf16>$' <(diff "$here/vadd_bf16.mlir" "$out") ||
      { diff "$here/vadd_bf16.mlir" "$out" >&2 || true; fail "addf-no-rounding: the moved line is not the bf16 addf on $backend"; }
  done
  echo "PASS  mutant: addf-no-rounding (vadd_bf16.mlir red on both backends; exactly the addf line moved)"
fi

# 10. The writer's type table gives bf16 the i16 tag. Same length, the type
#     section differs, and the verifier refuses addf over an integer tile:
#     the bf16 twin of f64-tag-as-i64.
if run_item bf16-tag-as-i16; then
  mutant_project bf16-tag-as-i16 bytecode.dawn
  writer_mutant_checks bf16-tag-as-i16 vadd_bf16 same-size \
    "'cuda_tile.addf' op operand #0 must be tile of f16 or bf16 or f32 or f64 values, but got '!cuda_tile.tile<128xi16>'"
fi

# 11. The writer gives the padding value the token's flag bit, so a masked
#     load says "mask and token, no padding value" while its operand list
#     still carries all three. The flags are the only thing that says how
#     many operands follow, so the reader takes the padding value for the
#     token and then reads the rest of the function one operand out of step.
#     The text is untouched (the renderer prints the operand it was given,
#     not the flag) and the file is the same length: a flag bit is a flag
#     bit either way. Only layer 1 sees it. The kernel is geglu, whose two
#     halves are masked pointer loads with a padding value; until tileir
#     0.8.0 it was vadd_tail, whose tail is a cell's extent since then.
if run_item load-pad-flag-as-token; then
  mutant_project load-pad-flag-as-token bytecode.dawn
  writer_mutant_checks load-pad-flag-as-token geglu same-size \
    "failed to get result type 0 for"
fi

# 12. The writer gives `ftoi` the nearest-even rounding mode where the
#     dialect accepts only `nearest_int_to_zero`. The text is untouched
#     (the renderer prints the mode from its own table) and the file is
#     the same length -- one enum value for another -- and the verifier
#     names the operation and the mode it wanted.
#
#     This one was written as a LAYER 2 mutant (the coverage memo's plan
#     for knife 10: a rounding mode is a semantic choice, and `int_ops`
#     converts `a / 2` on odd lanes where the two modes disagree) and
#     measured its way here instead: tileiras refuses it outright, so the
#     device never sees it. Recorded where it actually lands. The
#     conversion mutant that does reach layer 2 is
#     scripts/tile-gpu-diff's exti-sign-extends.
if run_item ftoi-rounds-instead-of-truncates; then
  mutant_project ftoi-rounds-instead-of-truncates bytecode.dawn
  writer_mutant_checks ftoi-rounds-instead-of-truncates int_ops same-size \
    "'cuda_tile.ftoi' op invalid rounding mode specified. Only 'nearest_int_to_zero' is supported"
fi

# 13. The writer gives a `scan` a `reduce`'s result types: the operand's
#     shape with the scanned dimension dropped. Every other byte is the
#     same -- a type index is one varint either way, and prefix_sum's type
#     table already holds the rank-0 f64 its region arguments use -- so the
#     file is the same length, the text is untouched, and the verifier says
#     what a scan's result is: the type of its operand.
#
#     The claim is the whole difference between `reduce` and `scan` below
#     the opcode: `lower_reduce` drops `dim` from the result types and
#     `lower_scan` keeps every dimension. Nothing under layer 1 knows which
#     is right -- the renderer prints the types it was handed either way.
if run_item scan-result-drops-the-dim; then
  mutant_project scan-result-drops-the-dim bytecode.dawn
  writer_mutant_checks scan-result-drops-the-dim prefix_sum same-size \
    "'cuda_tile.scan' op expect same type for operand at index: 0 and result at index: 0"
fi

# 14. The writer claims `weak` memory ordering on a read-modify-write. The
#     renderer prints `relaxed` from its own spelling table, so the text is
#     untouched and the file is the same length -- one enum value for
#     another -- and the verifier names the attribute: the atomics take
#     every ordering but that one.
if run_item atomic-rmw-claims-weak-ordering; then
  mutant_project atomic-rmw-claims-weak-ordering bytecode.dawn
  writer_mutant_checks atomic-rmw-claims-weak-ordering histogram same-size \
    "'cuda_tile.atomic_rmw_tko' op memory ordering semantics must be one of: relaxed, acquire, release, acq_rel"
fi

# 15. The writer gives a compare-and-swap the read-modify-write's `mode`
#     byte. That is one attribute the operation does not have, so the file
#     is one byte LONGER and every operand after it is read one place out
#     of step. The text cannot see it and the byte golden would be
#     re-recorded over it.
if run_item atomic-cas-writes-an-rmw-mode; then
  mutant_project atomic-cas-writes-an-rmw-mode bytecode.dawn
  writer_mutant_checks atomic-cas-writes-an-rmw-mode cas_swap func-one-long \
    "failed to parse function body for function 'cas_swap'"
fi

# 16. The writer gives `sin` a flags varint. None of knife T1's seven
#     operations has an optional field, so none of them writes one
#     (BytecodeGen.cpp only emits the varint where
#     getVersionOrderedBitAssignments found a bit to assign), and a byte
#     written anyway is one byte the reader takes for the operand index.
#     So the file is one byte LONGER and everything after the extra byte is
#     read one place out of step. Neither layer 0 nor the type checker can
#     see it: the renderer never prints a flags word, and a flags 0 is what
#     an operation WITH an optional field would legitimately write.
#
#     tileiras loses the stream one operation later and says so in four
#     lines, of which the first is the informative one:
#
#       error: error at offset 104: failed to get result type 0 for DivFOp
#       error: error at offset 823: failed to parse function body for
#         function 'trig_sweep'
#       error: error at offset 823: failed to create function from bytecode
#       error: input does not correspond to Tile IR bytecode
#
#     There is no `divf` in this kernel: `DivFOp` is what the byte after the
#     extra one decodes to once the reader is one place out of step (it was
#     `DivIOp` until tileir 0.8.0 moved the constants to where they are
#     used, which moved the byte after `sin`), which
#     is the same shape as the measurement `exp`'s doc comment records
#     (`failed to get result type 0 for CmpIOp`).
if run_item trig-extra-flags; then
  mutant_project trig-extra-flags bytecode.dawn
  writer_mutant_checks trig-extra-flags trig_sweep func-one-long \
    "error at offset 104: failed to get result type 0 for DivFOp"
fi

# 17. The writer says a `join_tokens` has one operand more than it wrote.
#     The count is a one-byte varint either way, so the file is the same
#     length and the text cannot see it; the reader walks past the end of
#     the operand list for that instruction.
#
#     This is knife T2's layer-3 evidence for `join_tokens` 0x3C. Its
#     operand list is the one thing about the operation that can be wrong
#     without being a type error: every token is a token, so a joined set
#     that is too large or too small is caught here and nowhere below.
if run_item join-tokens-operand-count-wrong; then
  mutant_project join-tokens-operand-count-wrong bytecode.dawn
  writer_mutant_checks join-tokens-operand-count-wrong token_join same-size \
    "operand index 91 out of bounds (size=40) for operand 2"
fi

# 18. The writer concatenates along the other dimension. `dim` is an inline
#     varint and 0 and 1 are both one byte, so the file is the same length.
#
#     `cat`'s `dim` decides the RESULT SHAPE (CatOp's verifier derives it),
#     so a wrong dimension can never reach the device: it is a type error,
#     always, whatever the operands. That is why this is a layer-1 mutant
#     and why `cat`'s device-level evidence is a different one --
#     cat-operands-swapped in scripts/tile-gpu-diff, which keeps the shape
#     and moves the answer.
if run_item cat-dim-swapped; then
  mutant_project cat-dim-swapped bytecode.dawn
  writer_mutant_checks cat-dim-swapped shape_ops same-size \
    "'cuda_tile.cat' op invalid concat at position 1, expected: 8 but got: 4"
fi

# 19, 20, 21. The three pointer conversions, each written as one of the
#     others. All three are one-byte opcodes, so the file is the same
#     length in every case, and all three are refused by the assembler
#     rather than by the device.
#
#     That is not a weakness of the corpus, it is what these operations
#     are: `ptr_to_int`, `int_to_ptr` and `ptr_to_ptr` change a TYPE and
#     leave the address alone, so there is no value for a writer to get
#     wrong. Any wrong writing of one is a type error, and a type error
#     never reaches a GPU. The three kernels behind them still carry the
#     ops at layer 2 (scripts/tile-gpu-diff runs ptr_roundtrip and
#     ptr_recast on the device against a host reference that decodes the
#     bit pattern itself); these three say that the byte written is the
#     byte meant.
if run_item int-to-ptr-as-ptr-to-int; then
  mutant_project int-to-ptr-as-ptr-to-int bytecode.dawn
  writer_mutant_checks int-to-ptr-as-ptr-to-int ptr_roundtrip same-size \
    "'cuda_tile.ptr_to_int' op operand #0 must be tile of Pointer type values"
fi

if run_item ptr-to-int-as-int-to-ptr; then
  mutant_project ptr-to-int-as-int-to-ptr bytecode.dawn
  writer_mutant_checks ptr-to-int-as-int-to-ptr ptr_roundtrip same-size \
    "'cuda_tile.int_to_ptr' op operand #0 must be tile of i64 values"
fi

if run_item ptr-to-ptr-as-bitcast; then
  mutant_project ptr-to-ptr-as-bitcast bytecode.dawn
  writer_mutant_checks ptr-to-ptr-as-bitcast ptr_recast same-size \
    "'cuda_tile.bitcast' op operand #0 must be tile of i1"
fi

# 22. The writer's type table gives i16 the bf16 tag. Both are two bytes,
#     so nothing about the file's shape is wrong and the reader gets as far
#     as the verifier, which says what `addi` wants. A tag of another WIDTH
#     could be refused for its length instead; this one cannot, which is
#     why it is the one taken: the twin of f64-tag-as-i64 (eight bytes for
#     eight) and bf16-tag-as-i16 (two for two).
if run_item i16-tag-as-bf16; then
  mutant_project i16-tag-as-bf16 bytecode.dawn
  writer_mutant_checks i16-tag-as-bf16 dtype_i16 same-size \
    "'cuda_tile.addi' op operand #0 must be tile of i1 or i8 or i16 or i32 or i64 values, but got '!cuda_tile.tile<128xbf16>'"
fi

# 23. The writer lays an i64 constant down four bytes wide. The type table
#     still says i64 and the renderer still prints the value, so this is
#     the OTHER half of what a type tag means: a tag says how wide a lane
#     is, and the constant section's blob has to be that wide or the reader
#     cannot tell how many lanes it holds. dtype_i64 is the only kernel
#     here with a constant of this width (2^32, which needs five bytes),
#     and it is in that kernel for this mutant.
if run_item i64-payload-four-bytes; then
  mutant_project i64-payload-four-bytes bytecode.dawn
  writer_mutant_checks i64-payload-four-bytes dtype_i64 file-shorter \
    "error at offset 5: failed to validate buffer size and format"
fi

# 24. The writer's type table gives f8E4M3FN the i8 tag. One byte for one
#     byte, so the file is the same length and the verifier is what
#     refuses it: `ftof` takes a float tile and an i8 tile is not one.
#
#     It is the ONLY fp8 tag mutant, and the reason is measured rather than
#     chosen: giving f8E5M2 the f8E4M3FN tag produces a program tileiras
#     accepts without a word (both are float formats of one byte and every
#     operation over them is legal), so below layer 2 those two are the
#     same type, and layer 2 for either is unreachable here since sm_86
#     refuses both. What this mutant shows is that the fp8 tags are
#     load-bearing at all.
#
#     The sentence spells the verifier's whole list of float types, so it
#     moves with the assembler: 13.4.92 appended `fnv8E5M3FNU` (its own
#     spelling of the dialect's f8E5M3FNU) to the list 13.3.36 printed.
if run_item e4m3-tag-as-i8; then
  mutant_project e4m3-tag-as-i8 bytecode.dawn
  writer_mutant_checks e4m3-tag-as-i8 dtype_e4m3 same-size \
    "'cuda_tile.ftof' op operand #0 must be tile of f16 or bf16 or f32 or f64 or tf32 or f8E4M3FN or f8E5M2 or f8E8M0FNU or f4E2M1FN or fnv8E5M3FNU values, but got '!cuda_tile.tile<128xi8>'"
fi

# 25. The writer stops keying `ftof`'s rounding mode on its target and
#     writes `nearest_even` for every conversion, which is the DEFAULT the
#     attribute would carry if nobody thought about it. f8E8M0FNU is the
#     one target that refuses it (Ops.td's FToFOp), so the file is the same
#     length, one enum value for another, and the verifier names both the
#     format and the two modes it does take.
if run_item e8m0-rounding-as-nearest-even; then
  mutant_project e8m0-rounding-as-nearest-even bytecode.dawn
  writer_mutant_checks e8m0-rounding-as-nearest-even dtype_e8m0 same-size \
    "'cuda_tile.ftof' op invalid rounding mode specified for conversion to f8E8M0FNU. Only 'zero' and 'positive_inf' are supported"
fi

# 26. The same sentence from the other side: the writer's type table gives
#     f8E8M0FNU the f8E5M2 tag, so the `rounding<zero>` written for that
#     target lands on a target that takes only `nearest_even`, and the
#     verifier says so. The two mutants together are what makes
#     ftof_rounding a claim: one says the mode has to be `zero` HERE, the
#     other says it has to be `nearest_even` EVERYWHERE ELSE, and either
#     alone would leave a writer that hard-codes the other mode green.
#     13.4.92 inserts `for conversion to low-precision type` into the
#     sentence 13.3.36 printed; the refusal is the same.
if run_item e8m0-tag-as-f8e5m2; then
  mutant_project e8m0-tag-as-f8e5m2 bytecode.dawn
  writer_mutant_checks e8m0-tag-as-f8e5m2 dtype_e8m0 same-size \
    "'cuda_tile.ftof' op invalid rounding mode specified for conversion to low-precision type. Only 'nearest_even' is supported"
fi

# 27. The `loop` region's own rollback. `for`'s is a mutant of the shared
#     `roll_back` function (for-results-not-rolled-back, above); this one
#     is the CALL in the loop arm, because the two regions are written by
#     two arms of the same match and only one of them is `for`'s.
if run_item loop-carried-not-rolled-back; then
  mutant_project loop-carried-not-rolled-back bytecode.dawn
  writer_mutant_checks loop-carried-not-rolled-back loop_count same-size \
    "operand index 32 out of bounds (size=14) for operand 0"
fi

# 28. `break` with no operands. The loop's results are the values the break
#     hands back, so dropping them is not a stream error but a TYPE error,
#     and the verifier prints both sides. The two operand indices (the two
#     tiles; the loop carries no token since tileir 0.18.1, its body only
#     reads an In) come out of the Func section. Until tileir 0.8.0
#     the alignment padding after it took them back and the file kept its
#     length; since the batch's PR-3 loop_count's sections fall so that the
#     file loses eight bytes, so the claim is held on the Func section.
if run_item break-values-missing; then
  mutant_project break-values-missing bytecode.dawn
  writer_mutant_checks break-values-missing loop_count func-two-short \
    "'cuda_tile.break' op operand types must correspond to the parent loop result types"
fi

# 29. The writer stops writing the `overflow` attribute of the three
#     assumptions. The three integer operations of attr_overflow then have
#     nothing between their result type and their operands, so the reader
#     takes the first operand index for the enum; the function section is
#     three bytes short and the assembler names the attribute it could not
#     parse.
#
#     This is where `nsw`, `nuw` and `nw` are covered, and it has to be:
#     they are assumptions the compiler MAY use, not arithmetic, so a
#     program that keeps its promise computes the same thing with them and
#     without them and no corpus can tell them apart.
#     scripts/tileir-features/attrs.txt records the three at layer 1 with
#     that reason spelled out.
if run_item overflow-attr-not-written; then
  mutant_project overflow-attr-not-written bytecode.dawn
  writer_mutant_checks overflow-attr-not-written attr_overflow func-three-short \
    "error at offset 77: invalid integer value for enum type: 15"
fi

# 30. The writer swaps the memory ordering and the memory scope of the
#     three suffixed atomic modes. Both are required inline enums written
#     in declaration order, so the swap is same-size and invisible at
#     layer 0 (the renderer spells them from its own table); the assembler
#     refuses it because 3 is not a memory scope.
#
#     One anchor carries six values -- `acquire`, `release`, `acq_rel`,
#     `tl_blk`, `sys` and `device` -- and that is the whole of what any
#     judgement here can be. An ordering constrains CONCURRENT accesses,
#     the corpus that reaches the device gives every lane its own slot, and
#     a judgement about the ordering itself would need two blocks racing
#     and a comparison shape this repository does not have.
if run_item atomic-memory-attrs-swapped; then
  mutant_project atomic-memory-attrs-swapped bytecode.dawn
  writer_mutant_checks atomic-memory-attrs-swapped attr_memsem same-size \
    "error at offset 123: invalid integer value for enum type: 3"
fi

# 31. The writer gives the float atomic mode the integer one's enum value.
#     `add` is 3 and `addf` is 4, neighbours in one enum over both, so this
#     is one byte and the same length; the dialect refuses it because the
#     buffer is f64 and `add` is defined for i32 and i64 only.
#
#     The device could not have caught this one: `add` on an f64 pointer
#     tile is not a wrong answer, it is a program the assembler will not
#     build.
if run_item rmw-addf-as-add; then
  mutant_project rmw-addf-as-add bytecode.dawn
  writer_mutant_checks rmw-addf-as-add attr_addf same-size \
    "'cuda_tile.atomic_rmw_tko' op 'add' works only with integers i32 and i64"
fi

# 32. `assert`'s message written SELF-CONTAINED, which is the shape every
#     other attribute in this writer has and the one this one must not.
#     `message` is a `StrAttr`, so the ODS getter answers a `StringRef` and
#     `writeOpAttribute` takes its own StringRef branch: the String section
#     index and no tag. Writing tag 5 in front of it is one byte more in
#     the Func section, and the reader takes the 5 for the index itself.
#     This is the mutant that makes "tag 5 is never emitted here" a claim
#     rather than an omission.
if run_item assert-message-tagged; then
  mutant_project assert-message-tagged bytecode.dawn
  writer_mutant_checks assert-message-tagged assert_pass func-one-long \
    "failed to parse attribute 'message'"
fi

# 33. `print_tko`'s token operand flagged and not written, which is
#     store-token-unwritten's twin one operand group over: the flags word
#     says the token is carried, the args are written with their own count,
#     and then nothing follows. The reader takes the next byte of the
#     stream for the token's value index. Since tileir 0.8.0 13.4.92
#     reports the first index it cannot place as the next instruction's
#     operand 1 rather than as the token segment.
if run_item print-tko-token-unwritten; then
  mutant_project print-tko-token-unwritten bytecode.dawn
  writer_mutant_checks print-tko-token-unwritten print_tile func-one-short \
    "operand index 67 out of bounds (size=14) for operand 1"
fi

# 34. `div_by`'s tag given to `same_elements`. One byte for one, so the file
#     is the same length, and the reader gets as far as parsing the payload
#     the OTHER attribute would have: it takes the divisor (32) for an
#     element count and runs off the end of the section. This is the first
#     of three that make the three predicate tags load-bearing.
#     tileiras 13.3.36 named the attribute (`failed to read DenseI64ArrayAttr
#     for SameElementsAttr`); 13.4.92 refuses at the same offset and says
#     `failed to read values data`, so the pin moved with the assembler.
if run_item assume-divby-tag-as-same-elements; then
  mutant_project assume-divby-tag-as-same-elements bytecode.dawn
  writer_mutant_checks assume-divby-tag-as-same-elements assume_divby same-size \
    "error at offset 90: failed to read values data"
fi

# 35. `same_elements`'s values laid down four bytes wide instead of eight.
#     A `DenseI64ArrayAttr` is the same `writeLEVarSize` shape as
#     `permute`'s `DenseI32ArrayAttr` one element WIDER, and nothing but
#     the width says so: the count is written the same way and the reader
#     takes it on trust. The Func section loses four bytes; until tileir
#     0.8.0 the alignment padding after it took them back and the file kept
#     its length, and since the batch's PR-3 assume_same's sections fall so
#     that the file is eight bytes shorter. What the reader then reads for
#     the operand is four bytes of the next instruction.
if run_item assume-same-elements-payload-four-bytes; then
  mutant_project assume-same-elements-payload-four-bytes bytecode.dawn
  writer_mutant_checks assume-same-elements-payload-four-bytes assume_same file-shorter \
    "operand index 78 out of bounds (size=16) for operand 0"
fi

# 36. `bounded`'s two bounds written the other way round. The presence byte
#     is unchanged (both bounds are there), so this is a legal file that
#     says a different predicate -- and the one the dialect refuses,
#     because a lower bound above an upper one is not a predicate anything
#     satisfies. It is the ORDER that this pins: the two payloads follow
#     the flag byte in declaration order and nothing in the stream labels
#     them.
if run_item assume-bounded-bounds-swapped; then
  mutant_project assume-bounded-bounds-swapped bytecode.dawn
  writer_mutant_checks assume-bounded-bounds-swapped assume_bounded same-size \
    "'cuda_tile.bounded' expects lower bound to be less than or equal to upper bound"
fi

# 37. The Global section's record loses its alignment field. The record is
#     six varints at 13.3 (name, type, constant, alignment, visibility,
#     constant flag) and this writes five, so the reader takes the SECOND
#     global's name index from the first record's leftover and reads the
#     rest of the section off by one field. The byte count in the message
#     moved when knife T8 grew the record: it was 6 at 13.2 and is 10 now.
#     `global_table` declares two globals for this reason: with one global
#     the three varints would be followed by nothing and the trailing byte
#     the reader never looks at would hide the mutant.
if run_item global-record-alignment-dropped; then
  mutant_project global-record-alignment-dropped bytecode.dawn
  writer_mutant_checks global-record-alignment-dropped global_table same-size \
    "number of globals (2) exceeds the maximum of 1 that can fit in the remaining payload of 10 bytes"
fi

# 38. The writer stops emitting the two fields the Global section grew at
#     13.3 (`symbol_visibility` and `constant`) from a 13.3 file. This is
#     the version wall from the inside, and it is knife T7's
#     `global-visibility-written-at-13-2` mirrored: the reader's
#     kMinGlobalInfoSize is 4 below 13.3 and 6 at or above it, so at 13.3
#     four varints are not a shorter record the reader tolerates, they are
#     four varints short of what it will read. T7 wrote the pair into a 13.2
#     file and got NULL TYPE out of the second record; knife T8 moved the
#     pin to 13.3, which made that spelling the CORRECT one, so the mutant
#     it retires comes back as its own mirror.
#
#     `global_table` declares two globals here for the same reason it does
#     above: the shortfall has to land inside a record the reader still
#     wants to parse.
if run_item global-visibility-omitted-at-13-3; then
  mutant_project global-visibility-omitted-at-13-3 bytecode.dawn
  writer_mutant_checks global-visibility-omitted-at-13-3 global_table same-size \
    "number of globals (2) exceeds the maximum of 1 that can fit in the remaining payload of 9 bytes"
fi

# 39. `get_global` stops writing its symbol. A FlatSymbolRefAttr is one
#     varint, the string table index, and without it the reader takes the
#     next byte of the instruction stream for the symbol: 91, which is
#     `reshape`'s opcode 0x5B, and the string table has three entries.
if run_item get-global-symbol-not-written; then
  mutant_project get-global-symbol-not-written bytecode.dawn
  writer_mutant_checks get-global-symbol-not-written global_table same-size \
    "failed to read string for FlatSymbolRefAttr"
fi

# 39a. The writer stops asking whether a global is private and writes
#      `public` for every one. This is the ONLY mutant in this directory
#      that `tileiras` accepts, and that is the point: it is a legal
#      program, one varint different and the same length, so the layers
#      that read our own bytes cannot call it wrong. What refuses it is the
#      ELF `tileiras` writes: with the enum forced to `public`, `@hidden`
#      is a GLOBAL binding instead of a LOCAL one, and that is the one
#      place in this repository where the two values of
#      `symbol_visibility` are told apart by something outside it.
#
#      Knife TG measured what happens further down and it is nothing: the
#      driver's `cuModuleGetGlobal` answers a LOCAL global as readily as a
#      GLOBAL one, so this mutant is GREEN on the device
#      (scripts/tile-gpu-diff runs it and holds it green). Layer 1 is
#      therefore the ceiling for these two values, and the exemption in
#      scripts/tileir-features/attrs.txt says so by name.
if run_item visibility-private-written-as-public; then
  mutant_project visibility-private-written-as-public bytecode.dawn
  mutant_run visibility-private-written-as-public global_syms
  mutant_run_bytecode visibility-private-written-as-public global_syms
  for backend in jvm native; do
    out="$work/m-visibility-private-written-as-public.global_syms.$backend"
    if [ "$(cat "$out.rc")" != 0 ] || ! cmp -s "$here/global_syms.mlir" "$out"; then
      cat "$out.err" >&2
      fail "visibility-private-written-as-public: the renderer was not edited, so global_syms.mlir should still match on $backend"
    fi
    out="$work/m-visibility-private-written-as-public.global_syms.$backend.tilebc"
    [ "$(cat "$out.rc")" = 0 ] ||
      { cat "$work/m-visibility-private-written-as-public.global_syms.$backend.out.err" >&2; fail "visibility-private-written-as-public: global_syms did not encode on $backend"; }
    cmp -s "$here/global_syms.tilebc" "$out" &&
      fail "visibility-private-written-as-public mutant stayed green on $backend: global_syms.tilebc still matches"
    [ "$(wc -c < "$out")" = "$(wc -c < "$here/global_syms.tilebc")" ] ||
      fail "visibility-private-written-as-public: the mutant's bytecode changed length on $backend, and one enum value is one varint"
  done
  cmp -s "$work/m-visibility-private-written-as-public.global_syms.jvm.tilebc" \
    "$work/m-visibility-private-written-as-public.global_syms.native.tilebc" ||
    fail "visibility-private-written-as-public: the two backends disagree on the mutant's bytes"
  if [ -n "$tileiras" ]; then
    assemble "$work/m-visibility-private-written-as-public.global_syms.jvm.tilebc" \
      "$work/m-visibility-private-written-as-public.cubin" "$(kernel_arch global_syms)" ||
      { cat "$work/m-visibility-private-written-as-public.cubin.log" >&2; fail "visibility-private-written-as-public: tileiras should ACCEPT this mutant, since writing public where private belongs is a legal program"; }
    got="$(object_sym "$work/m-visibility-private-written-as-public.cubin" hidden 2>/dev/null || true)"
    [ "$got" = "1 1024" ] ||
      fail "visibility-private-written-as-public mutant stayed green: the cubin's @hidden is '${got:-absent}' and should have become binding 1 of 1024 bytes"
    for want in "shown 1 1024" "frozen 1 1024"; do
      name="${want%% *}"
      got="$(object_sym "$work/m-visibility-private-written-as-public.cubin" "$name" 2>/dev/null || true)"
      [ "$got" = "1 1024" ] ||
        fail "visibility-private-written-as-public: @$name was public already and should not move, got '${got:-absent}'"
    done
    echo "PASS  mutant: visibility-private-written-as-public (global_syms.mlir untouched, global_syms.tilebc red on both backends at the same length; tileiras accepts it and gives @hidden a GLOBAL binding, the two public globals unmoved)"
  else
    echo "PASS  mutant: visibility-private-written-as-public (global_syms.tilebc red on both backends at the same length)"
    echo "SKIP  mutant: visibility-private-written-as-public not handed to tileiras (--without-tileiras)"
  fi
fi

# 39b. The writer stops asking whether a global is `constant` and writes 0
#      for every one. Like the mutant above this is a legal program that
#      `tileiras` accepts, and unlike it NOTHING further down moves: the
#      cubin is byte for byte the one the unmutated writer's bytes produce.
#      That is this block's assertion, and it is written as a gate rather
#      than left in the design document because it is the whole of
#      `unit.constant`'s exemption: a bit that does not reach the machine
#      cannot make the device answer anything else (the same argument, and
#      the same shape of measurement, as knife T8's `fast_acc`). If a later
#      `tileiras` starts placing a constant global somewhere else, this
#      block goes red and the exemption gets revisited instead of quietly
#      staying wrong.
if run_item constant-flag-as-mutable; then
  mutant_project constant-flag-as-mutable bytecode.dawn
  mutant_run constant-flag-as-mutable global_syms
  mutant_run_bytecode constant-flag-as-mutable global_syms
  for backend in jvm native; do
    out="$work/m-constant-flag-as-mutable.global_syms.$backend"
    if [ "$(cat "$out.rc")" != 0 ] || ! cmp -s "$here/global_syms.mlir" "$out"; then
      cat "$out.err" >&2
      fail "constant-flag-as-mutable: the renderer was not edited, so global_syms.mlir should still match on $backend"
    fi
    out="$work/m-constant-flag-as-mutable.global_syms.$backend.tilebc"
    [ "$(cat "$out.rc")" = 0 ] ||
      { cat "$work/m-constant-flag-as-mutable.global_syms.$backend.out.err" >&2; fail "constant-flag-as-mutable: global_syms did not encode on $backend"; }
    cmp -s "$here/global_syms.tilebc" "$out" &&
      fail "constant-flag-as-mutable is not mutating anything on $backend: global_syms.tilebc still matches"
    [ "$(wc -c < "$out")" = "$(wc -c < "$here/global_syms.tilebc")" ] ||
      fail "constant-flag-as-mutable: the mutant's bytecode changed length on $backend, and a unit attribute is one varint"
  done
  cmp -s "$work/m-constant-flag-as-mutable.global_syms.jvm.tilebc" \
    "$work/m-constant-flag-as-mutable.global_syms.native.tilebc" ||
    fail "constant-flag-as-mutable: the two backends disagree on the mutant's bytes"
  if [ -n "$tileiras" ]; then
    assemble "$work/m-constant-flag-as-mutable.global_syms.jvm.tilebc" \
      "$work/m-constant-flag-as-mutable.cubin" "$(kernel_arch global_syms)" ||
      { cat "$work/m-constant-flag-as-mutable.cubin.log" >&2; fail "constant-flag-as-mutable: tileiras should ACCEPT this mutant, since a mutable global is a legal program"; }
    # the golden's own cubin, assembled here rather than reused: the kernel
    # loop above does not run under `--only`, and the comparison is the
    # whole point of this block
    assemble "$here/global_syms.tilebc" "$work/clean-global_syms.cubin" "$(kernel_arch global_syms)" ||
      { cat "$work/clean-global_syms.cubin.log" >&2; fail "constant-flag-as-mutable: tileiras refused the unmutated global_syms.tilebc"; }
    cmp -s "$work/clean-global_syms.cubin" "$work/m-constant-flag-as-mutable.cubin" ||
      fail "constant-flag-as-mutable: the cubin MOVED, so the constant bit reaches this target after all and attrs.txt's constant-not-in-the-cubin exemption is out of date"
    echo "PASS  measurement: constant-flag-as-mutable (global_syms.tilebc red on both backends at the same length, and the sm_86 cubin is byte for byte the same: the constant bit does not reach the machine)"
  else
    echo "SKIP  measurement: constant-flag-as-mutable not handed to tileiras (--without-tileiras)"
  fi
fi

# 40. The inner dictionary of a hint says it holds one more entry than it
#     does. A count is a varint the reader takes on trust, and 1 and 2 are
#     one byte each, so the file is the same length; what follows the last
#     real entry is the load's first operand, and the reader takes it for
#     the String section index of another key.
#
#     This is the whole of what layer 1 can say about this family, and the
#     reason it is: the CONTENT of a hint is not checked at all.
#     `OptimizationHintsAttr::verifyParamWithContext` returns early unless
#     `-Wunsupported-hints` is on, which it is not by default, so an
#     unknown key, an unknown architecture and an out-of-range value are
#     each accepted in silence (measured, knife T15: `occupancy_qqq`,
#     `sm_86a` and `latency = 904` all assemble, exit 0 and print nothing).
#     Only the SHAPE is load-bearing, and these four mutants are its four
#     seams.
if run_item hint-dictionary-count-wrong; then
  mutant_project hint-dictionary-count-wrong bytecode.dawn
  writer_mutant_checks hint-dictionary-count-wrong hint_memory same-size \
    "failed to read key for DictionaryAttr element 1"
fi

# 41. The entry's `optimization_hints` announced with the Dictionary tag
#     instead of its own. Tag 10 and tag 11 are one byte each, and the
#     bytes that follow are the same bytes either way -- an
#     OptimizationHintsAttr IS a DictionaryAttr with a tag in front of it
#     -- so the reader parses the whole attribute without complaint and
#     then refuses what it has: the function table wants an
#     OptimizationHintsAttr and holds a DictionaryAttr. This is the mutant
#     that makes tag 11 a claim rather than a spelling.
if run_item hint-tag-as-dictionary; then
  mutant_project hint-tag-as-dictionary bytecode.dawn
  writer_mutant_checks hint-tag-as-dictionary hint_entry same-size \
    "invalid optimization hints attribute for function 'hint_entry'"
fi

# 42. The load's hints flagged on bit 0 instead of bit 1, which is
#     `memory_scope`'s bit. Nothing in the stream labels an optional
#     field: the bits are assigned by version and then by declaration
#     order (`getVersionOrderedBitAssignments`), attributes before
#     operands, so `memory_scope` is bit 0 and `optimization_hints` bit 1.
#     One bit for the other is the same length and the reader loses the
#     stream: it takes the outer dictionary's count for a memory scope
#     enum and every operand after it is one place out of step.
if run_item hint-flag-bit-misplaced; then
  mutant_project hint-flag-bit-misplaced bytecode.dawn
  writer_mutant_checks hint-flag-bit-misplaced hint_memory same-size \
    "operand index 91 out of bounds (size=19) for operand 1"
fi

# 43. The entry's hint bit cleared while the attribute is still written.
#     The function table's flag byte is what says whether an attribute
#     follows the location index, and it is the ONE place in this writer
#     where a bit and a payload have to agree outside an operation. With
#     the bit clear the reader takes the attribute's first byte for the
#     body's length and the body starts eleven bytes early.
#
#     The twin of this one -- the bit set and nothing written -- is not
#     expressible here: the flag and the payload are computed from the same
#     `len(k.hints)`, which is what a reader of that function should be able
#     to see, and this mutant is what says the two are joined on purpose.
if run_item hint-entry-flag-dropped; then
  mutant_project hint-entry-flag-dropped bytecode.dawn
  writer_mutant_checks hint-entry-flag-dropped hint_entry same-size \
    "error at offset 11: failed to get result type 3 for BreakOp"
fi

# 43a-43c. The VIEW side of the same family (knife P4-a). `load_view_tko` and
#     `store_view_tko` take `optimization_hints` too, and they are the
#     operations the flash and matmul kernels read through, so three of the
#     four seams above are held again for them. All three are `hint_view`,
#     whose first load, second load and store carry hints, none and hints, so
#     both states of the flag bit are in one kernel. Each is the same length
#     as the golden (bytes moved, none added) and each is refused by tileiras
#     for a reason of its own; the hint CONTENT is still not checked by
#     anything outside this repository.
#
#     43a  the view's hints flagged on bit 0, `memory_scope`'s, as 42 does for
#          a pointer load. The view's bits are assigned the same way (scope
#          0, hints 1, token 2) and one for the other loses the stream.
#     43b  the hints written AFTER the `inbounds` array. The attributes go in
#          the operation's declaration order (ordering, scope, hints,
#          inbounds), the flag says only THAT hints follow and nothing says
#          where, so the reader takes the hints' outer count for the first
#          byte of the array.
#     43c  the STORE's hints bit not set while its hints are still written
#          (the load's twin of 43's entry mutant): a body longer than its
#          flags promise.
#
#     The fourth seam, `allow_tma` written with the type `i64` instead of
#     `i1`, is NOT here, and that is measured: tileiras accepts it (exit 0 and
#     a cubin on sm_86), because it reads a hint's value as
#     an integer whatever its type and checks nothing about it. Only the
#     bytes golden (hint_view.tilebc, 387 bytes against 379) sees that
#     mutant, which is layer 0's job and why hint_view is a golden at all.

if run_item hint-view-flag-bit-misplaced; then
  mutant_project hint-view-flag-bit-misplaced bytecode.dawn
  writer_mutant_checks hint-view-flag-bit-misplaced hint_view same-size \
    "failed to get result type 0 for AbsIOp"
fi

if run_item hint-view-after-inbounds; then
  mutant_project hint-view-after-inbounds bytecode.dawn
  writer_mutant_checks hint-view-after-inbounds hint_view same-size \
    "failed to parse optional attribute 'optimization_hints'"
fi

if run_item hint-view-store-flag-dropped; then
  mutant_project hint-view-store-flag-dropped bytecode.dawn
  writer_mutant_checks hint-view-store-flag-dropped hint_view same-size \
    "failed to get referenced type for TypeAttr"
fi

# 44. `exp` stops writing the `rounding_mode` it must carry from 13.3 on.
#     The attribute is a DefaultValuedAttr and therefore REQUIRED rather
#     than optional, so BytecodeGen.cpp writes it inline behind a version
#     check and writes no flag for it; a reader at 13.3 expects the byte and,
#     not finding it, takes the source operand's index for the mode. This is
#     one of the four shapes knife T8 moved, and it is the one that would
#     have been invisible without layer 1: `exp` renders the same text at
#     both versions, because `full` is the default the printer omits.
if run_item exp-rounding-unwritten; then
  mutant_project exp-rounding-unwritten bytecode.dawn
  writer_mutant_checks exp-rounding-unwritten sigmoid func-one-short \
    "failed to parse attribute 'rounding_mode'"
fi

# 45. `mmaf` stops writing the flags varint that exists from 13.3 on. Its
#     `fast_acc` is the operation's ONLY optional field and it arrived at
#     13.3 while `mmaf` itself is 13.1, so getVersionOrderedBitAssignments
#     answers a minimum version later than the operation's and
#     generateFlagsFieldSerialization guards the word with it. Without the
#     word the reader takes the first operand for the flags and then runs
#     one operand short. `mmai`, which has no optional field at any version,
#     writes no such word and is untouched.
if run_item mmaf-flags-unwritten; then
  mutant_project mmaf-flags-unwritten bytecode.dawn
  writer_mutant_checks mmaf-flags-unwritten matmul func-one-short \
    "block is expected to have a terminator operation, but the last operation 'cuda_tile.absf' is not a terminator"
fi

# 46. The header says 13.2 while the body is written in the 13.3 shapes.
#     Every other mutant in this file changes one operation; this one
#     changes what the reader believes about the whole file, and it is the
#     only way to ask whether the version byte is load bearing at all. A
#     reader that ignored it would accept the file, because the bytes after
#     the header are a well formed 13.3 program.
#
#     The anchor is the header expression and not BYTECODE_MINOR itself: the
#     constant also drives `exp_has_rounding`, `mmaf_has_flags` and
#     `global_has_extended_fields`, so lowering it would produce an honest
#     13.2 file rather than the disagreement this is about.
if run_item header-minor-still-2; then
  mutant_project header-minor-still-2 bytecode.dawn
  writer_mutant_checks header-minor-still-2 global_table same-size \
    "expect Cuda Tile integer or float type but got: '<<NULL TYPE>>'"
fi

# 47. `alloca` stops writing its flags varint. Its `global` unit attribute
#     is the operation's only optional field and it arrived WITH the
#     operation at 13.3, so generateFlagsFieldSerialization writes the word
#     unconditionally: there is no version at which a reader would tolerate
#     its absence. Without it the reader takes `num_elem` for the flags,
#     `alignment` for `num_elem`, and the next instruction's opcode for the
#     alignment, and the stream is lost from there. The Func section is one
#     byte short while the FILE is the same length, which is the shape
#     knife T8 wrote down: section padding absorbs a byte, so the file size
#     is not this family's judgement.
if run_item alloca-flags-unwritten; then
  mutant_project alloca-flags-unwritten bytecode.dawn
  writer_mutant_checks alloca-flags-unwritten alloca_scratch func-one-short \
    "failed to get result type 0 for BitcastOp"
fi

# 48. `alloca` writes its element count where its alignment belongs. Both
#     are `I64Attr` and both are written as bare inline varints, so nothing
#     about the stream's SHAPE says which is which; what says so is the
#     dialect's own verifier, and only because ALLOCA_ELEMS is 192 and not
#     a power of two. That number is chosen in kernels.dawn for exactly
#     this, and the note there says so: with a power-of-two count the
#     mutant would be a legal program that allocates eight elements and
#     runs off the end of them, and undefined behaviour is not a judgement.
#     192 is a two-byte varint and 8 is one, so the Func section is one
#     byte LONGER here while the file is again the same length.
if run_item alloca-alignment-as-num-elem; then
  mutant_project alloca-alignment-as-num-elem bytecode.dawn
  writer_mutant_checks alloca-alignment-as-num-elem alloca_scratch func-one-long \
    "'cuda_tile.alloca' op 'alignment' must be power of two"
fi

# 49. `mmaf_scaled` stops writing its last operand. It takes five where
#     `mmaf` takes three, and the two extra ones are the scales; without
#     the last the reader takes the NEXT instruction's first varint for it
#     and the operation is handed whatever that varint names. Until tileir
#     0.8.0 it named a tile of the wrong element type and the verifier said
#     so; since the batch's PR-3 it is past every value the reader has, so
#     the reader stops first and names the operand. Nothing is variadic
#     here, so no count would have caught it: the arity is the operation's
#     identity and nothing in the stream repeats it.
if run_item mmaf-scaled-scale-operand-missing; then
  mutant_project mmaf-scaled-scale-operand-missing bytecode.dawn
  writer_mutant_checks mmaf-scaled-scale-operand-missing mmaf_scaled_e4m3 func-one-short \
    "operand index 42 out of bounds (size=33) for operand 4"
fi

# 50. `mmaf_scaled` writes a flags varint. This is the sibling comparison
#     that makes its ABSENCE load bearing, and it is the mirror of
#     mmaf-flags-unwritten one block up: `mmaf` gained an optional
#     `fast_acc` at 13.3 and therefore writes the word, while
#     `mmaf_scaled` has no optional field and no attribute at any version,
#     so getVersionOrderedBitAssignments answers an empty table and the
#     word does not exist. A writer that copied `mmaf`'s arm wholesale
#     would put one there, and the reader would take it for the first
#     operand and run one place out of step for the rest of the body.
#     Same file length, Func one byte longer, and the same kind of
#     evidence as trig-extra-flags (since tileir 0.8.0 the step lands on a
#     byte that is no opcode at all, and the reader says so).
if run_item mmaf-scaled-writes-a-flags-word; then
  mutant_project mmaf-scaled-writes-a-flags-word bytecode.dawn
  writer_mutant_checks mmaf-scaled-writes-a-flags-word mmaf_scaled_e4m3 func-one-long \
    "error at offset 137: unknown or unimplemented opcode: 30"
fi

# 51. The writer's type table gives `i4` the `i8` tag, which is the only
#     other tag a nibble could plausibly take: both are "small integer" and
#     the ledger's two rows are neighbours in the frozen table. The tile
#     types collapse (tile<256xi4> becomes tile<256xi8>, and one type
#     section entry goes with it, so the FILE is four bytes shorter), and
#     the reader refuses the first `unpack`: its source and its result are
#     both eight bits wide, and `bitcast` is the operation for that.
if run_item i4-tag-as-i8; then
  mutant_project i4-tag-as-i8 bytecode.dawn
  writer_mutant_checks i4-tag-as-i8 dtype_i4 file-shorter \
    "'cuda_tile.unpack' op expects source and result to have different element type widths"
fi

# 52. The writer's type table gives `f4E2M1FN` the `i4` tag: the other
#     four-bit format, so the widths agree and only the KIND differs. Same
#     length, and the reader refuses the `ftof`, which wants a float tile.
#     This is the fp4 twin of e4m3-tag-as-i8 and it says the same thing:
#     the tag is load bearing even where no device this tree can reach will
#     take the type. dtype_e2m1 is assembled for sm_100 (kernel_arch), so
#     this mutant is too.
if run_item e2m1-tag-as-i4; then
  mutant_project e2m1-tag-as-i4 bytecode.dawn
  writer_mutant_checks e2m1-tag-as-i4 dtype_e2m1 same-size \
    "'cuda_tile.ftof' op operand #0 must be tile of"
fi

# 53. The writer gives `unpack` the `pack` opcode. The two are neighbours
#     in the frozen table (0x70 and 0x6F) and inverse operations, so this
#     is the one keystroke between them; the text is untouched (the
#     renderer spells the name it was handed), the file is the same length,
#     and the reader refuses it by TYPE: a `pack` answers an i8 tile and
#     this one answers nibbles.
if run_item unpack-as-pack; then
  mutant_project unpack-as-pack bytecode.dawn
  writer_mutant_checks unpack-as-pack pack_roundtrip same-size \
    "'cuda_tile.pack' op result #0 must be tile of i8 values, but got '!cuda_tile.tile<256xi4>'"
fi

# 54. The result of a `pack` or an `unpack` keeps the operand's lane count
#     instead of scaling it by the ratio of the two widths. Until knife C1
#     this was the ONE mutant here whose text moved as well as its bytes
#     (the shape is the result TYPE, and the renderer prints the type it
#     was handed), and tileiras was the layer that named it: "'cuda_tile.pack'
#     op expects source and result to have the same size in bytes". Since
#     C1 the recording handler keeps the shape of every handle it mints and
#     holds each element-wise operand to it, so the first conversion that
#     reads the unpacked nibbles at the shape the body declared is refused
#     before anything is rendered (docs/tile-backend-design.md 6.21). The
#     layer moved from 1 to 0; the claim, that the result shape carries the
#     ratio, is the same one. Since tileir 0.8.0 the conversions take their
#     shape from their operand, so the first refusal is the `select` that
#     meets the 256-lane `odd` mask with tiles of the unhalved count.
#
#     The anchor is in prog.dawn because that is where a recorded `Repack`
#     gets its second shape; lower.dawn and the writer only carry it.
if run_item pack-result-shape-unhalved; then
  mutant_project pack-result-shape-unhalved prog.dawn
  refused_mutant_checks pack-result-shape-unhalved dtype_i4 \
    'tileir: kernel `dtype_i4`: op #66 `select`: condition is tile<256xi1>, declared tile<32xi1>'
fi

# 55. The writer gives a `tensor_view` the POINTER tag. Both are type-table
#     entries with a varint after the tag, so the file is the same length
#     and the reader gets as far as the type the partition view names --
#     which is `ptr<f64>` and not a tensor view, and the partition view's
#     second parameter is typed `TensorViewType` and nothing else. This is
#     the view family's tag mutant, the shape of every `<x>-tag-as-<y>`
#     above.
if run_item tensor-view-tag-as-ptr; then
  mutant_project tensor-view-tag-as-ptr bytecode.dawn
  writer_mutant_checks tensor-view-tag-as-ptr view_transpose same-size \
    "expected ::mlir::cuda_tile::TensorViewType but got '!cuda_tile.ptr<f64>'"
fi

# 56. The writer keeps writing the PRE-13.3 form of an optional type
#     parameter into a 13.3 file. `PartitionViewType`'s `padding_value` is
#     the first optional TYPE parameter this tree has ever written, and the
#     two forms are not "a byte in another place": at 13.3 a varint bitfield
#     sits between the tag and the first parameter and the presence byte is
#     gone, below it there is no bitfield and each optional parameter
#     carries its own inline `writeByte(present)`. So the mutant's file is
#     the SAME LENGTH and every parameter after the tag is read one field
#     out of step -- the reader takes the tile shape's count from what is
#     now the tile shape's first element.
#
#     The edit makes `partition_view_has_bitfield` answer false outright.
#     It used to move the predicate to `at_least(13, 4)`, which stopped
#     being a mutation the day knife U2 moved the pin to 13.4: run.sh said
#     `mutant stayed green ... still matches`, which is how that was found.
#
#     This is knife T8's version wall seen from a THIRD place: the Global
#     section's two 13.3 fields are the operation side of it and this is
#     the type side. It is also the reason bytecode.dawn writes both forms
#     rather than only the one it needs: without the pre-13.3 arm there
#     would be nothing here to get wrong.
if run_item partition-view-padding-inline-flag-at-13-3; then
  mutant_project partition-view-padding-inline-flag-at-13-3 bytecode.dawn
  writer_mutant_checks partition-view-padding-inline-flag-at-13-3 view_transpose same-size \
    "failed to read tile_shape data"
fi

# 57. Every partition view's padding becomes `nan`. The four SPECIAL
#     padding values (`neg_zero`, `nan`, `pos_inf`, `neg_inf`) are the one
#     rule the enum carries beyond its five numbers: `verifyPartitionViewLike`
#     allows them over a floating point element type and refuses them over
#     any other, and `zero` is allowed over both. `view_pad_i32` is the
#     kernel that holds the refusal, and it is in this corpus for that
#     reason as much as for reading an integer format through a view.
#
#     The rule has no test of its own in the dialect's own suite (grep for
#     the diagnostic in cuda-tile's test/ finds nothing), so this is the
#     only place either side of the fence exercises it.
if run_item padding-nan-on-integer-elements; then
  mutant_project padding-nan-on-integer-elements bytecode.dawn
  writer_mutant_checks padding-nan-on-integer-elements view_pad_i32 same-size \
    "padding_value nan can only be used with floating point element types, got 'i32'"
fi

# 58. A dynamic dimension is written as a STATIC extent. The type record is
#     the same length either way (every extent is eight raw bytes), so
#     nothing about the file's shape says which was meant; what says it is
#     the instruction, which still carries an operand for a question mark
#     the type no longer has. `MakeTensorViewOp::verify` counts the two and
#     refuses.
#
#     This is also the mutant that pins the VALUE: `ShapedType::kDynamic`
#     is INT64_MIN, and the two ways of getting it wrong (a static extent,
#     or a shifted minus one) are both the same length as the right answer.
if run_item dynamic-dim-written-static; then
  mutant_project dynamic-dim-written-static bytecode.dawn
  writer_mutant_checks dynamic-dim-written-static view_dyn_transpose same-size \
    "'cuda_tile.make_tensor_view' op expected 0 dynamic shape operands, got 2"
fi

# 59. `get_tensor_shape` is written with `get_index_space_shape`'s opcode.
#     The two records are the same shape to the byte (a result count, one
#     type index per result, one operand), so the reader gets all the way
#     to the operation's own type constraint -- and there the two part
#     company: `get_index_space_shape` takes a TileView, which is a
#     partition, strided or gather view and NOT a tensor view.
if run_item tensor-shape-as-index-space-shape; then
  mutant_project tensor-shape-as-index-space-shape bytecode.dawn
  writer_mutant_checks tensor-shape-as-index-space-shape view_tensor_shape same-size \
    "'cuda_tile.get_index_space_shape' op operand #0 must be TileView instance, but got '!cuda_tile.tensor_view<?x?xf64, strides=[?,?]>'"
fi

# 60. The same swap the other way, which is a different refusal and not the
#     same one read backwards: `get_tensor_shape`'s parameter is
#     `TensorViewType` exactly, and what it is handed here is a partition
#     view.
if run_item index-space-shape-as-tensor-shape; then
  mutant_project index-space-shape-as-tensor-shape bytecode.dawn
  writer_mutant_checks index-space-shape-as-tensor-shape view_index_space same-size \
    "'cuda_tile.get_tensor_shape' op operand #0 must be tensor view type, but got '!cuda_tile.partition_view<tile=(16x16), padding_value = zero, tensor_view<?x?xf64, strides=[?,?]>>'"
fi

# 61. `make_strided_view` is written with `make_partition_view`'s opcode.
#     The two records are the same shape to the byte (a result type index
#     and one operand: the whole of the view is in its TYPE), so the reader
#     reads the record to its end and the refusal comes from the
#     operation's own result constraint, which is `PartitionViewType`
#     exactly and not the strided view the type table holds.
if run_item make-strided-view-as-partition-view; then
  mutant_project make-strided-view-as-partition-view bytecode.dawn
  writer_mutant_checks make-strided-view-as-partition-view view_conv1d same-size \
    "'cuda_tile.make_partition_view' op result #0 must be partition view type"
fi

# 62. `make_gather_scatter_view` written with `make_strided_view`'s opcode,
#     which is the same swap one row further down the frozen table and a
#     different refusal: the result type this one is handed is a gather
#     view, and a strided view is what the operation wants.
if run_item make-gather-view-as-strided-view; then
  mutant_project make-gather-view-as-strided-view bytecode.dawn
  writer_mutant_checks make-gather-view-as-strided-view view_token_embed same-size \
    "'cuda_tile.make_strided_view' op result #0 must be strided view type"
fi

# 63. A gather view's `sparse_dim` and the index of its tensor view change
#     places. Both are small varints, so the record is the same length and
#     the reader reads it to the end; what it builds is a view whose tensor
#     is type 0 and whose gather dimension is whatever the tensor view's
#     index happened to be. This is the one rule that binds a gather view
#     to its tensor, and it is what says the two fields are not
#     interchangeable.
if run_item gather-sparse-dim-and-tensor-view-swapped; then
  mutant_project gather-sparse-dim-and-tensor-view-swapped bytecode.dawn
  writer_mutant_checks gather-sparse-dim-and-tensor-view-swapped view_token_embed same-size \
    "expected ::mlir::cuda_tile::TensorViewType but got 'i32'"
fi

# 64. `atomic_red_view_tko`'s memory scope and its mode change places. Both
#     are inline varints of a required attribute and the record is the same
#     length, so what refuses it is the ENUM's own domain: a scope is 0, 1
#     or 2 and the modes run to 8, so the first reduction whose mode is
#     above two is a scope the dialect has no name for.
if run_item atomic-red-scope-and-mode-swapped; then
  mutant_project atomic-red-scope-and-mode-swapped bytecode.dawn
  writer_mutant_checks atomic-red-scope-and-mode-swapped view_atomic same-size \
    "invalid integer value for enum type: 3"
fi

# 65. The value tile and the input token of an atomic reduction change
#     places. Both are operand indices, so the record is the same length
#     and the reader reads it to the end; what refuses it is that a token
#     is not a tile of the view's element format, which is the whole of
#     what the operand ORDER of this operation says.
if run_item atomic-red-value-and-token-swapped; then
  mutant_project atomic-red-value-and-token-swapped bytecode.dawn
  writer_mutant_checks atomic-red-value-and-token-swapped view_atomic same-size \
    "'cuda_tile.atomic_red_view_tko' op operand #2 must be Tile type, but got '!cuda_tile.token'"
fi

# 66. The pointer type stops writing its 13.4 bitfield word. PointerType is
#     13.1 and grew its first optional parameter (`ptr_attr`) at 13.4, and a
#     type with an optional parameter writes the unified bitfield between
#     its tag and its first parameter, so a 13.4 reader takes the pointee's
#     index for the bitfield and then finds no pointee. Knife U2 measured
#     the shape out of cuda-tile v13.4.0 (no release note names it), and
#     cuTile Python 1.6.0's `pointer()` writes the same word at the same
#     version. vadd's Type section is one byte short and the file is the
#     same length: the section padding absorbs it.
if run_item ptr-flags-unwritten; then
  mutant_project ptr-flags-unwritten bytecode.dawn
  writer_mutant_checks ptr-flags-unwritten vadd same-size \
    "error at offset 1: failed to get pointeeType type"
fi

# 67. `ftoi` stops writing its 13.4 flags varint. The operation is 13.1 and
#     its first optional field, the UnitAttr `saturating`, is 13.4, so the
#     word exists from 13.4 on (the `mmaf_has_flags` case one version
#     later). Without it the reader takes the signedness byte for the flags
#     and the rounding mode, 6 (`nearest_int_to_zero`), for the signedness.
if run_item ftoi-flags-unwritten; then
  mutant_project ftoi-flags-unwritten bytecode.dawn
  writer_mutant_checks ftoi-flags-unwritten int_ops func-one-short \
    "error at offset 185: invalid integer value for enum type: 6"
fi

# 68. The view load and store stop writing `inbounds`, the DenseBoolArrayAttr
#     13.4 made REQUIRED: inline after the memory ordering, a count and a
#     byte an index. view_transpose has one load and one store over two
#     indices, so its Func section is six bytes short, and the reader takes
#     the view for the count and the operand stream is lost.
#     The base-alignment assumption adds two SSA values before the view.
if run_item view-inbounds-unwritten; then
  mutant_project view-inbounds-unwritten bytecode.dawn
  writer_mutant_checks view-inbounds-unwritten view_transpose func-six-short \
    "error at offset 68: operand index 18 out of bounds (size=18) for token segment, element 0"
fi

# 69. The header says 13.3 while the body is written in the 13.4 shapes:
#     header-minor-still-2 one version on. The kernel is NOT vadd, and that
#     is measured: on vadd this lie assembles, because a 13.3 reader takes
#     the pointer's bitfield word (0) for the pointee and f64 is type 0
#     there anyway, so the one entry it misreads it misreads into the right
#     answer. view_transpose has a tensor view, whose bitfield word the
#     reader takes for its element type, and the shape that follows no
#     longer adds up.
if run_item header-minor-still-3; then
  mutant_project header-minor-still-3 bytecode.dawn
  writer_mutant_checks header-minor-still-3 view_transpose same-size \
    "expected shape and stride to be of same rank but got shape of rank 0 and stride of rank 2"
fi

# 70. `fpowi` writes its base twice, the second time where the exponent
#     belongs. Every operand is an index into the same value table, so the
#     record is the same length and the reader reads it to the end; what
#     refuses it is FPowIOp's exponent constraint (Ops.td's
#     CudaTile_PowIExponentTileType: i1, i8, i16 or i32), which is the one
#     thing that makes this operation a different operation from `fpowf`.
if run_item fpowi-exponent-as-float; then
  mutant_project fpowi-exponent-as-float bytecode.dawn
  writer_mutant_checks fpowi-exponent-as-float powi_sweep same-size \
    "'cuda_tile.fpowi' op operand #1 must be tile of i1 or i8 or i16 or i32 values, but got '!cuda_tile.tile<128xf64>'"
fi

# 71. `fpowi` is written with `fpowf`'s opcode (0x54 for 0x79). The two
#     records are the same shape -- a result type and two operands, no
#     flags word and no attribute on either -- so the file is the same
#     length and only the operands' TYPES can tell the reader which
#     operation it has. It is the other side of 70: there the operation was
#     right and an operand wrong, here the operands are right and the
#     operation wrong.
if run_item fpowi-as-fpowf; then
  mutant_project fpowi-as-fpowf bytecode.dawn
  writer_mutant_checks fpowi-as-fpowf powi_sweep same-size \
    "'cuda_tile.fpowf' op operand #1 must be tile of f16 or bf16 or f32 or f64 values, but got '!cuda_tile.tile<128xi32>'"
fi

# 72. `insert` writes the destination first and the subtile second. Both are
#     operand indices, so the record is the same length; what refuses it is
#     InsertOp's `AllTypesMatch<["destination", "result"]>`: the result type
#     the record carries is the whole tile's, and the operand now in the
#     destination's place is the quarter.
if run_item insert-source-and-destination-swapped; then
  mutant_project insert-source-and-destination-swapped bytecode.dawn
  writer_mutant_checks insert-source-and-destination-swapped insert_tile same-size \
    "'cuda_tile.insert' op failed to verify that all of {destination, result} have same type"
fi

# 73. `insert` drops its first slice index and counts one operand fewer, so
#     the record is consistent with itself and one byte short; insert_tile
#     has two of them, so its Func section is two bytes short. What refuses
#     it is the RANK: InsertOp's verifier wants one index per dimension of
#     the subtile. The other way to get an index wrong -- one out of range --
#     is not a verdict here: the verifier only warns about a constant index
#     past the last slice, and the assembler then fails with an unnamed
#     `failed to compile Tile IR program` (measured, knife T16), which is
#     undefined behaviour being declined rather than a rule being cited.
if run_item insert-index-dropped; then
  mutant_project insert-index-dropped bytecode.dawn
  writer_mutant_checks insert-index-dropped insert_tile func-two-short \
    "'cuda_tile.insert' op expected 2 indices, but got 1"
fi

# 74. Every `return` is written with `break`'s opcode (0x0A for 0x5C). The
#     four terminators -- return, break, continue, yield -- share one record
#     shape (opcode, a result count of 0, an operand count, the operands),
#     so the file is the same length and every record parses. loop_return
#     holds two returns, the early exit inside its loop and the entry's
#     last, and the reader meets the first one first: a `break` there is
#     legal in position (an `if` inside a `loop`) and wrong in TYPE, because
#     it hands the loop no values and the loop carries three, the ordering
#     token among them. So "lower the early return to a break" is not a
#     program the device could be asked about; the token alone makes it a
#     layer-1 refusal. The 13.3 boundary is not a verdict here: 13.4.92
#     assembles loop_return's bytes with the header patched to 13.3 into the
#     same cubin, and only 13.3.36 refuses them (`must be used within a
#     cuda_tile.entry, or cuda_tile.if operation`; measured, knife T17).
if run_item loop-return-as-break; then
  mutant_project loop-return-as-break bytecode.dawn
  writer_mutant_checks loop-return-as-break loop_return same-size \
    "'cuda_tile.break' op operand types must correspond to the parent loop result types: () vs ('!cuda_tile.tile<128xi32>', '!cuda_tile.tile<128xi32>', '!cuda_tile.token')"
fi

# 75. `ftof` toward zero is written with `nearest_away` (7 for 1). One byte
#     either way, so the file is the same length; what refuses it is the
#     table bytecode 13.4 put in FToFOp::verify, and attr_ftof's first
#     `zero` conversion is f64 to f32, the one narrowing that takes every
#     IEEE mode but this one. The same mode on attr_ftof's f32 to tf32
#     conversion would be legal, which is why the table is per pair of
#     formats and not per mode.
if run_item ftof-zero-as-nearest-away; then
  mutant_project ftof-zero-as-nearest-away bytecode.dawn
  writer_mutant_checks ftof-zero-as-nearest-away attr_ftof same-size \
    "'cuda_tile.ftof' op invalid rounding mode specified for conversion from f64 to f32. Only 'nearest_even', 'zero', 'negative_inf', and 'positive_inf' are supported"
fi

# The recording accepts an Out whose `along` names one grid axis twice
# (tileir 0.8.1, docs/tile-backend-design.md 6.27). Two dimensions that
# follow one axis would make two blocks write one cell, which is the
# disjointness the injectivity check keeps; no kernel here is written that
# way, so the claim is held by a probe kernels.dawn keeps out of the
# goldens, `out_along_twice`, cut `along: [Axis(0), Axis(0)]`. The clean recording
# refuses it, by name, on both backends; under the mutant it records and
# renders (exit 0), so the refusal is the check and nothing else is.
if run_item out-along-twice-accepted; then
  mutant_project out-along-twice-accepted prog.dawn
  mutant_run out-along-twice-accepted out_along_twice
  refusal='tileir: kernel `out_along_twice`: argument 0 (Out) follows grid axes [Axis(0), Axis(0)]; two of its dimensions follow one axis, so two blocks would write one cell'
  for backend in jvm native; do
    clean="$work/out_along_twice.clean.$backend"
    rc=0
    if [ "$backend" = jvm ]; then
      run_jvm "$work/clean" "$clean" out_along_twice || rc=$?
    else
      run_native "$work/clean.bin" "$clean" out_along_twice || rc=$?
    fi
    [ "$rc" != 0 ] && grep -Fq "$refusal" "$clean.err" ||
      { cat "$clean.err" >&2; fail "out-along-twice-accepted: the clean recording should refuse out_along_twice on $backend (exit $rc)"; }
    out="$work/m-out-along-twice-accepted.out_along_twice.$backend"
    [ "$(cat "$out.rc")" = 0 ] && [ -s "$out" ] ||
      { cat "$out.err" >&2; fail "out-along-twice-accepted mutant stayed green on $backend: out_along_twice is still refused"; }
  done
  echo "PASS  mutant: out-along-twice-accepted (out_along_twice refused by name when clean, recorded and rendered under the mutant, both backends)"
fi

# ---- knife K4.1: scalar kernel parameters ----
#
# Three claims, each held by a mutant that must go red where the claim says.
# scalar_scale and scalar_len are the kernels; the first reads an f32 scalar
# and the second an i32 one, so the three mutants share the two.

# 76. The writer types a by-value parameter as a pointer to its format
#     (`tile<ptr<f32>>` where the entry says `tile<f32>`). The text is the
#     lowering's and does not move; the bytes put a pointer where the
#     kernel's `ftof` wants a float tile, and the file is LONGER (the
#     pointer type is new to the table).
if run_item scalar-param-as-ptr; then
  mutant_project scalar-param-as-ptr bytecode.dawn
  writer_mutant_checks scalar-param-as-ptr scalar_scale file-longer \
    "'cuda_tile.ftof' op operand #0 must be tile of f16 or bf16 or f32 or f64 or tf32"
fi

# 77. The writer types an f32 by-value parameter as i32: the same width, a
#     different kind. The file is shorter, not the same length, because the
#     i32 scalar tile is a type the table already holds for scalar_scale's
#     block id and the f32 one is no longer written; what refuses it is the
#     widening `ftof`, which takes a float tile and is handed an i32 one.
if run_item scalar-dtype-as-i32; then
  mutant_project scalar-dtype-as-i32 bytecode.dawn
  writer_mutant_checks scalar-dtype-as-i32 scalar_scale file-shorter \
    "'cuda_tile.ftof' op operand #0 must be tile of f16 or bf16 or f32 or f64 or tf32"
fi

# 78. The lowering binds a scalar read to the parameter AFTER its own, so
#     scalar_len's `n` is the out buffer's pointer. Unlike the two above this
#     moves the text as well as the bytes (`%arg2` where the golden says
#     `%arg1`), on both backends, and tileiras refuses the program because the
#     pointer the shifted read names is not the i32 tile the reshape wants.
if run_item scalar-arg-index-shifted; then
  mutant_project scalar-arg-index-shifted lower.dawn
  lowering_mutant_checks scalar-arg-index-shifted scalar_len \
    "'cuda_tile.reshape' op requires the same element type for all operands and results"
fi

# ---- tileir 0.12.0 knife 5: flash_attn's scale is a parameter ----

# 79. flash_attn's softmax scale goes back to the host constant it was before
#     the knife (`f_const(F64, ATT_INV_SQRT_D)` for `scalar(scale)`). The
#     kernel still declares its fifth parameter and still assembles, so
#     tileiras has nothing to say: the golden is the whole claim. The text
#     carries the constant again and no read of `%arg4`, the bytes differ, and
#     no other kernel is involved. One backend (the JVM) because the edit is
#     to the kernel's source, which both backends compile alike; the two
#     already agree on the clean golden above.
if run_item scale-baked-again; then
  kernel_mutant_project scale-baked-again
  mutant_dir="$work/m-scale-baked-again"
  rc=0; run_jvm "$mutant_dir" "$work/m-scale-baked-again.flash_attn.jvm" flash_attn || rc=$?
  [ "$rc" = 0 ] || { cat "$work/m-scale-baked-again.flash_attn.jvm.err" >&2; fail "scale-baked-again: flash_attn did not trace and render on the JVM"; }
  rc=0; run_jvm "$mutant_dir" "$work/m-scale-baked-again.flash_attn.jvm.out" flash_attn \
    --bytecode "$work/m-scale-baked-again.flash_attn.jvm.tilebc" || rc=$?
  [ "$rc" = 0 ] || { cat "$work/m-scale-baked-again.flash_attn.jvm.out.err" >&2; fail "scale-baked-again: flash_attn did not encode on the JVM"; }
  cmp -s "$here/flash_attn.mlir" "$work/m-scale-baked-again.flash_attn.jvm" &&
    fail "scale-baked-again mutant stayed green: flash_attn.mlir still matches"
  cmp -s "$here/flash_attn.tilebc" "$work/m-scale-baked-again.flash_attn.jvm.tilebc" &&
    fail "scale-baked-again mutant stayed green: flash_attn.tilebc still matches"
  grep -Fq 'constant <f64: 0.17677669529663687>' "$work/m-scale-baked-again.flash_attn.jvm" ||
    fail "scale-baked-again: the mutant's text does not carry the scale as a constant"
  grep -Fq 'reshape %arg4' "$work/m-scale-baked-again.flash_attn.jvm" &&
    fail "scale-baked-again: the mutant still reads its scale parameter"
  grep -Fq 'reshape %arg4' "$here/flash_attn.mlir" ||
    fail "scale-baked-again: the golden does not read its scale parameter, so the mutant says nothing"
  echo "PASS  mutant: scale-baked-again (flash_attn.mlir and .tilebc red: the scale is a constant again and %arg4 is unread)"
fi

# 80. The writer invents true promises on a padded view. 13.5 accepts this
#     bytecode, so its verifier is no longer a refusal witness. Require the
#     external decoder to expose exactly those two incorrect arrays, while
#     the source text remains the original unpromised program. Do not launch
#     this mutant: an untrue promise cannot prove numerical correctness.
if run_item view-inbounds-all-true; then
  name=view-inbounds-all-true
  mutant_project "$name" bytecode.dawn
  mutant_run "$name" view_transpose
  mutant_run_bytecode "$name" view_transpose
  for backend in jvm native; do
    out="$work/m-$name.view_transpose.$backend"
    [ "$(cat "$out.rc")" = 0 ] && cmp -s "$here/view_transpose.mlir" "$out" ||
      fail "$name: original text changed on $backend"
    [ "$(cat "$out.tilebc.rc")" = 0 ] || fail "$name: mutant did not encode on $backend"
    cmp -s "$here/view_transpose.tilebc" "$out.tilebc" && fail "$name: mutant bytes still match"
    [ "$(wc -c < "$here/view_transpose.tilebc")" = "$(wc -c < "$out.tilebc")" ] || fail "$name: byte length changed"
  done
  cmp -s "$work/m-$name.view_transpose.jvm.tilebc" "$work/m-$name.view_transpose.native.tilebc" || fail "$name: backend bytes differ"
  if [ -n "$tileiras" ]; then
    assemble "$work/m-$name.view_transpose.jvm.tilebc" "$work/m-$name.cubin" "$gpu_name" ||
      fail "$name: 13.5 no longer accepts the promise probe"
    need_disasm
    "$disasm" "$work/m-$name.view_transpose.jvm.tilebc" > "$work/m-$name.disasm" 2> "$work/m-$name.disasm.err" ||
      fail "$name: independent decoder refused the probe"
    [ ! -s "$work/m-$name.disasm.err" ] || fail "$name: independent decoder wrote an error"
    python3 -I - "$here/disasm-norm.py" "$here/view_transpose.mlir" "$work/m-$name.disasm" <<'PY_FIELDS'
import importlib.util
from pathlib import Path
import re, sys
spec = importlib.util.spec_from_file_location("disasm_norm", sys.argv[1])
norm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(norm)
expected, actual = norm.compare(Path(sys.argv[2]).read_text(), Path(sys.argv[3]).read_text())
if actual == expected:
    raise SystemExit("inbounds writer mutant stayed green in the external decoder")
pattern = r"\s*inbounds\s*=\s*\[true,\s*true\]"
changes = sum(len(re.findall(pattern, line)) for line in actual)
attributed = [re.sub(pattern, "", line) for line in actual]
if changes != 2 or attributed != expected:
    raise SystemExit("inbounds writer mutant changed something beyond the two promise arrays")
print("PASS inbounds field control: external decoder exposes exactly two invented promise arrays")
PY_FIELDS
    echo "PASS  mutant: $name (text unchanged; 13.5 accepts; external decoded promises contradict the source)"
  else
    echo "PASS  mutant: $name (text unchanged; bytes red on both backends)"
    echo "SKIP  mutant: $name not handed to tileiras (--without-tileiras)"
  fi
fi

# 81. The array is written all false, whatever the kernel asked for. The
#     bytes differ from view_inbounds.tilebc in the array alone and the
#     assembler accepts them, as it accepts every promise it can honour; the
#     partial-view witness below keeps the promise observable in code.
#     The mutant must equal the ordinary bytes and code; both backends
#     must agree. Without the assembler only the bytes are checked.
if run_item view-inbounds-promise-dropped; then
  mutant_project view-inbounds-promise-dropped bytecode.dawn
  mutant_run_bytecode view-inbounds-promise-dropped view_inbounds
  for backend in jvm native; do
    out="$work/m-view-inbounds-promise-dropped.view_inbounds.$backend.tilebc"
    [ "$(cat "$out.rc")" = 0 ] ||
      { cat "$work/m-view-inbounds-promise-dropped.view_inbounds.$backend.out.err" >&2; fail "view-inbounds-promise-dropped: view_inbounds did not encode on $backend"; }
    cmp -s "$here/view_inbounds.tilebc" "$out" &&
      fail "view-inbounds-promise-dropped mutant stayed green on $backend: view_inbounds.tilebc still matches"
    [ "$(wc -c < "$out")" = "$(wc -c < "$here/view_inbounds.tilebc")" ] ||
      fail "view-inbounds-promise-dropped: the mutant's bytes are not the golden's length on $backend"
  done
  # Both variants have one entry name and a partial final row tile. The
  # writer mutant must become exactly the unpromised variant; the old full
  # matrix alone no longer distinguishes code generation under 13.5.
  for backend in jvm native; do
    for variant in promised ordinary mutant; do
      out="$work/inbounds-witness.$variant.$backend"
      promise=true
      owner=clean
      [ "$variant" != ordinary ] || promise=false
      [ "$variant" != mutant ] || owner=m-view-inbounds-promise-dropped
      if [ "$backend" = jvm ]; then
        run_jvm "$work/$owner" "$out" --inbounds-witness "$promise" "$out.tilebc" ||
          fail "view-inbounds-promise-dropped: $variant witness did not record on JVM"
      else
        run_native "$work/$owner.bin" "$out" --inbounds-witness "$promise" "$out.tilebc" ||
          fail "view-inbounds-promise-dropped: $variant witness did not record natively"
      fi
    done
    a="$work/inbounds-witness.promised.$backend"
    b="$work/inbounds-witness.ordinary.$backend"
    m="$work/inbounds-witness.mutant.$backend"
    [ "$(grep -Fc 'inbounds=[true, true]' "$a")" = 2 ] || fail "inbounds witness lost its two promises"
    sed 's/ inbounds=\[true, true\]//g' "$a" > "$a.without-promises"
    cmp -s "$a.without-promises" "$b" || fail "inbounds witnesses differ beyond their promise fields"
    cmp -s "$a" "$m" || fail "writer mutation changed the witness text"
    cmp -s "$a.tilebc" "$b.tilebc" && fail "inbounds witness bytes do not distinguish the promise"
    [ "$(wc -c < "$a.tilebc")" = "$(wc -c < "$b.tilebc")" ] || fail "inbounds witnesses have different byte lengths"
    cmp -s "$m.tilebc" "$b.tilebc" || fail "writer mutant is not exactly the unpromised witness"
    for variant in promised ordinary mutant; do
      for suffix in "" .tilebc; do
        cmp -s "$work/inbounds-witness.$variant.jvm$suffix" "$work/inbounds-witness.$variant.$backend$suffix" ||
          fail "inbounds witness $variant differs between backends"
      done
    done
  done
  if [ -n "$tileiras" ]; then
    for variant in promised ordinary mutant; do
      assemble "$work/inbounds-witness.$variant.jvm.tilebc" "$work/inbounds-witness.$variant.cubin" "$gpu_name" ||
        fail "inbounds witness $variant did not assemble"
      has_global_func "$work/inbounds-witness.$variant.cubin" inbounds_witness || fail "inbounds witness has no entry"
    done
    [ "$(cubin_text "$work/inbounds-witness.promised.cubin")" != "$(cubin_text "$work/inbounds-witness.ordinary.cubin")" ] ||
      fail "partial inbounds witness no longer distinguishes the promise in device code"
    [ "$(cubin_text "$work/inbounds-witness.mutant.cubin")" = "$(cubin_text "$work/inbounds-witness.ordinary.cubin")" ] ||
      fail "inbounds writer mutant did not become the unpromised device code"
    echo "PASS  inbounds witness: partial view code distinguishes promises; writer mutant becomes ordinary code"
  fi
  if [ -n "$tileiras" ]; then
    assemble "$work/m-view-inbounds-promise-dropped.view_inbounds.jvm.tilebc" "$work/m-view-inbounds-promise-dropped.cubin" "$gpu_name" ||
      { cat "$work/m-view-inbounds-promise-dropped.cubin.log" >&2; fail "view-inbounds-promise-dropped: tileiras refused the mutant, which promises nothing"; }
    assemble "$here/view_inbounds_off.tilebc" "$work/m-view-inbounds-promise-dropped.off.cubin" "$gpu_name" ||
      fail "view-inbounds-promise-dropped: tileiras refused view_inbounds_off.tilebc"
    [ "$(cubin_text "$work/m-view-inbounds-promise-dropped.cubin")" = "$(cubin_text "$work/m-view-inbounds-promise-dropped.off.cubin")" ] ||
      fail "view-inbounds-promise-dropped: the mutant's code is not the unpromised kernel's"
    echo "PASS  mutant: view-inbounds-promise-dropped (view_inbounds.tilebc red, same length; tileiras accepts it and its code is view_inbounds_off's)"
  else
    echo "PASS  mutant: view-inbounds-promise-dropped (view_inbounds.tilebc red on both backends)"
    echo "SKIP  mutant: view-inbounds-promise-dropped not handed to tileiras (--without-tileiras)"
  fi
fi

# 82. The fence is written with `gdc_wait_tko`'s opcode (0x7A for 0x78). The
#     two records are NOT one shape (the gdc pair has a flags word the fence
#     does not), so the file is the same length and only the reader's
#     reading of the bytes tells it apart: the fence's token index is read
#     as the flags word. token_fences has both a fence and two gdc signals,
#     so the golden is the control for the opposite swap.
if run_item fence-written-as-gdc-wait; then
  mutant_project fence-written-as-gdc-wait bytecode.dawn
  writer_mutant_checks fence-written-as-gdc-wait token_fences same-size \
    "operand index 61 out of bounds (size=22) for operand 0"
fi

# 83. The gdc signals write a flags word of 0 and still write the token
#     operand after it. The record is the same length; the reader takes the
#     flags as "no token operand" and the byte that follows as the next
#     operation's opcode. The assembler reads the next record where the
#     token was and names the operation it lost its place in (AddFOp, at
#     offset 19 of the function body); item 84's mutant is refused with the
#     same sentence at offset 20, so the two are told apart by the offset.
if run_item gdc-token-flag-unwritten; then
  mutant_project gdc-token-flag-unwritten bytecode.dawn
  writer_mutant_checks gdc-token-flag-unwritten token_fences same-size \
    "error at offset 19: failed to get result type 0 for AddFOp"
fi

# 84. The gdc signals write a count of one before the token, which is what
#     reading BytecodeGen.cpp suggested (an optional operand makes
#     `writeOperands` encode a size) and what the first golden of knife T19
#     did. tileiras refused it, which is the measurement the writer's
#     comment cites; this mutant keeps that claim from being edited away.
if run_item gdc-operand-count-written; then
  mutant_project gdc-operand-count-written bytecode.dawn
  writer_mutant_checks gdc-operand-count-written token_fences func-two-long \
    "error at offset 20: failed to get result type 0 for AddFOp"
fi

# 55. The writer's type table gives `f8E5M3FNU` the `f8E8M0FNU` tag: the other
#     scale format, one byte wide where this one is two on the wire (130 is a
#     varint of 82 01), so the types shrink and dtype_e5m3.tilebc is four
#     bytes shorter (251 to 247, measured). The reader takes the tile
#     for an exponent-only one and refuses the first `ftof` by the rounding
#     mode, since `nearest_even` is the one thing that format does not take.
#     Only dtype_e5m3 is red: `mmaf_scaled`'s verifier takes an e8m0 scale
#     beside f4E2M1FN operands (Ops.td's first row), so that kernel's mutant
#     bytes are a different valid program. Assembled for sm_107 (kernel_arch).
if run_item e5m3-tag-as-e8m0; then
  mutant_project e5m3-tag-as-e8m0 bytecode.dawn
  writer_mutant_checks e5m3-tag-as-e8m0 dtype_e5m3 file-shorter \
    "invalid rounding mode specified for conversion to f8E8M0FNU. Only 'zero' and 'positive_inf' are supported"
fi

# 56. The writer puts a type tag down as one byte again. Every tag but
#     `f8E5M3FNU`'s is below 128, where a varint and a byte are the same
#     thing, so no earlier golden could tell the two writers apart; 130 is
#     82 01 as a varint and a lone 82 as a byte. The file is four bytes
#     shorter (251 to 247, measured) and the reader loses its place before
#     it gets to the function's first result type.
if run_item type-tag-written-as-one-byte; then
  mutant_project type-tag-written-as-one-byte bytecode.dawn
  writer_mutant_checks type-tag-written-as-one-byte dtype_e5m3 file-shorter \
    "failed to get result type 0 for FToFOp"
fi

# 57. The Producer section points one string early. vadd interns only its
#     entry name before the producer, so the section names string 0, the
#     kernel's own name, and not "dawn-tileir". Nothing is malformed: the file
#     is the same length, tileiras assembles it, and the one place the section
#     is visible, tileirdisasm's first line, now says `// Producer:
#     vadd_producer`. Only that line sees it; the text and the cubin do not.
if run_item producer-index-off-by-one; then
  mutant_project producer-index-off-by-one bytecode.dawn
  mutant_run producer-index-off-by-one vadd_producer
  mutant_run_bytecode producer-index-off-by-one vadd_producer
  golden_size=$(wc -c < "$here/vadd_producer.tilebc")
  for backend in jvm native; do
    out="$work/m-producer-index-off-by-one.vadd_producer.$backend"
    if [ "$(cat "$out.rc")" != 0 ] || ! cmp -s "$here/vadd_producer.mlir" "$out"; then
      cat "$out.err" >&2
      fail "producer-index-off-by-one: the renderer was not edited, so vadd_producer.mlir should still match on $backend"
    fi
    out="$work/m-producer-index-off-by-one.vadd_producer.$backend.tilebc"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$work/m-producer-index-off-by-one.vadd_producer.$backend.out.err" >&2; fail "producer-index-off-by-one: vadd_producer did not encode on $backend"; }
    cmp -s "$here/vadd_producer.tilebc" "$out" && fail "producer-index-off-by-one mutant stayed green on $backend: vadd_producer.tilebc still matches"
    [ "$(wc -c < "$out")" = "$golden_size" ] ||
      fail "producer-index-off-by-one: vadd_producer.tilebc is $golden_size bytes and the mutant's is $(wc -c < "$out") on $backend; expected the same size"
  done
  cmp -s "$work/m-producer-index-off-by-one.vadd_producer.jvm.tilebc" "$work/m-producer-index-off-by-one.vadd_producer.native.tilebc" ||
    fail "producer-index-off-by-one: the two backends disagree on the mutant's bytes"
  if [ -n "$tileiras" ]; then
    need_disasm
    assemble "$work/m-producer-index-off-by-one.vadd_producer.jvm.tilebc" "$work/m-producer-index-off-by-one.cubin" "$(kernel_arch vadd_producer)" ||
      { cat "$work/m-producer-index-off-by-one.cubin.log" >&2; fail "producer-index-off-by-one: tileiras should take the mutant's bytes (the section is well formed)"; }
    got="$(disasm_first_line "$work/m-producer-index-off-by-one.vadd_producer.jvm.tilebc")"
    [ "$got" != "// Producer: $producer_want" ] ||
      fail "producer-index-off-by-one mutant stayed green: tileirdisasm still opens with '$got'"
    [ "$got" = "// Producer: vadd_producer" ] ||
      fail "producer-index-off-by-one: tileirdisasm opens with '$got', expected '// Producer: vadd_producer' (string 0)"
    echo "PASS  mutant: producer-index-off-by-one (vadd_producer.mlir untouched, .tilebc red on both backends; tileirdisasm: $got)"
  else
    echo "PASS  mutant: producer-index-off-by-one (vadd_producer.mlir untouched, .tilebc red on both backends)"
    echo "SKIP  mutant: producer-index-off-by-one not handed to tileirdisasm (--without-tileiras)"
  fi
fi

# 58. The pinned minor is 2 and the program carries a producer. The C++
#     writer would skip the section without a word; this one refuses, so a
#     caller never believes a Producer went into a file whose header cannot
#     hold it. The refusal is at encode time (non-zero exit, the message on
#     stderr, no file written) on both backends. `vadd`, which carries no
#     producer, still encodes under the same header: the refusal is about
#     the section and not about the version.
if run_item producer-under-13-2-header; then
  mutant_project producer-under-13-2-header bytecode.dawn
  mutant_run_bytecode producer-under-13-2-header vadd_producer
  mutant_run_bytecode producer-under-13-2-header vadd
  refusal='a Producer section needs bytecode 13.3 or later'
  for backend in jvm native; do
    out="$work/m-producer-under-13-2-header.vadd_producer.$backend.tilebc"
    [ "$(cat "$out.rc")" != 0 ] || fail "producer-under-13-2-header mutant stayed green on $backend: vadd_producer encoded under a 13.2 header"
    grep -Fq "$refusal" "$work/m-producer-under-13-2-header.vadd_producer.$backend.out.err" ||
      { cat "$work/m-producer-under-13-2-header.vadd_producer.$backend.out.err" >&2; fail "producer-under-13-2-header: vadd_producer failed on $backend for something other than the Producer refusal"; }
    [ ! -e "$out" ] || fail "producer-under-13-2-header: the refused vadd_producer left a file behind on $backend"
    ctrl="$work/m-producer-under-13-2-header.vadd.$backend.tilebc"
    [ "$(cat "$ctrl.rc")" = 0 ] && [ -s "$ctrl" ] ||
      { cat "$work/m-producer-under-13-2-header.vadd.$backend.out.err" >&2; fail "producer-under-13-2-header: vadd (no producer) should still encode on $backend"; }
  done
  echo "PASS  mutant: producer-under-13-2-header (vadd_producer refused at encode time on both backends; vadd untouched)"
fi

# 59. Every instruction's line moves down by one. The text is untouched (the
#     renderer is not edited; vadd_debug.mlir still matches), the bytes differ
#     by the lines inside the Debug section and tileiras assembles them. The
#     three statements the section makes break one each: tileirdisasm -g
#     prints the shifted table (and debug-check.py, which reads the golden's
#     text, names the first instruction that is not where it starts);
#     --lineinfo's .debug_line reads back other lines; and the default -O3
#     cubin, which never carries a location, is byte for byte the golden's.
if run_item debug-line-off-by-one; then
  mutant_project debug-line-off-by-one render.dawn
  mutant_run debug-line-off-by-one vadd_debug
  mutant_run_bytecode debug-line-off-by-one vadd_debug
  for backend in jvm native; do
    out="$work/m-debug-line-off-by-one.vadd_debug.$backend"
    if [ "$(cat "$out.rc")" != 0 ] || ! cmp -s "$here/vadd_debug.mlir" "$out"; then
      cat "$out.err" >&2
      fail "debug-line-off-by-one: the renderer was not edited, so vadd_debug.mlir should still match on $backend"
    fi
    out="$work/m-debug-line-off-by-one.vadd_debug.$backend.tilebc"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$work/m-debug-line-off-by-one.vadd_debug.$backend.out.err" >&2; fail "debug-line-off-by-one: vadd_debug did not encode on $backend"; }
    cmp -s "$here/vadd_debug.tilebc" "$out" && fail "debug-line-off-by-one mutant stayed green on $backend: vadd_debug.tilebc still matches"
  done
  cmp -s "$work/m-debug-line-off-by-one.vadd_debug.jvm.tilebc" "$work/m-debug-line-off-by-one.vadd_debug.native.tilebc" ||
    fail "debug-line-off-by-one: the two backends disagree on the mutant's bytes"
  if [ -n "$tileiras" ]; then
    need_disasm
    mbc="$work/m-debug-line-off-by-one.vadd_debug.jvm.tilebc"
    arch="$(kernel_arch vadd_debug)"
    "$disasm" -g "$mbc" > "$work/m-dlo.disasm" 2>&1 || fail "debug-line-off-by-one: tileirdisasm refused the mutant's bytes (they are well formed)"
    cmp -s "$here/vadd_debug.disasm" "$work/m-dlo.disasm" && fail "debug-line-off-by-one mutant stayed green: tileirdisasm -g still prints vadd_debug.disasm"
    python3 "$here/debug-check.py" locs "$here/vadd_debug.mlir" "$work/m-dlo.disasm" > "$work/m-dlo.locs" 2>&1 &&
      fail "debug-line-off-by-one mutant stayed green: the table still matches the golden's text"
    first="$(sed -n 1p "$work/m-dlo.locs")"
    assemble "$mbc" "$work/m-dlo.cubin" "$arch" ||
      { cat "$work/m-dlo.cubin.log" >&2; fail "debug-line-off-by-one: tileiras should take the mutant's bytes"; }
    assemble "$here/vadd_debug.tilebc" "$work/m-dlo.golden.cubin" "$arch" ||
      { cat "$work/m-dlo.golden.cubin.log" >&2; fail "debug-line-off-by-one: tileiras refused vadd_debug.tilebc"; }
    cmp -s "$work/m-dlo.cubin" "$work/m-dlo.golden.cubin" ||
      fail "debug-line-off-by-one: the -O3 cubin moved with the lines; the Debug section must not reach it"
    assemble_lineinfo "$mbc" "$work/m-dlo.li.cubin" "$arch" ||
      { cat "$work/m-dlo.li.cubin.log" >&2; fail "debug-line-off-by-one: tileiras --lineinfo should take the mutant's bytes"; }
    assemble_lineinfo "$here/vadd_debug.tilebc" "$work/m-dlo.golden.li.cubin" "$arch" ||
      { cat "$work/m-dlo.golden.li.cubin.log" >&2; fail "debug-line-off-by-one: tileiras --lineinfo refused vadd_debug.tilebc"; }
    cmp -s "$work/m-dlo.li.cubin" "$work/m-dlo.golden.li.cubin" &&
      fail "debug-line-off-by-one mutant stayed green: the --lineinfo cubin is the golden's"
    python3 "$here/debug-check.py" lines "$work/m-dlo.li.cubin" > "$work/m-dlo.lines" 2>/dev/null || true
    cmp -s "$here/vadd_debug.lines" "$work/m-dlo.lines" &&
      fail "debug-line-off-by-one mutant stayed green: .debug_line reads back vadd_debug.lines"
    echo "PASS  mutant: debug-line-off-by-one (vadd_debug.mlir untouched, .tilebc red on both backends; $first; --lineinfo cubin and .debug_line move, the -O3 cubin does not)"
  else
    echo "PASS  mutant: debug-line-off-by-one (vadd_debug.mlir untouched, .tilebc red on both backends)"
    echo "SKIP  mutant: debug-line-off-by-one not handed to tileirdisasm (--without-tileiras)"
  fi
fi

# 60. The Debug section states one index entry too few. Nothing else is
#     touched, so the text and the entry table are as before and only a
#     reader that checks the count against the table notices. `tileiras` and
#     `tileirdisasm` are both required to refuse the file, on stderr, and the
#     refusal is printed with the PASS line (run.sh does not pin its wording:
#     the message is the reader's, not ours).
if run_item debug-count-short; then
  mutant_project debug-count-short bytecode.dawn
  mutant_run_bytecode debug-count-short vadd_debug
  for backend in jvm native; do
    out="$work/m-debug-count-short.vadd_debug.$backend.tilebc"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$work/m-debug-count-short.vadd_debug.$backend.out.err" >&2; fail "debug-count-short: vadd_debug did not encode on $backend"; }
    cmp -s "$here/vadd_debug.tilebc" "$out" && fail "debug-count-short mutant stayed green on $backend: vadd_debug.tilebc still matches"
  done
  cmp -s "$work/m-debug-count-short.vadd_debug.jvm.tilebc" "$work/m-debug-count-short.vadd_debug.native.tilebc" ||
    fail "debug-count-short: the two backends disagree on the mutant's bytes"
  if [ -n "$tileiras" ]; then
    need_disasm
    mbc="$work/m-debug-count-short.vadd_debug.jvm.tilebc"
    if assemble "$mbc" "$work/m-dcs.cubin" "$(kernel_arch vadd_debug)"; then
      fail "debug-count-short mutant stayed green: tileiras assembled a Debug section whose count is one short"
    fi
    refusal="$(sed -n 1p "$work/m-dcs.cubin.log")"
    if "$disasm" -g "$mbc" > "$work/m-dcs.disasm" 2>&1; then
      fail "debug-count-short mutant stayed green: tileirdisasm printed a Debug section whose count is one short"
    fi
    echo "PASS  mutant: debug-count-short (tileiras refuses: '$refusal'; tileirdisasm refuses: '$(sed -n 1p "$work/m-dcs.disasm")')"
  else
    echo "PASS  mutant: debug-count-short (.tilebc red on both backends)"
    echo "SKIP  mutant: debug-count-short not handed to tileiras (--without-tileiras)"
  fi
fi

# Bitwise migration controls: preserving select is a byte-level contract,
# and the witness must be checked against the recorded operands.
if run_item mask-and-as-andi; then
  mutant_project mask-and-as-andi dev.dawn
  mutant_run mask-and-as-andi transpose_tail
  for backend in jvm native; do
    out="$work/m-mask-and-as-andi.transpose_tail.$backend"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$out.err" >&2; fail "mask-and-as-andi did not render"; }
    ! cmp -s "$here/transpose_tail.mlir" "$out" || fail "mask-and-as-andi stayed golden on $backend"
    grep -Fq 'andi ' "$out" || fail "mask-and-as-andi changed something other than conjunction"
  done
  echo "PASS  mutant: mask-and-as-andi (the existing mask golden differs on both backends)"
fi
if run_item bits-witness-mismatch; then
  mutant_project bits-witness-mismatch dev.dawn
  mutant_run bits-witness-mismatch bitwise_i32
  for backend in jvm native; do
    out="$work/m-bits-witness-mismatch.bitwise_i32.$backend"
    [ "$(cat "$out.rc")" != 0 ] || fail "bits-witness-mismatch stayed green on $backend"
    grep -Fq 'declared tile<128xi16>' "$out.err" || { cat "$out.err" >&2; fail "bits-witness-mismatch failed for another reason"; }
    grep -Fq 'src/main.dawn:' "$out.err" || fail "bits-witness-mismatch did not name a user line"
  done
  echo "PASS  mutant: bits-witness-mismatch (the operator refuses the recorded i32 operand as i16 on both backends)"
fi
if run_item bits-type-rejections; then
  project "$work/bits-rejected" "$root/packages/tileir"
  cp "$here/bitwise-rejected.dawn" "$work/bits-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/bits-rejected" > "$work/bits-rejected.out" 2>&1; then
    fail "bits-type-rejections: invalid programs were accepted"
  fi
  sed -n '/^error:/p' "$work/bits-rejected.out" > "$work/bits-rejected.errors"
  cmp -s "$here/bitwise-rejected.expected" "$work/bits-rejected.errors" || {
    diff -u "$here/bitwise-rejected.expected" "$work/bits-rejected.errors" >&2 || true
    fail "bits-type-rejections: the expected checker refusals changed"
  }
  echo "PASS  bitwise checker: ineligible formats, mixed masks, missing Dev and all ten removed names refused"
fi

if run_item plan-type-rejections; then
  # The plan tables are indexed by types, so the refusals are the checker's.
  # kernels.dawn is a module of this project and the fixture is its main.
  project "$work/plan-rejected" "$root/packages/tileir"
  mv "$work/plan-rejected/src/main.dawn" "$work/plan-rejected/src/kernels.dawn"
  cp "$here/plan-rejected.dawn" "$work/plan-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/plan-rejected" > "$work/plan-rejected.out" 2>&1; then
    fail "plan-type-rejections: unsupported formats or spellings were accepted"
  fi
  sed -n '/^error:/p' "$work/plan-rejected.out" > "$work/plan-rejected.errors"
  cmp -s "$here/plan-rejected.expected" "$work/plan-rejected.errors" || {
    diff -u "$here/plan-rejected.expected" "$work/plan-rejected.errors" >&2 || true
    fail "plan-type-rejections: the expected checker refusals changed"
  }
  echo "PASS  plan tables: unsupported element formats and string spellings of formats and architectures refused"
fi

# A missed mask is visible even when the interpreter would normalize the
# raw instruction; require a successful trace and a changed golden.
if run_item shift-count-unmasked; then
  mutant_project shift-count-unmasked dev.dawn
  mutant_run shift-count-unmasked shift_i32
  for backend in jvm native; do
    out="$work/m-shift-count-unmasked.shift_i32.$backend"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$out.err" >&2; fail "shift-count-unmasked did not render"; }
    ! cmp -s "$here/shift_i32.mlir" "$out" || fail "shift-count-unmasked stayed golden on $backend"
    ! grep -Fq 'andi ' "$out" || fail "shift-count-unmasked still masks the count"
  done
  echo "PASS  mutant: shift-count-unmasked (the shift golden differs on both backends)"
fi
if run_item shift-witness-mismatch; then
  mutant_project shift-witness-mismatch dev.dawn
  mutant_run shift-witness-mismatch shift_i32
  for backend in jvm native; do
    out="$work/m-shift-witness-mismatch.shift_i32.$backend"
    [ "$(cat "$out.rc")" != 0 ] || fail "shift-witness-mismatch stayed green on $backend"
    grep -Fq 'declared tile<128xi16>' "$out.err" || { cat "$out.err" >&2; fail "shift-witness-mismatch failed for another reason"; }
    grep -Fq 'src/main.dawn:' "$out.err" || fail "shift-witness-mismatch did not name a user line"
  done
  echo "PASS  mutant: shift-witness-mismatch (both backends refuse the wrong declared dtype at the user boundary)"
fi

if run_item staged-type-rejections; then
  project "$work/staged-rejected" "$root/packages/tileir"
  cp "$here/staged-if-rejected.dawn" "$work/staged-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/staged-rejected" > "$work/staged-rejected.out" 2>&1; then
    fail "staged-type-rejections: invalid device conditions or results were accepted"
  fi
  sed -n '/^error:/p' "$work/staged-rejected.out" > "$work/staged-rejected.errors"
  cmp -s "$here/staged-if-rejected.expected" "$work/staged-rejected.errors" || {
    diff -u "$here/staged-if-rejected.expected" "$work/staged-rejected.errors" >&2 || true
    fail "staged-type-rejections: exact checker refusals changed"
  }
  echo "PASS  staged if checker: ineligible conditions, unequal results, host values and missing arms refused"
fi

# The clean recording must reject malformed shapes and incomplete result slots
# before any renderer or assembler runs. Mutants remove exactly one guard.
if run_item staged-if-checks; then
  run_jvm "$work/clean" "$work/staged-checks.jvm" --staged-if-checks ||
    { cat "$work/staged-checks.jvm.err" >&2; fail "staged if recording checks failed on JVM"; }
  run_native "$work/clean.bin" "$work/staged-checks.native" --staged-if-checks ||
    { cat "$work/staged-checks.native.err" >&2; fail "staged if recording checks failed natively"; }
  cmp -s "$work/staged-checks.jvm" "$work/staged-checks.native" || fail "staged if checks disagree"
  cat "$work/staged-checks.jvm"
fi
staged_guard_mutant() { # name, module, assertion
  local m="$1" module="$2" expected="$3" out backend
  mutant_project "$m" "$module"
  mutant_run "$m" --staged-if-checks
  for backend in jvm native; do
    out="$work/m-$m.--staged-if-checks.$backend"
    [ "$(cat "$out.rc")" != 0 ] || fail "$m survived on $backend"
    grep -Fq "$expected" "$out.err" || { cat "$out.err" >&2; fail "$m failed for another reason"; }
  done
  echo "PASS  mutant: $m (built successfully, owning recording assertion red on both backends)"
}
if run_item staged-rank-accepted; then
  staged_guard_mutant staged-rank-accepted prog.dawn "S2 rank-0 guard is missing"
fi
if run_item staged-dtype-accepted; then
  staged_guard_mutant staged-dtype-accepted prog.dawn "S2 dtype guard is missing"
fi
if run_item staged-one-arm-accepted; then
  staged_guard_mutant staged-one-arm-accepted dev.dawn "S2 definite assignment guard is missing"
fi
staged_golden_mutant() { # name, kernel
  local m="$1" k="$2" out backend
  if [ "$m" = staged-invariance ] || [ "$m" = staged-write-leaks ]; then
    kernel_mutant_project "$m"
    build_native "$work/m-$m" "$work/m-$m.bin" -O0
  else
    mutant_project "$m" dev.dawn
  fi
  mutant_run "$m" "$k"
  mutant_run_bytecode "$m" "$k"
  for backend in jvm native; do
    out="$work/m-$m.$k.$backend"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$out.err" >&2; fail "$m failed to record"; }
    ! cmp -s "$here/$k.mlir" "$out" || fail "$m text stayed invariant on $backend"
    [ "$(cat "$out.tilebc.rc")" = 0 ] || fail "$m failed to encode"
    ! cmp -s "$here/$k.tilebc" "$out.tilebc" || fail "$m bytes stayed invariant on $backend"
  done
  echo "PASS  mutant: $m ($k text and byte invariance red on both backends)"
}
if run_item staged-eager-arm; then
  staged_golden_mutant staged-eager-arm staged_value
fi
if run_item staged-invariance; then
  staged_golden_mutant staged-invariance foldif
fi

if run_item staged-token-checks; then
  run_jvm "$work/clean" "$work/token-checks.jvm" --staged-token-checks ||
    { cat "$work/token-checks.jvm.err" >&2; fail "staged token checks failed on JVM"; }
  run_native "$work/clean.bin" "$work/token-checks.native" --staged-token-checks ||
    { cat "$work/token-checks.native.err" >&2; fail "staged token checks failed natively"; }
  cmp -s "$work/token-checks.jvm" "$work/token-checks.native" || fail "staged token checks disagree"
  cat "$work/token-checks.jvm"
fi
staged_token_mutant() { # name, assertion
  local m="$1" expected="$2" backend out
  mutant_project "$m" prog.dawn
  mutant_run "$m" --staged-token-checks
  for backend in jvm native; do
    out="$work/m-$m.--staged-token-checks.$backend"
    [ "$(cat "$out.rc")" != 0 ] || fail "$m survived on $backend"
    grep -Fq "$expected" "$out.err" || { cat "$out.err" >&2; fail "$m failed for another reason"; }
  done
  if [ "$m" = staged-token-unmerged ]; then
    mutant_run "$m" staged_store
    mutant_run_bytecode "$m" staged_store
    for backend in jvm native; do
      out="$work/m-$m.staged_store.$backend"
      [ "$(cat "$out.rc")" = 0 ] || fail "$m failed to record its golden witness"
      [ "$(cat "$out.tilebc.rc")" = 0 ] || fail "$m failed to encode its golden witness"
      ! cmp -s "$here/staged_store.mlir" "$out" || fail "$m text stayed invariant"
      ! cmp -s "$here/staged_store.tilebc" "$out.tilebc" || fail "$m bytes stayed invariant"
    done
  fi
  echo "PASS  mutant: $m (built successfully, owning token assertion red on both backends)"
}
# Literal entries keep the site coverage parser aligned with executable controls.
if run_item staged-token-unmerged; then
  staged_token_mutant staged-token-unmerged "S3 token merge is missing"
fi
if run_item staged-token-join; then
  staged_token_mutant staged-token-join "S3 if token must be a region result"
fi
if run_item staged-fork-accepted; then
  staged_token_mutant staged-fork-accepted "S3 fork conflict guard is missing"
fi
if run_item staged-write-leaks; then
  staged_golden_mutant staged-write-leaks staged_asym
fi

# A2 controls are type-consistent kernel edits. Native construction must
# succeed; the named output oracle, rather than a type/assembler error, reds.
flash_output_mutant() { # mutation, entry
  local m="$1" k="$2" backend out
  kernel_mutant_project "$m"
  build_native "$work/m-$m" "$work/m-$m.bin" -O0
  mutant_run "$m" "$k"
  for backend in jvm native; do
    out="$work/m-$m.$k.$backend"
    if [ "$m" = flash-output-bf16 ]; then
      [ "$(cat "$out.rc")" = 0 ] || fail "$m did not record"
      ! cmp -s "$here/$k.mlir" "$out" || fail "$m golden stayed green"
    else
      [ "$(cat "$out.rc")" != 0 ] || fail "$m output contract stayed green"
      grep -q "A2 $k: output entry must be f32" "$out.err" || fail "$m missed its named oracle"
    fi
  done
  echo "PASS  mutant: $m (type-consistent build, named A2 output oracle red on both backends)"
}
if run_item flash-output-f64; then
  flash_output_mutant flash-output-f64 flash_attn_bf16
fi
if run_item flash-output-one-f64; then
  flash_output_mutant flash-output-one-f64 flash_bf16_sm90_d128
fi
if run_item flash-output-bf16; then
  flash_output_mutant flash-output-bf16 flash_attn_bf16
fi

# A successfully recorded fixed instance must then fail its named policy
# oracle. Compiler errors and missing executables do not count.
flash_policy_mutant() {
  local m="$1" oracle="$2" backend out
  kernel_mutant_project "$m"
  build_native "$work/m-$m" "$work/m-$m.bin" -O0
  mutant_run "$m" flash_attn_bf16
  for backend in jvm native; do
    out="$work/m-$m.flash_attn_bf16.$backend"
    [ "$(cat "$out.rc")" != 0 ] || fail "$m policy oracle stayed green"
    grep -q "generic flash_attn_bf16: $oracle" "$out.err" || fail "$m did not reach its named policy oracle"
  done
  echo "PASS  mutant: $m (successful build and recording, named numeric policy oracle red on both backends)"
}
if run_item flash-exp-swapped; then
  flash_policy_mutant flash-exp-swapped exponent
fi
if run_item flash-exp-ftz-dropped; then
  flash_policy_mutant flash-exp-ftz-dropped exponent
fi
if run_item flash-div-exact; then
  flash_policy_mutant flash-div-exact division
fi
if run_item flash-div-ftz-dropped; then
  flash_policy_mutant flash-div-ftz-dropped division
fi
if run_item flash-l-rounded; then
  flash_policy_mutant flash-l-rounded l
fi
if run_item flash-p-unrounded; then
  flash_policy_mutant flash-p-unrounded probability
fi

# These numerical faults remain legal recordings. Device and interpreter
# comparisons independently reject their answers in tile-gpu-diff.
flash_demo_mutant() {
  local m="$1" backend out
  kernel_mutant_project "$m"
  build_native "$work/m-$m" "$work/m-$m.bin" -O0
  mutant_run "$m" flash_attn_bf16_demo
  mutant_run_bytecode "$m" flash_attn_bf16_demo
  for backend in jvm native; do
    out="$work/m-$m.flash_attn_bf16_demo.$backend"
    [ "$(cat "$out.rc")" = 0 ] && [ "$(cat "$out.tilebc.rc")" = 0 ] || fail "$m did not record"
    ! cmp -s "$here/flash_attn_bf16_demo.mlir" "$out" || fail "$m text stayed green"
    ! cmp -s "$here/flash_attn_bf16_demo.tilebc" "$out.tilebc" || fail "$m bytes stayed green"
  done
  cmp -s "$work/m-$m.flash_attn_bf16_demo.jvm.tilebc" "$work/m-$m.flash_attn_bf16_demo.native.tilebc" || fail "$m backends disagree"
  echo "PASS  mutant: $m (legal recording differs on both backends)"
}
if run_item flash-demo-scale-constant; then
  flash_demo_mutant flash-demo-scale-constant
fi
if run_item flash-demo-last-kv; then
  flash_demo_mutant flash-demo-last-kv
fi
if run_item flash-demo-no-rescale; then
  flash_demo_mutant flash-demo-no-rescale
fi

if run_item f16gemm-type-rejections; then
  # The accumulator format is a function of the input format, so a wrong
  # format, accumulator, output or operand list is the checker's refusal.
  project "$work/f16gemm-rejected" "$root/packages/tileir"
  mv "$work/f16gemm-rejected/src/main.dawn" "$work/f16gemm-rejected/src/kernels.dawn"
  cp "$here/f16gemm-rejected.dawn" "$work/f16gemm-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/f16gemm-rejected" > "$work/f16gemm-rejected.out" 2>&1; then
    fail "f16gemm-type-rejections: invalid GEMM formats, accumulators or epilogues were accepted"
  fi
  sed -n '/^error:/p' "$work/f16gemm-rejected.out" > "$work/f16gemm-rejected.errors"
  cmp -s "$here/f16gemm-rejected.expected" "$work/f16gemm-rejected.errors" || {
    diff -u "$here/f16gemm-rejected.expected" "$work/f16gemm-rejected.errors" >&2 || true
    fail "f16gemm-type-rejections: the expected checker refusals changed"
  }
  echo "PASS  gemm factory: unsupported input formats, wrong accumulator, wrong output and wrong operand lists refused"
fi

if run_item gemm-type-rejections; then
  # The accumulator format is a function of the input format, so a wrong
  # format, accumulator, output or operand list is the checker's refusal.
  project "$work/gemm-rejected" "$root/packages/tileir"
  mv "$work/gemm-rejected/src/main.dawn" "$work/gemm-rejected/src/kernels.dawn"
  cp "$here/gemm-rejected.dawn" "$work/gemm-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/gemm-rejected" > "$work/gemm-rejected.out" 2>&1; then
    fail "gemm-type-rejections: invalid GEMM formats, accumulators or epilogues were accepted"
  fi
  sed -n '/^error:/p' "$work/gemm-rejected.out" > "$work/gemm-rejected.errors"
  cmp -s "$here/gemm-rejected.expected" "$work/gemm-rejected.errors" || {
    diff -u "$here/gemm-rejected.expected" "$work/gemm-rejected.errors" >&2 || true
    fail "gemm-type-rejections: the expected checker refusals changed"
  }
  echo "PASS  gemm factory: unsupported input formats, wrong accumulator, wrong output and wrong operand lists refused"
fi

if run_item f32gemm-type-rejections; then
  # F32 GEMM refuses TF32 input format (no GemmElem[TF32] impl) and mismatched
  # accumulator or output epilogue types at check time.
  project "$work/f32gemm-rejected" "$root/packages/tileir"
  mv "$work/f32gemm-rejected/src/main.dawn" "$work/f32gemm-rejected/src/kernels.dawn"
  cp "$here/f32gemm-rejected.dawn" "$work/f32gemm-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/f32gemm-rejected" > "$work/f32gemm-rejected.out" 2>&1; then
    fail "f32gemm-type-rejections: invalid F32 GEMM formats or epilogues were accepted"
  fi
  sed -n '/^error:/p' "$work/f32gemm-rejected.out" > "$work/f32gemm-rejected.errors"
  cmp -s "$here/f32gemm-rejected.expected" "$work/f32gemm-rejected.errors" || {
    diff -u "$here/f32gemm-rejected.expected" "$work/f32gemm-rejected.errors" >&2 || true
    fail "f32gemm-type-rejections: the expected checker refusals changed"
  }
  echo "PASS  f32gemm factory: TF32 input and mismatched epilogue types refused"
fi

# These GEMM faults are legal recordings with wrong numbers. The goldens must
# move on both backends; tile-gpu-diff's gemm family runs the cubins and holds
# the independent reference against them.
gemm_mutant() { # mutation, kernel
  local m="$1" k="$2" backend out
  kernel_mutant_project "$m"
  build_native "$work/m-$m" "$work/m-$m.bin" -O0
  mutant_run "$m" "$k"
  mutant_run_bytecode "$m" "$k"
  for backend in jvm native; do
    out="$work/m-$m.$k.$backend"
    [ "$(cat "$out.rc")" = 0 ] && [ "$(cat "$out.tilebc.rc")" = 0 ] || fail "$m did not record"
    ! cmp -s "$here/$k.mlir" "$out" || fail "$m text stayed green"
    ! cmp -s "$here/$k.tilebc" "$out.tilebc" || fail "$m bytes stayed green"
  done
  cmp -s "$work/m-$m.$k.jvm.tilebc" "$work/m-$m.$k.native.tilebc" || fail "$m backends disagree"
  echo "PASS  mutant: $m (legal recording differs on both backends)"
}
if run_item f16gemm-acc-f16; then
  gemm_mutant f16gemm-acc-f16 gemm_f16_tail
fi
if run_item f16gemm-k-floor; then
  gemm_mutant f16gemm-k-floor gemm_f16_tail
fi
if run_item f16gemm-bias-after-convert; then
  gemm_mutant f16gemm-bias-after-convert gemm_bias_relu_f16_tail
fi
if run_item f16gemm-relu-before-bias; then
  gemm_mutant f16gemm-relu-before-bias gemm_bias_relu_f16_tail
fi
if run_item f16gemm-scale-dropped; then
  gemm_mutant f16gemm-scale-dropped gemm_scale_f16_tail
fi
if run_item f16gemm-no-pad; then
  gemm_mutant f16gemm-no-pad gemm_bias_relu_f16_tail
fi
if run_item f16gemm-out-roundup; then
  gemm_mutant f16gemm-out-roundup gemm_bias_relu_f16_tail
fi
if run_item f16gemm-bias-short; then
  gemm_mutant f16gemm-bias-short gemm_bias_relu_f16_tail
fi

if run_item f32gemm-narrow-a; then
  gemm_mutant f32gemm-narrow-a gemm_f32_tail
fi
if run_item f32gemm-narrow-b; then
  gemm_mutant f32gemm-narrow-b gemm_f32_tail
fi
if run_item f32gemm-narrow-both; then
  gemm_mutant f32gemm-narrow-both gemm_f32_tail
fi
if run_item f32gemm-carry-narrowed; then
  gemm_mutant f32gemm-carry-narrowed gemm_f32_tail
fi
if run_item f32gemm-carry-zeroed; then
  gemm_mutant f32gemm-carry-zeroed gemm_f32_tail
fi

if run_item rmsnorm-type-rejections; then
  # RMSNorm refuses unsupported integer inputs at check time and invalid
  # shape or block parameters at recording time.
  project "$work/rmsnorm-rejected" "$root/packages/tileir"
  mv "$work/rmsnorm-rejected/src/main.dawn" "$work/rmsnorm-rejected/src/kernels.dawn"
  cp "$here/rmsnorm-rejected.dawn" "$work/rmsnorm-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/rmsnorm-rejected" > "$work/rmsnorm-rejected.out" 2>&1; then
    fail "rmsnorm-type-rejections: invalid RMSNorm input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/rmsnorm-rejected.out" > "$work/rmsnorm-rejected.errors"
  cmp -s "$here/rmsnorm-rejected.expected" "$work/rmsnorm-rejected.errors" || {
    diff -u "$here/rmsnorm-rejected.expected" "$work/rmsnorm-rejected.errors" >&2 || true
    fail "rmsnorm-type-rejections: the expected checker refusals changed"
  }
  project "$work/rmsnorm-domain" "$root/packages/tileir"
  for probe in zero_rows zero_dim dim_over_limit block_non_pow2 block_too_small block_too_large; do
    if "$root/bin/dawn" run "$work/rmsnorm-domain" -- --rmsnorm-domain-probe "$probe" > "$work/rmsnorm-domain.$probe.out" 2>&1; then
      fail "rmsnorm-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/rmsnorm-domain" -- --rmsnorm-domain-probe ok_all > "$work/rmsnorm-domain.ok.out" 2>&1 || {
    cat "$work/rmsnorm-domain.ok.out" >&2
    fail "rmsnorm-type-rejections: legal BF16/F16/F32 positive controls failed"
  }
  echo "PASS  rmsnorm factory: I32 input and invalid shape/block domains refused; legal BF16/F16/F32 accepted"
fi

if run_item rmsnorm-div-padded-d; then
  gemm_mutant rmsnorm-div-padded-d fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-drop-eps; then
  gemm_mutant rmsnorm-drop-eps fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-eps-outside-sqrt; then
  gemm_mutant rmsnorm-eps-outside-sqrt fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-narrow-acc; then
  gemm_mutant rmsnorm-narrow-acc fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-drop-gamma; then
  gemm_mutant rmsnorm-drop-gamma fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-early-narrow; then
  gemm_mutant rmsnorm-early-narrow fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-drop-residual; then
  gemm_mutant rmsnorm-drop-residual fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-out-roundup; then
  gemm_mutant rmsnorm-out-roundup fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-pad-posinf; then
  gemm_mutant rmsnorm-pad-posinf fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-no-pad; then
  gemm_mutant rmsnorm-no-pad fused_rmsnorm_bf16_tail
fi
if run_item rmsnorm-use-rsqrt; then
  gemm_mutant rmsnorm-use-rsqrt fused_rmsnorm_bf16_tail
fi

if run_item softmax-type-rejections; then
  # Softmax refuses unsupported integer inputs at check time and invalid
  # shape or block parameters at recording time.
  project "$work/softmax-rejected" "$root/packages/tileir"
  mv "$work/softmax-rejected/src/main.dawn" "$work/softmax-rejected/src/kernels.dawn"
  cp "$here/softmax-rejected.dawn" "$work/softmax-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/softmax-rejected" > "$work/softmax-rejected.out" 2>&1; then
    fail "softmax-type-rejections: invalid Softmax input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/softmax-rejected.out" > "$work/softmax-rejected.errors"
  cmp -s "$here/softmax-rejected.expected" "$work/softmax-rejected.errors" || {
    diff -u "$here/softmax-rejected.expected" "$work/softmax-rejected.errors" >&2 || true
    fail "softmax-type-rejections: the expected checker refusals changed"
  }
  project "$work/softmax-domain" "$root/packages/tileir"
  for probe in zero_rows zero_cols cols_over_limit block_non_pow2 block_too_small block_too_large; do
    if "$root/bin/dawn" run "$work/softmax-domain" -- --softmax-domain-probe "$probe" > "$work/softmax-domain.$probe.out" 2>&1; then
      fail "softmax-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/softmax-domain" -- --softmax-domain-probe ok_all > "$work/softmax-domain.ok.out" 2>&1 || {
    cat "$work/softmax-domain.ok.out" >&2
    fail "softmax-type-rejections: legal BF16/F16/F32 positive controls failed"
  }
  echo "PASS  softmax factory: I32 input and invalid shape/block domains refused; legal BF16/F16/F32 accepted"
fi

if run_item softmax-no-max-subtract; then
  gemm_mutant softmax-no-max-subtract causal_softmax_bf16_large
fi
if run_item softmax-pad-zero; then
  gemm_mutant softmax-pad-zero causal_softmax_bf16_large
fi
if run_item softmax-pad-posinf; then
  gemm_mutant softmax-pad-posinf causal_softmax_bf16_large
fi
if run_item softmax-no-pad; then
  gemm_mutant softmax-no-pad causal_softmax_bf16_large
fi
if run_item softmax-online-drop-alpha; then
  gemm_mutant softmax-online-drop-alpha causal_softmax_bf16_large
fi
if run_item softmax-online-zero-alpha; then
  gemm_mutant softmax-online-zero-alpha causal_softmax_bf16_large
fi
if run_item softmax-causal-drop-mask; then
  gemm_mutant softmax-causal-drop-mask causal_softmax_bf16_large
fi
if run_item softmax-causal-strict-lt; then
  gemm_mutant softmax-causal-strict-lt causal_softmax_bf16_large
fi
if run_item softmax-causal-drop-offset; then
  gemm_mutant softmax-causal-drop-offset causal_softmax_bf16_large
fi
if run_item softmax-narrow-acc; then
  gemm_mutant softmax-narrow-acc causal_softmax_bf16_large
fi
if run_item softmax-out-roundup; then
  gemm_mutant softmax-out-roundup causal_softmax_bf16_large
fi

if run_item rope-type-rejections; then
  # RoPE refuses unsupported integer inputs at check time and invalid
  # shape, head_dim or block_s parameters at recording time.
  project "$work/rope-rejected" "$root/packages/tileir"
  mv "$work/rope-rejected/src/main.dawn" "$work/rope-rejected/src/kernels.dawn"
  cp "$here/rope-rejected.dawn" "$work/rope-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/rope-rejected" > "$work/rope-rejected.out" 2>&1; then
    fail "rope-type-rejections: invalid RoPE input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/rope-rejected.out" > "$work/rope-rejected.errors"
  cmp -s "$here/rope-rejected.expected" "$work/rope-rejected.errors" || {
    diff -u "$here/rope-rejected.expected" "$work/rope-rejected.errors" >&2 || true
    fail "rope-type-rejections: the expected checker refusals changed"
  }
  project "$work/rope-domain" "$root/packages/tileir"
  for probe in zero_bh zero_seq max_seq_lt_seq head_dim_96 block_non_pow2 block_too_large; do
    if "$root/bin/dawn" run "$work/rope-domain" -- --rope-domain-probe "$probe" > "$work/rope-domain.$probe.out" 2>&1; then
      fail "rope-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/rope-domain" -- --rope-domain-probe ok_all > "$work/rope-domain.ok.out" 2>&1 || {
    cat "$work/rope-domain.ok.out" >&2
    fail "rope-type-rejections: legal BF16/F16/F32 positive controls failed"
  }
  echo "PASS  rope factory: I32 input and invalid shape/head_dim/block_s domains refused; legal BF16/F16/F32 accepted"
fi

if run_item rope-sign-flip-y0; then
  gemm_mutant rope-sign-flip-y0 rope_half_bf16
fi
if run_item rope-sign-flip-y1; then
  gemm_mutant rope-sign-flip-y1 rope_half_bf16
fi
if run_item rope-swap-cos-sin; then
  gemm_mutant rope-swap-cos-sin rope_half_bf16
fi
if run_item rope-drop-pos-offset; then
  gemm_mutant rope-drop-pos-offset rope_half_bf16
fi
if run_item rope-offset-as-tile; then
  gemm_mutant rope-offset-as-tile rope_half_bf16
fi
if run_item rope-half-as-interleaved; then
  gemm_mutant rope-half-as-interleaved rope_half_bf16
fi
if run_item rope-interleaved-as-half; then
  gemm_mutant rope-interleaved-as-half rope_interleaved_bf16
fi
if run_item rope-narrow-rotate; then
  gemm_mutant rope-narrow-rotate rope_half_bf16
fi
if run_item rope-out-roundup; then
  gemm_mutant rope-out-roundup rope_half_bf16
fi
if run_item rope-trig-narrow-bf16; then
  gemm_mutant rope-trig-narrow-bf16 rope_half_bf16
fi
if run_item rope-drop-y1-store; then
  gemm_mutant rope-drop-y1-store rope_half_bf16
fi

if run_item swiglu-type-rejections; then
  # SwiGLU refuses unsupported integer inputs at check time and invalid
  # shape or tile parameters at recording time.
  project "$work/swiglu-rejected" "$root/packages/tileir"
  mv "$work/swiglu-rejected/src/main.dawn" "$work/swiglu-rejected/src/kernels.dawn"
  cp "$here/swiglu-rejected.dawn" "$work/swiglu-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/swiglu-rejected" > "$work/swiglu-rejected.out" 2>&1; then
    fail "swiglu-type-rejections: invalid SwiGLU input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/swiglu-rejected.out" > "$work/swiglu-rejected.errors"
  cmp -s "$here/swiglu-rejected.expected" "$work/swiglu-rejected.errors" || {
    diff -u "$here/swiglu-rejected.expected" "$work/swiglu-rejected.errors" >&2 || true
    fail "swiglu-type-rejections: the expected checker refusals changed"
  }
  project "$work/swiglu-domain" "$root/packages/tileir"
  for probe in zero_rows zero_dim bm_non_pow2 bd_non_pow2 bd_too_small tile_too_large; do
    if "$root/bin/dawn" run "$work/swiglu-domain" -- --swiglu-domain-probe "$probe" > "$work/swiglu-domain.$probe.out" 2>&1; then
      fail "swiglu-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/swiglu-domain" -- --swiglu-domain-probe ok_all > "$work/swiglu-domain.ok.out" 2>&1 || {
    cat "$work/swiglu-domain.ok.out" >&2
    fail "swiglu-type-rejections: legal BF16/F16/F32 positive controls failed"
  }
  echo "PASS  swiglu factory: I32 input and invalid shape/tile domains refused; legal BF16/F16/F32 accepted"
fi

if run_item swiglu-drop-silu; then
  gemm_mutant swiglu-drop-silu swiglu_packed_bf16_odd
fi
if run_item swiglu-swap-gate-up; then
  gemm_mutant swiglu-swap-gate-up swiglu_packed_bf16_odd
fi
if run_item swiglu-exp-pos-sign; then
  gemm_mutant swiglu-exp-pos-sign swiglu_packed_bf16_odd
fi
if run_item swiglu-drop-one; then
  gemm_mutant swiglu-drop-one swiglu_packed_bf16_odd
fi
if run_item swiglu-drop-up; then
  gemm_mutant swiglu-drop-up swiglu_packed_bf16_odd
fi
if run_item swiglu-packed-pad-offset; then
  gemm_mutant swiglu-packed-pad-offset swiglu_packed_bf16_odd
fi
if run_item swiglu-packed-wrong-stride; then
  gemm_mutant swiglu-packed-wrong-stride swiglu_packed_bf16_odd
fi
if run_item swiglu-narrow-silu; then
  gemm_mutant swiglu-narrow-silu swiglu_packed_bf16_odd
fi
if run_item swiglu-early-narrow-mul; then
  gemm_mutant swiglu-early-narrow-mul swiglu_packed_bf16_odd
fi
if run_item swiglu-narrow-trunc; then
  gemm_mutant swiglu-narrow-trunc swiglu_packed_bf16_odd
fi
if run_item swiglu-out-roundup; then
  gemm_mutant swiglu-out-roundup swiglu_packed_bf16_odd
fi

if run_item gqa-fa-type-rejections; then
  # GQA/MQA FlashAttention refuses unsupported F32/I32 inputs at check time and
  # invalid shape, grouping or tile parameters at recording time.
  project "$work/gqa-fa-rejected" "$root/packages/tileir"
  mv "$work/gqa-fa-rejected/src/main.dawn" "$work/gqa-fa-rejected/src/kernels.dawn"
  cp "$here/gqa-fa-rejected.dawn" "$work/gqa-fa-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/gqa-fa-rejected" > "$work/gqa-fa-rejected.out" 2>&1; then
    fail "gqa-fa-type-rejections: invalid GQA FA input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/gqa-fa-rejected.out" > "$work/gqa-fa-rejected.errors"
  cmp -s "$here/gqa-fa-rejected.expected" "$work/gqa-fa-rejected.errors" || {
    diff -u "$here/gqa-fa-rejected.expected" "$work/gqa-fa-rejected.errors" >&2 || true
    fail "gqa-fa-type-rejections: the expected checker refusals changed"
  }
  project "$work/gqa-fa-domain" "$root/packages/tileir"
  for probe in zero_batch zero_seq bad_group bad_d bq_non_pow2 bk_too_small; do
    if "$root/bin/dawn" run "$work/gqa-fa-domain" -- --gqa-fa-domain-probe "$probe" > "$work/gqa-fa-domain.$probe.out" 2>&1; then
      fail "gqa-fa-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/gqa-fa-domain" -- --gqa-fa-domain-probe ok_all > "$work/gqa-fa-domain.ok.out" 2>&1 || {
    cat "$work/gqa-fa-domain.ok.out" >&2
    fail "gqa-fa-type-rejections: legal BF16/F16 GQA FA positive controls failed"
  }
  echo "PASS  gqa-fa factory: F32/I32 inputs and invalid shape/group/tile domains refused; legal BF16/F16 accepted"
fi

if run_item gqa-fa-drop-scale; then
  gemm_mutant gqa-fa-drop-scale causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-drop-log2e; then
  gemm_mutant gqa-fa-drop-log2e causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-drop-prefix-mask; then
  gemm_mutant gqa-fa-drop-prefix-mask gqa_fa_bf16_g3_tail
fi
if run_item gqa-fa-drop-causal-mask; then
  gemm_mutant gqa-fa-drop-causal-mask causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-causal-strict-lt; then
  gemm_mutant gqa-fa-causal-strict-lt causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-causal-drop-offset; then
  gemm_mutant gqa-fa-causal-drop-offset causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-causal-early-stop-short; then
  gemm_mutant gqa-fa-causal-early-stop-short causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-drop-online-alpha; then
  gemm_mutant gqa-fa-drop-online-alpha causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-drop-v-rescale; then
  gemm_mutant gqa-fa-drop-v-rescale causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-ignore-kv-len; then
  gemm_mutant gqa-fa-ignore-kv-len causal_gqa_fa_bf16_prefill
fi
if run_item gqa-fa-out-roundup; then
  gemm_mutant gqa-fa-out-roundup causal_gqa_fa_bf16_prefill
fi

if run_item splitkv-type-rejections; then
  # Split-KV GQA decode refuses unsupported F32/I32 inputs at check time and
  # invalid shape, grouping, split count, scale or tile parameters at recording.
  project "$work/splitkv-rejected" "$root/packages/tileir"
  mv "$work/splitkv-rejected/src/main.dawn" "$work/splitkv-rejected/src/kernels.dawn"
  cp "$here/splitkv-rejected.dawn" "$work/splitkv-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/splitkv-rejected" > "$work/splitkv-rejected.out" 2>&1; then
    fail "splitkv-type-rejections: invalid Split-KV input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/splitkv-rejected.out" > "$work/splitkv-rejected.errors"
  cmp -s "$here/splitkv-rejected.expected" "$work/splitkv-rejected.errors" || {
    diff -u "$here/splitkv-rejected.expected" "$work/splitkv-rejected.errors" >&2 || true
    fail "splitkv-type-rejections: the expected checker refusals changed"
  }
  project "$work/splitkv-domain" "$root/packages/tileir"
  for probe in zero_batch zero_splits bad_group bad_d bm_non_pow2 bad_scale; do
    if "$root/bin/dawn" run "$work/splitkv-domain" -- --split-kv-domain-probe "$probe" > "$work/splitkv-domain.$probe.out" 2>&1; then
      fail "splitkv-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/splitkv-domain" -- --split-kv-domain-probe ok_all > "$work/splitkv-domain.ok.out" 2>&1 || {
    cat "$work/splitkv-domain.ok.out" >&2
    fail "splitkv-type-rejections: legal BF16/F16 Split-KV positive controls failed"
  }
  echo "PASS  splitkv factory: F32/I32 inputs and invalid shape/group/split/scale/tile domains refused; legal BF16/F16 accepted"
fi

if run_item splitkv-bad-kv-start; then
  gemm_mutant splitkv-bad-kv-start split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-short-kv-end; then
  gemm_mutant splitkv-short-kv-end split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-drop-scale; then
  gemm_mutant splitkv-drop-scale split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-drop-log2e; then
  gemm_mutant splitkv-drop-log2e split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-drop-tail-mask; then
  gemm_mutant splitkv-drop-tail-mask split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-ignore-kv-len; then
  gemm_mutant splitkv-ignore-kv-len split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-drop-empty-guard; then
  gemm_mutant splitkv-drop-empty-guard split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-part-drop-online-alpha; then
  gemm_mutant splitkv-part-drop-online-alpha split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-part-wrong-lse; then
  gemm_mutant splitkv-part-wrong-lse split_kv_bf16_g7_tail_s8_part
fi
if run_item splitkv-combine-drop-lse-max; then
  gemm_mutant splitkv-combine-drop-lse-max split_kv_bf16_g7_tail_s8_combine
fi
if run_item splitkv-combine-unweighted-avg; then
  gemm_mutant splitkv-combine-unweighted-avg split_kv_bf16_g7_tail_s8_combine
fi

if run_item ce-type-rejections; then
  # Cross-entropy refuses unsupported I32/F64 inputs at check time and invalid
  # shape, chunk-width, or reduce parameters at recording.
  project "$work/ce-rejected" "$root/packages/tileir"
  mv "$work/ce-rejected/src/main.dawn" "$work/ce-rejected/src/kernels.dawn"
  cp "$here/ce-rejected.dawn" "$work/ce-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/ce-rejected" > "$work/ce-rejected.out" 2>&1; then
    fail "ce-type-rejections: invalid Cross-Entropy input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/ce-rejected.out" > "$work/ce-rejected.errors"
  cmp -s "$here/ce-rejected.expected" "$work/ce-rejected.errors" || {
    diff -u "$here/ce-rejected.expected" "$work/ce-rejected.errors" >&2 || true
    fail "ce-type-rejections: the expected checker refusals changed"
  }
  project "$work/ce-domain" "$root/packages/tileir"
  for probe in zero_rows zero_vocab bad_bv_non_pow2 bad_bv_small bad_bv_large bad_reduce_rows; do
    if "$root/bin/dawn" run "$work/ce-domain" -- --cross-entropy-domain-probe "$probe" > "$work/ce-domain.$probe.out" 2>&1; then
      fail "ce-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/ce-domain" -- --cross-entropy-domain-probe ok_all > "$work/ce-domain.ok.out" 2>&1 || {
    cat "$work/ce-domain.ok.out" >&2
    fail "ce-type-rejections: legal BF16/F16/F32 Cross-Entropy positive controls failed"
  }
  echo "PASS  ce factory: I32/F64 inputs and invalid shape/bv/reduce domains refused; legal BF16/F16/F32 and 64-bit N*V accepted"
fi

if run_item ce-drop-pad-neginf; then
  gemm_mutant ce-drop-pad-neginf ce_bf16_v50257
fi
if run_item ce-drop-online-alpha; then
  gemm_mutant ce-drop-online-alpha ce_bf16_v50257
fi
if run_item ce-drop-shift-m; then
  gemm_mutant ce-drop-shift-m ce_bf16_v50257
fi
if run_item ce-drop-target-sub; then
  gemm_mutant ce-drop-target-sub ce_bf16_v50257
fi
if run_item ce-bad-tgt-block; then
  gemm_mutant ce-bad-tgt-block ce_bf16_v50257
fi
if run_item ce-drop-tgt-col-mask; then
  gemm_mutant ce-drop-tgt-col-mask ce_bf16_v50257
fi
if run_item ce-drop-ignore-guard; then
  gemm_mutant ce-drop-ignore-guard ce_bf16_v50257
fi
if run_item ce-hardcode-ignore-100; then
  gemm_mutant ce-hardcode-ignore-100 ce_bf16_v50257
fi
if run_item ce-lse-wrong-sign; then
  gemm_mutant ce-lse-wrong-sign ce_bf16_v50257
fi
if run_item ce-smooth-drop-tail-mask; then
  gemm_mutant ce-smooth-drop-tail-mask ce_smooth_bf16_v50257
fi
if run_item ce-reduce-count-ignored; then
  gemm_mutant ce-reduce-count-ignored ce_reduce_mean
fi

if run_item ln-type-rejections; then
  # LayerNorm refuses unsupported I32/F64 inputs at check time and invalid
  # shape or block parameters at recording.
  project "$work/ln-rejected" "$root/packages/tileir" "scripts/tile-golden/families/layernorm/kernels.dawn"
  mv "$work/ln-rejected/src/main.dawn" "$work/ln-rejected/src/kernels.dawn"
  cp "$here/layernorm-rejected.dawn" "$work/ln-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/ln-rejected" > "$work/ln-rejected.out" 2>&1; then
    fail "ln-type-rejections: invalid LayerNorm input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/ln-rejected.out" > "$work/ln-rejected.errors"
  cmp -s "$here/layernorm-rejected.expected" "$work/ln-rejected.errors" || {
    diff -u "$here/layernorm-rejected.expected" "$work/ln-rejected.errors" >&2 || true
    fail "ln-type-rejections: the expected checker refusals changed"
  }
  project "$work/ln-domain" "$root/packages/tileir" "scripts/tile-golden/families/layernorm/kernels.dawn"
  for probe in zero_rows zero_dim dim_over_limit block_non_pow2 block_too_small block_too_large; do
    if "$root/bin/dawn" run "$work/ln-domain" -- --layernorm-domain-probe "$probe" > "$work/ln-domain.$probe.out" 2>&1; then
      fail "ln-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/ln-domain" -- --layernorm-domain-probe ok_all > "$work/ln-domain.ok.out" 2>&1 || {
    cat "$work/ln-domain.ok.out" >&2
    fail "ln-type-rejections: legal BF16/F16/F32 LayerNorm positive controls failed"
  }
  echo "PASS  layernorm factory: I32/F64 inputs and invalid shape/block domains refused; legal BF16/F16/F32 accepted"
fi

if run_item ln-drop-mean; then
  gemm_mutant ln-drop-mean layernorm_bf16_d768
fi
if run_item ln-naive-ex2-var; then
  gemm_mutant ln-naive-ex2-var layernorm_f32_large
fi
if run_item ln-drop-var-tail-mask; then
  gemm_mutant ln-drop-var-tail-mask layernorm_bf16_d768
fi
if run_item ln-drop-welford-cross-term; then
  gemm_mutant ln-drop-welford-cross-term layernorm_f32_large
fi
if run_item ln-div-padded-d; then
  gemm_mutant ln-div-padded-d layernorm_bf16_d768
fi
if run_item ln-drop-eps; then
  gemm_mutant ln-drop-eps layernorm_bf16_d768
fi
if run_item ln-drop-gamma; then
  gemm_mutant ln-drop-gamma layernorm_bf16_d768
fi
if run_item ln-drop-beta; then
  gemm_mutant ln-drop-beta layernorm_bf16_d768
fi
if run_item ln-drop-residual; then
  gemm_mutant ln-drop-residual res_layernorm_bf16_tail
fi
if run_item ln-use-rsqrt; then
  gemm_mutant ln-use-rsqrt layernorm_bf16_d768
fi
if run_item ln-out-roundup; then
  gemm_mutant ln-out-roundup layernorm_bf16_d768
fi

if run_item paged-kv-type-rejections; then
  # PagedAttention refuses unsupported F32/I32 inputs at check time and
  # invalid shape, page_size, bk, or scale parameters at recording.
  project "$work/pagedkv-rejected" "$root/packages/tileir" "scripts/tile-golden/families/paged_attn/kernels.dawn"
  mv "$work/pagedkv-rejected/src/main.dawn" "$work/pagedkv-rejected/src/kernels.dawn"
  cp "$here/pagedkv-rejected.dawn" "$work/pagedkv-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/pagedkv-rejected" > "$work/pagedkv-rejected.out" 2>&1; then
    fail "paged-kv-type-rejections: invalid PagedAttention input formats were accepted"
  fi
  sed -n '/^error:/p' "$work/pagedkv-rejected.out" > "$work/pagedkv-rejected.errors"
  cmp -s "$here/pagedkv-rejected.expected" "$work/pagedkv-rejected.errors" || {
    diff -u "$here/pagedkv-rejected.expected" "$work/pagedkv-rejected.errors" >&2 || true
    fail "paged-kv-type-rejections: the expected checker refusals changed"
  }
  project "$work/pagedkv-domain" "$root/packages/tileir" "scripts/tile-golden/families/paged_attn/kernels.dawn"
  for probe in zero_batch bad_group bad_page_size bad_d bad_bk_div bad_scale; do
    if "$root/bin/dawn" run "$work/pagedkv-domain" -- --paged-attn-domain-probe "$probe" > "$work/pagedkv-domain.$probe.out" 2>&1; then
      fail "paged-kv-type-rejections: invalid domain probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/pagedkv-domain" -- --paged-attn-domain-probe ok_all > "$work/pagedkv-domain.ok.out" 2>&1 || {
    cat "$work/pagedkv-domain.ok.out" >&2
    fail "paged-kv-type-rejections: legal BF16/F16 PagedAttention positive controls failed"
  }
  echo "PASS  paged-kv factory: F32/I32 inputs and invalid shape/page_size/bk/scale domains refused; legal BF16/F16 accepted"
fi

if run_item paged-kv-bad-btable-group; then
  kernel_mutant_project paged-kv-bad-btable-group
  build_native "$work/m-paged-kv-bad-btable-group" "$work/m-paged-kv-bad-btable-group.bin" -O0
  mutant_run paged-kv-bad-btable-group paged_kv_gqa_p16_d64_bf16
  mutant_run paged-kv-bad-btable-group paged_kv_mqa_wide_g32_bf16
  for backend in jvm native; do
    out="$work/m-paged-kv-bad-btable-group.paged_kv_gqa_p16_d64_bf16.$backend"
    [ "$(cat "$out.rc")" != 0 ] || fail "paged-kv-bad-btable-group stayed green on $backend for hkv=2"
    ctrl="$work/m-paged-kv-bad-btable-group.paged_kv_mqa_wide_g32_bf16.$backend"
    [ "$(cat "$ctrl.rc")" = 0 ] && cmp -s "$here/paged_kv_mqa_wide_g32_bf16.mlir" "$ctrl" ||
      fail "paged-kv-bad-btable-group broke hkv=1 control on $backend"
  done
  echo "PASS  mutant: paged-kv-bad-btable-group (refused for hkv=2 on both backends; hkv=1 MQA control unchanged)"
fi
if run_item paged-kv-drop-btable; then
  gemm_mutant paged-kv-drop-btable paged_kv_gqa_p16_d64_bf16
fi
if run_item paged-kv-v-reads-k; then
  gemm_mutant paged-kv-v-reads-k paged_kv_gqa_p16_d64_bf16
fi
if run_item paged-kv-wrong-hkv; then
  gemm_mutant paged-kv-wrong-hkv paged_kv_gqa_p16_d64_bf16
fi
if run_item paged-kv-drop-tail-mask; then
  gemm_mutant paged-kv-drop-tail-mask paged_kv_gqa_p16_d64_bf16
fi
if run_item paged-kv-bad-subblk; then
  gemm_mutant paged-kv-bad-subblk paged_kv_p128_subblk_bf16
fi
if run_item paged-kv-drop-empty-guard; then
  gemm_mutant paged-kv-drop-empty-guard paged_kv_empty_splits_bf16
fi
if run_item paged-kv-ignore-seq-len; then
  gemm_mutant paged-kv-ignore-seq-len paged_kv_gqa_p16_d64_bf16
fi
if run_item paged-kv-drop-log2e; then
  gemm_mutant paged-kv-drop-log2e paged_kv_gqa_p16_d64_bf16
fi

if run_item fp8-invalid-plan-reject; then
  project "$work/fp8-blk-domain" "$root/packages/tileir" "scripts/tile-golden/families/fp8_gemm/kernels.dawn"
  for probe in blk_zero_m blk_zero_k blk_bad_tn blk_bad_tk blk_bad_tm; do
    if "$root/bin/dawn" run "$work/fp8-blk-domain" -- --fp8-gemm-domain-probe "$probe" > "$work/fp8-blk.$probe.out" 2>&1; then
      fail "fp8-invalid-plan-reject: invalid primary-track probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/fp8-blk-domain" -- --fp8-gemm-domain-probe ok_all > "$work/fp8-blk.ok.out" 2>&1 || {
    cat "$work/fp8-blk.ok.out" >&2
    fail "fp8-invalid-plan-reject: positive FP8 GEMM domain control failed"
  }
  echo "PASS  fp8-gemm primary domain: invalid shape/tn/tk/tm refused; legal dual-track accepted"
fi
if run_item fp8-mxfp8-bad-block; then
  project "$work/fp8-mx-domain" "$root/packages/tileir" "scripts/tile-golden/families/fp8_gemm/kernels.dawn"
  for probe in mx_zero_n mx_tk_small mx_tk_non_pow2 mx_tk_not_32; do
    if "$root/bin/dawn" run "$work/fp8-mx-domain" -- --fp8-gemm-domain-probe "$probe" > "$work/fp8-mx.$probe.out" 2>&1; then
      fail "fp8-mxfp8-bad-block: invalid MXFP8 block probe $probe was accepted"
    fi
  done
  "$root/bin/dawn" run "$work/fp8-mx-domain" -- --fp8-gemm-domain-probe ok_all > "$work/fp8-mx.ok.out" 2>&1 || {
    cat "$work/fp8-mx.ok.out" >&2
    fail "fp8-mxfp8-bad-block: positive MXFP8 domain control failed"
  }
  echo "PASS  fp8-gemm mxfp8 domain: invalid V=32 tk/shape refused; legal dual-track accepted"
fi
if run_item fp8-arch-refuse-sm86; then
  if [ -n "$tileiras" ]; then
    for k in fp8_blk_gemm_sq_f32 fp8_mxfp8_gemm_sq_f32; do
      rc=0
      "$tileiras" --gpu-name sm_86 -o "$work/refuse-sm86-$k.cubin" "$here/$k.tilebc" > "$work/refuse-sm86-$k.log" 2>&1 || rc=$?
      [ "$rc" = 5 ] && grep -Fq "unsupported type 'f8E4M3FN'" "$work/refuse-sm86-$k.log" || {
        cat "$work/refuse-sm86-$k.log" >&2
        fail "fp8-arch-refuse-sm86: expected rc=5 unsupported type f8E4M3FN for $k, got rc=$rc"
      }
    done
    echo "PASS  arch-floor: sm_86 refuses both FP8 tracks with rc=5 (unsupported type 'f8E4M3FN')"
  fi
fi
if run_item fp8-mxfp8-refuse-sm90; then
  if [ -n "$tileiras" ]; then
    rc=0
    "$tileiras" --gpu-name sm_90 -o "$work/refuse-sm90-mx.cubin" "$here/fp8_mxfp8_gemm_sq_f32.tilebc" > "$work/refuse-sm90-mx.log" 2>&1 || rc=$?
    [ "$rc" = 5 ] && grep -Fq "unsupported type 'f8E8M0FNU'" "$work/refuse-sm90-mx.log" || {
      cat "$work/refuse-sm90-mx.log" >&2
      fail "fp8-mxfp8-refuse-sm90: expected rc=5 unsupported type f8E8M0FNU, got rc=$rc"
    }
    echo "PASS  arch-floor: sm_90 refuses MXFP8 with rc=5 (unsupported type 'f8E8M0FNU')"
  fi
fi
if run_item fp8-blk-drop-sa; then
  gemm_mutant fp8-blk-drop-sa fp8_blk_gemm_sq_f32
fi
if run_item fp8-blk-drop-sb; then
  gemm_mutant fp8-blk-drop-sb fp8_blk_gemm_sq_f32
fi
if run_item fp8-blk-no-reset-mma; then
  gemm_mutant fp8-blk-no-reset-mma fp8_blk_gemm_sq_f32
fi
if run_item fp8-blk-bad-k-scale-idx; then
  gemm_mutant fp8-blk-bad-k-scale-idx fp8_blk_gemm_sq_f32
fi
if run_item fp8-blk-bad-sb-n-idx; then
  gemm_mutant fp8-blk-bad-sb-n-idx fp8_blk_gemm_sq_f32
fi
if run_item fp8-blk-swap-ab; then
  gemm_mutant fp8-blk-swap-ab fp8_blk_gemm_longk_f32
fi
if run_item fp8-mxfp8-swap-scales; then
  gemm_mutant fp8-mxfp8-swap-scales fp8_mxfp8_gemm_sq_f32
fi
if run_item fp8-mxfp8-bad-k-scale; then
  gemm_mutant fp8-mxfp8-bad-k-scale fp8_mxfp8_gemm_sq_f32
fi

if run_item gemm-bias-after-convert; then
  gemm_mutant gemm-bias-after-convert gemm_bias_relu_bf16
fi
if run_item gemm-relu-before-bias; then
  gemm_mutant gemm-relu-before-bias gemm_bias_relu_bf16
fi
if run_item gemm-scale-dropped; then
  gemm_mutant gemm-scale-dropped gemm_scale_bf16
fi

# The tail faults (G14-2) are legal recordings too. A K loop that floors drops
# the tail, a read that is not padded with zero reads whatever the view's
# partial tile holds, and an output extent rounded up to the tile writes where
# the view no longer masks. The goldens must move on both backends, and
# tile-gpu-diff's mmtail family launches the cubins against its own reference.
for m in fa-tail-no-mask fa-tail-q-roundup fa-tail-extent-short; do
  if run_item "$m"; then
    gemm_mutant "$m" flash_bf16_tail
  fi
done

if run_item mm-tail-k-floor; then
  gemm_mutant mm-tail-k-floor matmul_f16_tail
fi
if run_item mm-tail-no-pad; then
  gemm_mutant mm-tail-no-pad matmul_f16_tail
fi
if run_item mm-tail-out-roundup; then
  gemm_mutant mm-tail-out-roundup matmul_f16_tail
fi

# The same faults in the epilogue factories (G14-2, third knife). The GEMM
# with a fused epilogue has its own operand and output views, and its bias row
# has an extent of its own: operands that are not padded, an output extent
# rounded up (the epilogue then stores lanes past C), and a bias row one
# column short. tile-gpu-diff's mmtail family launches each against the
# bias+relu kernel's oracle.
if run_item gemm-tail-no-pad; then
  gemm_mutant gemm-tail-no-pad gemm_bias_relu_bf16_tail
fi
if run_item gemm-tail-out-roundup; then
  gemm_mutant gemm-tail-out-roundup gemm_bias_relu_bf16_tail
fi
if run_item gemm-tail-bias-extent-short; then
  gemm_mutant gemm-tail-bias-extent-short gemm_bias_relu_bf16_tail
fi

if run_item entry6-type-rejections; then
  project "$work/entry6-rejected" "$root/packages/tileir"
  cp "$here/entry6-rejected.dawn" "$work/entry6-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/entry6-rejected" > "$work/entry6-rejected.out" 2>&1; then
    fail "entry6-type-rejections: sixth Launch[F32] accepted as I32"
  fi
  sed -n '/^error:/p' "$work/entry6-rejected.out" > "$work/entry6-rejected.errors"
  cmp -s "$here/entry6-rejected.expected" "$work/entry6-rejected.errors" || {
    diff -u "$here/entry6-rejected.expected" "$work/entry6-rejected.errors" >&2 || true
    fail "entry6-type-rejections: checker refusal changed"
  }
  echo "PASS  entry6 checker: sixth dtype refused independently of runtime kind"
fi

if run_item entry6-source-controls; then
  python3 "$here/entry6-source-controls.py"
fi

# Numeric mutants must record and assemble before the independent device
# oracle judges them. A separate mode proves the structural dataflow red.
entry6_numeric_mutant() {
  local m="$1"
  kernel_mutant_project "$m"
  build_native "$work/m-$m" "$work/m-$m.bin" -O0
  mutant_run "$m" entry6_dynamic
  mutant_run_bytecode "$m" entry6_dynamic
  for backend in jvm native; do
    out="$work/m-$m.entry6_dynamic.$backend"
    [ "$(cat "$out.rc")" = 0 ] || { cat "$out.err" >&2; fail "$m did not record"; }
    ! cmp -s "$here/entry6_dynamic.mlir" "$out" || fail "$m stayed golden"
  done
  rc=0; run_jvm "$work/m-$m" "$work/$m.structure" --entry6-structure || rc=$?
  [ "$rc" != 0 ] && grep -Eq 'entry6: (sixth scalar dataflow|dynamicShape|dynamic index space|dynamic loop bound)' "$work/$m.structure.err" ||
    { cat "$work/$m.structure.err" >&2; fail "$m escaped the structural oracle"; }
}
entry6_assemble_mutant() {
  local m="$1"
  assemble "$work/m-$m.entry6_dynamic.jvm.tilebc" "$work/$m.cubin" "$gpu_name" ||
    { cat "$work/$m.cubin.log" >&2; fail "$m failed assembly"; }
}
if run_item entry6-n-constant; then
  entry6_numeric_mutant entry6-n-constant
  if [ -n "$tileiras" ]; then
    entry6_assemble_mutant entry6-n-constant
  fi
  echo "PASS  mutant: entry6-n-constant (recorded on both backends; structural oracle red; assembly checked when available)"
fi
if run_item entry6-view-capacity; then
  entry6_numeric_mutant entry6-view-capacity
  if [ -n "$tileiras" ]; then
    entry6_assemble_mutant entry6-view-capacity
  fi
  echo "PASS  mutant: entry6-view-capacity (recorded on both backends; structural oracle red; assembly checked when available)"
fi
if run_item entry6-loop-floor; then
  entry6_numeric_mutant entry6-loop-floor
  if [ -n "$tileiras" ]; then
    entry6_assemble_mutant entry6-loop-floor
  fi
  echo "PASS  mutant: entry6-loop-floor (recorded on both backends; structural oracle red; assembly checked when available)"
fi
entry6_refusal_mutant() {
  local m="$1" k fragment
  mutant_project "$m" prog.dawn
  k=entry6_dynamic
  fragment='no marker'
  if [ "$m" = entry6-sixth-as-pointer ]; then fragment='passed by value'; fi
  if [ "$m" = entry6-erase-projection ]; then k=entry6_project3; fragment='projected value shape'; fi
  mutant_run "$m" "$k"
  for backend in jvm native; do
    out="$work/m-$m.$k.$backend"
    [ "$(cat "$out.rc")" != 0 ] && grep -Fq "$fragment" "$out.err" ||
      { cat "$out.err" >&2; fail "$m missed its recording oracle"; }
  done
}
if run_item entry6-unmarked; then
  entry6_refusal_mutant entry6-unmarked
  echo "PASS  mutant: entry6-unmarked (compiled; expected marker or projection refusal)"
fi
if run_item entry6-sixth-as-pointer; then
  entry6_refusal_mutant entry6-sixth-as-pointer
  echo "PASS  mutant: entry6-sixth-as-pointer (compiled; expected marker or projection refusal)"
fi
if run_item entry6-erase-projection; then
  entry6_refusal_mutant entry6-erase-projection
  echo "PASS  mutant: entry6-erase-projection (compiled; expected marker or projection refusal)"
fi


if run_item read-layout-type-rejections; then
  project "$work/read-rejected" "$root/packages/tileir"
  cp "$here/read-layout-rejected.dawn" "$work/read-rejected/src/main.dawn"
  if "$root/bin/dawn" check "$work/read-rejected" > "$work/read-rejected.out" 2>&1; then fail "read view write or integer along accepted"; fi
  sed -n '/^error:/p' "$work/read-rejected.out" > "$work/read-rejected.errors"
  cmp -s "$here/read-layout-rejected.expected" "$work/read-rejected.errors" || {
    cat "$work/read-rejected.out" >&2; fail "read layout type refusal changed";
  }
  echo "PASS  read layout checker: integer along and writing ReadView refused"
fi

read_layout_mutant() {
  local m="$1" k=read_layout_g3 backend out rc=0
  case "$m" in
    read-n-constant|read-loop-floor|read-no-mask) kernel_mutant_project "$m"; build_native "$work/m-$m" "$work/m-$m.bin" -O0 ;;
    *) mutant_project "$m" prog.dawn ;;
  esac
  if [ "$m" = read-no-mask ]; then k=read_mask; fi
  mutant_run "$m" "$k"
  mutant_run_bytecode "$m" "$k"
  for backend in jvm native; do
    out="$work/m-$m.$k.$backend"
    [ "$(cat "$out.rc")" = 0 ] && [ "$(cat "$out.tilebc.rc")" = 0 ] || { cat "$out.err" >&2; fail "$m did not record"; }
    ! cmp -s "$here/$k.tilebc" "$out.tilebc" || fail "$m stayed golden"
  done
  cmp -s "$work/m-$m.$k.jvm.tilebc" "$work/m-$m.$k.native.tilebc" || fail "$m backend bytes disagree"
  if [ "$without_tileiras" != yes ]; then assemble "$work/m-$m.$k.jvm.tilebc" "$work/$m.cubin" "$gpu_name" || fail "$m assembly refused"; fi
  if [ "$m" != read-no-mask ]; then
    run_jvm "$work/m-$m" "$work/$m.structure" --read-layout-structure || rc=$?
    local fragment
    case "$m" in
      read-group-*) fragment='read layout: grouped axis2 division by three' ;;
      read-loop-floor) fragment='read layout: effective loop bound' ;;
      *) fragment='read layout: dynamicShape and capacity stride' ;;
    esac
    [ "$rc" != 0 ] && grep -Fq "$fragment" "$work/$m.structure.err" || fail "$m structural oracle stayed green"
  fi
  echo "PASS  mutant: $m (legal JVM/native recording, byte parity and assembly; structural or device reference oracle)"
}
if run_item read-group-axis; then
  read_layout_mutant read-group-axis
fi
if run_item read-group-zero; then
  read_layout_mutant read-group-zero
fi
if run_item read-group-div2; then
  read_layout_mutant read-group-div2
fi
if run_item read-group-shift; then
  read_layout_mutant read-group-shift
fi
if run_item read-n-constant; then
  read_layout_mutant read-n-constant
fi
if run_item read-loop-floor; then
  read_layout_mutant read-loop-floor
fi
if run_item read-view-capacity; then
  read_layout_mutant read-view-capacity
fi
if run_item read-live-stride; then
  read_layout_mutant read-live-stride
fi
if run_item read-no-mask; then
  read_layout_mutant read-no-mask
fi

if run_item scaled-mma-combinations; then
  producer_json="$(python3 -c 'import json,sys; print(json.dumps([sys.argv[1]]))' "$work/clean.bin")"
  scaled_args=(--producer-json "$producer_json" --out "$work/scaled-matrix")
  if [ -n "$tileiras" ]; then scaled_args+=(--tileiras "$tileiras"); fi
  python3 "$here/scaled-combinations.py" "${scaled_args[@]}" || fail "scaled MMA combination matrix"
fi


# Every body contract control runs after successful builds on both backends.
# Only the owning red group may fail when one shared check is removed.
combiner_contract_checks() { # item, expected red group (empty for clean)
  local m="$1" red="$2" tree="$work/combiner-$1" backend out rc
  mkdir -p "$tree/packages"
  fork_pkg "$tree/packages/tileir"
  if [ -n "$red" ]; then python3 "$here/mutate.py" "$m" "$tree"; fi
  project "$tree/probe" "$tree/packages/tileir"
  cp "$here/combiner-contract.dawn" "$tree/probe/src/main.dawn"
  build_native "$tree/probe" "$tree/probe.bin" -O0
  for backend in jvm native; do
    out="$tree/$backend.out"
    rc=0
    if [ "$backend" = jvm ]; then run_jvm "$tree/probe" "$out" || rc=$?
    else run_native "$tree/probe.bin" "$out" || rc=$?; fi
    if [ -z "$red" ]; then
      [ "$rc" = 0 ] || { cat "$out" "$out.err" >&2; fail "$m: clean $backend checks failed"; }
    else
      [ "$rc" = 1 ] && grep -Fq 'combiner contract assertions failed' "$out.err" ||
        fail "$m: expected assertions after successful $backend build"
    fi
    python3 - "$out" "$red" <<'COMBINER' || fail "$m: wrong owning assertions on $backend"
from pathlib import Path
import sys
lines = Path(sys.argv[1]).read_text().splitlines()
red = {sys.argv[2]} if sys.argv[2] else set()
failed = [line for line in lines if line.startswith('FAIL combiner ')]
assert len(lines) == 4 and len(failed) == len(red), lines
assert {line.split(':', 1)[0].removeprefix('FAIL combiner ') for line in failed} == red, lines
assert {line.removeprefix('PASS combiner ') for line in lines if line.startswith('PASS combiner ')} == {'capture', 'rank', 'region', 'positive'} - red, lines
if red:
    assert all('accepted' in line for line in failed), failed
COMBINER
  done
  cmp -s "$tree/jvm.out" "$tree/native.out" || fail "$m: backend verdicts differ"
  cat "$tree/jvm.out"
  echo "PASS  $m (built and checked on JVM and native)"
}
if run_item combiner-contract-checks; then combiner_contract_checks combiner-contract-checks ""; fi
if run_item combiner-capture-check-dropped; then combiner_contract_checks combiner-capture-check-dropped capture; fi
if run_item combiner-rank-check-dropped; then combiner_contract_checks combiner-rank-check-dropped rank; fi
if run_item combiner-region-check-dropped; then combiner_contract_checks combiner-region-check-dropped region; fi

# Runtime geometry controls compile a small producer against an isolated std.
# The metadata-only Gpu handler never allocates backing storage or calls a driver.
dynamic_geometry_checks() { # item, expected red group (empty for clean)
  local m="$1" red="$2" tree="$work/geometry-$1" backend out rc
  mkdir -p "$tree"
  cp -R "$root/std" "$tree/std"
  if [ -n "$red" ]; then python3 "$here/mutate.py" "$m" "$tree"; fi
  project "$tree/probe" "$root/packages/tileir"
  cp "$here/dynamic-geometry.dawn" "$tree/probe/src/main.dawn"
  DAWN_STD="$tree/std" build_native "$tree/probe" "$tree/probe.bin" -O0
  for backend in jvm native; do
    out="$tree/$backend.out"
    rc=0
    if [ "$backend" = jvm ]; then
      DAWN_STD="$tree/std" run_jvm "$tree/probe" "$out" || rc=$?
    else
      run_native "$tree/probe.bin" "$out" || rc=$?
    fi
    if [ -z "$red" ]; then
      [ "$rc" = 0 ] || { cat "$out" "$out.err" >&2; fail "$m: clean $backend checks failed"; }
    else
      [ "$rc" = 1 ] && grep -Fq 'dynamic geometry assertions failed' "$out.err" ||
        fail "$m: expected assertions after successful $backend build"
    fi
    python3 - "$out" "$red" <<'GEOMETRY' || fail "$m: wrong owning assertions on $backend"
from pathlib import Path
import sys
lines = Path(sys.argv[1]).read_text().splitlines()
red = {sys.argv[2]} if sys.argv[2] else set()
failures = [line for line in lines if line.startswith('FAIL dynamic geometry ')]
assert len(lines) == 3 and len(failures) == len(red), lines
assert {line.split(':', 1)[0].removeprefix('FAIL dynamic geometry ') for line in failures} == red, lines
assert {line.removeprefix('PASS dynamic geometry ') for line in lines if line.startswith('PASS dynamic geometry ')} == {'extent', 'suffix', 'metadata'} - red, lines
if red:
    marker = {'extent': 'missing dimension 0 dynamic extent: sentinel.launch',
              'suffix': 'missing dimension 0 dynamic suffix: sentinel.launch',
              'metadata': 'legal geometry rejected: gpu.short_tensor'}[sys.argv[2]]
    assert marker in failures[0], failures
GEOMETRY
  done
  cmp -s "$tree/jvm.out" "$tree/native.out" || fail "$m: backend verdicts differ"
  cat "$tree/jvm.out"
  echo "PASS  $m (built and checked on JVM and native)"
}
if run_item dynamic-geometry-checks; then dynamic_geometry_checks dynamic-geometry-checks ""; fi
if run_item dynamic-extent-check-dropped; then dynamic_geometry_checks dynamic-extent-check-dropped extent; fi
if run_item dynamic-suffix-check-dropped; then dynamic_geometry_checks dynamic-suffix-check-dropped suffix; fi
if run_item dynamic-metadata-limited-to-i32; then dynamic_geometry_checks dynamic-metadata-limited-to-i32 metadata; fi

# Representation boundary fixtures run on both consumers of the same recording.
if run_item idx-bounds-checks; then
  python3 - <<'ORACLE'
for n, t, expected in [(16, 8, 2), (17, 8, 3), (1, 8, 1),
                       (9223372036854775807, 8589934592, 1073741824)]:
    assert (n + t - 1) // t == expected
for n, t in [(9223372036854775807, 1), (9223372036854775807, 2),
             (9223372036854775800, 8), (4294967296, 1)]:
    assert (n + t - 1) // t > 2147483647
ORACLE
  run_jvm "$work/clean" "$work/idx-bounds.jvm" --idx-bounds-checks ||
    { cat "$work/idx-bounds.jvm" "$work/idx-bounds.jvm.err" >&2; fail "index bounds checks failed on JVM"; }
  run_native "$work/clean.bin" "$work/idx-bounds.native" --idx-bounds-checks ||
    { cat "$work/idx-bounds.native" "$work/idx-bounds.native.err" >&2; fail "index bounds checks failed natively"; }
  cmp -s "$work/idx-bounds.jvm" "$work/idx-bounds.native" || fail "index bounds checks disagree"
  cat "$work/idx-bounds.jvm"
fi

# Removing a guard must fail its owning assertions after a successful build.
# Compare the complete red set so a crash or an unrelated rejection cannot count.
idx_bounds_mutant() { # name, module, expected comma-separated red groups
  local m="$1" module="$2" reds="$3" backend rc out
  mutant_project "$m" "$module"
  for backend in jvm native; do
    out="$work/m-$m.bounds.$backend"
    rc=0
    if [ "$backend" = jvm ]; then
      run_jvm "$work/m-$m" "$out" --idx-bounds-checks || rc=$?
    else
      run_native "$work/m-$m.bin" "$out" --idx-bounds-checks || rc=$?
    fi
    [ "$rc" = 1 ] || fail "$m did not reach the expected assertion on $backend"
    grep -Fq 'index bounds assertions failed' "$out.err" || fail "$m failed outside the assertions"
    python3 - "$out" "$reds" "$m" <<'REDS' || fail "$m failed the wrong checks on $backend"
from pathlib import Path
import sys
lines = Path(sys.argv[1]).read_text().splitlines()
expected = set(sys.argv[2].split(','))
red = {line.split(':', 1)[0].removeprefix('FAIL index bounds ') for line in lines if line.startswith('FAIL index bounds ')}
all_groups = {'idx', 'ceil', 'geometry', 'suffix', 'prefix', 'mixed', 'metadata', 'pointer', 'locations', 'lower', 'ordinary'}
green = {line.removeprefix('PASS index bounds ') for line in lines if line.startswith('PASS index bounds ')}
assert red == expected, (red, expected, lines)
assert green == all_groups - expected, (green, lines)
markers = {
    'idx-check-dropped': {'idx': ['missing index constant -2147483649'], 'locations': ['default caller location missing: accepted']},
    'geometry-check-dropped': {'geometry': ['missing geometry value: accepted'], 'mixed': ['missing geometry value: accepted']},
    'pointer-check-dropped': {'pointer': ['missing pointer stride: accepted']},
    'ceil-div-overflows': {'ceil': ['kernel `geometry_bounds`', 'geometry value -1073741823', 'extent=9223372036854775807, tile=8589934592']},
    'suffix-check-dropped': {'suffix': ['missing static suffix product'], 'prefix': ['missing static suffix product']},
    'suffix-positive-wrap-accepted': {'suffix': ['4294967297 * 4294967297: accepted'], 'prefix': ['4294967297 * 4294967297: accepted']},
    'prefix-check-dropped': {'prefix': ['missing static suffix product']},
    'row-major-check-dropped': {'pointer': ['row-major overflow guard missing']},
    'idx-lower-check-dropped': {'lower': ['manual index lowering guard missing: accepted']},
    'pointer-lower-check-dropped': {'lower': ['manual pointer lowering guard missing: accepted']},
    'metadata-limited-to-i32': {'metadata': ['metadata narrowed to i32']},
    'metadata-four-bytes': {'metadata': ['int64 metadata fields changed']},
}[sys.argv[3]]
assert set(markers) == expected
for group, fragments in markers.items():
    failures = [line for line in lines if line.startswith('FAIL index bounds ' + group + ':')]
    assert len(failures) == 1 and all(fragment in failures[0] for fragment in fragments), failures
REDS
  done
  echo "PASS  mutant: $m (owning boundary assertions red on both backends; other groups green)"
}
if run_item idx-check-dropped; then
  idx_bounds_mutant idx-check-dropped prog.dawn idx,locations
fi
if run_item geometry-check-dropped; then
  idx_bounds_mutant geometry-check-dropped prog.dawn geometry,mixed
fi
if run_item pointer-check-dropped; then
  idx_bounds_mutant pointer-check-dropped prog.dawn pointer
fi
if run_item ceil-div-overflows; then
  idx_bounds_mutant ceil-div-overflows prog.dawn ceil
fi
if run_item suffix-check-dropped; then
  idx_bounds_mutant suffix-check-dropped prog.dawn suffix,prefix
fi
if run_item suffix-positive-wrap-accepted; then
  idx_bounds_mutant suffix-positive-wrap-accepted prog.dawn suffix,prefix
fi
if run_item prefix-check-dropped; then
  idx_bounds_mutant prefix-check-dropped prog.dawn prefix
fi
if run_item row-major-check-dropped; then
  idx_bounds_mutant row-major-check-dropped dev.dawn pointer
fi
if run_item idx-lower-check-dropped; then
  idx_bounds_mutant idx-lower-check-dropped lower.dawn lower
fi
if run_item pointer-lower-check-dropped; then
  idx_bounds_mutant pointer-lower-check-dropped lower.dawn lower
fi
if run_item metadata-limited-to-i32; then
  idx_bounds_mutant metadata-limited-to-i32 lower.dawn metadata
fi
if run_item metadata-four-bytes; then
  idx_bounds_mutant metadata-four-bytes bytecode.dawn metadata
fi

# Each new numeric writer control first proves the clean target and an
# unrelated f64-only program on both backends. A type rejection is layer 1;
# none of these controls claims a device numeric failure.
numeric_writer_mutant() { # name, kernel, shape, diagnostic
  local name="$1" k="$2" shape="$3" diagnostic="$4" backend out variant
  for backend in jvm native; do
    out="$work/$name.clean.$backend"
    if [ "$backend" = jvm ]; then
      run_jvm "$work/clean" "$out" "$k" || fail "$name: clean target did not render"
      run_jvm "$work/clean" "$out.bytes" "$k" --bytecode "$out.tilebc" || fail "$name: clean target did not encode"
    else
      run_native "$work/clean.bin" "$out" "$k" || fail "$name: clean target did not render"
      run_native "$work/clean.bin" "$out.bytes" "$k" --bytecode "$out.tilebc" || fail "$name: clean target did not encode"
    fi
    cmp -s "$here/$k.mlir" "$out" || fail "$name: clean target text differs on $backend"
    cmp -s "$here/$k.tilebc" "$out.tilebc" || fail "$name: clean target bytes differ on $backend"
  done
  if [ -n "$tileiras" ]; then
    assemble "$work/$name.clean.jvm.tilebc" "$work/$name.clean.cubin" "$(kernel_arch "$k")" ||
      fail "$name: clean target did not assemble"
  fi
  mutant_project "$name" bytecode.dawn
  writer_mutant_checks "$name" "$k" "$shape" "$diagnostic"
  if [ -n "$tileiras" ] && [[ "$name" = *-payload-* ]]; then
    grep -Fq "failed to parse function body for function '$k'" "$work/m-$name.cubin.log" ||
      fail "$name: the reader did not attribute the invalid payload to $k"
  fi
  for variant in clean "m-$name"; do
    for backend in jvm native; do
      out="$work/$name.$variant.control.$backend"
      if [ "$backend" = jvm ]; then
        run_jvm "$work/$variant" "$out" --writer-control-f64 || fail "$name: f64 control did not render"
        run_jvm "$work/$variant" "$out.bytes" --writer-control-f64 --bytecode "$out.tilebc" || fail "$name: f64 control did not encode"
      else
        run_native "$work/$variant.bin" "$out" --writer-control-f64 || fail "$name: f64 control did not render"
        run_native "$work/$variant.bin" "$out.bytes" --writer-control-f64 --bytecode "$out.tilebc" || fail "$name: f64 control did not encode"
      fi
      grep -Fq 'addf' "$out" && grep -Fq 'constant <f64: 1.25>' "$out" ||
        fail "$name: f64 control lost its arithmetic or constant"
      if grep -Eq 'i1|i32|f16|f32' "$out"; then fail "$name: f64 control contains a target type"; fi
      cmp -s "$work/$name.clean.control.jvm" "$out" || fail "$name: f64 control text changed"
      cmp -s "$work/$name.clean.control.jvm.tilebc" "$out.tilebc" || fail "$name: f64 control bytes changed"
    done
  done
  if [ -n "$tileiras" ]; then
    assemble "$work/$name.m-$name.control.native.tilebc" "$work/$name.control.cubin" "$gpu_name" ||
      fail "$name: unrelated f64 control did not assemble"
  fi
  echo "PASS  writer isolation: $name (clean target green; unrelated f64 text and bytes unchanged on both backends)"
}

if run_item i32-tag-as-f32; then
  numeric_writer_mutant i32-tag-as-f32 sum same-size \
    "'cuda_tile.get_tile_block_id' op result #0 must be 0D tile of i32 values"
fi
if run_item i32-payload-two-bytes; then
  numeric_writer_mutant i32-payload-two-bytes int_ops file-shorter \
    "error at offset 3: failed to validate buffer size and format"
fi
if run_item f32-tag-as-tf32; then
  numeric_writer_mutant f32-tag-as-tf32 vadd_f32 same-size \
    "'cuda_tile.addf' op operand #0 must be tile of f16 or bf16 or f32 or f64 values, but got '!cuda_tile.tile<64xtf32>'"
fi
if run_item f32-payload-two-bytes; then
  # Constant interning and section alignment keep the total file size here;
  # the reader, rather than the outer length, checks the lane's two bytes.
  numeric_writer_mutant f32-payload-two-bytes flash_attn_bf16 same-size \
    "error at offset 3: failed to validate buffer size and format"
fi

if run_item f16-tag-as-i16; then
  numeric_writer_mutant f16-tag-as-i16 f16_ops same-size \
    "'cuda_tile.addf' op operand #0 must be tile of f16 or bf16 or f32 or f64 values, but got '!cuda_tile.tile<128xi16>'"
fi
if run_item f16-payload-one-byte; then
  # Section alignment absorbs the missing byte; the reader checks the blob.
  numeric_writer_mutant f16-payload-one-byte matmul_f16 same-size \
    "error at offset 2: failed to validate buffer size and format"
fi
if run_item i1-tag-as-i8; then
  numeric_writer_mutant i1-tag-as-i8 interleave same-size \
    "'cuda_tile.cmpi' op result #0 must be tile of i1 values, but got '!cuda_tile.tile<128xi8>'"
fi
if run_item i1-payload-three-bytes; then
  numeric_writer_mutant i1-payload-three-bytes bitwise_mask file-shorter \
    "error at offset 4: i1 dense attribute payload size 3 is not a recognized encoding for 128 elements"
fi

_item_tick ""
shard_report "${#items[@]}"
echo "tile golden ok"
