#!/usr/bin/env bash
# Layer 2 of docs/tile-backend-design.md 6.2: the vadd kernels (f64 and
# bf16) on this machine's GPU against the fake device, bit for bit, and the
# ledger that says it was done (6.4, decision D4).
#
#   ./scripts/tile-gpu-diff/run.sh            # run, and append a ledger line
#   ./scripts/tile-gpu-diff/run.sh --dry      # run, append nothing
#   ./scripts/tile-gpu-diff/run.sh --check    # the CI gate: no GPU, no tileiras
#   ./scripts/tile-gpu-diff/run.sh --toolchain scripts/tile-golden/toolchain-sm100.txt
#
# ONE LEDGER PER MACHINE, and `--toolchain` is how a second machine gets one
# (knife TA, docs 6.17). The default is scripts/tile-golden/toolchain.txt and
# scripts/tile-gpu-diff/ledger.txt, which are this machine's RTX 3080 and the
# only pair `--check` and therefore CI reads. `--toolchain <file>` names
# another toolchain file in scripts/tile-golden and appends to the ledger
# whose name follows from it (`toolchain-sm100.txt` -> `ledger-sm100.txt`);
# the file carries that machine's driver and gpu-name, and everything else
# about the run is the same script. The two remote ledgers are
# recorded that way and no gate reads them: what they buy is the layer-2
# rows the fp8, fp4 and block-scaled kernels could never reach on an Ampere
# card, and they buy it as a record in the tree rather than as a claim.
#
# The run:
#
#   assemble  scripts/tile-golden's recorded bytecode goldens (vadd,
#             vadd_bf16, vadd_f32 and the rest named below) through the pinned
#             tileiras into cubins for toolchain.txt's gpu-name. install-tileiras.sh
#             installs the pin under $TILEIRAS_DIR (default
#             ~/.cache/dawn-tileiras) unless $TILEIRAS names a binary.
#             Every kernel uses default O3 with tileiras 13.5.37, which
#             fixes #558. Dawn still writes bytecode 13.4.
#   jvm       vadd_diff.dawn on the JVM stops at the first operation with
#             `gpu.unsupported_backend`: the JVM has no device runtime and
#             says so by construction rather than by a LinkageError.
#   native    vadd_diff.dawn built natively runs four f64, three bf16 and
#             three f32 input sets (the f32 ones through vadd_f32, the
#             first f32 buffers a device here was handed), mask_diff.dawn the six boundary kernels of
#             knife 7a (each with an output buffer longer than its answer, so
#             that what the mask keeps is compared too), red_diff.dawn the
#             thirteen reduction and transcendental kernels of knife 7b,
#             mm_diff.dawn the seven two-dimensional kernels of knife 8,
#             stride_diff.dawn the nine strided kernels of knife 9,
#             int_diff.dawn the four integer kernels of knife 10 (the first
#             over i32 buffers, and the first family that is exact tier by
#             algebra rather than by a chosen corpus) and wide_diff.dawn the
#             eight wide kernels of knife 11 (the first with more than one
#             output buffer, the first that write a buffer they read, and the
#             first over f16, i8 and u8) and gath_diff.dawn the four gather
#             and scatter kernels of knife 12 (the first whose ADDRESSES are
#             computed rather than recorded, two of them out of a buffer) and
#             scan_diff.dawn the six scan kernels of knife 13 (the first
#             whose region bodies need not commute, and the first family
#             whose float tier is decided by a measurement of the device's
#             fold order rather than by a chosen corpus) and atom_diff.dawn
#             the two atomic kernels of knife 14 (the first in which two
#             lanes may name ONE element, which every scatter here is
#             forbidden to do) and erf_diff.dawn the two error function
#             kernels of knife 15 and trig_diff.dawn the two trigonometric
#             kernels of knife T1 (the seven operations of the frozen
#             table's trigonometric corner, plus leetgpu 61, which computes
#             none of them and is therefore that family's kernel-level
#             control) and dtype_diff.dawn the three element format kernels
#             of knife T3 that a device this tree can reach will run (i16,
#             i64 and tf32; the three fp8 formats are not here, because
#             tileiras refuses them at sm_86 and at sm_89 and this machine
#             is sm_86) and arch_diff.dawn the six kernels no cubin of which
#             this machine can load AT ALL (knife TA: the fp8 and fp4
#             conversions, the block-scaled matrix product and the bf16
#             atomic reduction, each with a measured `--gpu-name` floor;
#             this is the only family whose SIZE depends on the machine, and
#             on a ledger below every floor it runs nothing and says in the
#             ledger line which kernels it did not run) and loop_diff.dawn
#             the four kernels of knife T5
#             (the first whose TRIP COUNT is data: two of them iterate
#             until a value they computed says stop, one stops before its
#             first step, and the fourth computes the first one's answer
#             with a `for` over a host constant and is the family's
#             kernel-level control) and knife T17's fifth, whose blocks
#             leave the loop and the kernel at once by `return` and
#             whose missing store after the loop is the measurement, and assert_diff.dawn the six debugging
#             kernels of knife T6 in THREE processes (the three `assume`
#             predicates and the assertion that holds in one; the assertion
#             that FIRES alone, because a fired assertion poisons the
#             context for the whole process; and `print_tko` alone, because
#             the bytes it puts on standard output are the judgement --
#             that program writes its own transcript to standard ERROR so
#             that standard output belongs to the device) and hint_diff.dawn
#             the two `optimization_hints` kernels of knife T15 with `vadd`
#             beside them as the family's kernel-level control (the first
#             family whose judgement is an equality between KERNELS: a hint
#             does not change what a kernel computes, so the question is
#             whether the hinted kernels answer the unhinted one's bytes)
#             and alloca_diff.dawn the two automatic-allocation kernels of
#             knife T10 with a kernel-level control beside them (the other
#             opcode that knife adds, `mmaf_scaled`, takes only fp8 and fp4
#             operands and is refused below sm_100, so no program here can
#             launch it)
#             and view_diff.dawn the five view kernels of knife T11 (and,
#             since knife T18, three copies that promise `inbounds`) with
#             `transpose_tail` beside them as the family's kernel-level
#             control (the first family whose subject is a second way to
#             ADDRESS memory: three of its kernels are knife 9's strided
#             ones written through `tensor_view` and `partition_view` and
#             are held to the same host references, so the judgement is
#             that two ways of computing an address answer the same bits)
#             and scalar_diff.dawn the four scalar-parameter kernels of tileir
#             0.12.0 (one cubin per kernel launched on several values of its
#             by-value f32, i32, f64 and i64 parameters, three of them with
#             garbage in the upper half of the argument word) and
#             dyn_diff.dawn the three dynamic-dimension kernels of
#             knife T12 with `view_transpose` beside them (the first family
#             whose unit of comparison is a KERNEL AND A SHAPE: the tensors
#             these read have no extent in the program, so each cubin is
#             launched twice on two different tensors, and the static
#             spelling of one of them runs in the same process so that the
#             two can be compared to each other rather than each to a
#             reference)
#             and gsview_diff.dawn the five kernels of the view family's
#             REMAINDER (knife T13) with `conv1d` beside them as the
#             family's kernel-level control: a strided view whose traversal
#             need not be its tile, a gather/scatter view whose index at
#             `sparse_dim` is a tile of row numbers, and
#             `atomic_red_view_tko` in all nine of its modes, which is the
#             first memory operation here that answers nothing at all
#             and seq_diff.dawn the eleven multi-launch
#             problems of knives 16 and 17 (the first whose unit of
#             comparison is a SEQUENCE of launches over shared device buffers
#             rather than a kernel: one allocation, one upload, up to sixteen
#             launches, one download, one verdict, and intermediates that
#             never leave the device),
#             under `with_gpu_real` and `with_gpu_fake` and prints a transcript
#             (its header says the format). The last line is the verdict:
#             `pass` (every set bit-identical), `blocked:<kind>@<stage>`
#             (the driver refused at that stage, the same way in every set;
#             on a driver older than the cubin's CUDA generation the runtime
#             refuses the module itself with gpu.driver_too_old, since such
#             a driver's loader answers INVALID_IMAGE or crashes depending on
#             the heap layout) or `fail` (the device answered and the numbers
#             differ, or the memory round trip did).
#
#   Every device program above and below runs under `device`, which is
#   `timeout` and nothing else. Knife T5 is why: a `loop` whose exit
#   condition never holds does not fail, it runs forever, and a kernel that
#   runs forever holds the GPU until something kills the process (the
#   driver's watchdog does not fire on a headless device). No corpus here
#   can reach that -- every loop mutant below is built so that reading the
#   condition backwards makes the loop stop SOONER, and run.sh's comments
#   say so kernel by kernel -- but "no corpus can" is an argument and this
#   is a machine. A program killed at DEVICE_TIMEOUT seconds (300 by
#   default) is reported as `launch:timeout` and stops the run; it is never
#   a verdict a mutant can be satisfied by.
#
#   mutant    one rule removed from a copy of std/gpu.dawn's real handler,
#             the program rebuilt against that copy, and the verdict
#             required to move. Knife 16's four are the exception and are
#             not files at all: what they change is the launch SEQUENCE,
#             which seq_diff.dawn carries as data, so they are applied
#             in-process to the real device while the fake device keeps
#             answering the honest sequence. Their red sets are held by
#             name and by count where the seq family runs, below:
#
#     download-short   the handler asks the device for n-1 f64 elements (eight bytes fewer) ->
#                      every f64 set's round trip differs, verdict `fail`.
#                      A handler-layer claim, so it is required on every
#                      driver, blocked or not: the memory path is the part
#                      a pre-r580 driver can already run.
#     pack-truncates   the bf16 packer stops rounding and lets
#                      narrow.bf16_bits truncate the Float instead -> every
#                      bf16 set's round trip differs (each set carries
#                      Floats off the grid on purpose), verdict `fail`.
#                      The same layer as download-short, so required on
#                      every driver; the device never sees the difference
#                      between a truncated and a rounded operand as such,
#                      only the fake device does.
#     f32-pack-truncates
#                      the same mistake in the f32 packer: narrow.f32_bits
#                      truncates the Float instead of rounding it -> every
#                      f32 set's round trip differs (each carries Floats off
#                      the binary32 grid), the f64 and bf16 sets do not,
#                      verdict `fail`. Required on every driver, for
#                      pack-truncates' reason.
#     mask-all-true    the package's lowering answers an all-true mask
#                      instead of the comparison -> layers 0 and 1 move but
#                      stay legal (an all-true mask is a mask), and on the
#                      device every boundary kernel writes the lanes past the
#                      end of its vector, so the sentinel in the output
#                      buffer's tail is gone and all six say differ:result.
#                      A launch-layer claim, so SKIP where the clean run is
#                      blocked, for grid-zero's reason
#     grid-y-ignored   the C runtime's cuLaunchKernel forces gridDimY to 1
#                      -> layers 0 and 1 cannot see it at all (a grid is not
#                      in the bytecode) and neither can any earlier program
#                      here (every kernel before knife 8 has a
#                      one-dimensional grid), while on the device the four
#                      kernels with a second grid axis leave the sentinel
#                      where the blocks nobody launched should have written
#     assert-condition-inverted
#                      the kernel source's one assertion condition is
#                      inverted, and `assert_guard` is instantiated at two
#                      limits the corpus is entirely under and entirely
#                      over -> the launch that held now fails and the
#                      launch that failed now holds. BOTH directions are in
#                      the red set: a gate that only knew how to notice a
#                      failing launch would be satisfied by a kernel that
#                      always fires. The three `assume` kernels do not go
#                      through the anchor and must not move
#     print-format-wrong
#                      the package hands `print_tko` its operands
#                      backwards -> the buffer is untouched, the program's
#                      own verdict is still `pass`, and the only thing that
#                      moves is the line on standard output. It is the one
#                      mutant here that no buffer comparison can see
#     global-initializer-reversed
#                      the Global section carries a global's initializer
#                      back to front -> same length, same type, and
#                      `tileiras` has nothing to object to, because a table
#                      is a table. Only the device says global_table
#                      answers the mirror of what the host declared;
#                      global_scratch's all-zero global is unmoved and
#                      global_ctl has no global at all
#     get-global-wrong-symbol
#                      every `get_global` names the module's FIRST global
#                      whatever it was asked for -> the bytes are the same
#                      length, `tileiras` accepts it (naming a declared
#                      symbol twice is legal), and only the device says
#                      global_table's second segment is its first
#     module-reloaded-per-launch
#                      the real handler stops keeping the module it loaded
#                      and loads the cubin again for every launch -> NO
#                      BYTE MOVES, because nothing in a Tile IR file says
#                      how long a module lives, and global_scratch's second
#                      launch starts from the initializer again. It is the
#                      second mutant here that the bytes cannot see
#                      (grid-y-ignored is the first)
# ONE THING THAT IS NOT A MUTANT HERE, and is named rather than left out.
# `visibility-private-written-as-public` (the writer's SymbolVisibility enum
# forced to `public`) has NO RED SET on this device, so it is not in the list
# above and must not be: a mutant whose green carries no information is a
# green this directory would have to explain every time it was read.
# scripts/tile-golden owns it instead, where it does have one -- the cubin's
# `@hidden` binding moves from LOCAL to GLOBAL and the symbol check reds.
# Knife TG measured what the device does with that difference and the answer
# is nothing (docs/tile-backend-design.md 6.13): `cuModuleGetGlobal` answers
# a LOCAL global exactly as it answers a GLOBAL one, and `cuLinkComplete`,
# where a duplicate public symbol would have been the other judgement,
# refuses every cubin on this driver whether one or two and whether from
# `tileiras` or from `ptxas`. sym_diff's own transcript is the standing
# record of the first half, and it runs on every pass.
#
#     mma-acc-not-carried
#                      the GEMM's K loop starts from a fresh zero tile each
#                      iteration instead of carrying its accumulator ->
#                      layer 0 moves and tileiras accepts the result (it is
#                      a legal kernel), and only the device says matmul
#                      answers the last K slice rather than the product
#     stride-row-major-swapped
#                      the transpose writes with the two stride dimensions
#                      of its OUTPUT layout swapped (the extents of the
#                      input, not of the output) -> layer 0 moves, layer 1
#                      accepts it, and only the device says the values land
#                      in the wrong place. On a SQUARE matrix the two
#                      expressions are the same list and the mutant is not
#                      even a change, which is why stride_diff's matrix is
#                      100 by 60
#     ladder-strides-reversed
#                      the package's LOWERING takes each dimension's stride
#                      from the opposite dimension, so every rank-2 layout
#                      in a kernel is swapped at once -> six of the nine
#                      kernels' bytes move, tileiras accepts all six, and
#                      exactly ONE goes red on the device: reversing every
#                      layout together is a relabelling of the tile's own
#                      axes, which cancels on a square tile.
#                      depthwise_conv1d's tile is 4 by 32 and cannot hide
#                      behind it. Recorded because the surprise is the
#                      evidence: a stride swap in the lowering is invisible
#                      wherever the tile is square
#     halo-one-lane-short
#                      the gaussian blur's tap bound stops one lane early,
#                      so a neighbour at the far edge of the image counts as
#                      padding -> layer 0 moves, layer 1 accepts it (a mask
#                      is a mask) and the device answers a blurred image
#                      that is wrong along two of its four edges.
#                      gaussian_blur is the only kernel with a halo, so the
#                      other eight are the control
#     shri-always-logical
#                      the WRITER gives `shri` the unsigned signedness, so
#                      every arithmetic right shift becomes a logical one ->
#                      layer 0 cannot see it at all (the renderer has its own
#                      table and still prints `signed`), the bytes of the two
#                      kernels that shift right arithmetically move, tileiras
#                      accepts both (a signedness is a signedness), and on the
#                      device exactly those two answer differently. The
#                      corpus is half the claim: the two shifts agree on
#                      every non-negative operand, so int_diff's data spans
#                      the whole i32 range
#     exti-sign-extends
#                      the writer gives `exti` the signed signedness, so a
#                      comparison mask widens to 0 and -1 rather than 0 and 1
#                      -> layer 0 is blind again (the renderer prints
#                      `unsigned` from its own table), the bytes of the two
#                      kernels that widen a mask move, tileiras accepts both,
#                      and on the device `count_eq` answers the negated count
#                      while `int_ops`'s parity term becomes -1. The other two
#                      widen nothing and are the control.
#                      Its sibling `ftoi-rounds-instead-of-truncates` is NOT
#                      here: it is refused at layer 1 (scripts/tile-golden's
#                      mutant list), because `nearest_int_to_zero` is the one
#                      integer rounding mode the dialect accepts and tileiras
#                      says so. Measured, not assumed
#     inplace-writes-copy
#                      the fake device applies a reference's write-back to a
#                      handle NOBODY HAS instead of the argument position the
#                      reference named -> layers 0 and 1 are blind by
#                      construction (std/gpu emits no Tile IR; not one
#                      golden byte moves) and every one of the eight wide
#                      kernels differs, because its answer now lands where
#                      nothing reads it. The two IN-PLACE kernels are where
#                      the mistake is legible rather than merely fatal:
#                      `reverse` and `invert` read back the buffer they were
#                      given, so under the mutant that buffer still holds the
#                      CORPUS, while the six others read back a buffer that
#                      still holds the sentinel. The gate checks both
#                      readings
#     f16-rounds-like-bf16
#                      the f16 packer rounds with `narrow.round_bf16` before
#                      laying down the binary16 pattern, which is the mistake
#                      of copying `pack_bf16` and changing only the codec ->
#                      layer 0 and layer 1 are blind again, and on the device
#                      exactly ONE of the eight goes red. The corpus is the
#                      whole of the difference: bf16 and f16 agree on every
#                      value with eight significand bits, so `dot_f16`'s
#                      small integers and the two GEMMs' multiples of a half
#                      pack identically under both roundings even though all
#                      three upload f16 buffers. Only `f16_ops`, whose corpus
#                      is deliberately off the bf16 grid, can see it. Three
#                      f16 kernels as the control and a fourth that reds is a
#                      stronger statement than four that red
#     u8-reads-signed  the u8 reader (`decode_floats`'s u8 arm) sign-extends,
#                      so an octet above 127 comes back negative -> layers 0
#                      and 1 blind, and `invert` alone reds: it is the only
#                      kernel here over an 8-bit buffer, and its corpus spans
#                      the WHOLE octet range on purpose. A corpus of the low
#                      half would forgive this entirely, which is the same
#                      shape as knife 10's shri-always-logical
#     gather-mask-dropped
#                      the package's `gather_masked` stops passing the mask
#                      and the padding value, so every gather reads every
#                      lane -> layer 0 moves and layer 1 accepts it (a load
#                      without a mask is a load), and only the device says
#                      that `token_embed`'s eleven out-of-range ids read the
#                      table instead of the miss value. It answers a WRONG
#                      NUMBER rather than faulting because the kernel clamps
#                      the address as well as masking the lane, which is
#                      what makes this a layer-2 mutant at all. The other
#                      three kernels gather nothing and are the control, in
#                      the bytes and on the device both
#     scatter-unpermuted
#                      `scatter_perm`'s kernel writes at the LANE index
#                      instead of at the destination it read out of a buffer
#                      -> layer 0 moves, layer 1 accepts it (one index tile
#                      is as legal as another), and the device says 255 of
#                      264 lanes hold the wrong value. The permutation is
#                      the whole of what the kernel does and nothing below
#                      the device knows it
#     rank-scatter-in-lane-order
#                      `sort_rank` stores its values contiguously instead of
#                      scattering them at the ranks it computed -> the ranks
#                      are still computed and still correct, and only the
#                      device says the answer is the input. The scatter is
#                      what turns a rank into a sort
#     scan-reverse-ignored
#                      the writer pins a scan's `reverse` attribute to
#                      false -> layer 0 is blind (the renderer prints the
#                      record's own `reverse=true`) and layer 1 accepts it,
#                      and on the device `gae` alone answers a forward
#                      prefix where leetgpu 110 wants a backward one. It is
#                      also the only kernel whose BYTES move, so the other
#                      six are the control twice over
#     exclusive-scan-as-inclusive
#                      `compact` scatters at the inclusive count of kept
#                      lanes instead of the exclusive one -> every value
#                      lands one place late and element 0 is never written.
#                      The dialect's scan is inclusive and has no attribute
#                      to make it exclusive, so subtracting the lane's own
#                      element is the only spelling and getting it wrong is
#                      a legal kernel. `seg_scan` takes the same step in
#                      floats through a different expression and is the
#                      control
#     atomic-as-plain-store
#                      the package's `atomic_add_masked` stops issuing an
#                      atomic and issues a gather, an addi and a scatter
#                      instead, which is what the operation would be if the
#                      lanes never collided -> layer 0 moves and layer 1
#                      accepts it (a load and a store are a load and a
#                      store), and on the device the histogram loses every
#                      increment but one per bin per block. `cas_swap` does
#                      not use the surface and is the control in the bytes
#                      as well as on the device.
#                      Its CORPUS is the other half of the claim and is
#                      checked as one: the same mutant is run a second time
#                      with atom_diff's `--corpus unique`, one lane a bin
#                      and no bin twice, where it must stay GREEN. Without
#                      that second run "the mutant reds" would not say
#                      whether the atomic or the corpus did the work
#     cas-compare-ignored
#                      `cas_swap` hands the compare-and-swap the value it is
#                      about to write as the value it expects to find, so
#                      the comparison can never decide anything -> layer 0
#                      moves, layer 1 accepts it (one i32 tile is as legal
#                      as another) and only the device says that the 34
#                      slots that should have taken a new value kept the
#                      old one. The histogram is the control and its bytes
#                      do not move
#     erf-tanh-approx  the package's `erf` stops running Abramowitz-Stegun
#                      7.1.26 and runs the tanh formula PyTorch calls
#                      `gelu(approximate="tanh")` instead -> layer 0 moves
#                      and layer 1 accepts it (a `tanh` is as legal as an
#                      `exp`), and on the device both kernels are out by
#                      about 3.6e-4, which is 36 times the `atol = 1e-5`
#                      they are compared under. This one exists to show the
#                      TIER IS NOT LOOSE: a tolerance that forgave it would
#                      forgive an approximation nobody chose
#     erf-sign-not-flipped
#                      the package's `erf` drops the odd symmetry and
#                      answers `erf(|x|)` -> layer 0 moves, layer 1 accepts
#                      it (the `select` and its compare simply are not
#                      there) and on the device every negative lane has the
#                      wrong sign.
#                      Its CORPUS is the other half of the claim and is
#                      checked as one, the way atomic-as-plain-store's is:
#                      the same mutant is run again with erf_diff's
#                      `--corpus positive`, every lane non-negative, where
#                      it must stay GREEN. The tanh mutant is run against
#                      that corpus too and must still RED, which is what
#                      separates "the corpus caught it" from "anything
#                      would have"
#     loop-break-condition-inverted
#                      the recording handler puts the loop's `break` in the
#                      `if`'s ELSE branch and the empty `yield` in its
#                      THEN, so the loop stops on the negation of the
#                      condition its body computed -> layer 0 moves (the
#                      .mlir shows the two branches exchanged) and
#                      `tileiras` accepts it, because a loop that stops
#                      somewhere else is a legal loop. Only the device says
#                      the three kernels with a `loop` answer something
#                      else. It is the one mutant here that could HANG a
#                      device, and it does not: each of the three is built
#                      so that the negated condition is true within one
#                      iteration (loop_count and loop_until stop on their
#                      first test, loop_none on its second, because its
#                      single step takes the tile over the threshold, and
#                      loop_return's blocks break or return on their first
#                      iteration), and loop_bound, which has no loop, is
#                      the control
#     loop-return-dropped
#                      the recording handler writes the early exit's `if`
#                      with an empty `yield` where its `return` belongs, so
#                      no block leaves early (knife T17) -> layer 0 moves,
#                      `tileiras` accepts it (an `if` that does nothing is
#                      legal), and on the device loop_return's three
#                      returning blocks run to their RETURN_LIMIT-th
#                      iteration and store after the loop. The other four
#                      loop kernels have no `return` and are its control
#     grid-zero        the handler launches over 0 tile blocks -> the
#                      driver refuses the launch (CUDA_ERROR_INVALID_VALUE)
#                      and the verdict is not `pass`. A launch-layer claim:
#                      required when the clean run passed, and reported as
#                      SKIP, not PASS, on a driver whose clean run is
#                      blocked before the launch, because there the mutant
#                      and the clean run are indistinguishable.
#   ledger    one line appended to the ledger the toolchain file names:
#               <commit> <date> <driver> <tileiras> <gpu-name> <result> # inputs=<12 hex> ...
#             commit is HEAD (12 hex; refused when the tile paths have
#             uncommitted changes, since the line would name a tree that was
#             not run), driver is nvidia-smi's, and result is the verdict.
#             inputs= is the digest of the tile inputs at HEAD (inputs.py),
#             which is what --check keys the line by; the commit stays as
#             provenance only.
#             Refused unless the toolchain file's `driver` line already says
#             the driver nvidia-smi reports and its `gpu-name` line already
#             says what nvidia-smi's compute_cap makes of the card. These
#             exact device values are independent of the assembler and
#             bytecode versions (6.3); the new ledger row records the run.
#
# --check, the gate the `tile` job runs on every push (docs 6.4):
#
#   the last ledger line parses; its `inputs=` digest equals the digest
#   inputs.py computes at HEAD (a line written before 2026-09-24 has none,
#   and is held to the old rule instead: its commit exists and is an ancestor
#   of HEAD, with no tile path changed since); its date is a day that has happened; its result is `pass` or
#   `blocked:...` (a recorded `fail` may sit in the history but not at the
#   end); no tile path changed between that commit and HEAD, where the tile
#   paths are packages/tileir, std/gpu.dawn, std/narrow.dawn (the bf16
#   reference the fake device rounds with), scripts/tile-golden,
#   scripts/tile-gpu-diff minus EVERY ledger in it (this gate's own and the
#   remote ledger-sm*.txt alike: a line appended to another machine's
#   record is not a change to what this machine ran), and the GPU section of
#   runtime/c/dawn_rt.c (between its DAWN_RT_GPU_BEGIN / END markers; the
#   rest of the runtime is not a tile path); and toolchain.txt's driver
#   line is the ledger's. It proves that somebody ran this script on a
#   machine with a driver at this tree, and what the driver said. It does
#   not prove the GPU answer reached CI: `blocked` is an allowed state,
#   because the honest record of a machine whose driver cannot load the
#   cubin is worth more than no record. What it refuses is silence.
# shellcheck disable=SC2016  # the mutant anchors are Dawn source, quoted verbatim on purpose
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/tile-gpu-diff"
# shellcheck source=scripts/tile-gpu-diff/fold_verdict.sh
. "$here/fold_verdict.sh"
golden="$root/scripts/tile-golden"
default_ledger="$here/ledger.txt"
default_toolchain="$golden/toolchain.txt"
ledger="$default_ledger"
toolchain="$default_toolchain"
cc_bin="${CC:-cc}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

usage() {
  echo "usage: run.sh [--dry | --check] [--toolchain <scripts/tile-golden/toolchain*.txt>]" >&2
  exit 2
}

mode=run
append=yes
chosen=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) mode=check ;;
    --dry) append=no ;;
    --toolchain) shift; [ $# -gt 0 ] || usage; chosen="$1" ;;
    --toolchain=*) chosen="${1#--toolchain=}" ;;
    *) usage ;;
  esac
  shift
done

# The toolchain file names the ledger, and the two names are held together
# here rather than passed separately: a run that read one machine's driver
# and wrote another machine's ledger would be a lie no reader could catch.
if [ -n "$chosen" ]; then
  if [ "$mode" = check ]; then
    fail "--check reads scripts/tile-golden/toolchain.txt and scripts/tile-gpu-diff/ledger.txt only: it is the CI gate, and CI has one machine"
  fi
  if [ -f "$chosen" ]; then
    toolchain="$(cd "$(dirname "$chosen")" && pwd)/$(basename "$chosen")"
  elif [ -f "$root/$chosen" ]; then
    toolchain="$(cd "$(dirname "$root/$chosen")" && pwd)/$(basename "$chosen")"
  else
    fail "no such toolchain file: $chosen"
  fi
  [ "$(dirname "$toolchain")" = "$golden" ] ||
    fail "a toolchain file lives in scripts/tile-golden, and $chosen does not"
  case "$(basename "$toolchain")" in
    toolchain.txt) ledger="$default_ledger" ;;
    toolchain-*.txt) ledger="$here/ledger-${toolchain##*/toolchain-}" ;;
    *) fail "a toolchain file is named toolchain.txt or toolchain-<machine>.txt, and $chosen is neither" ;;
  esac
  [ -f "$ledger" ] ||
    fail "$(basename "$toolchain") names the ledger $(basename "$ledger"), which does not exist. Create it with its header first: a ledger is a file somebody wrote down, not one a script invents"
fi

# ---------------------------------------------------------------- --check

if [ "$mode" = check ]; then
  cd "$root"
  python3 - "$ledger" "$toolchain" <<'PY'
import datetime
import pathlib
import re
import subprocess
import sys

ledger, toolchain = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
# Every ledger is excluded and not only this gate's own: the remote
# ledger-sm100.txt and ledger-sm90.txt are records of other machines, and a
# line appended to one of them is not a change to what this machine ran.
TILE_PATHS = ["packages/tileir", "packages/tileref", "std/gpu.dawn", "std/narrow.dawn", "scripts/tile-golden",
              "scripts/tile-gpu-diff", ":(exclude)scripts/tile-gpu-diff/ledger.txt",
              ":(exclude)scripts/tile-gpu-diff/ledger-*.txt"]
BEGIN, END = "=== DAWN_RT_GPU_BEGIN ===", "=== DAWN_RT_GPU_END ==="
problems = []


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True)


def gpu_section(rev):
    r = git("show", f"{rev}:runtime/c/dawn_rt.c")
    if r.returncode != 0:
        return None
    text = r.stdout
    if BEGIN not in text or END not in text:
        return None
    return text[text.index(BEGIN):text.index(END)]


lines = [ln for ln in ledger.read_text().splitlines() if ln.strip() and not ln.lstrip().startswith("#")]
if not lines:
    print("FAIL: scripts/tile-gpu-diff/ledger.txt has no entry. Run scripts/tile-gpu-diff/run.sh on a "
          "machine with a driver and commit the line it appends; a blocked run counts, silence does not.")
    sys.exit(1)
last = lines[-1].split("#", 1)[0].split()
note = lines[-1].split("#", 1)[1] if "#" in lines[-1] else ""
m_inputs = re.search(r"\binputs=([0-9a-f]{12})\b", note)
if len(last) != 6:
    print(f"FAIL: the last ledger line has {len(last)} fields, not 6: {lines[-1]!r}")
    sys.exit(1)
commit, date, driver, tileiras, gpu, result = last

# Keyed by content since 2026-09-24: main is linear and pull requests are
# rebase-merged, which rewrites every SHA on the branch, so the recorded
# commit can never be an ancestor of what lands. The digest of the tile
# inputs answers the real question -- was this exact input run on a device --
# on any history. A line written before then has no digest and keeps the old
# commit rule below.
sys.path.insert(0, str(pathlib.Path("scripts/tile-gpu-diff").resolve()))
import inputs as tile_inputs

if m_inputs:
    recorded, now_digest = m_inputs.group(1), tile_inputs.digest("HEAD")
    if recorded != now_digest:
        problems.append(f"the tile input digest at HEAD is {now_digest} and the ledger's last line "
                        f"records {recorded}: tile paths changed since that run. Re-run "
                        f"scripts/tile-gpu-diff/run.sh and commit the line it appends")
elif not re.fullmatch(r"[0-9a-f]{7,40}", commit):
    problems.append(f"commit {commit!r} is not a hex id")
elif git("cat-file", "-e", f"{commit}^{{commit}}").returncode != 0:
    problems.append(f"commit {commit} is not in this repository (a shallow checkout cannot run this gate; "
                    f"fetch-depth: 0)")
elif git("merge-base", "--is-ancestor", commit, "HEAD").returncode != 0:
    problems.append(f"commit {commit} is not an ancestor of HEAD: the ledger names a tree this history "
                    f"does not contain")
else:
    r = git("diff", "--name-only", commit, "HEAD", "--", *TILE_PATHS)
    changed = [p for p in r.stdout.split("\n") if p]
    before, now = gpu_section(commit), gpu_section("HEAD")
    if now is None:
        changed.append("runtime/c/dawn_rt.c (the GPU section markers are missing at HEAD)")
    elif before != now:
        changed.append("runtime/c/dawn_rt.c (GPU section)")
    if changed:
        problems.append("tile paths changed since the ledger's commit " + commit + " and nobody re-ran "
                        "scripts/tile-gpu-diff/run.sh: " + ", ".join(changed))

try:
    when = datetime.date.fromisoformat(date)
    if when > datetime.datetime.now(datetime.timezone.utc).date() + datetime.timedelta(days=1):
        problems.append(f"date {date} has not happened")
except ValueError:
    problems.append(f"date {date!r} is not YYYY-MM-DD")

if result == "fail":
    problems.append("the last ledger line records `fail`: the device answered and disagreed with the fake "
                    "device. Fix it and run again; a red run may stay in the history but not at the end")
elif result != "pass" and not re.fullmatch(r"blocked:[A-Za-z_.0-9]+@[a-z]+", result):
    problems.append(f"result {result!r} is neither `pass` nor `blocked:<kind>@<stage>`")

tc = dict(ln.split(None, 1) for ln in toolchain.read_text().splitlines()
          if ln.strip() and not ln.startswith("#") and len(ln.split(None, 1)) == 2)
if tc.get("driver", "").strip() != driver:
    problems.append(f"toolchain.txt says driver {tc.get('driver', '?').strip()} and the ledger's last line "
                    f"says {driver}: the recorded device must match its exact toolchain identity (docs 6.3)")
if tc.get("tileiras", "").strip() != tileiras:
    problems.append(f"toolchain.txt pins tileiras {tc.get('tileiras', '?').strip()} and the ledger's last "
                    f"line was assembled with {tileiras}")

if problems:
    for p in problems:
        print("FAIL: " + p)
    sys.exit(1)
if m_inputs:
    print(f"PASS  ledger: inputs {m_inputs.group(1)} ({commit}, {date}, driver {driver}, tileiras {tileiras}, "
          f"{gpu}) is the tile input digest at HEAD; result {result}")
else:
    print(f"PASS  ledger: {commit} ({date}, driver {driver}, tileiras {tileiras}, {gpu}) is an ancestor of HEAD "
          f"with no tile path changed since; result {result}")
PY
  exit $?
fi

# ---------------------------------------------------------------- the run

work="$(mktemp -d)"
# Keep the named narrow-format evidence on failure as well as success.
finish() {
  if [ -n "${SCALED_EVIDENCE:-}" ]; then
    mkdir -p "$SCALED_EVIDENCE"
    find "$work" -maxdepth 1 -type f \( -name '*scaled*' -o -name 'arch.out' -o -name 'arch.err' \) \
      -exec cp {} "$SCALED_EVIDENCE/" \;
    if [ -d "$work/scaled-matrix" ]; then cp -r "$work/scaled-matrix" "$SCALED_EVIDENCE/"; fi
    (cd "$SCALED_EVIDENCE" && find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) > "$SCALED_EVIDENCE/SHA256SUMS"
  fi
  if [ -n "${NARROW_EVIDENCE:-}" ]; then
    mkdir -p "$NARROW_EVIDENCE"
    find "$work" -maxdepth 1 -type f \( -name '*.out' -o -name '*.err' -o -name '*e5m2*' -o -name '*e8m0*' -o -name 'oracle-*' -o -name '*narrow*' \) \
      -exec cp {} "$NARROW_EVIDENCE/" \;
    (cd "$NARROW_EVIDENCE" && sha256sum ./*) > "$work/narrow-sha256.txt"
    cp "$work/narrow-sha256.txt" "$NARROW_EVIDENCE/SHA256SUMS"
  fi
  rm -rf "$work"
}
trap finish EXIT
cd "$root"

toolchain_value() { # key
  awk -v k="$1" '$1 == k { print $2; exit }' "$toolchain"
}
want_tileiras="$(toolchain_value tileiras)"
gpu_name="$(toolchain_value gpu-name)"
pinned_driver="$(toolchain_value driver)"
if [ -z "$want_tileiras" ] || [ -z "$gpu_name" ]; then
  fail "$(basename "$toolchain") must name tileiras and gpu-name"
fi

# A second toolchain file carries what its MACHINE is (gpu-name, driver) and
# repeats what the toolchain IS (bytecode, tileiras). The repetition is
# held here rather than trusted: the wheels are pinned in toolchain.txt
# alone, install-tileiras.sh reads that file and no other, so a remote file
# whose tileiras line had drifted would name a version nothing installs.
if [ "$toolchain" != "$default_toolchain" ]; then
  for key in bytecode tileiras; do
    mine="$(awk -v k="$key" '$1 == k { print $2; exit }' "$toolchain")"
    theirs="$(awk -v k="$key" '$1 == k { print $2; exit }' "$default_toolchain")"
    [ "$mine" = "$theirs" ] ||
      fail "$(basename "$toolchain") says $key $mine and toolchain.txt says $theirs: a machine chooses its card, not its toolchain"
  done
  [ -z "$(awk '$1 == "wheel" { print }' "$toolchain")" ] ||
    fail "$(basename "$toolchain") carries a wheel line: the wheels are pinned in toolchain.txt, which is the only file install-tileiras.sh reads"
fi

# The gpu-name is still COPIED from the toolchain file and never guessed --
# it is what the goldens are assembled for, and a machine does not get to
# choose it. What is new (knife TA) is that the copy is now held against the
# card: nvidia-smi's compute_cap is the architecture the driver will load a
# cubin for, and `sm_` plus that number with the dot removed is the name
# tileiras spells it with. On one machine the two could not disagree without
# somebody noticing; with a toolchain file per machine they can, and the way
# they would is a `--toolchain` pointed at the wrong file. That is a run
# whose cubins are for another card and whose ledger line would name this
# one, so it is refused here, before a single kernel is assembled.
#
# THE MAPPING IS NOT A GUESS EITHER, and its edge is why this check earns
# its place: compute_cap 10.3 is sm_103, a real target tileiras knows and a
# different one from sm_100. A check that compared only the major number
# would take a Blackwell variant for the card the goldens were built for.
device_cap="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | sed -n 1p |
  tr -d ' ' || true)"
if [ -n "$device_cap" ]; then
  device_gpu_name="sm_$(printf '%s' "$device_cap" | tr -d '.')"
  [ "$device_gpu_name" = "$gpu_name" ] ||
    fail "$(basename "$toolchain") says gpu-name $gpu_name and nvidia-smi reports compute_cap $device_cap, which is $device_gpu_name: this is another machine's toolchain file"
  echo "      gpu-name: $gpu_name ($(basename "$toolchain")); nvidia-smi compute_cap $device_cap"
else
  echo "      gpu-name: $gpu_name ($(basename "$toolchain")); nvidia-smi has no compute_cap to hold it against"
fi

tileiras="${TILEIRAS:-}"
if [ -z "$tileiras" ]; then
  tileiras="$("$golden/install-tileiras.sh" "${TILEIRAS_DIR:-$HOME/.cache/dawn-tileiras}")"
fi
[ -x "$tileiras" ] || fail "tileiras is not executable: $tileiras"
"$tileiras" --version > "$work/tileiras.version" 2>&1 || fail "tileiras --version failed"
grep -q "V${want_tileiras}\b" "$work/tileiras.version" ||
  { cat "$work/tileiras.version" >&2; fail "tileiras is not the pinned ${want_tileiras} (toolchain.txt)"; }

# All cubins use default O3. Keep the recorded policy explicit in the
# ledger; o0=- means no kernel used the former version-specific workaround.
asm_probe="--gpu-name,$gpu_name o0=-"
echo "      assemble with: tileiras --gpu-name $gpu_name (default O3, tileiras $want_tileiras)"
# The existing producer project also supplies the scaled MMA refusal matrix.
asm_proj="$work/proj-asm"
mkdir -p "$asm_proj/src"
cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
cat > "$asm_proj/dawn.toml" <<TOML
schema = 1
name = "tile_scaled_producer"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
# Recheck the operation's actual assembler refusals on this ledger's target;
# the architecture floor alone cannot witness a refusal. The producer runs
# in one existing project and never changes the recorded goldens.
case "$gpu_name" in
  sm_100|sm_90|sm_86)
    producer_json="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$root/bin/dawn" run "$asm_proj" --)"
    python3 "$golden/scaled-combinations.py" --producer-json "$producer_json" \
      --out "$work/scaled-matrix" --tileiras "$tileiras" --arch "$gpu_name" || fail "scaled MMA target refusals" ;;
esac


# The boundary kernels of knife 7a, in the order mask_diff takes them.
masked=(vadd_tail copy relu leaky_relu clip elemops)

# The reduction, transcendental and region kernels of knife 7b, in the order
# red_diff takes them.
reduced=(reduce_sum softmax dot mse monte_carlo rms_norm silu sigmoid ppo_loss dpo_loss mathops foldif argmax
  agent_step)

# The two-dimensional kernels of knife 8, in the order mm_diff takes them.
# The first three run over a grid with more than one axis.
twod=(matmul batched_matmul transpose layer_norm batch_norm group_norm fused_rms_norm matvec)

# The strided kernels of knife 9, in the order stride_diff takes them. Six
# read or write a rank-2 layout and three are rank-1 ladders, which is the
# split stride-row-major-swapped below is held to.
strided=(transpose_tail conv1d conv2d max_pool interleave rgb_gray jacobi depthwise_conv1d gaussian_blur
  conv3d)

# The integer kernels of knife 10, in the order int_diff takes them. The
# first two reduce over one block; the last two are element-wise over eight.
# Only the last two shift right arithmetically, and only the last converts,
# which is the split the two mutants below are held to.
integers=(count_eq subarray_sum rainbow int_ops subarray_sum2d subarray_sum3d)

# The wide kernels of knife 11, in the order wide_diff takes them. Two are
# in place (reverse, invert), one fills two buffers (sum_diff), four upload
# f16 buffers (f16_ops, dot_f16, matmul_f16, batched_matmul_f16) and one is
# over 8-bit buffers (invert), which are the four splits the mutants below
# are held to.
wide=(sum_diff reverse invert f16_ops dot_f16 matmul_f16 batched_matmul_f16 matmul_i8)

# The gather and scatter kernels of knife 12, in the order gath_diff takes
# them. Only `token_embed` gathers, only `scatter_perm` scatters through a
# mask, and the two rank kernels scatter without one, which is the split the
# three mutants below are held to.
gathered=(token_embed sort_rank merge_rank scatter_perm dequant nearest_idx)

# The scan kernels of knife 13, in the order scan_diff takes them. Only
# `gae` scans in reverse and only `compact` turns an inclusive scan into an
# exclusive one at the point where it matters, which are the two splits the
# mutants below are held to. Two are integer scans and exact tier; the five
# float ones are tolerance tier, because the device does not fold a prefix
# the way a host reference does (measured, see the order probe). `ssm_scan`
# is the only one over a rank-2 tile and the only one with a second grid
# axis.
scanned=(prefix_sum max_subarray seg_scan compact linrec gae ssm_scan)

# The atomic kernels of knife 14, in the order atom_diff takes them. Only
# `histogram` has colliding lanes and only `cas_swap` compares, which are
# the two splits the mutants below are held to.
atomic=(histogram cas_swap)

# The error function kernels of knife 15, in the order erf_diff takes them.
# Both go through the package's `erf` composition, so both mutants below
# move both of them: what separates the two mutants is the CORPUS, not the
# kernel, which is why this family has no kernel-level control and runs
# every mutant twice instead.
erfs=(erf_sweep geglu swiglu_half)

# Of those three, the two that go through the package's `erf` composition
# and the one that does not: knife 18's `swiglu_half` has `geglu`'s shape
# (one buffer, two halves, a gate) and a swish where the gate is, so it is
# the family's kernel-level control -- neither erf mutant may move it, at
# layer 0 or on the device -- and the corpus lines below, which count what
# 7.1.26 sees, are held over `erf_red` and not over all three.
erf_red=(erf_sweep geglu)
erf_green=(swiglu_half)

# The trigonometric kernels of knife T1, in the order trig_diff takes them.
# `trig_sweep` applies each of the seven new operations to the same block of
# lanes and writes each to its own segment of one output buffer, so every
# lane of every operation is its own comparison and nothing is summed.
trigs=(trig_sweep rope)

# `rope` is leetgpu 61 and computes NO trigonometric function: the problem
# hands `cos` and `sin` in as buffers, exactly as leetgpu 93 does. So it
# goes through none of the seven and is this family's KERNEL-LEVEL CONTROL,
# the way `swiglu_half` is the error function family's: no mutant below may
# move it, at layer 0 or on the device.
trig_red=(trig_sweep)
trig_green=(rope)

# The shape, grid, token and pointer kernels of knife T2, in the order
# shape_diff takes them. This is the first family here whose subject is the
# opcode table rather than a leetgpu problem
# (docs/tile-backend-design.md 2.4). Only `shape_ops` carries the three
# shape operations, only `grid_stride` reads the grid's extent, only
# `token_join` joins tokens and only the last two address memory through a
# pointer tile the body built, which is the split the four mutants below
# are held to.
#
# Knife T16 put two 13.4 opcodes in the same family, both exact tier:
# `insert_tile` (`insert`, which calls `extract` on the way, so
# extract-indices-reversed reds it as well as `shape_ops`) and `powi_sweep`
# (`fpowi`, which nothing else here issues and no mutant below may move).
#
# Knife T19 added `token_fences` (the alias fence and the two `gdc_*`
# signals around a store and a load; no mutant below moves it, and the
# claim it carries is the narrow one shape_diff.dawn's header states).
shaped=(shape_ops grid_stride token_join ptr_roundtrip ptr_recast insert_tile powi_sweep token_fences)

# The element format kernels of knife T3, in the order dtype_diff takes
# them. Each is five or two segments of one output buffer, so a lane of one
# operation is its own comparison, and each names a different FORMAT: what
# separates them is the type tag and nothing else.
#
# The knife's other three kernels (dtype_e4m3, dtype_e5m2, dtype_e8m0) are
# not here and cannot be: `tileiras` refuses the three fp8 types at
# --gpu-name sm_86 and at sm_89, so no cubin of them can be loaded on this
# machine's RTX 3080. They stop at layer 1 with a named exemption in
# scripts/tileir-features/types.txt.
#
# Knife T9 put two more in the same family, and they are the sub-byte end
# of it: `dtype_i4` is the format narrower than a byte and `pack_roundtrip`
# is the pair of operations that reach it. Neither has a buffer of its own
# format -- there is no `ptr<i4>` in the dialect at all -- so both take
# ordinary i32 words and the kernel packs and unpacks them. The knife's
# other kernel, dtype_e2m1, is absent for exactly the reason the fp8 ones
# are: `tileiras` refuses the TYPE `f4E2M1FN` at sm_86 and sm_89.
dtypes=(dtype_i16 dtype_i64 dtype_tf32 dtype_i4 pack_roundtrip)

# The bitwise operators, one segment per operator at every supported width.
bitwise_kernels=(bitwise_i8 bitwise_i16 bitwise_i32 bitwise_i64 bitwise_mask)
shift_kernels=(shift_i8 shift_i16 shift_i32 shift_i64)
staged_kernels=(staged_unit staged_value staged_nested staged_one staged_load staged_store staged_for staged_atomic staged_asym staged_effect_nested)

# The tf32 mutant below names one of the five; the others are its
# kernel-level control, and a tag mutant that moved them would be changing
# something other than the tag it names.
dtype_red=(dtype_tf32)
dtype_green=(dtype_i16 dtype_i64 dtype_i4 pack_roundtrip)

# The same two lists for knife T9's writer mutant, which names another
# format: `exti-i4-zero-extends` rewrites the signedness of the widening,
# and dtype_i4 is the only kernel here that widens anything. The
# dtype_writer_mutant function reads dtype_red and dtype_green, so the
# caller assigns them from these before it runs.
i4_red=(dtype_i4)
i4_green=(dtype_i16 dtype_i64 dtype_tf32 pack_roundtrip)

# The architecture-gated kernels of knife TA, in the order arch_diff takes
# them, and the LOWEST --gpu-name tileiras 13.3.36 accepts each one at.
#
# The floors are measured, one --gpu-name at a time, and the measurement
# corrected what knives T3, T9 and T10 had written down. They tried sm_86,
# sm_89 and sm_100 and recorded "sm_86 and sm_89 refuse, sm_100 accepts" for
# all of fp8; the step between was never tried, and it is where two of these
# five change their answer:
#
#   dtype_e4m3         sm_86 rc=5, sm_89 rc=5, sm_90 OK,    sm_100 OK
#   dtype_e5m2         sm_86 rc=5, sm_89 rc=5, sm_90 OK,    sm_100 OK
#   dtype_e8m0         sm_86 rc=5, sm_89 rc=5, sm_90 rc=5,  sm_100 OK
#   dtype_e2m1         sm_86 rc=5, sm_89 rc=5, sm_90 rc=5,  sm_100 OK
#   mmaf_scaled_e4m3   sm_86 rc=5, sm_89 rc=5, sm_90 rc=5,  sm_100 OK
#
# each refusal being `error: Incompatibility with architecture '<arch>':
# unsupported type '<format>'`. mmaf_scaled_e4m3 is refused at sm_90 for
# f8E8M0FNU and not for f8E4M3FN, which is knife T10's reading confirmed:
# the block-scaled product's wall is its SCALE format.
#
# So fp8 is not one wall but two, and the sm_90 ledger is what says so: it
# runs three of these six and skips three.
#
# The sixth kernel is not an element format at all. view_atomic_bf16 is
# knife T13's bf16 corner: `atomic_red_view_tko`'s `addf` over a BF16 tile
# is refused at sm_80, sm_86 and sm_87 and taken from sm_89 on (`error:
# Incompatibility with architecture 'sm_86': atomicRMW ADDF with bf16 is not
# supported`), which T13 measured and could not follow with a device.
# sm_89 is its floor and the lowest in this list.
arch_kernels=(dtype_e4m3 dtype_e5m2 dtype_e8m0 dtype_e2m1 mmaf_scaled_e4m3 view_atomic_bf16
  mmaf_scaled_e5m2 mmaf_scaled_fp4_e8m0_v16 mmaf_scaled_fp4_e8m0_v32 mmaf_scaled_fp4_e4m3_v16 e8m0_source
  mmaf_scaled_e5m2_acc mmaf_scaled_fp4_e8m0_v16_acc)
arch_floors=(sm_90 sm_90 sm_100 sm_100 sm_100 sm_89 sm_100 sm_100 sm_100 sm_100 sm_100 sm_100 sm_100)
# The attribute kernels of knife T4, in the order attr_diff takes them. Its
# subject is the ATTRIBUTE DOMAINS and not the opcode table: the knife adds
# no opcode at all, and every one of these eight computes the same thing
# twice or more under different values of one attribute, so the difference
# between the segments is the measurement (docs 6.8). Which kernel carries
# which value is what the six mutants below are held to: the directed
# roundings are attr_round's, the two NaN questions are attr_nan's, the
# flush is attr_ftz's, the approximate root is attr_approx's and the loop
# bound comparison is attr_ucmp's. attr_overflow, attr_memsem and attr_addf
# carry values no corpus here can see, and their mutants are in
# scripts/tile-golden/run.sh, where a refusal is the verdict.
#
# Knife T17 added three more, all exact tier: attr_sat (`ftoi`'s 13.4
# `saturating` modifier), attr_ftof (the `ftof` rounding modes 13.4 allows
# per pair of formats, `nearest_away` among them) and attr_xchg (the atomic
# exchange, the last read-modify-write mode without a kernel). Their three
# mutants are below with the T4 six.
attrs=(attr_round attr_nan attr_ftz attr_approx attr_exp2 attr_overflow attr_memsem attr_addf attr_ucmp
  attr_sat attr_ftof attr_xchg)

# The loop kernels of knife T5, in the order loop_diff takes them. Three of
# them hold a `loop` and a `break`; `loop_bound` computes `loop_count`'s
# answer with a `for` over a host constant instead, so it holds neither
# opcode and is this family's KERNEL-LEVEL CONTROL. It is also a second
# opinion on the counts: the two kernels answer the same tile or the run is
# red.
#
# Knife T17's `loop_return` is the fifth: four blocks of one loop, three of
# which leave it by `return` and so never reach the store after it.
loops=(loop_count loop_bound loop_until loop_none loop_return)
loop_red=(loop_count loop_until loop_none loop_return)
loop_green=(loop_bound)

# The debugging kernels of knife T6, in the order assert_diff's DEFAULT case
# takes them. `assert_pass` is last for a reason that is not tidiness: a
# fired assertion poisons the CUDA context for the rest of the process, so a
# mutant that makes it fire would take every kernel after it down too. The
# three `assume` kernels hold neither of the two mutable opcodes and are
# this family's KERNEL-LEVEL CONTROL.
dbg=(assume_divby assume_same assume_bounded assert_pass)
dbg_red=(assert_pass)
dbg_green=(assume_divby assume_same assume_bounded)

# The two that cannot share a process with anything: `assert_fail` because
# it poisons the context, `print_tile` because the bytes it puts on standard
# output are the judgement and nothing else may be mixed into them.
dbg_alone=(assert_fail print_tile)
# The static-global kernels of knife T7, in the order global_diff takes
# them. `global_table` reads two globals and `global_scratch` writes one;
# `global_ctl` computes global_table's answer out of two BUFFERS instead,
# so it holds neither opcode and is this family's KERNEL-LEVEL CONTROL as
# well as a second opinion on the tables. `global_scratch` is also the one
# kernel in this directory launched more than once WITHOUT being a step of
# a sequence: the two launches are the same kernel on the same module, and
# that is the only shape in which a static allocation's lifetime is
# visible from outside the device.
globals_=(global_table global_ctl global_scratch)

# The knife TG kernel, in a family of its own. `global_syms` declares three
# globals and reads all three, and the reason it is not in `globals_` above
# is that its judgement is a SYMBOL LOOKUP rather than a buffer: sym_diff
# asks the host what it can name in the module, read, write and launch
# against. Keeping it out also keeps the T7 mutants' arithmetic ("exactly
# one of these kernels may differ") the arithmetic those mutants were
# measured with.
syms_=(global_syms)

# The automatic-allocation kernels of knife T10, in the order alloca_diff
# takes them. `alloca_scratch` writes a fresh allocation and reads it back
# in the same launch; `alloca_two` makes two of them in one block and
# answers a value that is 0 on every lane if they are the same address;
# `alloca_ctl` computes alloca_scratch's answer with no allocation in it at
# all, so it holds none of the opcode and is this family's KERNEL-LEVEL
# CONTROL. `mmaf_scaled_e4m3`, the other opcode of the same knife, is NOT
# here and cannot be: every operand type it takes is fp8 or fp4, which
# `tileiras` refuses below sm_100, so it is assembled for sm_100 in
# scripts/tile-golden and this machine's RTX 3080 never sees it.
allocas=(alloca_scratch alloca_two alloca_ctl)

# The `optimization_hints` kernels of knife T15, in the order hint_diff
# takes them. `vadd` is the family's KERNEL-LEVEL CONTROL and is what makes
# the family a judgement at all: a hint does not change what a kernel
# computes, so the question this family asks the device is not "is the
# answer right" but "is it the same answer the kernel with no hints gives",
# and that needs the unhinted kernel in the same process on the same corpus.
# vadd's cubin is assembled already; naming it here is what puts it on
# hint_diff's command line.
hints=(hint_entry hint_memory)
hint_order=("${hints[@]}" vadd)

# The view kernels of knife T11, in the order view_diff takes them.
# `view_transpose`, `view_max_pool` and `view_conv2d` are the strided
# kernels of knife 9 written through views and share their host references
# with the ladder versions stride_diff runs; `view_padding` and
# `view_pad_i32` are about the `PaddingValue` enum. `transpose_tail` is the
# family's KERNEL-LEVEL CONTROL and is what makes the first three a
# judgement about ADDRESSING rather than about a kernel: it is
# view_transpose's ladder twin, on the same corpus, with none of the four
# view opcodes in it. Its cubin is assembled already (it is one of the
# strided kernels); naming it here is what puts it on view_diff's command
# line, exactly as `vadd` is named in hint_order.
views=(view_transpose view_max_pool view_conv2d view_padding view_pad_i32)
# The `inbounds` copies of knife T18 ride after the control, in the order
# view_diff takes them. They are in no mutant's `views`: the mutants below
# change how a view is written, and these three copy through a square-free
# pair of views with strides [64, 1] that a swapped pair would turn into a
# different program, so they are the family's second control group and stay
# on their clean cubins.
inbounds_ks=(view_inbounds view_inbounds_off view_inbounds_dim)
view_order=("${views[@]}" transpose_tail "${inbounds_ks[@]}")

# The dynamic-dimension kernels of knife T12, in the order dyn_diff takes
# them. Their tensors' extents and strides are OPERANDS rather than type
# parameters, so each cubin is launched twice on two different shapes; that
# is a property of dyn_diff's case list and not of this one.
# `view_dyn_transpose` is `view_transpose` written that way, and
# `view_transpose` is therefore the family's KERNEL-LEVEL CONTROL: two
# cubins, one corpus, one process, and the `twin` count says whether they
# wrote the same bytes. Its cubin is assembled with the T11 family above;
# naming it here is what puts it on dyn_diff's command line, exactly as
# `vadd` is named in hint_order.
dyns=(view_dyn_transpose view_tensor_shape view_index_space)
dyn_order=("${dyns[@]}" view_transpose)

# The scalar-parameter kernels of tileir 0.12.0, in the order scalar_diff
# takes them. Their scalars are launch arguments, so each cubin is launched
# on several values (and, for three of the cases, with garbage in the upper
# half of the 8-byte argument word); that is a property of scalar_diff's case
# list and not of this one.
scalars=(scalar_scale scalar_len scalar_loop scalar_wide)
entry_six=(entry6_dynamic entry6_project1 entry6_project3)
read_layout_kernels=(read_layout_g3 read_layout_g1 read_layout_mqa read_repeat read_mask)

# The rest of the view family (knife T13), in the order gsview_diff takes
# them: the two views a grid view cannot spell (a strided one, whose
# traversal need not be its tile, and a gather/scatter one, whose index at
# `sparse_dim` is a tile of row numbers) and the reduction that writes into
# a view and answers nothing. `conv1d` is the family's KERNEL-LEVEL CONTROL
# and is what makes `view_conv1d` a judgement about ADDRESSING: it is the
# same convolution through a pointer ladder, held to the same
# `conv1d_ref`, with none of the three new opcodes in it. Its cubin is
# assembled already (it is one of the strided kernels); naming it here is
# what puts it on gsview_diff's command line, exactly as `vadd` is named in
# hint_order.
gsviews=(view_conv1d view_token_embed view_atomic view_stride_pad view_gather_pad)
gsview_order=("${gsviews[@]}" conv1d)

# The multi-launch kernels of knives 16 and 17, in the order seq_diff takes
# them on the command line. These are not eighteen independent kernels the
# way every list above is: they are the STEPS of eleven sequences, and what
# seq_diff compares is one buffer at the end of a sequence, not one buffer
# per kernel. `matpow_step` belongs to two sequences (leetgpu 37 and the
# decoupled control), `swiglu_proj` is launched twice inside one, and
# `attn_softmax` and `attn_context` are steps of five and six of them: knife
# 17's four masked-score problems reuse both, and its decayed one reuses the
# context product. That reuse is why six more problems cost seven kernels.
# Knife 20 spends the same coin harder: `attn_scores` is a step of NINE
# sequences after it (leetgpu 111 launches it twice inside one sequence, on
# different operands), `attn_softmax` of ten, and leetgpu 56's two launches
# of `lin_attn_s` differ only in which buffer is its second argument.
# Knife 21 spends it hardest of all: its two transformer blocks are twelve
# and seventeen launches, and six of those twenty-nine are kernels it does
# not record -- `attn_softmax` (a thirteenth and fourteenth sequence for
# it), `gqa_context`, `swiglu_act`, and `vadd`, the first milestone's
# kernel, whose length is its GRID and so is a residual add over four
# thousand lanes as readily as over one twenty-eighth.
sequenced=(lora_base lora_hidden lora_out attn_scores attn_softmax attn_context
  matpow_step swiglu_proj swiglu_act swiglu_down apsp_step
  attn_causal attn_alibi attn_window attn_sinks attn_decay cce_row cce_mean
  mha_scores mha_context
  xattn_scores xattn_context gqa_scores gqa_context grpo_adv grpo_row
  kmeans_assign kmeans_centroid
  kv_scores kv_context attn_bwd_mmt attn_bwd_ds lin_attn_s lin_attn_out
  ols_gram ols_elim ols_beta
  gpt_ln gpt_qkv gpt_scores gpt_context gpt_dense gpt_fc gpt_gelu gpt_down
  llama_rms llama_qkv llama_rope llama_scores llama_out llama_ffn llama_down
  flash_attn flash_attn_bf16 flash_attn_bf16_demo)

# `vadd` is assembled with the first milestone's pair above, so it is not in
# `sequenced` (that list is what the assemble loop walks) but it IS the
# last cubin seq_diff takes on the command line: knife 21's two residual
# adds launch it.
seq_order=("${sequenced[@]}" vadd)

# tileiras can exit 0 and still print a diagnostic (scripts/tile-golden's
# `assemble` says which one), so the empty error stream is part of the
# verdict here too.
assemble_golden() { # kernel, tilebc, cubin
  "$tileiras" --gpu-name "$gpu_name" -o "$3" "$2" > "$work/assemble.log" 2>&1 ||
    { cat "$work/assemble.log" >&2; fail "tileiras refused $2"; }
  ! grep -q '^error:' "$work/assemble.log" ||
    { cat "$work/assemble.log" >&2; fail "tileiras exited 0 but refused $2"; }
  [ "$(head -c 4 "$3" | od -An -tx1 | tr -d ' \n')" = 7f454c46 ] ||
    fail "tileiras wrote no ELF cubin for $1"
}

# Which of knife TA's kernels THIS ledger's card can be asked at all. The
# comparison is on the number alone, which is what `sm_` names are: 86 < 89
# < 90 < 100, and a card at or above a kernel's floor assembles it.
#
# A SKIP IS NOT A PASS, and the split is here rather than inside arch_diff
# for that reason. A kernel below the floor has no cubin: `tileiras` refuses
# to write one, so there is nothing to launch and nothing a program could
# compare. run.sh therefore assembles only the runnable ones, hands
# arch_diff those, and writes the rest into the ledger line by name, so that
# a reader of ledger.txt can see that the sm_86 machine answered nothing
# here rather than that it agreed.
arch_level() { # sm_NNN
  printf '%s' "${1#sm_}"
}
arch_ran=()
arch_skipped=()
for i in "${!arch_kernels[@]}"; do
  if [ "$(arch_level "$gpu_name")" -ge "$(arch_level "${arch_floors[$i]}")" ]; then
    arch_ran+=("${arch_kernels[$i]}")
  else
    arch_skipped+=("${arch_kernels[$i]}")
  fi
done
arch_ran_list="$(IFS=,; printf '%s' "${arch_ran[*]-}")"
arch_skipped_list="$(IFS=,; printf '%s' "${arch_skipped[*]-}")"
[ -n "$arch_ran_list" ] || arch_ran_list="-"
[ -n "$arch_skipped_list" ] || arch_skipped_list="-"
arch_probe="ran=$arch_ran_list skipped=$arch_skipped_list@$gpu_name"
echo "      arch: ${#arch_ran[@]} of ${#arch_kernels[@]} architecture-gated kernels are at or above $gpu_name ($arch_probe)"

for k in vadd vadd_bf16 vadd_f32 "${masked[@]}" "${reduced[@]}" "${twod[@]}" "${strided[@]}" "${integers[@]}" \
  "${wide[@]}" "${gathered[@]}" "${scanned[@]}" "${atomic[@]}" "${erfs[@]}" "${trigs[@]}" \
  "${shaped[@]}" "${dtypes[@]}" "${bitwise_kernels[@]}" "${shift_kernels[@]}" "${staged_kernels[@]}" "${loops[@]}" "${attrs[@]}" "${globals_[@]}" "${syms_[@]}" "${allocas[@]}" \
  "${hints[@]}" "${views[@]}" "${inbounds_ks[@]}" "${dyns[@]}" "${entry_six[@]}" "${read_layout_kernels[@]}" "${scalars[@]}" "${gsviews[@]}" "${dbg[@]}" "${dbg_alone[@]}" \
  "${sequenced[@]}" ${arch_ran[@]+"${arch_ran[@]}"}; do
  assemble_golden "$k" "$golden/$k.tilebc" "$work/$k.cubin"
  echo "PASS  assemble: $k.tilebc -> cubin ($(wc -c < "$work/$k.cubin") bytes, tileiras V$want_tileiras, $gpu_name)"
done
cubins=("$work/vadd.cubin" "$work/vadd_bf16.cubin" "$work/vadd_f32.cubin")
masked_cubins=()
for k in "${masked[@]}"; do masked_cubins+=("$work/$k.cubin"); done
reduced_cubins=()
for k in "${reduced[@]}"; do reduced_cubins+=("$work/$k.cubin"); done
twod_cubins=()
for k in "${twod[@]}"; do twod_cubins+=("$work/$k.cubin"); done
strided_cubins=()
for k in "${strided[@]}"; do strided_cubins+=("$work/$k.cubin"); done
int_cubins=()
for k in "${integers[@]}"; do int_cubins+=("$work/$k.cubin"); done
wide_cubins=()
for k in "${wide[@]}"; do wide_cubins+=("$work/$k.cubin"); done
gath_cubins=()
for k in "${gathered[@]}"; do gath_cubins+=("$work/$k.cubin"); done
scan_cubins=()
for k in "${scanned[@]}"; do scan_cubins+=("$work/$k.cubin"); done
atom_cubins=()
for k in "${atomic[@]}"; do atom_cubins+=("$work/$k.cubin"); done
erf_cubins=()
for k in "${erfs[@]}"; do erf_cubins+=("$work/$k.cubin"); done
trig_cubins=()
for k in "${trigs[@]}"; do trig_cubins+=("$work/$k.cubin"); done
shape_cubins=()
for k in "${shaped[@]}"; do shape_cubins+=("$work/$k.cubin"); done

dtype_cubins=()
for k in "${dtypes[@]}"; do dtype_cubins+=("$work/$k.cubin"); done
loop_cubins=()
for k in "${loops[@]}"; do loop_cubins+=("$work/$k.cubin"); done
attr_cubins=()
for k in "${attrs[@]}"; do attr_cubins+=("$work/$k.cubin"); done
hint_cubins=()
for k in "${hint_order[@]}"; do hint_cubins+=("$work/$k.cubin"); done
dbg_cubins=()
for k in "${dbg[@]}"; do dbg_cubins+=("$work/$k.cubin"); done
global_cubins=()
for k in "${globals_[@]}"; do global_cubins+=("$work/$k.cubin"); done
sym_cubins=()
for k in "${syms_[@]}"; do sym_cubins+=("$work/$k.cubin"); done
alloca_cubins=()
for k in "${allocas[@]}"; do alloca_cubins+=("$work/$k.cubin"); done
view_cubins=()
for k in "${view_order[@]}"; do view_cubins+=("$work/$k.cubin"); done
dyn_cubins=()
for k in "${dyn_order[@]}"; do dyn_cubins+=("$work/$k.cubin"); done
gsview_cubins=()
for k in "${gsview_order[@]}"; do gsview_cubins+=("$work/$k.cubin"); done
scalar_cubins=()
for k in "${scalars[@]}"; do scalar_cubins+=("$work/$k.cubin"); done
read_layout_cubins=()
for k in "${read_layout_kernels[@]}"; do read_layout_cubins+=("$work/$k.cubin"); done
entry6_cubins=()
for k in "${entry_six[@]}"; do entry6_cubins+=("$work/$k.cubin"); done
seq_cubins=()
for k in "${seq_order[@]}"; do seq_cubins+=("$work/$k.cubin"); done

driver="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | sed -n 1p | tr -d ' ' || true)"
[ -n "$driver" ] || driver=none
echo "      driver: $driver (nvidia-smi); toolchain.txt says $pinned_driver"

"$root/bin/dawn" --version > /dev/null

# The runtime is compiled once; every native build below links this object.
rt_obj="$work/dawn_rt.o"
"$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  -I "$root/runtime/c" -c -o "$rt_obj" "$root/runtime/c/dawn_rt.c" ||
  fail "the C runtime does not compile"

# Each program is built as a one-file project whose only dependency is
# packages/tileref, the host references it holds the device to (they left
# std/gpu in 0.82.0, docs/tile-backend-design.md 5.3), the way
# scripts/tile-golden/run.sh builds kernels.dawn against packages/tileir.
# `--std` still names the std the program sees, so every mutant_std below
# reaches the device model it mutates and nothing else: none of them touches
# a reference.
build_native() { # std-dir, bin, program (default vadd_diff.dawn)
  local program="${3:-$here/vadd_diff.dawn}"
  local proj="$2.proj"
  rm -rf "$proj"
  mkdir -p "$proj/src"
  cp "$program" "$proj/src/main.dawn"
  cp "$here/rounding.dawn" "$proj/src/rounding.dawn"
  cat > "$proj/dawn.toml" <<TOML
schema = 1
name = "tile_gpu_diff"

[deps]
tileref = "$root/packages/tileref"
TOML
  "$root/bin/dawn" __emitc --std "$1" "$proj" -o "$2.c" > "$2.emit" 2>&1 ||
    { cat "$2.emit" >&2; fail "native emit failed for $program against $1"; }
  "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -I "$root/runtime/c" -o "$2" "$2.c" "$rt_obj" -lm > "$2.cc" 2>&1 ||
    { cat "$2.cc" >&2; fail "native compile failed for $program against $1"; }
}

python3 "$here/rounding_cases.py" --check || fail "the independent rounding table is stale"

# The independent table must first accept the actual host reference.
build_native "$root/std" "$work/arch.bin" "$here/arch_diff.dawn"
"$work/arch.bin" --oracle-selftest > "$work/oracle-clean.out" 2>&1 || {
  cat "$work/oracle-clean.out" >&2
  fail "the clean narrow-format reference disagrees with the independent table"
}
cat "$work/oracle-clean.out"

verdict_of() { # transcript
  sed -n 's/^tile-gpu-diff: //p' "$1" | tail -n 1
}

# How long one device program may run before it is killed. Nothing here
# should come near it: the longest of these programs is seconds of GPU work
# and a few seconds of host reference. It is a bound on the ONE failure mode
# a Tile IR `loop` introduced (knife T5): a kernel whose exit condition
# never holds does not answer wrongly, it does not answer, and it keeps the
# device until the process dies. Killing the process is what releases the
# context; waiting on CUDA does not.
device_timeout="${DEVICE_TIMEOUT:-300}"

# The original stderr, so that a timeout can say so on the terminal even
# though every call below has its output redirected into the transcript.
exec 9>&2

# Run one device program under that bound. On a timeout the transcript gets
# a `launch:timeout` verdict line -- so a caller that reads the verdict sees
# a named refusal rather than an empty file -- and the whole run stops:
# there is no situation in which a program that would not stop is the
# answer a mutant wanted.
device() { # program, args...
  local rc=0
  timeout -k 5 "$device_timeout" "$@" || rc=$?
  if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
    echo "tile-gpu-diff: launch:timeout"
    echo "FAIL: $1 ran past ${device_timeout}s and was killed; the device was not asked again" >&9
    exit 1
  fi
  return "$rc"
}

# ---- jvm
rc=0
"$root/bin/dawn" run "$here/vadd_diff.dawn" -- "${cubins[@]}" > "$work/jvm.out" 2> "$work/jvm.err" || rc=$?
[ "$rc" = 0 ] || { cat "$work/jvm.err" >&2; fail "vadd_diff did not run on the JVM (exit $rc)"; }
[ "$(verdict_of "$work/jvm.out")" = "blocked:gpu.unsupported_backend@alloc" ] ||
  { cat "$work/jvm.out" >&2; fail "on the JVM the real handler must stop at the first operation with gpu.unsupported_backend"; }
echo "PASS  jvm: the real handler refuses every operation with gpu.unsupported_backend (no device runtime)"

# ---- native, clean std
build_native "$root/std" "$work/clean.bin"
rc=0
device "$work/clean.bin" "${cubins[@]}" > "$work/clean.out" 2> "$work/clean.err" || rc=$?
cat "$work/clean.out"
verdict="$(verdict_of "$work/clean.out")"
case "$verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: vadd, vadd_bf16 and vadd_f32 on the GPU are bit-identical to the fake device in every set" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $verdict" ;;
  fail) cat "$work/clean.err" >&2; fail "the device answered and disagreed with the fake device (see the transcript above)" ;;
  *) cat "$work/clean.err" >&2; fail "vadd_diff printed no verdict (exit $rc)" ;;
esac
note="$(sed -n 's/^  note  //p' "$work/clean.out" | sed -n 1p)"

# ---- native, the boundary kernels (knife 7a)
build_native "$root/std" "$work/masked.bin" "$here/mask_diff.dawn"
rc=0
device "$work/masked.bin" "${masked_cubins[@]}" > "$work/masked.out" 2> "$work/masked.err" || rc=$?
cat "$work/masked.out"
masked_verdict="$(verdict_of "$work/masked.out")"
case "$masked_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the six boundary kernels on the GPU are bit-identical to the fake device, tail lanes included" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $masked_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $masked_verdict" ;;
  fail) cat "$work/masked.err" >&2; fail "the device answered and disagreed with the fake device on a boundary kernel (see the transcript above)" ;;
  *) cat "$work/masked.err" >&2; fail "mask_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/masked.out" | sed -n 1p)"

# ---- native, the reduction and transcendental kernels (knife 7b)
build_native "$root/std" "$work/reduced.bin" "$here/red_diff.dawn"
rc=0
device "$work/reduced.bin" "${reduced_cubins[@]}" > "$work/reduced.out" 2> "$work/reduced.err" || rc=$?
cat "$work/reduced.out"
reduced_verdict="$(verdict_of "$work/reduced.out")"
case "$reduced_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#reduced[@]} reduction and transcendental kernels agree with the fake device, each under its own tier" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $reduced_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $reduced_verdict" ;;
  fail) cat "$work/reduced.err" >&2; fail "the device answered and disagreed with the fake device on a reduction kernel (see the transcript above)" ;;
  *) cat "$work/reduced.err" >&2; fail "red_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/reduced.out" | sed -n 1p)"

# ---- native, the two-dimensional kernels (knife 8)
build_native "$root/std" "$work/twod.bin" "$here/mm_diff.dawn"
rc=0
device "$work/twod.bin" "${twod_cubins[@]}" > "$work/twod.out" 2> "$work/twod.err" || rc=$?
cat "$work/twod.out"
twod_verdict="$(verdict_of "$work/twod.out")"
case "$twod_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#twod[@]} two-dimensional kernels agree with the fake device, each under its own tier" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $twod_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $twod_verdict" ;;
  fail) cat "$work/twod.err" >&2; fail "the device answered and disagreed with the fake device on a two-dimensional kernel (see the transcript above)" ;;
  *) cat "$work/twod.err" >&2; fail "mm_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/twod.out" | sed -n 1p)"

# ---- native, the strided kernels (knife 9)
build_native "$root/std" "$work/strided.bin" "$here/stride_diff.dawn"
rc=0
device "$work/strided.bin" "${strided_cubins[@]}" > "$work/strided.out" 2> "$work/strided.err" || rc=$?
cat "$work/strided.out"
strided_verdict="$(verdict_of "$work/strided.out")"
case "$strided_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#strided[@]} strided kernels are bit-identical to the fake device, tails included" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $strided_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $strided_verdict" ;;
  fail) cat "$work/strided.err" >&2; fail "the device answered and disagreed with the fake device on a strided kernel (see the transcript above)" ;;
  *) cat "$work/strided.err" >&2; fail "stride_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/strided.out" | sed -n 1p)"

# ---- native, the integer kernels (knife 10)
build_native "$root/std" "$work/ints.bin" "$here/int_diff.dawn"
rc=0
device "$work/ints.bin" "${int_cubins[@]}" > "$work/ints.out" 2> "$work/ints.err" || rc=$?
cat "$work/ints.out"
int_verdict="$(verdict_of "$work/ints.out")"
case "$int_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#integers[@]} integer kernels on the GPU are bit-identical to the fake device, i32 buffers and tails included" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $int_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $int_verdict" ;;
  fail) cat "$work/ints.err" >&2; fail "the device answered and disagreed with the fake device on an integer kernel (see the transcript above)" ;;
  *) cat "$work/ints.err" >&2; fail "int_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/ints.out" | sed -n 1p)"

# ---- native, the wide kernels (knife 11)
build_native "$root/std" "$work/wide.bin" "$here/wide_diff.dawn"
rc=0
device "$work/wide.bin" "${wide_cubins[@]}" > "$work/wide.out" 2> "$work/wide.err" || rc=$?
cat "$work/wide.out"
wide_verdict="$(verdict_of "$work/wide.out")"
case "$wide_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#wide[@]} wide kernels on the GPU are bit-identical to the fake device, both outputs and both in-place buffers included" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $wide_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $wide_verdict" ;;
  fail) cat "$work/wide.err" >&2; fail "the device answered and disagreed with the fake device on a wide kernel (see the transcript above)" ;;
  *) cat "$work/wide.err" >&2; fail "wide_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/wide.out" | sed -n 1p)"

# ---- native, the gather and scatter kernels (knife 12)
build_native "$root/std" "$work/gath.bin" "$here/gath_diff.dawn"
rc=0
device "$work/gath.bin" "${gath_cubins[@]}" > "$work/gath.out" 2> "$work/gath.err" || rc=$?
cat "$work/gath.out"
gath_verdict="$(verdict_of "$work/gath.out")"
case "$gath_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#gathered[@]} gather and scatter kernels on the GPU are bit-identical to the fake device, tails included" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $gath_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $gath_verdict" ;;
  fail) cat "$work/gath.err" >&2; fail "the device answered and disagreed with the fake device on a gather or scatter kernel (see the transcript above)" ;;
  *) cat "$work/gath.err" >&2; fail "gath_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/gath.out" | sed -n 1p)"

# ---- native, the scan kernels (knife 13)
build_native "$root/std" "$work/scan.bin" "$here/scan_diff.dawn"
rc=0
device "$work/scan.bin" "${scan_cubins[@]}" > "$work/scan.out" 2> "$work/scan.err" || rc=$?
cat "$work/scan.out"
scan_verdict="$(verdict_of "$work/scan.out")"
case "$scan_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#scanned[@]} scan kernels agree with the fake device, each under its own tier" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $scan_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $scan_verdict" ;;
  fail) cat "$work/scan.err" >&2; fail "the device answered and disagreed with the fake device on a scan kernel (see the transcript above)" ;;
  *) cat "$work/scan.err" >&2; fail "scan_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/scan.out" | sed -n 1p)"

# ---- native, the atomic kernels (knife 14)
build_native "$root/std" "$work/atom.bin" "$here/atom_diff.dawn"
rc=0
device "$work/atom.bin" "${atom_cubins[@]}" > "$work/atom.out" 2> "$work/atom.err" || rc=$?
cat "$work/atom.out"
atom_verdict="$(verdict_of "$work/atom.out")"
case "$atom_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#atomic[@]} atomic kernels on the GPU are bit-identical to the fake device, colliding lanes and all" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $atom_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $atom_verdict" ;;
  fail) cat "$work/atom.err" >&2; fail "the device answered and disagreed with the fake device on an atomic kernel (see the transcript above)" ;;
  *) cat "$work/atom.err" >&2; fail "atom_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/atom.out" | sed -n 1p)"

# ---- native, the error function kernels (knife 15)
build_native "$root/std" "$work/erf.bin" "$here/erf_diff.dawn"
rc=0
device "$work/erf.bin" "${erf_cubins[@]}" > "$work/erf.out" 2> "$work/erf.err" || rc=$?
cat "$work/erf.out"
erf_verdict="$(verdict_of "$work/erf.out")"
case "$erf_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#erfs[@]} error function kernels agree with the fake device inside the tolerance tier" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $erf_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $erf_verdict" ;;
  fail) cat "$work/erf.err" >&2; fail "the device answered and disagreed with the fake device on an error function kernel (see the transcript above)" ;;
  *) cat "$work/erf.err" >&2; fail "erf_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/erf.out" | sed -n 1p)"

# ---- native, the trigonometric kernels (knife T1)
build_native "$root/std" "$work/trig.bin" "$here/trig_diff.dawn"
rc=0
device "$work/trig.bin" "${trig_cubins[@]}" > "$work/trig.out" 2> "$work/trig.err" || rc=$?
cat "$work/trig.out"
trig_verdict="$(verdict_of "$work/trig.out")"
case "$trig_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#trigs[@]} trigonometric kernels agree with the fake device inside the tolerance tier" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $trig_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $trig_verdict" ;;
  fail) cat "$work/trig.err" >&2; fail "the device answered and disagreed with the fake device on a trigonometric kernel (see the transcript above)" ;;
  *) cat "$work/trig.err" >&2; fail "trig_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/trig.out" | sed -n 1p)"

# ---- native, the element format kernels (knife T3)
build_native "$root/std" "$work/dtype.bin" "$here/dtype_diff.dawn"
rc=0
device "$work/dtype.bin" "${dtype_cubins[@]}" > "$work/dtype.out" 2> "$work/dtype.err" || rc=$?
cat "$work/dtype.out"
dtype_verdict="$(verdict_of "$work/dtype.out")"
case "$dtype_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#dtypes[@]} element format kernels and the i64 corpus past 2^53 agree with the fake device bit for bit" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $dtype_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $dtype_verdict" ;;
  fail) cat "$work/dtype.err" >&2; fail "the device answered and disagreed with the fake device on an element format kernel (see the transcript above)" ;;
  *) cat "$work/dtype.err" >&2; fail "dtype_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/dtype.out" | sed -n 1p)"

# ---- native, the architecture-gated kernels (knife TA)
#
# The one family whose SIZE depends on the machine. On a ledger below every
# floor there is nothing to build and nothing to run, and the line printed
# here says so by name; on the sm_100 ledger all five run and the four rows
# of scripts/tileir-features/types.txt and the one row of features.txt that
# carried an `architecture` exemption from knife T3 are answered by a
# device.
arch_verdict=skipped
if [ "${#arch_ran[@]}" -eq 0 ]; then
  echo "SKIP  native: no architecture-gated kernel is at or above $gpu_name, so none was assembled or launched ($arch_probe)"
else
  arch_args=()
  for k in "${arch_ran[@]}"; do arch_args+=("$k" "$work/$k.cubin"); done
  rc=0
  device "$work/arch.bin" "${arch_args[@]}" > "$work/arch.out" 2> "$work/arch.err" || rc=$?
  cat "$work/arch.out"
  arch_verdict="$(verdict_of "$work/arch.out")"
  case "$arch_verdict" in
    pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
          echo "PASS  native: the ${#arch_ran[@]} architecture-gated kernels this card is high enough for agree with the fake device bit for bit" ;;
    blocked:*) [ "$rc" = 0 ] || fail "verdict $arch_verdict with exit $rc"
          echo "BLOCKED  native: the driver refused before a result could be compared: $arch_verdict" ;;
    fail) cat "$work/arch.err" >&2; fail "the device answered and disagreed with the fake device on an architecture-gated kernel (see the transcript above)" ;;
    *) cat "$work/arch.err" >&2; fail "arch_diff printed no verdict (exit $rc)" ;;
  esac
  [ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/arch.out" | sed -n 1p)"

  # The kernels arch_diff itself says it compared and agreed on. It is read
  # back from the transcript rather than assumed from arch_ran, because the
  # ledger line is what scripts/tileir-features/check.py holds a `device@`
  # evidence token to: a row may cite a kernel only while a run of this
  # program answered for it, and "run.sh meant to launch it" is not that.
  arch_ran_list="$(sed -n 's/^ran //p' "$work/arch.out" | tail -n 1)"
  [ -n "$arch_ran_list" ] || fail "arch_diff printed no ran line"
  arch_probe="ran=$arch_ran_list skipped=$arch_skipped_list@$gpu_name"

  # The corpus claims, held above zero the way the dtype family's are. A
  # conversion corpus already on the format's grid would let a truncating
  # `ftof` pass for a rounding one; a scale corpus whose two blocks agreed
  # would let a device that broadcast one scale over the whole of K pass for
  # one that honours the block size; and a matrix whose partial sums left
  # 2^24 would make the fold order visible and the exact tier a lie.
  for kernel in "${arch_ran[@]}"; do
    arch_shape="$(awk -v want="$kernel" '/^kernel /{cur=$2} cur == want && /^  index /{sub(/^  index /, ""); print; exit}' "$work/arch.out")"
    [ -n "$arch_shape" ] || fail "arch_diff printed no index line for $kernel"
    case "$kernel" in
      e8m0_source) fields="source_bits single_vs_two segments" ;;
      dtype_e2m1) fields="encodings off_grid saturating" ;;
      mmaf_scaled_*_acc) fields="scale_blocks rows_with_split_scale cols_with_split_scale bound_inside_2p24 acc_nonzero acc_positive acc_negative acc_unique_magnitudes acc_transpose_differs" ;;
      mmaf_scaled_*) fields="scale_blocks rows_with_split_scale cols_with_split_scale bound_inside_2p24" ;;
      view_atomic_bf16) fields="bins_hit blocks max_count exact_in_bf16" ;;
      *) fields="off_grid rounded_on_upload host_nan beyond_max" ;;
    esac
    for field in $fields; do
      value="$(printf '%s\n' "$arch_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
      [ -n "$value" ] || fail "$kernel's index line names no $field: $arch_shape"
      [ "$value" -gt 0 ] 2> /dev/null ||
        fail "$kernel has $field=0, so that claim is not being tested: $arch_shape"
    done
    echo "PASS  corpus: $kernel covers every lane class its format needs ($arch_shape)"
  done
fi

# ---- native, the loop kernels (knife T5)
build_native "$root/std" "$work/loop.bin" "$here/loop_diff.dawn"
rc=0
device "$work/loop.bin" "${loop_cubins[@]}" > "$work/loop.out" 2> "$work/loop.err" || rc=$?
cat "$work/loop.out"
loop_verdict="$(verdict_of "$work/loop.out")"
case "$loop_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#loops[@]} loop kernels agree with the fake device bit for bit, trip counts included" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $loop_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $loop_verdict" ;;
  fail) cat "$work/loop.err" >&2; fail "the device answered and disagreed with the fake device on a loop kernel (see the transcript above)" ;;
  *) cat "$work/loop.err" >&2; fail "loop_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/loop.out" | sed -n 1p)"

# ---- native, the debugging kernels (knife T6)
#
# THREE RUNS OF ONE PROGRAM, AND THE TRANSCRIPT IS ON STANDARD ERROR. This
# family is the only one here whose kernels write to the process's standard
# output: the driver flushes `assert`'s message and `print_tko`'s formatted
# line there when the context is synchronised. So assert_diff.dawn prints
# its whole transcript, verdict line included, on standard ERROR, and what
# arrives on standard output is exactly what the device put there -- which
# is what makes "this launch should print these bytes" a judgement a machine
# can make.
#
# The three runs are three PROCESSES because a fired assertion is sticky:
# measured here, `cuCtxSynchronize` answers CUDA_ERROR_LAUNCH_FAILED and
# every call after it in the same process answers the same thing. A kernel
# that is expected to fail therefore cannot share a process with one whose
# answer is to be compared.
build_native "$root/std" "$work/assert.bin" "$here/assert_diff.dawn"
rc=0
device "$work/assert.bin" "${dbg_cubins[@]}" > "$work/assert.stdout" 2> "$work/assert.out" || rc=$?
cat "$work/assert.out"
[ ! -s "$work/assert.stdout" ] ||
  { cat "$work/assert.stdout" >&2; fail "the default case put bytes on standard output: none of ${dbg[*]} prints"; }
dbg_verdict="$(verdict_of "$work/assert.out")"
case "$dbg_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#dbg[@]} debugging kernels agree with the fake device bit for bit, and none of them printed" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $dbg_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $dbg_verdict" ;;
  fail) fail "the device answered and disagreed with the fake device on a knife T6 kernel (see the transcript above)" ;;
  *) fail "assert_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/assert.out" | sed -n 1p)"

# The FAIL case: one kernel in a process of its own, whose judgement is that
# the host is told. Two halves, and neither is a comparison: the driver's
# error, and the message this repository wrote into the bytecode's String
# section coming back out once per failing lane with that lane's index.
rc=0
device "$work/assert.bin" --case fail "$work/assert_fail.cubin" \
  > "$work/assert-fail.stdout" 2> "$work/assert-fail.out" || rc=$?
cat "$work/assert-fail.out"
dbg_fail_verdict="$(verdict_of "$work/assert-fail.out")"
case "$dbg_fail_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        assert_message_lines=$(grep -c 'tile-golden: a lane reached the limit' "$work/assert-fail.stdout" || true)
        [ "$assert_message_lines" = 128 ] ||
          { head -3 "$work/assert-fail.stdout" >&2; fail "assert_fail printed the message on $assert_message_lines lane(s), not 128"; }
        for pos in 0 127; do
          grep -q "position: \[$pos\]: tile-golden: a lane reached the limit" "$work/assert-fail.stdout" ||
            fail "assert_fail's output names no lane $pos: the message carries the index of the lane that failed"
        done
        echo "PASS  native: assert_fail's launch failed the way it was meant to, and the message came back on all 128 lanes with their indices" ;;
  blocked:*) echo "BLOCKED  native: the driver stopped assert_fail somewhere else: $dbg_fail_verdict" ;;
  fail) cat "$work/assert-fail.stdout" >&2; fail "assert_fail's assertion did not fire: the launch was expected to fail and did not" ;;
  *) fail "assert_diff --case fail printed no verdict (exit $rc)" ;;
esac

# The PRINT case: one kernel in a process of its own, and the only judgement
# in this directory whose subject is the bytes a launch put on standard
# output. The expected bytes are computed by the HOST references from the
# corpus (assert_diff prints them as hex on standard error), not copied from
# what the device did.
rc=0
device "$work/assert.bin" --case print "$work/print_tile.cubin" \
  > "$work/print.stdout" 2> "$work/print.out" || rc=$?
cat "$work/print.out"
dbg_print_verdict="$(verdict_of "$work/print.out")"
print_want_hex="$(sed -n 's/^print-expect-hex //p' "$work/print.out" | tail -n 1)"
print_got_hex="$(od -An -tx1 "$work/print.stdout" | tr -d ' \n')"
case "$dbg_print_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        [ -n "$print_want_hex" ] || fail "assert_diff --case print printed no expected bytes"
        [ "$print_got_hex" = "$print_want_hex" ] ||
          fail "print_tile put $print_got_hex on standard output and the host reference wanted $print_want_hex"
        echo "PASS  native: print_tile's line on standard output is the host reference's byte for byte ($print_want_hex)" ;;
  blocked:*) echo "BLOCKED  native: the driver refused before print_tile could be compared: $dbg_print_verdict" ;;
  fail) fail "the device answered and disagreed with the fake device on print_tile (see the transcript above)" ;;
  *) fail "assert_diff --case print printed no verdict (exit $rc)" ;;
esac

# The same two kernels on the CONTROL corpus, where no lane is negative and
# the odd symmetry's `select` never chooses its negated arm. The clean run
# must pass there as well -- it is the same kernel -- and what matters is
# the negative count on the index lines, which the erf-sign-not-flipped
# mutant needs to be zero here and nonzero above.
rc=0
device "$work/erf.bin" --corpus positive "${erf_cubins[@]}" > "$work/erf-positive.out" 2> "$work/erf-positive.err" || rc=$?
erf_positive_verdict="$(verdict_of "$work/erf-positive.out")"
[ "$erf_positive_verdict" = "$erf_verdict" ] ||
  { cat "$work/erf-positive.out" >&2; fail "the control corpus answers $erf_positive_verdict where the main one answers $erf_verdict"; }

# The same two programs on the CONTROL corpus, where no two lanes share a
# bin. The clean run must pass there as well -- it is the same kernel -- and
# the number that matters is the collision count on the line below, which
# the atomic-as-plain-store mutant needs to be zero here and nonzero above.
rc=0
device "$work/atom.bin" --corpus unique "${atom_cubins[@]}" > "$work/atom-unique.out" 2> "$work/atom-unique.err" || rc=$?
atom_unique_verdict="$(verdict_of "$work/atom-unique.out")"
[ "$atom_unique_verdict" = "$atom_verdict" ] ||
  { cat "$work/atom-unique.out" >&2; fail "the control corpus answers $atom_unique_verdict where the main one answers $atom_verdict"; }

# ---- native, the shape, grid, token and pointer kernels (knife T2)
build_native "$root/std" "$work/shape.bin" "$here/shape_diff.dawn"
rc=0
device "$work/shape.bin" "${shape_cubins[@]}" > "$work/shape.out" 2> "$work/shape.err" || rc=$?
cat "$work/shape.out"
shape_verdict="$(verdict_of "$work/shape.out")"
case "$shape_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#shaped[@]} shape, grid, token and pointer kernels agree with the fake device bit for bit" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $shape_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $shape_verdict" ;;
  fail) cat "$work/shape.err" >&2; fail "the device answered and disagreed with the fake device on a knife T2 kernel (see the transcript above)" ;;
  *) cat "$work/shape.err" >&2; fail "shape_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/shape.out" | sed -n 1p)"

# `powi_sweep`'s exponents, held field by field: negative ones are where
# the final reciprocal of the device's sequence is visible, and ones above
# 127 are where the i8 half of the kernel reads a NEGATIVE low octet. A
# corpus without either would let the kernel agree with a reference that
# had the reciprocal or the octet's sign wrong.
powi_shape="$(sed -n 's/^  exponents //p' "$work/shape.out" | tail -n 1)"
[ -n "$powi_shape" ] || fail "shape_diff printed no exponents line for powi_sweep"
for field in negative above_i8; do
  count="$(printf '%s\n' "$powi_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
  [ "${count:-0}" -gt 0 ] ||
    fail "powi_sweep's corpus has no lane counted as $field ($powi_shape)"
done
echo "PASS  corpus: powi_sweep's exponents ($powi_shape)"

# ---- native, the attribute kernels (knife T4)
build_native "$root/std" "$work/attr.bin" "$here/attr_diff.dawn"
rc=0
device "$work/attr.bin" "${attr_cubins[@]}" > "$work/attr.out" 2> "$work/attr.err" || rc=$?
cat "$work/attr.out"
attr_verdict="$(verdict_of "$work/attr.out")"
case "$attr_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#attrs[@]} attribute kernels agree with the fake device" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $attr_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $attr_verdict" ;;
  fail) cat "$work/attr.err" >&2; fail "the device answered and disagreed with the fake device on a knife T4 kernel (see the transcript above)" ;;
  *) cat "$work/attr.err" >&2; fail "attr_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/attr.out" | sed -n 1p)"

# ---- native, the static-global kernels (knife T7)
build_native "$root/std" "$work/global.bin" "$here/global_diff.dawn"
rc=0
device "$work/global.bin" "${global_cubins[@]}" > "$work/global.out" 2> "$work/global.err" || rc=$?
cat "$work/global.out"
global_verdict="$(verdict_of "$work/global.out")"
case "$global_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#globals_[@]} static-global kernels agree with the fake device bit for bit" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $global_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $global_verdict" ;;
  fail) cat "$work/global.err" >&2; fail "the device answered and disagreed with the fake device on a knife T7 kernel (see the transcript above)" ;;
  *) cat "$work/global.err" >&2; fail "global_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/global.out" | sed -n 1p)"

# The static-global corpus, held field by field. Each of these is what
# makes one of the three mutants below a measurement rather than a
# sentence: two tables that agreed everywhere would hide a `get_global`
# that named the wrong symbol; a table that read the same backwards would
# hide an initializer written in reverse; a table whose lanes were all its
# first would hide one written as a one-element splat; and an input with a
# zero lane is a lane whose second launch answers what its first did,
# where the persistence claim has nothing to say.
global_shape="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/global.out")"
[ -n "$global_shape" ] || fail "global_diff printed no index line"
for field in distinct asymmetric growing; do
  value="$(printf '%s\n' "$global_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
  [ -n "$value" ] || fail "the global index line names no $field: $global_shape"
  [ "$value" = "128" ] ||
    fail "the global corpus has $field=$value of 128 lanes, so that claim is not fully tested: $global_shape"
done
# 127 and not 128: lane 0 IS its own first element, so an initializer
# written as a one-element splat agrees with the truth there whatever the
# table is, and 127 is the most this count can be.
nonsplat="$(printf '%s\n' "$global_shape" | tr ' ' '\n' | sed -n 's/^nonsplat=//p')"
[ "$nonsplat" = "127" ] ||
  fail "the global corpus has nonsplat=$nonsplat of the 127 lanes it could have: $global_shape"
launches="$(printf '%s\n' "$global_shape" | tr ' ' '\n' | sed -n 's/^scratch_launches=//p')"
[ "${launches:-0}" -ge 2 ] ||
  fail "global_scratch is launched ${launches:-0} time(s), so nothing observes the global's lifetime: $global_shape"
echo "PASS  corpus: the two tables differ on every lane, neither is a mirror or a splat, every input lane is non-zero, and global_scratch is launched $launches times ($global_shape)"

# ---- native, the module's globals as the host sees them (knife TG)
build_native "$root/std" "$work/sym.bin" "$here/sym_diff.dawn"
rc=0
device "$work/sym.bin" "${sym_cubins[@]}" > "$work/sym.out" 2> "$work/sym.err" || rc=$?
cat "$work/sym.out"
sym_verdict="$(verdict_of "$work/sym.out")"
case "$sym_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the module's three globals agree with the fake device bit for bit, before and after the host wrote all three" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $sym_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $sym_verdict" ;;
  fail) cat "$work/sym.err" >&2; fail "the device answered and disagreed with the fake device on the knife TG kernel or its symbols (see the transcript above)" ;;
  *) cat "$work/sym.err" >&2; fail "sym_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/sym.out" | sed -n 1p)"

# The symbol corpus, held field by field, for the same reason the T7 one is:
# three tables that agreed anywhere would forgive a lookup that answered the
# wrong symbol, and three WRITTEN tables that agreed anywhere would forgive
# a write that landed in the wrong one.
sym_shape="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/sym.out")"
[ -n "$sym_shape" ] || fail "sym_diff printed no index line"
for field in distinct rewritten apart asymmetric; do
  value="$(printf '%s\n' "$sym_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
  [ -n "$value" ] || fail "the symbol index line names no $field: $sym_shape"
  [ "$value" = "128" ] ||
    fail "the symbol corpus has $field=$value of 128 lanes, so that claim is not fully tested: $sym_shape"
done
sym_nonsplat="$(printf '%s\n' "$sym_shape" | tr ' ' '\n' | sed -n 's/^nonsplat=//p')"
[ "$sym_nonsplat" = "127" ] ||
  fail "the symbol corpus has nonsplat=$sym_nonsplat of the 127 lanes it could have: $sym_shape"
echo "PASS  corpus: the three declared tables differ from each other on every lane, the three written ones do too and differ from what they replace, and none is a mirror or a splat ($sym_shape)"

# WHAT THE DRIVER ANSWERED, held verbatim. The three declared symbols are
# all found -- the private one included, which is the measurement this knife
# turned on its head -- and a name the module does not declare is the
# driver's own CUresult. Reading the transcript rather than trusting the
# program's own verdict is the rule knife T6 set for `cuda.` kinds.
if [ "$sym_verdict" = pass ]; then
  for want in \
    '  sym shown real=ok found elements=128' \
    '  sym hidden real=ok found elements=128' \
    '  sym frozen real=ok found elements=128'; do
    grep -qF "$want" "$work/sym.out" ||
      { cat "$work/sym.out" >&2; fail "sym_diff did not print '$want'; the driver's answer for a declared global changed"; }
  done
  grep -qF '  sym absent real=cuda.CUDA_ERROR_NOT_FOUND missing' "$work/sym.out" ||
    { cat "$work/sym.out" >&2; fail "a name the module does not declare should answer cuda.CUDA_ERROR_NOT_FOUND"; }
  for want in '  write shown real=ok' '  write hidden real=ok' '  write frozen real=ok'; do
    grep -qF "$want" "$work/sym.out" ||
      { cat "$work/sym.out" >&2; fail "sym_diff did not print '$want'; a host write to a module global was refused"; }
  done
  echo "PASS  symbols: cuModuleGetGlobal answers all three declared globals at 128 f64 elements, private and constant included, refuses an undeclared name with cuda.CUDA_ERROR_NOT_FOUND, and accepts a host write to every one"
else
  echo "SKIP  symbols: the driver answered $sym_verdict, so its verdicts on the symbol lookups are not verifiable here"
fi

# ---- native, the automatic-allocation kernels (knife T10)
build_native "$root/std" "$work/alloca.bin" "$here/alloca_diff.dawn"
rc=0
device "$work/alloca.bin" "${alloca_cubins[@]}" > "$work/alloca.out" 2> "$work/alloca.err" || rc=$?
cat "$work/alloca.out"
alloca_verdict="$(verdict_of "$work/alloca.out")"
case "$alloca_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#allocas[@]} automatic-allocation kernels agree with the fake device bit for bit" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $alloca_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $alloca_verdict" ;;
  fail) cat "$work/alloca.err" >&2; fail "the device answered and disagreed with the fake device on a knife T10 kernel (see the transcript above)" ;;
  *) cat "$work/alloca.err" >&2; fail "alloca_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/alloca.out" | sed -n 1p)"

# The allocation corpus, held field by field. `live` is the lanes where
# `3 * x` differs from `x`, so a scratch that read back zeros has somewhere
# to show; `unaliased` is the lanes where `2 * x + 1` is not 0, which is
# what alloca-aliased needs; `apart` is the lanes where the two allocations
# hold different values, without which overwriting one with the other would
# be invisible whatever the addresses were.
alloca_shape="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/alloca.out")"
[ -n "$alloca_shape" ] || fail "alloca_diff printed no index line"
for field in live unaliased apart; do
  value="$(printf '%s
' "$alloca_shape" | tr ' ' '
' | sed -n "s/^$field=//p")"
  [ -n "$value" ] || fail "the alloca index line names no $field: $alloca_shape"
  [ "$value" = "128" ] ||
    fail "the alloca corpus has $field=$value of 128 lanes, so that claim is not fully tested: $alloca_shape"
done
echo "PASS  corpus: every lane makes the scratch visible, tells two allocations apart, and holds two different values ($alloca_shape)"

# ---- native, the view kernels (knife T11)
#
# The verdict is the usual one, and its content is unusual: three of the
# five kernels are held to the SAME host references the pointer-ladder
# kernels above are held to. Two ways of computing an address answering the
# same bits is the whole of what this family claims, and `transpose_tail`
# rides along in the same process as the ladder half of that sentence.
build_native "$root/std" "$work/view.bin" "$here/view_diff.dawn"
rc=0
device "$work/view.bin" "${view_cubins[@]}" > "$work/view.out" 2> "$work/view.err" || rc=$?
cat "$work/view.out"
view_verdict="$(verdict_of "$work/view.out")"
case "$view_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#views[@]} view kernels and their ladder control agree with the fake device bit for bit" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $view_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $view_verdict" ;;
  fail) cat "$work/view.err" >&2; fail "the device answered and disagreed with the fake device on a knife T11 kernel (see the transcript above)" ;;
  *) cat "$work/view.err" >&2; fail "view_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/view.out" | sed -n 1p)"

# The view corpus, held field by field. Each of these is what makes one of
# the four mutants below a measurement rather than a sentence.
#
#   distinct    every lane of view_transpose's input is its own value. A
#               corpus with a repeat would forgive a store whose dim_map
#               was reversed, because two lanes that swapped would agree
#   padded      how many lanes of view_padding's output are past the end of
#               the tensor, so the padding value is what is there. Zero
#               would mean the tile never ran off the tensor and the whole
#               `PaddingValue` half of this family measured nothing
#   distinct_pads  how many of the five padding values put a DIFFERENT bit
#               pattern on those lanes. Five: without it,
#               padding-enum-off-by-one could rotate the enum and leave
#               every output where it was
view_shape_line="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/view.out")"
[ -n "$view_shape_line" ] || fail "view_diff printed no index line"
if [ "$view_verdict" = pass ]; then
  distinct="$(printf '%s\n' "$view_shape_line" | tr ' ' '\n' | sed -n 's/^distinct=//p')"
  [ "$distinct" = "6000" ] ||
    fail "view_transpose's corpus has $distinct of 6000 distinct lanes, so a reversed dim_map could hide in a repeat: $view_shape_line"
  padded="$(printf '%s\n' "$view_shape_line" | tr ' ' '\n' | sed -n 's/^padded=//p')"
  [ "$padded" = "28" ] ||
    fail "view_padding's last tile runs $padded lanes past the tensor, so the padding value is not fully measured: $view_shape_line"
  distinct_pads="$(printf '%s\n' "$view_shape_line" | tr ' ' '\n' | sed -n 's/^distinct_pads=//p')"
  [ "$distinct_pads" = "5" ] ||
    fail "the five padding values put $distinct_pads distinct bit patterns on the device, so the enum is not fully told apart: $view_shape_line"
  echo "PASS  corpus: every transpose lane is distinct, the last tile runs 28 lanes off the tensor, and the five padding values are five patterns ($view_shape_line)"
else
  echo "SKIP  corpus: the view counts are not verifiable on this driver ($view_verdict)"
fi

# ---- native, the dynamic-dimension kernels (knife T12)
#
# The verdict is the usual one, and two things about it are not: every
# dynamic cubin is launched TWICE, on tensors of two different shapes, and
# `view_transpose` rides along so that the dynamic spelling of one operator
# and the static one can be compared to each other rather than each to a
# reference.
build_native "$root/std" "$work/dyn.bin" "$here/dyn_diff.dawn"
rc=0
device "$work/dyn.bin" "${dyn_cubins[@]}" > "$work/dyn.out" 2> "$work/dyn.err" || rc=$?
cat "$work/dyn.out"
dyn_verdict="$(verdict_of "$work/dyn.out")"
case "$dyn_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#dyns[@]} dynamic-dimension kernels and their static control agree with the fake device bit for bit" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $dyn_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $dyn_verdict" ;;
  fail) cat "$work/dyn.err" >&2; fail "the device answered and disagreed with the fake device on a knife T12 kernel (see the transcript above)" ;;
  *) cat "$work/dyn.err" >&2; fail "dyn_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/dyn.out" | sed -n 1p)"

# The dynamic corpus, held field by field, and then the family's own claim.
# Each field is what makes one of the mutants below a measurement rather
# than a sentence.
#
#   distinct  every lane of the transpose corpus is its own value, so a
#             store that mapped two lanes onto one cannot hide in a repeat
#   masked    lanes view_tensor_shape's grid covers and its mask excludes.
#             Zero would mean get_tensor_shape's answer never decided
#             anything, because every lane the grid reached would have been
#             written whatever it said
#   padded    lanes of view_index_space's grid that fall outside the tensor.
#             Zero would mean the grid fitted the tensor exactly and the
#             loop bound could have been one tile short without showing
#   shapes    how many DIFFERENT tensor shapes the seven cases run over.
#             Two or more is the whole family: one cubin, more than one
#             tensor. One would make every `?` a constant spelled the long
#             way
dyn_shape_line="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/dyn.out")"
[ -n "$dyn_shape_line" ] || fail "dyn_diff printed no index line"
if [ "$dyn_verdict" = pass ]; then
  distinct="$(printf '%s\n' "$dyn_shape_line" | tr ' ' '\n' | sed -n 's/^distinct=//p')"
  [ "$distinct" = "6000" ] ||
    fail "the transpose corpus has $distinct of 6000 distinct lanes, so a reversed operand group could hide in a repeat: $dyn_shape_line"
  for field in masked padded; do
    value="$(printf '%s\n' "$dyn_shape_line" | tr ' ' '\n' | sed -n "s/^$field=//p")"
    [ -n "$value" ] || fail "the dyn index line names no $field: $dyn_shape_line"
    [ "$value" -gt 0 ] 2> /dev/null ||
      fail "$field is $value: nothing outside the tensor, so the bound the device answered decided nothing here: $dyn_shape_line"
  done
  shapes="$(printf '%s\n' "$dyn_shape_line" | tr ' ' '\n' | sed -n 's/^shapes=//p')"
  [ "$shapes" -ge 2 ] 2> /dev/null ||
    fail "the dynamic kernels run over $shapes tensor shape(s): with one, every question mark is a constant spelled the long way: $dyn_shape_line"
  dyn_probe="$(sed -n 's/^probe dyn //p' "$work/dyn.out" | tail -n 1)"
  twin="$(printf '%s\n' "$dyn_probe" | tr ' ' '\n' | sed -n 's/^twin=//p' | sed -n 1p)"
  [ "$twin" = same ] ||
    { printf '%s\n' "$dyn_probe" >&2; fail "the dynamic transpose and the static one did not write the same bytes: twin=$twin"; }
  echo "PASS  corpus: every transpose lane is distinct, both bounds decide something, $shapes shapes from three cubins, and the dynamic transpose wrote the static one's bytes ($dyn_shape_line $dyn_probe)"
else
  echo "SKIP  corpus: the dynamic counts are not verifiable on this driver ($dyn_verdict)"
fi

# ---- native, the rest of the view family (knife T13)
#
# The verdict is the usual one. What is unusual about this family is that
# three of its five kernels are held to references a POINTER-LADDER kernel
# elsewhere in this directory answers to (`conv1d_ref` in stride_diff,
# `token_embed_ref` in gath_diff, and `histogram_ref` inside
# `view_atomic_ref`), and that the ladder convolution rides along in the
# same process as the control.
build_native "$root/std" "$work/gsview.bin" "$here/gsview_diff.dawn"
rc=0
device "$work/gsview.bin" "${gsview_cubins[@]}" > "$work/gsview.out" 2> "$work/gsview.err" || rc=$?
cat "$work/gsview.out"
gsview_verdict="$(verdict_of "$work/gsview.out")"
case "$gsview_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#gsviews[@]} kernels of the view family's remainder and their ladder control agree with the fake device bit for bit" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $gsview_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $gsview_verdict" ;;
  fail) cat "$work/gsview.err" >&2; fail "the device answered and disagreed with the fake device on a knife T13 kernel (see the transcript above)" ;;
  *) cat "$work/gsview.err" >&2; fail "gsview_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/gsview.out" | sed -n 1p)"

# The corpora, held field by field. Each field is what makes one of the
# mutants below a measurement rather than a sentence.
#
#   overlap    elements of view_conv1d's tensor that more than one window
#              reads. Zero would mean the traversal was the tile and a
#              partition view would have done
#   skipped    elements view_stride_pad's grid never reaches, because its
#              traversal is longer than its tile. Zero says the same thing
#              from the other side
#   padded     lanes of view_stride_pad's output that hold the padding
#              value, and `gpadded` the same for view_gather_pad, where the
#              padding is on the COLUMN side. Zero would mean the tile
#              never left the tensor
#   repeats    row numbers a gather corpus names more than once, in the
#              embedding corpus and in the padded one. Zero would leave "a
#              gather may read one row twice" unsaid
#   cross      bins of view_atomic's histogram hit from more than one tile
#              block. Zero would make every one of the nine modes a fold
#              over one contribution
#   negative   contributions that are below zero once the bias is taken
#              off. Zero would make `umax` and `umin` answer what `max` and
#              `min` do
gsview_shape_line="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/gsview.out")"
[ -n "$gsview_shape_line" ] || fail "gsview_diff printed no index line"
if [ "$gsview_verdict" = pass ]; then
  for field in overlap skipped padded gpadded repeats grepeats cross negative; do
    value="$(printf '%s\n' "$gsview_shape_line" | tr ' ' '\n' | sed -n "s/^$field=//p")"
    [ -n "$value" ] || fail "the gsview index line names no $field: $gsview_shape_line"
    [ "$value" -gt 0 ] 2> /dev/null ||
      fail "$field is $value, so what it stands for is not tested at all: $gsview_shape_line"
  done
  modes="$(printf '%s\n' "$gsview_shape_line" | tr ' ' '\n' | sed -n 's/^modes=//p')"
  [ "$modes" = 9 ] ||
    fail "view_atomic runs $modes atomic modes and the operation takes nine: $gsview_shape_line"
  gsview_probe="$(sed -n 's/^probe gsview //p' "$work/gsview.out" | tail -n 1)"
  hist="$(printf '%s\n' "$gsview_probe" | tr ' ' '\n' | sed -n 's/^histogram=//p' | sed -n 1p)"
  [ "$hist" = same ] ||
    { printf '%s\n' "$gsview_probe" >&2; fail "view_atomic's add output is not the histogram reference's answer: histogram=$hist"; }
  echo "PASS  corpus: the windows overlap, the grid skips, both padded kernels leave the tensor, the gathers repeat a row, the bins collide across blocks, the contributions go negative, and the nine modes are nine ($gsview_shape_line $gsview_probe)"
else
  echo "SKIP  corpus: the gsview counts are not verifiable on this driver ($gsview_verdict)"
fi

# ---- native, the optimization hint kernels (knife T15)
#
# The verdict is the usual one (every kernel agrees with its reference),
# and the family's own claim is the `agree` count below it: a hint is a
# suggestion, so what a device can be asked about one is whether the
# hinted kernels answer the bytes the UNHINTED kernel answers, and that is
# a comparison between three cubins in one process rather than three
# comparisons against a reference.
build_native "$root/std" "$work/hint.bin" "$here/hint_diff.dawn"
rc=0
device "$work/hint.bin" "${hint_cubins[@]}" > "$work/hint.out" 2> "$work/hint.err" || rc=$?
cat "$work/hint.out"
hint_verdict="$(verdict_of "$work/hint.out")"
case "$hint_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#hints[@]} hint kernels and their control agree with the fake device bit for bit" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $hint_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $hint_verdict" ;;
  fail) cat "$work/hint.err" >&2; fail "the device answered and disagreed with the fake device on a knife T15 kernel (see the transcript above)" ;;
  *) cat "$work/hint.err" >&2; fail "hint_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/hint.out" | sed -n 1p)"

# The claim, held here and not only inside the program: all three kernels
# answered the control's bytes, and the corpus really did carry hints. A
# writer that dropped the attribute would keep the first count at 3 of 3
# and is caught in scripts/tile-golden instead; a corpus that carried no
# hint would keep it at 3 of 3 too, and nothing but these counts would say
# so.
if [ "$hint_verdict" = pass ]; then
  hint_probe="$(sed -n 's/^probe hints //p' "$work/hint.out" | tail -n 1)"
  hint_agree="$(printf '%s\n' "$hint_probe" | tr ' ' '\n' | sed -n 's/^agree=//p' | sed -n 1p)"
  [ "$hint_agree" = "3/3" ] ||
    { printf '%s\n' "$hint_probe" >&2; fail "the hinted kernels and the control did not answer the same bytes: agree=$hint_agree"; }
  for claim in entry_archs entry_keys memory_hinted memory_plain; do
    value="$(printf '%s\n' "$hint_probe" | tr ' ' '\n' | sed -n "s/^${claim}=//p" | sed -n 1p)"
    [ -n "$value" ] ||
      { printf '%s\n' "$hint_probe" >&2; fail "the hint probe line has no $claim count"; }
    [ "$value" -gt 0 ] 2> /dev/null ||
      { printf '%s\n' "$hint_probe" >&2; fail "$claim is $value: the corpus carries no hint there, so nothing here is evidence about it"; }
  done
  echo "PASS  probe: hint_entry and hint_memory answered vadd's bytes ($hint_probe)"
else
  echo "SKIP  probe: the hint counts are not verifiable on this driver ($hint_verdict)"
fi

# Each of these counts is a pair of segments that the attribute has to move
# APART on the device. A zero would mean the value reached the assembler and
# did nothing, and the reference would still have agreed, because the
# reference is written from the dialect and not from the device. That is the
# whole reason the counts are held here and not only inside the program: the
# six package mutants below each drive exactly one of them to zero or change
# the kernel's answer, and without the pin half of them would stay green.
if [ "$attr_verdict" = pass ]; then
  attr_probe_line="$(sed -n 's/^probe attrs //p' "$work/attr.out" | tail -n 1)"
  for claim in attr_round:add attr_round:mul attr_round:div attr_nan:ordering attr_nan:maxf \
    attr_nan:minf attr_ftz:add attr_ftz:mul attr_ftz:normal_sum attr_approx:lanes attr_exp2:lanes attr_exp2:flushed \
    attr_sat:nan_zero attr_sat:clamped attr_ftof:f32_zero attr_ftof:f32_down attr_ftof:f32_up \
    attr_ftof:tf32_zero attr_ftof:tf32_away attr_ftof:f16_zero attr_ftof:bf16_zero; do
    field="${claim#*:}"
    kernel="${claim%%:*}"
    value="$(printf '%s\n' "$attr_probe_line" | tr ' ' '\n' | sed -n "s/^${kernel}:${field}=//p" | sed -n 1p)"
    [ -n "$value" ] ||
      { printf '%s\n' "$attr_probe_line" >&2; fail "the attribute probe line has no $claim count"; }
    [ "$value" -gt 0 ] 2> /dev/null ||
      { printf '%s\n' "$attr_probe_line" >&2; fail "$claim is $value: the attribute moved no lane, so nothing here is evidence about it"; }
  done
  # The CORPUS half of attr_ftz's third lane shape, held where the probe
  # cannot: the probe says the device moved those lanes, this says the
  # corpus still has lanes for it to move. Two failures that would read
  # the same on one pin (the shape gone, or the device no longer flushing
  # operands) read differently on two.
  ftz_shape="$(awk '$1 == "kernel" && $2 == "attr_ftz" {f=1} f && /^  index /{print; exit}' "$work/attr.out")"
  normal_sum="$(printf '%s\n' "$ftz_shape" | tr ' ' '\n' | sed -n 's/^normal_sum_from_subnormal=//p')"
  [ -n "$normal_sum" ] && [ "$normal_sum" -gt 0 ] 2> /dev/null ||
    { printf '%s\n' "$ftz_shape" >&2; fail "attr_ftz's corpus has no lane whose sum is normal and whose operand is subnormal, so only the result flush is being tested"; }
  echo "PASS  corpus: attr_ftz has a lane shape only the operand flush can move ($ftz_shape)"

  # The loop bound comparison is not a lane count but two numbers, and both
  # of them are the claim: a signed comparison of this range runs the loop
  # no times and an unsigned one runs it thirty-two times.
  grep -q 'attr_ucmp:signed=0.0 attr_ucmp:unsigned=32.0' "$work/attr.out" ||
    { cat "$work/attr.out" >&2; fail "attr_ucmp did not answer 0 signed and 32 unsigned"; }
  echo "PASS  corpus: every attribute moved its own pair of segments ($attr_probe_line)"
fi

# ---- native, the multi-launch sequences (knife 16)
#
# One program, six sequences, and a verdict per sequence rather than per
# kernel: this is the first family here whose unit of comparison is a
# SEQUENCE of launches over shared device buffers. Its mutants are inside
# the program, because the thing being mutated is the launch sequence and a
# launch sequence is data (seq_diff.dawn's header says why); what this
# script does is hold the verdicts, the red sets and the corpus counts the
# program prints.
build_native "$root/std" "$work/seq.bin" "$here/seq_diff.dawn"
"$work/seq.bin" --probe-selection-selftest > "$work/seq-selection.out" 2>&1 ||
  { cat "$work/seq-selection.out" >&2; fail "sequence probe selection selftest failed"; }
grep -Fxq 'probe selection defined=107 excluded=grid-of-later-launch-copied-from-the-first:cce' "$work/seq-selection.out" ||
  fail "sequence probe selection excluded another pair"
grep -Eq '^probe grid-domain bounded sequences=27 clipped_steps=[1-9][0-9]*$' "$work/seq-selection.out" ||
  fail "sequence grid probes are not bounded by the original valid domains"
echo "PASS  sequence probe selection: 107 defined pairs; one CCE pair excluded; copied grids bounded by original domains"
rc=0
device "$work/seq.bin" "${seq_cubins[@]}" > "$work/seq.out" 2> "$work/seq.err" || rc=$?
cat "$work/seq.out"
seq_verdict="$(verdict_of "$work/seq.out")"
case "$seq_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the twenty-two multi-launch problems, the fused attention at f64 and at bf16 and the decoupled control agree with the fake device, sequence for sequence" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $seq_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $seq_verdict" ;;
  fail) cat "$work/seq.err" >&2; fail "the device answered and disagreed with the fake device on a sequence (see the transcript above)" ;;
  *) cat "$work/seq.err" >&2; fail "seq_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/seq.out" | sed -n 1p)"

# An atomic add is only an atomic where two lanes meet. gath_diff holds its
# scatter's repeats DOWN to zero for the opposite reason; here the repeats
# are the point, and a corpus that stopped having them would leave the
# mutant below nothing to catch.
hist_shape="$(awk '/^kernel histogram /{f=1} f && /^  index /{print; exit}' "$work/atom.out")"
case "$hist_shape" in
  *bin_repeated=0*) fail "the histogram's corpus has no repeated bin, so its atomic is not being tested: $hist_shape" ;;
  *cross_block_bins=0*) fail "the histogram's corpus has no bin shared between blocks: $hist_shape" ;;
  *) echo "PASS  corpus: the histogram's bins collide, and across blocks ($hist_shape)" ;;
esac
hist_unique_shape="$(awk '/^kernel histogram /{f=1} f && /^  index /{print; exit}' "$work/atom-unique.out")"
case "$hist_unique_shape" in
  *bin_repeated=0*) echo "PASS  corpus: the control corpus has one lane a bin ($hist_unique_shape)" ;;
  *) fail "the control corpus has repeated bins, so it is not a control: $hist_unique_shape" ;;
esac

# A compare-and-swap whose corpus never matches would forgive a mutant that
# ignores the comparison, and one that never masks would leave half the
# surface untested.
slot_shape="$(awk '/^kernel cas_swap /{f=1} f && /^  index /{print; exit}' "$work/atom.out")"
case "$slot_shape" in
  *matched=0*) fail "no slot in the compare-and-swap's corpus matches, so nothing is ever swapped: $slot_shape" ;;
  *masked=0*) fail "no slot in the compare-and-swap's corpus is masked out: $slot_shape" ;;
  *) echo "PASS  corpus: the compare-and-swap's corpus matches, misses and masks ($slot_shape)" ;;
esac

# A scatter whose lanes name one element twice has NO answer on the device,
# so a corpus that stopped being a permutation would turn every verdict
# above into a coin toss rather than a comparison. gath_diff counts the
# repeats among its IN-RANGE destinations and prints them; this is where the
# count is held to zero. The gather case is the control: its ids repeat 31
# times over and that is legal.
scatter_repeats="$(awk '/^kernel scatter_perm /{f=1} f && /^  index /{print; exit}' "$work/gath.out")"
case "$scatter_repeats" in
  *in_range_repeated=0) echo "PASS  corpus: scatter_perm's destinations are a permutation ($scatter_repeats)" ;;
  *) fail "scatter_perm's corpus is not a permutation, so its verdict means nothing: $scatter_repeats" ;;
esac

# The loop corpus, held field by field. Every one of these is what makes a
# claim above a measurement: a corpus whose longest chain were one step
# would not tell a data-dependent trip count from a constant one; a corpus
# with no lane already at 1 would leave the saturation untested, and the
# exit condition is a maximum, so an unsaturated lane would run the tile
# forever; a corpus with no odd lane would never take the `3n + 1` branch;
# and `loop_none`'s corpus has to be UNDER its threshold or the kernel is
# not the zero-iteration case at all.
loop_shape="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/loop.out")"
[ -n "$loop_shape" ] || fail "loop_diff printed no index line"
for field in at_one odd; do
  value="$(printf '%s\n' "$loop_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
  [ -n "$value" ] || fail "the loop index line names no $field: $loop_shape"
  [ "$value" != 0 ] ||
    fail "the loop corpus has $field=0, so that claim is not being tested: $loop_shape"
done
longest="$(printf '%s\n' "$loop_shape" | tr ' ' '\n' | sed -n 's/^longest_chain=//p')"
[ "${longest:-0}" -gt 1 ] ||
  fail "the loop corpus's longest chain is ${longest:-none}, so its trip count is not data: $loop_shape"
over="$(printf '%s\n' "$loop_shape" | tr ' ' '\n' | sed -n 's/^loop_none_over_threshold=//p')"
[ "$over" = 0 ] ||
  fail "loop_none's corpus has $over lane(s) over its threshold, so it is not the zero-iteration case: $loop_shape"
echo "PASS  corpus: the loop corpus decides its own trip count, saturates and stays under loop_none's threshold ($loop_shape)"

# loop_return's corpus and its measurement. The corpus has to hold a block
# that returns MID-loop (neither on its first iteration nor on its last),
# one that does not return at all and so breaks, and more than one that
# returns; and the device has to have left each block where the corpus
# says it leaves. The second half is what `return` adds and what the
# reference alone cannot say: the reference agreeing is the verdict, and
# this is the iteration each block stopped on, read out of the device's own
# stores and held to the corpus's own count rather than to the reference's.
for field in return_blocks return_mid_loop break_blocks; do
  value="$(printf '%s\n' "$loop_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
  [ -n "$value" ] || fail "the loop index line names no $field: $loop_shape"
  [ "$value" != 0 ] ||
    fail "loop_return's corpus has $field=0, so that claim is not being tested: $loop_shape"
done
if [ "$loop_verdict" = pass ]; then
  planned_exits="$(sed -n 's/^  plan  exits=//p' "$work/loop.out" | tail -n 1)"
  device_exits="$(sed -n 's/^probe rounds //p' "$work/loop.out" | tail -n 1 | tr ' ' '\n' | sed -n 's/^loop_return=//p')"
  [ -n "$planned_exits" ] && [ "$planned_exits" = "$device_exits" ] ||
    { cat "$work/loop.out" >&2; fail "loop_return's blocks left at ${device_exits:-nothing} on the device and the corpus says ${planned_exits:-nothing}"; }
  echo "PASS  probe: loop_return's blocks left where the corpus says, by return (r) or break (b): $device_exits"
fi

# The knife T6 corpus, held field by field. Three of these five hold a count
# DOWN to zero, which is the opposite of every other corpus check here and
# is what an `assume` needs: a lane that breaks the predicate does not make
# the answer wrong, it makes the program undefined (Ops.td's AssumeOp), so
# there would be nothing to compare. The other two are the two SIDES of the
# assertion's condition: every lane under assert_pass's limit and no lane
# under assert_fail's, which is what makes the inverted mutant flip both
# kernels cleanly instead of half-firing either.
dbg_shape="$(awk '/^index /{sub(/^index /, ""); print; exit}' "$work/assert.out")"
[ -n "$dbg_shape" ] || fail "assert_diff printed no index line"
for field in divby_off_grid same_broken_group bounded_out_of_range under_fail_limit; do
  value="$(printf '%s\n' "$dbg_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
  [ -n "$value" ] || fail "the knife T6 index line names no $field: $dbg_shape"
  [ "$value" = 0 ] ||
    fail "the knife T6 corpus has $field=$value: an assume whose predicate is false is undefined, not wrong ($dbg_shape)"
done
under_pass="$(printf '%s\n' "$dbg_shape" | tr ' ' '\n' | sed -n 's/^under_pass_limit=//p')"
[ "$under_pass" = 128 ] ||
  fail "only $under_pass of 128 lanes are under assert_pass's limit, so its assertion is not the all-true side: $dbg_shape"
echo "PASS  corpus: every knife T6 predicate is true of its corpus, and the two assertion limits are its two sides ($dbg_shape)"

# Abramowitz-Stegun 7.1.26 is an approximation, so the corpus is what says
# WHERE it was checked. Three counts, all of them held above zero: the
# negative lanes (the odd symmetry, and the only branch in the
# composition), the lanes past |x| = 4 (the tail, where `t` goes to zero
# and `exp(-x^2)` underflows) and the lanes near zero. Both kernels carry
# all three; `geglu`'s are counted on what its gate hands the composition,
# after the 1/sqrt(2).
for k in "${erf_red[@]}"; do
  erf_shape="$(awk -v want="$k" '$1 == "kernel" && $2 == want {f=1} f && /^  index /{print; exit}' "$work/erf.out")"
  case "$erf_shape" in
    *negative=0\ *) fail "$k's corpus has no negative lane, so the odd symmetry is not being tested: $erf_shape" ;;
    *\ tail=0\ *) fail "$k's corpus never reaches |x| > 4, so 7.1.26's tail is not being tested: $erf_shape" ;;
    *near_zero=0) fail "$k's corpus has no lane near zero: $erf_shape" ;;
    *) echo "PASS  corpus: $k covers the negative half, the tail and the neighbourhood of zero ($erf_shape)" ;;
  esac
  erf_positive_shape="$(awk -v want="$k" '$1 == "kernel" && $2 == want {f=1} f && /^  index /{print; exit}' "$work/erf-positive.out")"
  case "$erf_positive_shape" in
    *negative=0\ *) echo "PASS  corpus: $k's control corpus has no negative lane ($erf_positive_shape)" ;;
    *) fail "$k's control corpus has negative lanes, so it is not a control: $erf_positive_shape" ;;
  esac
done

# The trigonometric corpus, held the same way. Each of these counts is a
# claim the family's comments make, and holding it above zero is what turns
# the claim into a measurement:
#
#   negative      the odd functions have a half the even ones do not
#   past_pi       the range reduction is doing work, not just a polynomial
#   big           the reach of sinh and cosh (|x| = 30 is 5.3e12)
#   q2, q3        the two quadrants where atan2 is a whole `pi` away from
#                 `atan(a / b)`, which is what the sign logic is for
#   axis          the `y = 0` lanes, both signs of the numerator
#   origin        `atan2(0, 0)`, the one lane of the sweep that is pinned
#   rem_negative  a negative dividend, which is where truncated division
#                 and floored division part company
#   rem_smaller   `|a| < |b|`, where the answer is the dividend
#   rem_over_half the lanes where IEEE `remainder` would answer something
#                 else. Without these, `fmod` and `remainder` would be the
#                 same function on this corpus and `remf`'s semantics would
#                 be a sentence rather than a measurement
trig_shape="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/trig.out")"
[ -n "$trig_shape" ] || fail "trig_diff printed no index line"
for field in negative past_pi big q2 q3 axis origin rem_negative rem_smaller rem_over_half; do
  value="$(printf '%s\n' "$trig_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
  [ -n "$value" ] || fail "the trigonometric index line names no $field: $trig_shape"
  [ "$value" -gt 0 ] ||
    fail "the trigonometric corpus has $field=0, so that claim is not being tested: $trig_shape"
done
echo "PASS  corpus: trig_sweep covers every lane class the seven operations need ($trig_shape)"

# The element format corpora, one `index` line a kernel. Each count is a
# claim the corpus makes and run.sh holds above zero:
#
#   i16   negative, add_wrapped, mul_wrapped, shift_wrapped, extremes
#         Without the three wrap counts an i32 `addi` would agree on every
#         lane, and the tag would be saying nothing; `extremes` is the two
#         pinned lanes that hold -32768 and 32767.
#   i64   beyond_i32, products_beyond_i32
#         Without these an i32 `muli` would agree everywhere, and the
#         width would be a spelling rather than an answer.
#         products_inside_2p52 is the other side of the same coin: it must
#         be every lane, because past 2^52 the `List[Float]` channel stops
#         being exact and nothing here would be a bit-exact claim.
#   tf32  off_grid, near_ties, subnormal, infinite, rounded_on_upload
#         A corpus on the tf32 grid would let a truncating conversion pass
#         for a rounding one, and one without ties would not see
#         ties-to-even at all.
#   i4    negative, add_wrapped, mul_wrapped, shift_differs, nibble_values
#         `negative` and `shift_differs` are the same lanes counted twice
#         over, and they are what makes the SIGN of the widening visible:
#         with none of them the two shift segments would be one segment
#         written twice. `nibble_values` must be all sixteen, so no
#         encoding of the format is missing from the corpus.
for kernel in dtype_i16 dtype_i64 dtype_tf32 dtype_i4 pack_roundtrip; do
  dtype_shape="$(awk -v want="$kernel" '/^kernel /{cur=$2} cur == want && /^  index /{sub(/^  index /, ""); print; exit}' "$work/dtype.out")"
  [ -n "$dtype_shape" ] || fail "dtype_diff printed no index line for $kernel"
  case "$kernel" in
    dtype_i16) fields="negative add_wrapped mul_wrapped shift_wrapped extremes" ;;
    dtype_i64) fields="negative beyond_i32 products_beyond_i32 products_inside_2p52" ;;
    dtype_i4|pack_roundtrip) fields="negative add_wrapped mul_wrapped shift_differs nibble_values" ;;
    *) fields="off_grid near_ties subnormal infinite rounded_on_upload" ;;
  esac
  for field in $fields; do
    value="$(printf '%s\n' "$dtype_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
    [ -n "$value" ] || fail "$kernel's index line names no $field: $dtype_shape"
    [ "$value" -gt 0 ] ||
      fail "$kernel has $field=0, so that claim is not being tested: $dtype_shape"
  done
  echo "PASS  corpus: $kernel covers every lane class its format needs ($dtype_shape)"
done

# Every i64 product has to be inside 2^52, not merely some of them: that is
# where the host channel stops being exact, and one lane past it would make
# the whole kernel's bit-exact verdict meaningless.
i64_shape="$(awk '/^kernel dtype_i64 /{f=1} f && /^  index /{sub(/^  index /, ""); print; exit}' "$work/dtype.out")"
i64_lanes="$(printf '%s\n' "$i64_shape" | tr ' ' '\n' | sed -n 's/^lanes=//p')"
i64_inside="$(printf '%s\n' "$i64_shape" | tr ' ' '\n' | sed -n 's/^products_inside_2p52=//p')"
[ "$i64_inside" = "$i64_lanes" ] ||
  fail "the i64 corpus has $i64_inside of $i64_lanes products inside 2^52; past that the List[Float] channel is not exact: $i64_shape"
echo "PASS  corpus: every i64 product is inside 2^52, so the host channel is exact ($i64_inside of $i64_lanes)"

# The same kernel past that edge, through the typed DeviceBuffer[Int] transfer
# (std/gpu 'upload'), against tileref's Int twin. Each field is a claim: lanes
# beyond 2^53, lanes whose Int is not a Float at all (the Float channel would
# have rounded them), and products that wrapped at 2^64 (the device wraps).
big_shape="$(awk '/^kernel dtype_i64_big /{f=1} f && /^  index /{sub(/^  index /, ""); print; exit}' "$work/dtype.out")"
[ -n "$big_shape" ] || fail "dtype_diff printed no index line for dtype_i64_big"
for field in negative beyond_2p53 not_a_float products_wrapped; do
  value="$(printf '%s\n' "$big_shape" | tr ' ' '\n' | sed -n "s/^$field=//p")"
  [ -n "$value" ] || fail "dtype_i64_big's index line names no $field: $big_shape"
  [ "$value" -gt 0 ] ||
    fail "dtype_i64_big has $field=0, so that claim is not being tested: $big_shape"
done
echo "PASS  corpus: dtype_i64_big covers lanes past 2^53, lanes no Float holds, and wrapped products ($big_shape)"

# leetgpu 14's corpus is two claims in one line. A flock where every agent
# has a neighbour would never take the branch that keeps an agent's own
# velocity, and one where none does would leave all three reductions with
# nothing to fold; both counts are held above zero.
agents_shape="$(sed -n 's/^probe agents //p' "$work/reduced.out" | tail -n 1)"
case "$agents_shape" in
  *isolated=0\ *) fail "no agent in the flocking corpus is alone, so the empty-neighbourhood branch is not being tested: $agents_shape" ;;
  *crowded=0) fail "every agent in the flocking corpus is alone, so nothing is ever averaged: $agents_shape" ;;
  *) echo "PASS  corpus: the flock has isolated agents and crowded ones ($agents_shape)" ;;
esac

# A nearest neighbour is only an answer where it is unique: the fold order
# of a reduction is not specified, so a point with two equally near
# neighbours is the same undefined case as a scatter with two lanes on one
# element. gath_diff counts the ties and this is where the count is held to
# zero.
nearest_ties="$(awk '/^kernel nearest_idx /{f=1} f && /^  index /{print; exit}' "$work/gath.out")"
case "$nearest_ties" in
  *nearest_ties=0) echo "PASS  corpus: no point has two equally near neighbours ($nearest_ties)" ;;
  *) fail "the point cloud has a tie, so nearest_idx's answer is not defined there: $nearest_ties" ;;
esac

# THE SEQUENCE FAMILY'S CORPUS, and it is a measurement rather than a
# sentence. A sequence of launches is only a sequence if a later launch
# reads what an earlier one wrote; a corpus where it does not is a corpus
# where every mutant below would be forgiven and every verdict would still
# be green. seq_diff prints, for each sequence, how many lanes of the
# ANSWER change when the intermediate is put back to what it was uploaded
# with -- both sides the fake device, so this is a property of the corpus
# and the references and not of the GPU.
#
# The twenty problems must be above zero. `decoupled` must be exactly zero:
# it is two launches whose second does not read the first's output, and it
# is the control that says the counter can print a zero at all. Without
# it, "has never printed zero" and "cannot print zero" look the same.
# `flash` and `flash_bf16` are in neither list: each is ONE launch, so there
# is no earlier launch for its answer to depend on, and their corpus claim
# is the `probe flash` line held further down instead (the bf16 kernel reads
# the same q, k and v, rounded to bf16).
for s in lora attention matpow swiglu apsp causal alibi window sinks decay cce mha xattn gqa grpo kmeans \
  kv attnbwd linattn ols gpt2 llama; do
  seq_shape="$(awk -v want="$s" '$1 == "sequence" && $2 == want {f=1} f && /^  index /{print; exit}' "$work/seq.out")"
  case "$seq_shape" in
    *changed_by_first=0) fail "$s's answer does not depend on its earlier launches, so it is not a sequence: $seq_shape" ;;
    *) echo "PASS  corpus: $s's answer depends on what an earlier launch wrote ($seq_shape)" ;;
  esac
done
seq_control_shape="$(awk '$1 == "sequence" && $2 == "decoupled" {f=1} f && /^  index /{print; exit}' "$work/seq.out")"
case "$seq_control_shape" in
  *changed_by_first=0) echo "PASS  corpus: the decoupled control's answer depends on no earlier launch ($seq_control_shape)" ;;
  *) fail "the decoupled control's second launch reads the first's output, so it is not a control: $seq_control_shape" ;;
esac

# THE NEGATIVE CONTROL OF flash_bf16's TOLERANCE (seq_diff.dawn's
# `tolerance_of` says why it is 2^-16 * max|v|): the reference that never
# narrows p must be judged red. The host line needs no GPU and is held on
# every driver, so a loosened tolerance cannot hide behind a blocked one;
# the device line is the same judgement with the device's answer in the
# chair, held when the sequence family ran.
unrounded_host="$(grep -c '^control unrounded-reference host sequence=flash_bf16 verdict differ:result ' "$work/seq.out" || true)"
[ "$unrounded_host" = 1 ] ||
  { grep '^control unrounded-reference' "$work/seq.out" >&2 || true
    fail "flash_bf16's tolerance judged the reference that never narrows p as something other than differ:result"; }
echo "PASS  control: flash_bf16's tolerance reds the reference that forgets to narrow p ($(sed -n 's/^control unrounded-reference host .* miss //p' "$work/seq.out" | sed -n 1p))"
if [ "$seq_verdict" = pass ]; then
  unrounded_device="$(grep -c '^control unrounded-reference device sequence=flash_bf16 verdict differ:result$' "$work/seq.out" || true)"
  [ "$unrounded_device" = 1 ] ||
    { grep '^control unrounded-reference' "$work/seq.out" >&2 || true
      fail "the device's answer was not told apart from the reference that never narrows p"; }
  echo "PASS  control: the device's flash_bf16 answer is not the answer of a reference that skips the p narrowing"
fi

# Both scales of the reader recording retain the strict rounded-p witness.
for demo in flash_demo flash_demo_scaled; do
  grep -q "^control unrounded-reference host sequence=$demo verdict differ:result " "$work/seq.out" ||
    fail "$demo: strict tolerance accepted an unrounded probability reference"
  if [ "$seq_verdict" = pass ]; then
    grep -q "^control unrounded-reference device sequence=$demo verdict differ:result$" "$work/seq.out" ||
      fail "$demo: device answer did not reject the unrounded reference"
  fi
  echo "PASS  control: $demo rejects the unrounded probability reference"
done

# `repeat`'s two boundaries. A repetition whose count is a host value can be
# off by one in a way every sequence above would agree with, because they
# would all be off by one together.
seq_repeat="$(sed -n 's/^probe repeat //p' "$work/seq.out" | tail -n 1)"
[ "$seq_repeat" = "one_round_equals_single=true zero_rounds_equals_upload=true" ] ||
  fail "repeat(n) does not agree with itself at its boundaries: $seq_repeat"
echo "PASS  repeat: one round is the single-round sequence and zero rounds leave every buffer as uploaded"

# The mutants of the judgement itself, by NAME and by COUNT. Each is a
# transformation of the sequence applied to the real device while the fake
# device answers the honest one, and the table below is the whole claim:
# which sequences each one reaches, and which it must leave alone.
#
#   second-launch-sees-stale-buffer
#       the driver puts the intermediate's uploaded contents back just
#       before the launch that reads it -> every problem reds. The
#       decoupled control does not, which is the same argument knife 14's
#       collision-free corpus makes: the mutant catches the DEPENDENCY and
#       not the presence of a second launch.
#   launch-order-swapped
#       the launches are issued in reverse -> four of the five problems
#       red. `apsp` does NOT, and not by luck: Floyd-Warshall's rounds
#       commute. Split a shortest path at the LAST of its intermediates to
#       be processed and both halves were finished before that round, in
#       any order, so one pass over every k is correct however the k are
#       ordered. What the sequence owes is that all sixteen run, which is
#       last-launch-dropped's job, not that they run in order. Algebra
#       again, the way knife 10's exact tier and knife 14's were: recorded
#       here because a reader who expected a red would otherwise call this
#       a hole.
#   last-launch-dropped
#       the final launch never happens -> everything reds, the control
#       included. This is the one that says the launches all happen.
#   grid-of-later-launch-copied-from-the-first
#       copy the first grid, bounded on each axis by the original valid
#       grid of that step. Too few blocks must still produce the measured
#       numerical reds; an out-of-view launch is never a witness. In
#       particular GPT-2's 64x1x1 first grid becomes 1x1x1 on its 1x6x1
#       QKV step, leaving valid columns unwritten without exceeding rows.
#       A projected grid equal to the original, or a changed axis the
#       kernel does not read, can remain green. The CCE pair is excluded
#       explicitly rather than turning its former UB into a guarantee.

seq_reds="second-launch-sees-stale-buffer:lora launch-order-swapped:lora last-launch-dropped:lora"
seq_reds="$seq_reds second-launch-sees-stale-buffer:attention launch-order-swapped:attention"
seq_reds="$seq_reds last-launch-dropped:attention grid-of-later-launch-copied-from-the-first:attention"
seq_reds="$seq_reds second-launch-sees-stale-buffer:matpow launch-order-swapped:matpow last-launch-dropped:matpow"
seq_reds="$seq_reds second-launch-sees-stale-buffer:swiglu launch-order-swapped:swiglu"
seq_reds="$seq_reds last-launch-dropped:swiglu grid-of-later-launch-copied-from-the-first:swiglu"
seq_reds="$seq_reds second-launch-sees-stale-buffer:apsp last-launch-dropped:apsp"
for c in causal alibi window sinks; do
  seq_reds="$seq_reds second-launch-sees-stale-buffer:$c launch-order-swapped:$c"
  seq_reds="$seq_reds last-launch-dropped:$c grid-of-later-launch-copied-from-the-first:$c"
done
for c in decay cce; do
  seq_reds="$seq_reds second-launch-sees-stale-buffer:$c launch-order-swapped:$c last-launch-dropped:$c"
done
seq_reds="$seq_reds second-launch-sees-stale-buffer:mha launch-order-swapped:mha"
seq_reds="$seq_reds last-launch-dropped:mha grid-of-later-launch-copied-from-the-first:mha"
for c in xattn gqa grpo; do
  seq_reds="$seq_reds second-launch-sees-stale-buffer:$c launch-order-swapped:$c"
  seq_reds="$seq_reds last-launch-dropped:$c grid-of-later-launch-copied-from-the-first:$c"
done
seq_reds="$seq_reds second-launch-sees-stale-buffer:kmeans launch-order-swapped:kmeans"
seq_reds="$seq_reds last-launch-dropped:kmeans"
seq_reds="$seq_reds second-launch-sees-stale-buffer:kv launch-order-swapped:kv last-launch-dropped:kv"
for c in attnbwd linattn; do
  seq_reds="$seq_reds second-launch-sees-stale-buffer:$c launch-order-swapped:$c"
  seq_reds="$seq_reds last-launch-dropped:$c grid-of-later-launch-copied-from-the-first:$c"
done
seq_reds="$seq_reds second-launch-sees-stale-buffer:ols launch-order-swapped:ols last-launch-dropped:ols"
# Knife 21's two blocks take all four. Both begin with a normalisation over
# one row a block and follow it with a projection whose grid's SECOND axis
# is the output's column tiles (six of them for GPT-2's packed QKV, four
# heads for Llama's Q), so copying the first launch's Nx1x1 grid onto the
# second leaves all but one of those tiles unwritten: the mutant that three
# of the twenty-one sequences before them are immune to is not idempotent
# here.
for c in gpt2 llama; do
  seq_reds="$seq_reds second-launch-sees-stale-buffer:$c launch-order-swapped:$c"
  seq_reds="$seq_reds last-launch-dropped:$c grid-of-later-launch-copied-from-the-first:$c"
done
# `flash` is one launch, so the only one of the four that can change it is
# the one that drops that launch: the stale-buffer mutant puts back an
# output nothing has written yet, and there is no second launch to reorder
# or to hand the first one's grid.
seq_reds="$seq_reds last-launch-dropped:flash"
seq_reds="$seq_reds last-launch-dropped:flash_bf16"
seq_reds="$seq_reds last-launch-dropped:flash_demo last-launch-dropped:flash_demo_scaled"
seq_reds="$seq_reds last-launch-dropped:decoupled"
if [ "$seq_verdict" = pass ]; then
  seq_probe="$(sed -n 's/^probe mutants //p' "$work/seq.out" | tail -n 1)"
  [ "$seq_probe" = "red=84 $seq_reds" ] ||
    { printf 'wanted: red=84 %s\ngot:    %s\n' "$seq_reds" "$seq_probe" >&2
      fail "the sequence mutants' red set moved"; }
  [ "$(grep -c '^mutant ' "$work/seq.out" || true)" = 107 ] || fail "defined sequence probe count changed"
  [ "$(grep -c '^probe excluded-ub grid-of-later-launch-copied-from-the-first:cce$' "$work/seq.out" || true)" = 1 ] ||
    fail "the CCE grid UB exclusion is missing or repeated"
  echo "PASS  mutant: the four sequence mutants red on exactly 84 of 107 defined pairs, by name; CCE grid UB excluded"
  seq_controls="$(grep -c '^control intermediate-round-tripped ' "$work/seq.out" || true)"
  seq_controls_moved="$(grep -c '^control intermediate-round-tripped .* verdict differ:result$' "$work/seq.out" || true)"
  if [ "$seq_controls" != 27 ] || [ "$seq_controls_moved" != 0 ]; then
    cat "$work/seq.out" >&2
    fail "the round-trip control moved a verdict: $seq_controls_moved of $seq_controls"
  fi
  echo "PASS  control: sending an intermediate through the host and back changes no sequence's verdict (27 of 27)"
else
  echo "SKIP  mutant: the sequence mutants are not verifiable on this driver: the clean run is $seq_verdict, before any launch reaches the device"
fi

# The fused attention kernel's two corpus claims, both on the fake device and
# so both independent of the driver. Every query row's maximum score must be
# outside the first FA_BK keys (otherwise the online rescale only ever
# multiplies by exp(0) and a kernel without it would pass), and the online
# softmax's answer must be inside the tolerance of the three launches it
# replaces, over the same buffers.
flash_probe="$(sed -n 's/^probe flash //p' "$work/seq.out" | tail -n 1)"
case "$flash_probe" in
  rows_raised=64\ fused_vs_three_launch=*) ;;
  *) fail "the fused attention's corpus no longer raises every row's maximum after the first key block: $flash_probe" ;;
esac
flash_miss="${flash_probe#*fused_vs_three_launch=}"
flash_miss="${flash_miss%% *}"
python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) <= 1.0 else 1)" "$flash_miss" ||
  fail "the online softmax is outside the tolerance of the three-launch chain on the fake device: $flash_probe"
echo "PASS  corpus: every row's maximum rises after the first key block, and the online softmax is ${flash_miss} tolerances from the three launches"

# The measurement the composition's doc comment claims: 7.1.26's absolute
# error is at most 1.5e-7. `erf_sweep` puts the device's erf beside an
# accurate series with nothing multiplied on top, so the number on its
# `error` line IS that error, and this is where the claim is a gate rather
# than a sentence. Held above zero as well: an error of exactly zero would
# mean the reference had become the kernel's own code path.
if [ "$erf_verdict" = pass ]; then
  as_error="$(awk '$1 == "kernel" && $2 == "erf_sweep" {f=1} f && $1 == "error" {print $NF; exit}' "$work/erf.out")"
  python3 -c "
import sys
e = float(sys.argv[1])
if not (0.0 < e <= 1.5e-7):
    print(f'the sweep measured {e:.3e}, outside (0, 1.5e-7]: 7.1.26 does not have the error its doc comment claims')
    sys.exit(1)
print(f'PASS  measured: Abramowitz-Stegun 7.1.26 is out by {e:.3e} on the device, inside its 1.5e-7 bound')
" "$as_error" || fail "the erf composition's measured error is outside the bound it claims ($as_error)"
fi

# ---- native, the scalar-parameter kernels (tileir 0.12.0)
#
# The verdict is the usual one. What is new is what the cases do: each cubin
# is launched on more than one value of its scalar, three cases put garbage
# in the upper 32 bits of the 8-byte argument word (docs/tileir-k4-design.md
# 3.6's assumption that the driver reads the declared width), and the
# transcript's `probe scalars` line says whether the answers moved with the
# value.
build_native "$root/std" "$work/scalar.bin" "$here/scalar_diff.dawn"
rc=0
device "$work/scalar.bin" "${scalar_cubins[@]}" > "$work/scalar.out" 2> "$work/scalar.err" || rc=$?
cat "$work/scalar.out"
scalar_verdict="$(verdict_of "$work/scalar.out")"
case "$scalar_verdict" in
  pass) [ "$rc" = 0 ] || fail "verdict pass with exit $rc"
        echo "PASS  native: the ${#scalars[@]} scalar-parameter kernels agree with the fake device bit for bit on every value" ;;
  blocked:*) [ "$rc" = 0 ] || fail "verdict $scalar_verdict with exit $rc"
        echo "BLOCKED  native: the driver refused before a result could be compared: $scalar_verdict" ;;
  fail) cat "$work/scalar.err" >&2; fail "the device answered and disagreed with the fake device on a scalar-parameter kernel (see the transcript above)" ;;
  *) cat "$work/scalar.err" >&2; fail "scalar_diff printed no verdict (exit $rc)" ;;
esac
[ -n "$note" ] || note="$(sed -n 's/^  note  //p' "$work/scalar.out" | sed -n 1p)"

# The fixed-six family is part of the normal device gate, sharing one real
# handler across the complete runtime-length and projection replay.
build_native "$root/std" "$work/read-layout.bin" "$here/read_layout_diff.dawn"
device "$work/read-layout.bin" "${read_layout_cubins[@]}" > "$work/read-layout.out" 2> "$work/read-layout.err" || {
  cat "$work/read-layout.out" "$work/read-layout.err" >&2
  fail "read layout runtime reference or launch refused"
}
cat "$work/read-layout.out"
[ "$(verdict_of "$work/read-layout.out")" = pass ] || fail "read layout reference differs"
if [ -n "${READ_LAYOUT_EVIDENCE:-}" ]; then
  mkdir -p "$READ_LAYOUT_EVIDENCE"
  "$root/bin/dawn" run "$asm_proj" -- --read-layout-programs > "$READ_LAYOUT_EVIDENCE/programs.txt" || fail "read layout identity recording"
  cp "$work/read-layout.out" "$work/read-layout.err" "$READ_LAYOUT_EVIDENCE/"
  for k in "${read_layout_kernels[@]}"; do cp "$work/$k.cubin" "$golden/$k.tilebc" "$golden/$k.mlir" "$READ_LAYOUT_EVIDENCE/"; done
  (cd "$READ_LAYOUT_EVIDENCE" && sha256sum programs.txt *.tilebc *.cubin) > "$READ_LAYOUT_EVIDENCE/SHA256SUMS"
fi
echo "PASS  native: read layout grouped coordinates, dynamic prefixes and BF16 score mask"

build_native "$root/std" "$work/entry6.bin" "$here/entry6_diff.dawn"
device "$work/entry6.bin" "${entry6_cubins[@]}" > "$work/entry6.out" 2> "$work/entry6.err" || {
  cat "$work/entry6.out" "$work/entry6.err" >&2
  fail "entry6 runtime reference or launch refused"
}
cat "$work/entry6.out"
[ "$(verdict_of "$work/entry6.out")" = pass ] || fail "entry6 runtime reference differs"
echo "PASS  native: entry6 dynamic prefix and projected storage agree exactly"
if [ -n "${ENTRY6_DEVICE_EVIDENCE:-}" ]; then
  mkdir -p "$ENTRY6_DEVICE_EVIDENCE"
  "$root/bin/dawn" run "$asm_proj" -- --entry6-programs > "$ENTRY6_DEVICE_EVIDENCE/entry6.programs.txt" 2> "$work/entry6.identity.err" ||
    { cat "$work/entry6.identity.err" >&2; fail "entry6 identity recording failed"; }
  while read -r kernel program; do
    case "$kernel" in entry6_dynamic|entry6_project1|entry6_project3) ;; *) fail "unexpected entry6 program identity";; esac
    printf '%s\n' "$program" > "$ENTRY6_DEVICE_EVIDENCE/$kernel.prog"
  done < "$ENTRY6_DEVICE_EVIDENCE/entry6.programs.txt"
  cp "$work/entry6.out" "$work/entry6.err" "$ENTRY6_DEVICE_EVIDENCE/"
  for k in "${entry_six[@]}"; do
    cp "$work/$k.cubin" "$golden/$k.tilebc" "$golden/$k.mlir" "$ENTRY6_DEVICE_EVIDENCE/"
  done
  (cd "$ENTRY6_DEVICE_EVIDENCE" && sha256sum *.prog *.tilebc *.cubin) > "$ENTRY6_DEVICE_EVIDENCE/SHA256SUMS"
fi


# The scalar corpus, held field by field. `garbage` is the cases that hand the
# device a word with garbage in its upper half; zero would mean the
# assumption was never tested. `masked` is the lanes the mask bound switched
# off in the n=5 case. The probe line says the answers MOVED with the value
# (`distinct`) and that the garbage cases answered what their clean twin did
# (`highbits=ignored`): `same` there would mean the scalar never arrived.
scalar_shape_line="$(awk '/^  index /{sub(/^  index /, ""); print; exit}' "$work/scalar.out")"
[ -n "$scalar_shape_line" ] || fail "scalar_diff printed no index line"
scalar_probe="$(sed -n 's/^probe scalars //p' "$work/scalar.out" | tail -n 1)"
if [ "$scalar_verdict" = pass ]; then
  for field in garbage masked; do
    value="$(printf '%s\n' "$scalar_shape_line" | tr ' ' '\n' | sed -n "s/^$field=//p")"
    [ "$value" -gt 0 ] 2> /dev/null ||
      fail "the scalar corpus has $field=$value, so that claim is not tested: $scalar_shape_line"
  done
  [ "$scalar_probe" = "highbits=ignored scales=distinct lens=distinct trips=distinct" ] ||
    fail "the scalar probe is not the one the claims need ($scalar_probe)"
  echo "PASS  corpus: the answers move with every scalar, the garbage-high-half cases answer what their clean words do ($scalar_shape_line $scalar_probe)"
else
  echo "SKIP  corpus: the scalar counts are not verifiable on this driver ($scalar_verdict)"
fi

# The tier summary and the fold-order probe go into the ledger note: the
# probe is a RECORD and not an assertion (docs 6.5), so a tileiras upgrade
# that changes the device's reduction tree shows up in the ledger rather
# than in a red run.
tiers="$(sed -n 's/^tiers //p' "$work/reduced.out" | tail -n 1) 2d:$(sed -n 's/^tiers //p' "$work/twod.out" | tail -n 1)"
tiers="$tiers strided:$(sed -n 's/^tiers //p' "$work/strided.out" | tail -n 1)"
tiers="$tiers int:$(sed -n 's/^tiers //p' "$work/ints.out" | tail -n 1)"
tiers="$tiers wide:$(sed -n 's/^tiers //p' "$work/wide.out" | tail -n 1)"
tiers="$tiers gath:$(sed -n 's/^tiers //p' "$work/gath.out" | tail -n 1)"
tiers="$tiers scan:$(sed -n 's/^tiers //p' "$work/scan.out" | tail -n 1)"
tiers="$tiers atom:$(sed -n 's/^tiers //p' "$work/atom.out" | tail -n 1)"
tiers="$tiers erf:$(sed -n 's/^tiers //p' "$work/erf.out" | tail -n 1)"
tiers="$tiers trig:$(sed -n 's/^tiers //p' "$work/trig.out" | tail -n 1)"
tiers="$tiers dtype:$(sed -n 's/^tiers //p' "$work/dtype.out" | tail -n 1)"
if [ "${#arch_ran[@]}" -gt 0 ]; then
  tiers="$tiers arch:$(sed -n 's/^tiers //p' "$work/arch.out" | tail -n 1)"
fi
tiers="$tiers shape:$(sed -n 's/^tiers //p' "$work/shape.out" | tail -n 1)"
tiers="$tiers loop:$(sed -n 's/^tiers //p' "$work/loop.out" | tail -n 1)"
tiers="$tiers attr:$(sed -n 's/^tiers //p' "$work/attr.out" | tail -n 1)"
tiers="$tiers hint:$(sed -n 's/^tiers //p' "$work/hint.out" | tail -n 1)"
tiers="$tiers dbg:$(sed -n 's/^tiers //p' "$work/assert.out" | tail -n 1)"
tiers="$tiers global:$(sed -n 's/^tiers //p' "$work/global.out" | tail -n 1)"
tiers="$tiers syms:$(sed -n 's/^tiers //p' "$work/sym.out" | tail -n 1)"
tiers="$tiers alloca:$(sed -n 's/^tiers //p' "$work/alloca.out" | tail -n 1)"
tiers="$tiers seq:$(sed -n 's/^tiers //p' "$work/seq.out" | tail -n 1)"
tiers="$tiers scalar:$(sed -n 's/^tiers //p' "$work/scalar.out" | tail -n 1)"
probe="$(sed -n 's/^probe fold-order //p' "$work/reduced.out" | tail -n 1)"
scan_probe="$(awk '/^  order /{sub(/^  order /, ""); print; exit}' "$work/scan.out")"
erf_probe="$(sed -n 's/^probe as-error //p' "$work/erf.out" | tail -n 1)"
trig_probe="$(sed -n 's/^probe per-op //p' "$work/trig.out" | tail -n 1)"
attr_probe="$(sed -n 's/^probe attrs //p' "$work/attr.out" | tail -n 1)"
hint_probe_line="$(sed -n 's/^probe hints //p' "$work/hint.out" | tail -n 1)"
seq_launch_probe="$(sed -n 's/^probe launches //p' "$work/seq.out" | tail -n 1)"
loop_probe="$(sed -n 's/^probe rounds //p' "$work/loop.out" | tail -n 1)"
sym_probe="$(sed -n 's/^probe symbols //p' "$work/sym.out" | tail -n 1)"
echo "      tiers: $tiers; fold-order probe: $probe; scan order: $scan_probe; erf error: $erf_probe;"\
  " per-op miss: $trig_probe; sequence launches: $seq_launch_probe; loop rounds: $loop_probe"

# Every operator and supported format, including typed full-width i64.
build_native "$root/std" "$work/bitwise.bin" "$here/bitwise_diff.dawn"
bitwise_cubins=()
for k in "${bitwise_kernels[@]}"; do bitwise_cubins+=("$work/$k.cubin"); done
rc=0
device "$work/bitwise.bin" "${bitwise_cubins[@]}" > "$work/bitwise.out" 2> "$work/bitwise.err" || rc=$?
cat "$work/bitwise.out"
bitwise_verdict="$(sed -n 's/^tile-gpu-diff: //p' "$work/bitwise.out" | tail -n 1)"
case "$bitwise_verdict" in
  pass) ;;
  blocked:*) ;;
  *) cat "$work/bitwise.err" >&2; fail "bitwise_diff disagreed or printed no verdict (exit $rc)" ;;
esac

# Every operator and supported format, including typed full-width i64.
build_native "$root/std" "$work/shift.bin" "$here/shift_diff.dawn"
shift_cubins=()
for k in "${shift_kernels[@]}"; do shift_cubins+=("$work/$k.cubin"); done
rc=0
device "$work/shift.bin" "${shift_cubins[@]}" > "$work/shift.out" 2> "$work/shift.err" || rc=$?
cat "$work/shift.out"
shift_verdict="$(sed -n 's/^tile-gpu-diff: //p' "$work/shift.out" | tail -n 1)"
case "$shift_verdict" in
  pass) ;;
  blocked:*) ;;
  *) cat "$work/shift.err" >&2; fail "shift_diff disagreed or printed no verdict (exit $rc)" ;;
esac

# Pure branches use the same independent reference on every device and the interpreter.
build_native "$root/std" "$work/staged.bin" "$here/staged_if_diff.dawn"
staged_cubins=()
for k in "${staged_kernels[@]}"; do staged_cubins+=("$work/$k.cubin"); done
rc=0
device "$work/staged.bin" "${staged_cubins[@]}" > "$work/staged.out" 2> "$work/staged.err" || rc=$?
cat "$work/staged.out"
staged_verdict="$(sed -n 's/^tile-gpu-diff: //p' "$work/staged.out" | tail -n 1)"
case "$staged_verdict" in
  pass) ;;
  blocked:*) ;;
  *) cat "$work/staged.err" >&2; fail "staged_if_diff disagreed or printed no verdict (exit $rc)" ;;
esac

# The reader recording's numerical controls must produce valid cubins and
# launch before the independent sequence oracle rejects their answers.
for m in flash-demo-scale-constant flash-demo-last-kv flash-demo-no-rescale; do
  variant="$work/$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  "$root/bin/dawn" run "$asm_proj" -- flash_attn_bf16_demo --bytecode "$work/$m.tilebc" > "$work/$m.record.out" 2> "$work/$m.record.err" ||
    { cat "$work/$m.record.err" >&2; fail "$m failed before recording"; }
  assemble_golden flash_attn_bf16_demo "$work/$m.tilebc" "$work/$m.cubin"
  broken_cubins=()
  for k in "${seq_order[@]}"; do
    if [ "$k" = flash_attn_bf16_demo ]; then broken_cubins+=("$work/$m.cubin")
    else broken_cubins+=("$work/$k.cubin"); fi
  done
  rc=0
  device "$work/seq.bin" "${broken_cubins[@]}" > "$work/$m.device.out" 2> "$work/$m.device.err" || rc=$?
  [ "$rc" != 0 ] && grep -A8 '^sequence flash_demo_scaled ' "$work/$m.device.out" | grep -q 'verdict differ:result' ||
    { cat "$work/$m.device.err" >&2; fail "$m did not reach the reader numerical oracle"; }
  grep -A6 '^sequence flash_demo_scaled ' "$work/$m.device.out" | grep -q 'launch=ok sync=ok download=ok' ||
    fail "$m did not successfully launch and download"
  echo "PASS  mutant: $m (valid cubin, launch and independent numerical oracle red)"
done
cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"

# The same assembled module remains valid for these three wrong numerical
# programs. Their first runtime sample must reach a successful raw download
# and then fail the independent scalar reference, never a device refusal.
for m in entry6-n-constant entry6-view-capacity entry6-loop-floor; do
  variant="$work/$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  "$root/bin/dawn" run "$asm_proj" -- entry6_dynamic --bytecode "$work/$m.tilebc" > "$work/$m.record.out" 2> "$work/$m.record.err" ||
    { cat "$work/$m.record.err" >&2; fail "$m failed recording"; }
  assemble_golden entry6_dynamic "$work/$m.tilebc" "$work/$m.cubin"
  rc=0
  device "$work/entry6.bin" "$work/$m.cubin" "$work/entry6_project1.cubin" "$work/entry6_project3.cubin" > "$work/$m.device.out" 2> "$work/$m.device.err" || rc=$?
  [ "$rc" != 0 ] && grep -q '^  raw-f32 ' "$work/$m.device.out" && grep -q '^  verdict differ:result$' "$work/$m.device.out" ||
    { cat "$work/$m.device.out" "$work/$m.device.err" >&2; fail "$m did not reach its independent numerical oracle"; }
  if [ -n "${ENTRY6_DEVICE_EVIDENCE:-}" ]; then
    cp "$work/$m.cubin" "$work/$m.tilebc" "$work/$m.device.out" "$work/$m.device.err" "$ENTRY6_DEVICE_EVIDENCE/"
  fi
  echo "PASS  mutant: $m (valid cubin, launch and independent numerical oracle red)"
done
cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"

# Run the same persistent type, provenance, two-view and parser-span controls
# in each device round. They cannot substitute for the actual launches below.
ENTRY6_CONTROL_EVIDENCE="${READ_LAYOUT_EVIDENCE:-$work/read-source}/source-controls" \
  python3 "$golden/entry6-source-controls.py" > "$work/read-source-controls.log" 2>&1 || {
    cat "$work/read-source-controls.log" >&2; fail "read layout source or region controls";
  }
for m in read-group-axis read-group-zero read-group-div2 read-group-shift read-n-constant read-loop-floor read-view-capacity read-live-stride read-no-mask; do
  variant="$work/$m-tree"
  mkdir -p "$variant/scripts/tile-golden" "$variant/packages"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  cp -a "$root/packages/tileir" "$variant/packages/tileir"
  python3 "$golden/mutate.py" "$m" "$variant"
  proj="$variant/probe"
  mkdir -p "$proj/src"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$proj/src/main.dawn"
  cat > "$proj/dawn.toml" <<TOML
schema = 1
name = "read_layout_mutant"
[deps]
tileir = "$variant/packages/tileir"
tileref = "$root/packages/tileref"
TOML
  k=read_layout_g3
  if [ "$m" = read-no-mask ]; then k=read_mask; fi
  "$root/bin/dawn" run "$proj" -- "$k" --bytecode "$work/$m.tilebc" > "$work/$m.record.out" 2> "$work/$m.record.err" || {
    cat "$work/$m.record.err" >&2; fail "$m did not record";
  }
  assemble_golden "$k" "$work/$m.tilebc" "$work/$m.cubin"
  if [ "$m" != read-no-mask ]; then
    rc=0
    "$root/bin/dawn" run "$proj" -- --read-layout-structure > "$work/$m.structure.out" 2> "$work/$m.structure.err" || rc=$?
    case "$m" in
      read-group-*) fragment='read layout: grouped axis2 division by three' ;;
      read-loop-floor) fragment='read layout: effective loop bound' ;;
      *) fragment='read layout: dynamicShape and capacity stride' ;;
    esac
    [ "$rc" != 0 ] && grep -Fq "$fragment" "$work/$m.structure.err" || fail "$m structure did not reject"
  fi
  # Division by two can leave the logical index space. Its assembled program
  # is judged structurally, without treating an out-of-space launch as proof.
  if [ "$m" != read-group-div2 ]; then
    broken_cubins=()
    for name in "${read_layout_kernels[@]}"; do
      if [ "$name" = "$k" ]; then broken_cubins+=("$work/$m.cubin"); else broken_cubins+=("$work/$name.cubin"); fi
    done
    rc=0
    device "$work/read-layout.bin" "${broken_cubins[@]}" > "$work/$m.device.out" 2> "$work/$m.device.err" || rc=$?
    [ "$rc" != 0 ] && grep -q '^  raw-f32 ' "$work/$m.device.out" && grep -q '^  verdict differ:result$' "$work/$m.device.out" || {
      cat "$work/$m.device.err" >&2; fail "$m did not reach its independent numerical oracle";
    }
    [ "$(grep -c '^  raw-f32 ' "$work/$m.device.out")" = 296 ] &&
      grep -Eq '^probe read-layout modules=5 runtime-cases=296 failures=[1-9][0-9]* domain=refused$' "$work/$m.device.out" ||
      fail "$m did not complete every launch and download before its reference rejection"
    if [ "$m" = read-no-mask ]; then
      python3 - "$work/$m.device.out" <<'PYMASK'
from pathlib import Path
import sys
lines = Path(sys.argv[1]).read_text().splitlines()
whole = [lines[i+2] for i, line in enumerate(lines) if line.startswith('kernel read_mask n=16 ')]
assert len(whole) == 2 and all(x == '  verdict identical:reference' for x in whole), 'unmasked whole-tile control must stay green'
tails = [lines[i+2] for i, line in enumerate(lines) if line.startswith('kernel read_mask n=') and ' n=16 ' not in line]
assert tails and all(x == '  verdict differ:result' for x in tails), 'unmasked tail must fail the independent reference'
PYMASK
    fi
  fi
  if [ -n "${READ_LAYOUT_EVIDENCE:-}" ]; then
    cp "$work/$m.tilebc" "$work/$m.cubin" "$READ_LAYOUT_EVIDENCE/"
    for suffix in record.out record.err structure.out structure.err device.out device.err; do
      if [ -f "$work/$m.$suffix" ]; then cp "$work/$m.$suffix" "$READ_LAYOUT_EVIDENCE/"; fi
    done
  fi
  echo "PASS  mutant: $m (assembled; effective-domain structure or actual raw-download reference rejected)"
done

# A2 typed output witnesses use additional recordings from the same factory.
"$root/bin/dawn" run "$asm_proj" -- --flash-output-record "$gpu_name" "$work" > "$work/a2-record.out" 2> "$work/a2-record.err" ||
  { cat "$work/a2-record.err" >&2; fail "A2 sample recording failed"; }
for d in 32 64 128; do
  assemble_golden flash_attn_bf16 "$work/a2_d$d.tilebc" "$work/a2_d$d.cubin"
done
build_native "$root/std" "$work/flash-output.bin" "$here/flash_output_diff.dawn"
rc=0
device "$work/flash-output.bin" "$gpu_name" "$work/a2_d32.cubin" "$work/a2_d64.cubin" "$work/a2_d128.cubin" > "$work/flash-output.out" 2> "$work/flash-output.err" || rc=$?
cat "$work/flash-output.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/flash-output.out")" = pass ] ||
  { cat "$work/flash-output.err" >&2; fail "A2 typed output contract or dyadic precision witness failed"; }

# A valid BF16-rounding variant must assemble and launch, then fail the
# exact finite witness. The existing general flash tolerance is unchanged.
a2_tree="$work/a2-mutant"
mkdir -p "$a2_tree/scripts/tile-golden" "$work/a2-red"
cp "$golden/kernels.dawn" "$a2_tree/scripts/tile-golden/kernels.dawn"
python3 "$golden/mutate.py" flash-output-bf16 "$a2_tree"
cp "$a2_tree/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
"$root/bin/dawn" run "$asm_proj" -- --flash-output-record "$gpu_name" "$work/a2-red" > "$work/a2-red/record.out" 2> "$work/a2-red/record.err" ||
  { cat "$work/a2-red/record.err" >&2; fail "A2 precision mutant failed to record"; }
for d in 32 64 128; do
  assemble_golden flash_attn_bf16 "$work/a2-red/a2_d$d.tilebc" "$work/a2-red/a2_d$d.cubin"
done
cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
rc=0
device "$work/flash-output.bin" "$gpu_name" "$work/a2-red/a2_d32.cubin" "$work/a2-red/a2_d64.cubin" "$work/a2-red/a2_d128.cubin" > "$work/a2-red/device.out" 2> "$work/a2-red/device.err" || rc=$?
[ "$rc" != 0 ] || fail "A2 BF16 output precision mutant stayed green"
grep -q 'A2 finite dyadic mean' "$work/a2-red/device.err" ||
  { cat "$work/a2-red/device.err" >&2; fail "A2 precision mutant missed its named oracle"; }
echo "PASS  mutant: flash-output-bf16 (valid cubin, finite dyadic mean oracle red)"

# G14-1: the GEMM factory's three epilogues on this card, from the same
# factory and the architecture's selected plan. Exact corpus for the identity,
# the scale and the fused bias, relu and bf16 conversion; a tolerance tier for
# arbitrary bf16 inputs. The plans are unmeasured defaults, so this run is the
# only claim about them: they assemble, launch and compute on this card.
mkdir -p "$work/gemm"
"$root/bin/dawn" run "$asm_proj" -- --gemm-record "$gpu_name" "$work/gemm" > "$work/gemm/record.out" 2> "$work/gemm/record.err" ||
  { cat "$work/gemm/record.err" >&2; fail "gemm recording failed"; }
for k in gemm_bf16 gemm_scale_bf16 gemm_bias_relu_bf16; do
  assemble_golden "$k" "$work/gemm/$k.tilebc" "$work/gemm/$k.cubin"
done
build_native "$root/std" "$work/gemm.bin" "$here/gemm_diff.dawn"
rc=0
device "$work/gemm.bin" "$gpu_name" "$work/gemm/record.out" "$work/gemm/gemm_bf16.cubin" "$work/gemm/gemm_scale_bf16.cubin" "$work/gemm/gemm_bias_relu_bf16.cubin" > "$work/gemm.out" 2> "$work/gemm.err" || rc=$?
cat "$work/gemm.out"
gemm_result="$(verdict_of "$work/gemm.out")"
[ "$rc" = 0 ] && [ "$gemm_result" = pass ] ||
  { cat "$work/gemm.err" >&2; fail "gemm_diff disagreed with its independent reference (exit $rc)"; }

# Each numerical fault is a legal recording: it must assemble and launch and
# then be rejected by the named oracle of the epilogue it breaks.
for m in gemm-bias-after-convert gemm-relu-before-bias gemm-scale-dropped; do
  variant="$work/$m-tree"
  mkdir -p "$variant/scripts/tile-golden" "$work/$m-out"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  "$root/bin/dawn" run "$asm_proj" -- --gemm-record "$gpu_name" "$work/$m-out" > "$work/$m-out/record.out" 2> "$work/$m-out/record.err" ||
    { cat "$work/$m-out/record.err" >&2; fail "$m failed to record"; }
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  for k in gemm_bf16 gemm_scale_bf16 gemm_bias_relu_bf16; do
    assemble_golden "$k" "$work/$m-out/$k.tilebc" "$work/$m-out/$k.cubin"
  done
  rc=0
  device "$work/gemm.bin" "$gpu_name" "$work/$m-out/record.out" "$work/$m-out/gemm_bf16.cubin" "$work/$m-out/gemm_scale_bf16.cubin" "$work/$m-out/gemm_bias_relu_bf16.cubin" > "$work/$m-out/device.out" 2> "$work/$m-out/device.err" || rc=$?
  [ "$rc" != 0 ] || fail "$m stayed green"
  case "$m" in
    gemm-scale-dropped) oracle='scale exact: lane' ;;
    *) oracle='bias relu bf16 exact: lane' ;;
  esac
  grep -q "$oracle" "$work/$m-out/device.err" ||
    { cat "$work/$m-out/device.err" >&2; fail "$m missed its named oracle ($oracle)"; }
  echo "PASS  mutant: $m (valid cubins, the $oracle oracle is red)"
done

# G14-2, first knife: what a partition view does with a tile that runs past
# its tensor. The probe kernels live in scripts/tile-golden/kernels.dawn
# (`--tail-record`) but are not goldens: nothing pins their bytes, this run is
# the whole claim. Each probe has a control that must be seen red, and tail_diff
# says how red. Two of the kernels have rows of 1998 bytes, not a multiple of
# 16: the assembler may refuse them on a card that loads tiles through the
# tensor-memory path, and that refusal is a finding the transcript records,
# not a failure of the run. Every other kernel must assemble.
mkdir -p "$work/tail"
"$root/bin/dawn" run "$asm_proj" -- --tail-record "$work/tail" > "$work/tail/record.out" 2> "$work/tail/record.err" ||
  { cat "$work/tail/record.err" >&2; fail "tail recording failed"; }
tail_args=()
for k in tail_store_2d tail_store_2d_wide tail_stride_f16_n999 tail_stride_f16_n1000 tail_stride_f16_narrow \
  tail_mm_f16 tail_mm_i8 tail_mm_bf16 tail_mm_f16_floor tail_mm_f16_wide; do
  case "$k" in
    tail_stride_f16_n999|tail_stride_f16_narrow)
      if "$tileiras" --gpu-name "$gpu_name" -o "$work/tail/$k.cubin" "$work/tail/$k.tilebc" > "$work/tail/$k.asm.log" 2>&1 &&
        ! grep -q '^error:' "$work/tail/$k.asm.log"; then
        tail_args+=("$work/tail/$k.cubin")
      else
        echo "FINDING $k: tileiras $want_tileiras refused for $gpu_name:"
        sed 's/^/        /' "$work/tail/$k.asm.log"
        tail_args+=(-)
      fi ;;
    *)
      assemble_golden "$k" "$work/tail/$k.tilebc" "$work/tail/$k.cubin"
      tail_args+=("$work/tail/$k.cubin") ;;
  esac
done
build_native "$root/std" "$work/tail.bin" "$here/tail_diff.dawn"
rc=0
device "$work/tail.bin" "$gpu_name" "${tail_args[@]}" > "$work/tail.out" 2> "$work/tail.err" || rc=$?
cat "$work/tail.out"
tail_result="$(verdict_of "$work/tail.out")"
[ "$rc" = 0 ] && [ "$tail_result" = pass ] ||
  { cat "$work/tail.err" >&2; fail "tail_diff: a probe disagreed with its reference or a control stayed green (exit $rc)"; }
echo "PASS  tail: partial tiles store masked and load padded on $gpu_name, every control red (tileiras $want_tileiras)"

# G14-2, second and third knives: the matmul factories on a shape that is a
# multiple of no tile, with this card's own plans (the same factories the
# goldens pin). f64, f16 and i8 matmul, the bf16 to f32 GEMM and its bias,
# relu and scale epilogues each run M=301, N=203, K=299 against an expectation computed on the host for
# the whole output buffer, sentinels past C included.
mmtail_record() { # outdir; prints the cubin and tile arguments
  local out="$1" k
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --mmtail-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "mmtail recording failed in $out"; }
  mmtail_args=()
  for k in mmtail_f64 mmtail_f16 mmtail_i8 mmtail_bf16 mmtail_bias mmtail_scale; do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    mmtail_args+=("$out/$k.cubin" $(sed -n "s/^tiles $k //p" "$out/record.out"))
  done
  [ "${#mmtail_args[@]}" = 24 ] || fail "mmtail recording named no tiles for some kernel"
}
mmtail_record "$work/mmtail"
build_native "$root/std" "$work/mmtail.bin" "$here/mmtail_diff.dawn"
rc=0
device "$work/mmtail.bin" "$gpu_name" "${mmtail_args[@]}" > "$work/mmtail.out" 2> "$work/mmtail.err" || rc=$?
cat "$work/mmtail.out"
mmtail_result="$(verdict_of "$work/mmtail.out")"
[ "$rc" = 0 ] && [ "$mmtail_result" = pass ] ||
  { cat "$work/mmtail.err" >&2; fail "mmtail_diff: a tail kernel disagreed with its independent reference (exit $rc)"; }
echo "PASS  mmtail: the matmul factories hold a shape that is a multiple of no tile on $gpu_name (tileiras $want_tileiras)"

# Each tail fault is a legal recording. It must assemble, launch, and be
# rejected by its named oracle, the kernel's own line in the family's output.
# The first three are faults of the matmul factories and are judged by the f16
# kernel. The epilogue faults (third knife) are judged by the bias+relu kernel:
# operands not padded, an output extent rounded up so the epilogue stores
# lanes past C, and a bias row one column short, the one fault only the bias
# kernel can see (the scale kernel has no bias row). A bias row that is not
# padded is not among them on purpose: its unspecified values land only in
# lanes the output view masks, so no whole-buffer comparison can tell it
# apart (the design note records the run that shows it). The last three are
# the G14-1 numeric faults, which must be red on the tail shape as well.
tail_mutant() { # mutation, kernels that must be red, kernels that must stay green
  local m="$1" red="$2" green="$3" variant k
  variant="$work/$m-tree"
  mkdir -p "$variant/scripts/tile-golden" "$work/$m-out"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  mmtail_record_rc=0
  mmtail_record "$work/$m-out" || mmtail_record_rc=$?
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  [ "$mmtail_record_rc" = 0 ] || fail "$m failed to record"
  rc=0
  device "$work/mmtail.bin" "$gpu_name" "${mmtail_args[@]}" > "$work/$m-out/device.out" 2> "$work/$m-out/device.err" || rc=$?
  [ "$rc" != 0 ] || fail "$m stayed green"
  for k in $red; do
    grep -q "^  FAIL $k:" "$work/$m-out/device.out" ||
      { cat "$work/$m-out/device.out" >&2; fail "$m missed its named oracle ($k)"; }
  done
  for k in $green; do
    grep -q "^  PASS $k:" "$work/$m-out/device.out" ||
      { cat "$work/$m-out/device.out" >&2; fail "$m turned $k red, which it must not touch"; }
  done
  k="${red%% *}"
  echo "PASS  mutant: $m (valid cubins, the $k oracle is red: $(sed -n "s/^  FAIL $k: //p" "$work/$m-out/device.out" | cut -c1-120))"
}
tail_mutant mm-tail-k-floor mmtail_f16 ""
tail_mutant mm-tail-no-pad mmtail_f16 ""
tail_mutant mm-tail-out-roundup mmtail_f16 ""
tail_mutant gemm-tail-no-pad "mmtail_bias mmtail_scale" "mmtail_f16"
tail_mutant gemm-tail-out-roundup "mmtail_bias mmtail_scale" "mmtail_f16"
tail_mutant gemm-tail-bias-extent-short mmtail_bias "mmtail_scale mmtail_f16"
tail_mutant gemm-scale-dropped mmtail_scale "mmtail_bias"
tail_mutant gemm-bias-after-convert mmtail_bias "mmtail_scale"
tail_mutant gemm-relu-before-bias mmtail_bias "mmtail_scale"

# The FA tail family uses exact means, including the sentinel region after
# the last head. Zero-filled keys alone cannot remove softmax denominator terms.
fatail_record() {
  local out="$1" k
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --fatail-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "fatail recording failed"; }
  fatail_args=()
  for k in fatail_d64 fatail_d128 fatail_q fatail_kv fatail_exact64 fatail_exact128; do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    fatail_args+=("$out/$k.cubin" $(sed -n "s/^tiles $k //p" "$out/record.out"))
  done
  [ "${#fatail_args[@]}" = 30 ] || fail "fatail recording omitted dimensions"
}
fatail_record "$work/fatail"
build_native "$root/std" "$work/fatail.bin" "$here/fatail_diff.dawn"
# Run the legal faults first: each must reach the device and its named oracle.
for m in fa-tail-no-mask fa-tail-q-roundup fa-tail-extent-short; do
  bad_tree="$work/$m-tree"
  mkdir -p "$bad_tree/scripts/tile-golden"
  cp "$asm_proj/src/main.dawn" "$bad_tree/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$bad_tree"
  cp "$bad_tree/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  fatail_record "$work/$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/fatail.bin" "$gpu_name" "${fatail_args[@]}" > "$work/$m-out/device.out" 2> "$work/$m-out/device.err" || rc=$?
  cat "$work/$m-out/device.out"
  [ "$rc" = 1 ] && [ "$(verdict_of "$work/$m-out/device.out")" = fail ] ||
    { cat "$work/$m-out/device.err" >&2; fail "$m did not fail its numerical oracle"; }
  grep -q '^  FAIL fatail_d64: different=[1-9]' "$work/$m-out/device.out" || fail "$m missed the tail oracle"
  if [ "$m" = fa-tail-q-roundup ]; then
    grep -q '^  FAIL fatail_d64: .*sentinel-overwritten=[1-9]' "$work/$m-out/device.out" || fail "$m missed the output sentinel"
  else
    grep -q '^  FAIL fatail_d64: .*red-separated=yes' "$work/$m-out/device.out" || fail "$m did not exceed the two-ULP bound by 1000x"
    grep -q '^  PASS fatail_q:' "$work/$m-out/device.out" || fail "$m changed the complete KV control"
  fi
  echo "PASS  mutant: $m (legal cubins, exact FA tail oracle red)"
done
fatail_record "$work/fatail"
rc=0
device "$work/fatail.bin" "$gpu_name" "${fatail_args[@]}" > "$work/fatail.out" 2> "$work/fatail.err" || rc=$?
cat "$work/fatail.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/fatail.out")" = pass ] ||
  { cat "$work/fatail.err" >&2; fail "fatail: an exact mean or output sentinel differs"; }
echo "PASS  fatail: exact isolation, bounded general means and Q tail sentinels"

# The ledger records one verdict for the tree: every family passes (or was
# skipped on purpose), or it is the first thing that stopped one of them. The
# list is in run order and is the only place the fold reads; fold_verdict.sh
# checks that each `<name>_verdict=` this script assigns is named here and
# carries the negative control (#575: the ladder this replaced never read the
# fourteen families after atom_diff).
verdict_families=(
  verdict masked_verdict reduced_verdict twod_verdict strided_verdict int_verdict
  wide_verdict gath_verdict scan_verdict atom_verdict erf_verdict trig_verdict
  dtype_verdict arch_verdict loop_verdict dbg_verdict dbg_fail_verdict
  dbg_print_verdict shape_verdict attr_verdict global_verdict sym_verdict
  alloca_verdict view_verdict dyn_verdict gsview_verdict hint_verdict seq_verdict
  scalar_verdict bitwise_verdict shift_verdict staged_verdict
)
fold_verdict_selftest || fail "the verdict fold's negative control failed"
(fold_script_selftest "$here/run.sh") || fail "a family verdict is assigned in run.sh but not read by the fold"
verdict="$(fold_named_verdicts "${verdict_families[@]}")" || fail "the verdict fold could not read every family"

# F16-input / F32-accumulator GEMM. Run executable faults before the clean
# host path; each fault has a named oracle and an unaffected control.
f16gemm_record() { # output directory
  local out="$1" k
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --f16gemm-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "f16gemm recording failed"; }
  for k in "$out"/*.tilebc; do
    assemble_golden "$(basename "$k" .tilebc)" "$k" "${k%.tilebc}.cubin"
  done
}
build_native "$root/std" "$work/f16gemm.bin" "$here/f16gemm_diff.dawn"
for m in f16gemm-acc-f16 f16gemm-k-floor f16gemm-bias-after-convert f16gemm-relu-before-bias f16gemm-scale-dropped f16gemm-no-pad f16gemm-out-roundup f16gemm-bias-short; do
  variant="$work/$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  f16gemm_record "$work/$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/f16gemm.bin" "$gpu_name" "$work/$m-out" > "$work/$m-out/device.out" 2> "$work/$m-out/device.err" || rc=$?
  cat "$work/$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/$m-out/device.out")" = fail ] ||
    { cat "$work/$m-out/device.err" >&2; fail "$m did not fail numerically"; }
  case "$m" in
    f16gemm-acc-f16) red='f16gemm accumulator'; green='' ;;
    f16gemm-k-floor) red='f16gemm shape=4 301x203x299 identity'; green='f16gemm shape=0 256x256x256 identity' ;;
    f16gemm-scale-dropped) red='f16gemm shape=4 301x203x299 scale'; green='f16gemm shape=4 301x203x299 bias' ;;
    *) red='f16gemm shape=4 301x203x299 bias'; green='f16gemm shape=4 301x203x299 identity' ;;
  esac
  grep -q "^FAIL $red " "$work/$m-out/device.out" || fail "$m missed $red"
  if [ -n "$green" ]; then
    grep -q "^PASS $green " "$work/$m-out/device.out" || fail "$m broke $green"
  fi
  if [ "$m" = f16gemm-out-roundup ]; then
    grep -Eq '^FAIL f16gemm shape=4 .* bias .*sentinel=[1-9]' "$work/$m-out/device.out" || fail "$m missed sentinels"
  fi
  if [ "$m" = f16gemm-bias-short ]; then
    python3 - "$work/$m-out/device.out" <<'PYORACLE'
import re, sys
text = open(sys.argv[1]).read()
for q, m in [(0,256),(1,301),(2,256),(3,256),(4,301),(5,64)]:
    match = re.search(rf'^FAIL f16gemm shape={q} .* bias different=(\d+) sentinel=0 last-column=(\d+) nonfinite=0 ', text, re.M)
    if not match or not 0 < int(match[1]) == int(match[2]) <= m:
        raise SystemExit('bias-short must change only the final column')
PYORACLE
  fi
  echo "PASS  mutant: $m (legal F16 GEMM cubins rejected by $red)"
done
f16gemm_record "$work/f16gemm"
rc=0
device "$work/f16gemm.bin" "$gpu_name" "$work/f16gemm" > "$work/f16gemm.out" 2> "$work/f16gemm.err" || rc=$?
cat "$work/f16gemm.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/f16gemm.out")" = pass ] ||
  { cat "$work/f16gemm.err" >&2; fail "f16gemm independent reference disagreed"; }
echo "PASS  f16gemm: typed host launches, exact lattice and fixed general tolerance on $gpu_name"

# F32-input / F32-accumulator GEMM (N1b). The contract is that the uploaded F32
# bit patterns are the numbers multiplied: no operand and no carried sum is
# quietly replaced by a TF32, F16 or BF16 one. The witness corpora of
# f32gemm_diff.dawn make that falsifiable at zero tolerance, so the faults below
# run first and each one has to turn a NAMED oracle red while leaving a control
# green. Unlike the f16 family, this one never writes the plan's tiles down: the
# recorder prints `tiles <kernel> <tm> <tn> <tk>` with the values the factory
# actually selected and the host derives its own expected group count, so the
# two sides disagree rather than agreeing on a stale constant.
f32gemm_record() { # output directory; fills f32gemm_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --f32gemm-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "f32gemm recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "f32gemm recording reported no kernel count"
  f32gemm_args=()
  for k in $(sed -n 's/^tiles \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    f32gemm_args+=("$out/$k.cubin" $(sed -n "s/^tiles $k //p" "$out/record.out"))
  done
  [ "${#f32gemm_args[@]}" = "$((4 * count))" ] ||
    fail "f32gemm recording named tiles for $((${#f32gemm_args[@]} / 4)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/f32gemm.bin" "$here/f32gemm_diff.dawn"
# A clean reference recording for the no-pad mechanism check below. It is
# read, never executed, so it does not reuse $work/f32gemm: that name is
# f32gemm_args's last writer for the clean device run after this loop.
f32gemm_record "$work/f32gemm-ref"
f32_tail4='f32gemm shape=4 301x203x299'
f32_whole0='f32gemm shape=0 256x256x256'
f32_short6='f32gemm shape=6 64x64x13'
for m in f32gemm-narrow-a f32gemm-narrow-b f32gemm-narrow-both f32gemm-carry-narrowed f32gemm-carry-zeroed \
  f16gemm-k-floor f16gemm-no-pad f16gemm-out-roundup f16gemm-scale-dropped f16gemm-bias-after-convert \
  f16gemm-relu-before-bias f16gemm-bias-short; do
  variant="$work/f32-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  f32gemm_record "$work/f32-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  if [ "$m" = f16gemm-no-pad ]; then
    # A lost PadZero is confined to the recordings it was removed from: only
    # `gemm_record_with`'s two operands lose their padding, so every `trace3`
    # identity .tilebc, which never calls it, must be byte-identical to the
    # clean reference, while at least one `trace4` (scale or bias) .tilebc
    # must move. Checked before the device ever runs, so a mutant that
    # happens to compile to the same bytes cannot be mistaken below for one
    # that ran and left the answer unchanged.
    moved=0
    for q in 0 1 2 3 4 5 6; do
      cmp -s "$work/f32gemm-ref/f32gemm_${q}_identity.tilebc" "$work/f32-$m-out/f32gemm_${q}_identity.tilebc" ||
        fail "$m moved an identity .tilebc, which never calls PadZero"
      for tier in scale bias; do
        cmp -s "$work/f32gemm-ref/f32gemm_${q}_${tier}.tilebc" "$work/f32-$m-out/f32gemm_${q}_${tier}.tilebc" || moved=1
      done
    done
    [ "$moved" = 1 ] || fail "$m left every padded-operand .tilebc unchanged on $gpu_name: the mutation did not compile"
  fi
  rc=0
  device "$work/f32gemm.bin" "$gpu_name" "${f32gemm_args[@]}" > "$work/f32-$m-out/device.out" 2> "$work/f32-$m-out/device.err" || rc=$?
  cat "$work/f32-$m-out/device.out"
  if [ "$m" = f16gemm-no-pad ]; then
    # The F32 plans decide whether this fault can be seen at all. With the
    # N1b plans (256x128x64 on sm_100) the removed PadZero read past the live
    # matrix and landed on the poison sentinel there (shape 64x64x17's scale
    # and bias tiers went nonfinite), while the same recompiled .tilebc
    # (confirmed to move above) answered identically to the clean
    # implementation on sm_90 and sm_86. With the N2 plans (64x64x16 FFMA
    # kernels on sm_90 and sm_100) sm_100 answers identically too, on the
    # seven shapes here and on eight more probed once (K from 16 to 100,
    # M and N overhangs up to 63 rows). That is tileiras 13.5.37 codegening
    # a NoPadding boundary load of an F32 kernel safely at these tiles, not
    # a corpus blind to the fault. The fault is still held to a numeric fail
    # on sm_100 by the F16 family above, whose plan reads past the matrix
    # there, so a clean run here is reported as SKIP, never as PASS.
    if [ "$rc" != 0 ] && [ "$(verdict_of "$work/f32-$m-out/device.out")" = fail ]; then
      grep -Eq '^FAIL f32gemm shape=[0-9]+ [0-9x]+ (scale|bias) ' "$work/f32-$m-out/device.out" ||
        { cat "$work/f32-$m-out/device.err" >&2; fail "$m failed without naming a padded-operand entry on $gpu_name"; }
      ! grep -Eq '^FAIL f32gemm shape=[0-9]+ [0-9x]+ (witness-a|witness-b|single-a|single-b|lattice-a|lattice-b|general) ' \
        "$work/f32-$m-out/device.out" ||
        fail "$m reached an entry whose padding it never removed on $gpu_name"
      echo "PASS  mutant: $m (a padded-operand entry read the poison sentinel on $gpu_name)"
    elif [ "$rc" = 0 ] && [ "$(verdict_of "$work/f32-$m-out/device.out")" = pass ]; then
      echo "SKIP  mutant: $m (.tilebc moved for a padded-operand entry on $gpu_name but the answer did not; the F16 family above holds the same removal to a numeric fail on sm_100, so this is tileiras's boundary-load codegen for these F32 plans, not a blind corpus)"
    else
      cat "$work/f32-$m-out/device.err" >&2
      fail "$m produced neither a clean pass nor a named padded-operand fail on $gpu_name"
    fi
    continue
  fi
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/f32-$m-out/device.out")" = fail ] ||
    { cat "$work/f32-$m-out/device.err" >&2; fail "$m did not fail numerically on the F32 corpus"; }
  # An operand narrowed on one side must leave the other side's witnesses
  # alone: that is what separates "the inputs lost bits" from "the answer is
  # wrong somehow". narrow-both has no green control and says so.
  case "$m" in
    f32gemm-narrow-a)
      reds=("$f32_tail4 witness-a" "$f32_tail4 single-a" "$f32_tail4 lattice-a")
      greens=("$f32_tail4 witness-b" "$f32_tail4 single-b" "$f32_tail4 lattice-b") ;;
    f32gemm-narrow-b)
      reds=("$f32_tail4 witness-b" "$f32_tail4 single-b" "$f32_tail4 lattice-b")
      greens=("$f32_tail4 witness-a" "$f32_tail4 single-a" "$f32_tail4 lattice-a") ;;
    f32gemm-narrow-both)
      reds=("$f32_tail4 witness-a" "$f32_tail4 witness-b" "$f32_tail4 single-a" "$f32_tail4 single-b" "$f32_tail4 lattice-a" "$f32_tail4 lattice-b")
      greens=() ;;
    f32gemm-carry-narrowed|f32gemm-carry-zeroed)
      reds=("$f32_tail4 lattice-a" "$f32_tail4 lattice-b")
      greens=("$f32_short6 lattice-a" "$f32_short6 lattice-b") ;;
    f16gemm-k-floor)
      reds=("$f32_tail4 lattice-a"); greens=("$f32_whole0 lattice-a") ;;
    f16gemm-scale-dropped)
      reds=("$f32_tail4 scale"); greens=("$f32_tail4 bias" "$f32_tail4 lattice-a") ;;
    *)
      reds=("$f32_tail4 bias"); greens=("$f32_tail4 lattice-a") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/f32-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/f32-$m-out/device.out" || fail "$m broke $want"
  done
  # An output extent rounded up to the tile writes exactly the lanes between
  # the live matrix and the rounded one, so the sentinels it covers are
  # countable from the plan the recorder reported: no number is written here.
  if [ "$m" = f16gemm-out-roundup ]; then
    python3 - "$work/f32-$m-out/device.out" "$work/f32-$m-out/record.out" <<'PYROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
tiles = dict((n, tuple(int(v) for v in rest.split()))
             for n, rest in re.findall(r'^tiles (\S+) (.*)$', open(sys.argv[2]).read(), re.M))
for q, (m, n) in enumerate([(256, 256), (301, 256), (256, 203), (256, 256), (301, 203), (64, 64), (64, 64)]):
    tm, tn, _tk = tiles[f'f32gemm_{q}_bias']
    over = -(-m // tm) * tm * (-(-n // tn) * tn) - m * n
    # A shape the plan's tiles already cover exactly has nothing to round up,
    # so its answer must be unchanged rather than merely red.
    if over == 0:
        if not re.search(rf'^PASS f32gemm shape={q} .* bias ', text, re.M):
            raise SystemExit(f'out-roundup moved shape {q}, which its tiles cover exactly')
        continue
    match = re.search(rf'^FAIL f32gemm shape={q} .* bias .* sentinel=(\d+) ', text, re.M)
    if not match or int(match[1]) != over:
        raise SystemExit(f'out-roundup must cover {over} sentinel lanes at shape {q}')
PYROUNDUP
  fi
  if [ "$m" = f16gemm-bias-short ]; then
    python3 - "$work/f32-$m-out/device.out" <<'PYORACLE'
import re, sys
text = open(sys.argv[1]).read()
for q, m in [(0,256),(1,301),(2,256),(3,256),(4,301),(5,64)]:
    match = re.search(rf'^FAIL f32gemm shape={q} .* bias different=(\d+) sentinel=0 last-column=(\d+) nonfinite=0 ', text, re.M)
    if not match or not 0 < int(match[1]) == int(match[2]) <= m:
        raise SystemExit('bias-short must change only the final column')
PYORACLE
  fi
  echo "PASS  mutant: $m (legal F32 GEMM cubins rejected by ${reds[0]:-a padded-operand entry})"
done
f32gemm_record "$work/f32gemm"
rc=0
device "$work/f32gemm.bin" "$gpu_name" "${f32gemm_args[@]}" > "$work/f32gemm.out" 2> "$work/f32gemm.err" || rc=$?
cat "$work/f32gemm.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/f32gemm.out")" = pass ] ||
  { cat "$work/f32gemm.err" >&2; fail "f32gemm independent reference disagreed"; }
# The whole knife in one assertion: on the shape that is a multiple of no
# tile, each of the four F32-only witnesses answers with zero differing lanes
# AND a maximum error of exactly zero. "Within a bound" is not the claim.
for want in witness-a witness-b single-a single-b; do
  grep -Eq "^PASS f32gemm shape=4 301x203x299 $want different=0 .* max-error=0\.0 " "$work/f32gemm.out" ||
    fail "f32gemm: $want must be exact, not merely within a bound"
done
echo "PASS  f32gemm: F32 operands kept all 24 significand bits through the MMA on $gpu_name"

# Mixed-precision RMSNorm and fused residual+RMSNorm (GPU P0 N3). The contract
# holds F32 reduction, IEEE nearest-even sqrt/div, exact dim denominator,
# PadZero tail masking and single narrow output conversion against an
# independent host oracle. Every plan's block and out_tile arrive from the
# recorder's receipt.
rmsnorm_record() { # output directory; fills rmsnorm_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --rmsnorm-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "rmsnorm recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "rmsnorm recording reported no kernel count"
  rmsnorm_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    rmsnorm_args+=("$out/$k.cubin" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#rmsnorm_args[@]}" = "$((5 * count))" ] ||
    fail "rmsnorm recording named plans for $((${#rmsnorm_args[@]} / 5)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/rmsnorm.bin" "$here/rmsnorm_diff.dawn"
rmsnorm_record "$work/rmsnorm-ref"
for m in rmsnorm-div-padded-d rmsnorm-drop-eps rmsnorm-eps-outside-sqrt rmsnorm-narrow-acc \
  rmsnorm-drop-gamma rmsnorm-early-narrow rmsnorm-drop-residual rmsnorm-out-roundup \
  rmsnorm-pad-posinf rmsnorm-no-pad rmsnorm-use-rsqrt; do
  variant="$work/rms-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rmsnorm_record "$work/rms-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  if [ "$m" = rmsnorm-no-pad ]; then
    moved=0
    for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$work/rmsnorm-ref/record.out"); do
      cmp -s "$work/rmsnorm-ref/$k.tilebc" "$work/rms-$m-out/$k.tilebc" || moved=1
    done
    [ "$moved" = 1 ] || fail "$m left every RMSNorm .tilebc unchanged on $gpu_name: the mutation did not compile"
  fi
  rc=0
  device "$work/rmsnorm.bin" "$gpu_name" "${rmsnorm_args[@]}" > "$work/rms-$m-out/device.out" 2> "$work/rms-$m-out/device.err" || rc=$?
  cat "$work/rms-$m-out/device.out"
  if [ "$m" = rmsnorm-no-pad ]; then
    if [ "$rc" != 0 ] && [ "$(verdict_of "$work/rms-$m-out/device.out")" = fail ]; then
      grep -Eq '^FAIL rmsnorm (pure|fused) .* shape=(0|1|3|7) ' "$work/rms-$m-out/device.out" ||
        { cat "$work/rms-$m-out/device.err" >&2; fail "$m failed without naming a tail shape on $gpu_name"; }
      grep -q '^PASS rmsnorm pure bf16->f32 shape=2 65x256 e1 ' "$work/rms-$m-out/device.out" ||
        fail "$m broke dim=256 control on $gpu_name"
      echo "PASS  mutant: $m (tail shape read poison sentinel on $gpu_name)"
    elif [ "$rc" = 0 ] && [ "$(verdict_of "$work/rms-$m-out/device.out")" = pass ]; then
      echo "SKIP  mutant: $m (.tilebc moved on $gpu_name but boundary-load codegen masked NoPadding; rmsnorm-pad-posinf holds padding to a hard numeric fail on every card)"
    else
      cat "$work/rms-$m-out/device.err" >&2
      fail "$m produced neither a clean pass nor a named tail fail on $gpu_name"
    fi
    continue
  fi
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/rms-$m-out/device.out")" = fail ] ||
    { cat "$work/rms-$m-out/device.err" >&2; fail "$m did not fail numerically on the RMSNorm corpus"; }
  case "$m" in
    rmsnorm-div-padded-d)
      reds=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=3 17x257 e1" "rmsnorm pure bf16->f32 shape=4 8x3072 e1" "rmsnorm pure bf16->f32 shape=6 4x5120 e1")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1" "rmsnorm pure bf16->f32 shape=5 4x4096 e1") ;;
    rmsnorm-drop-eps)
      reds=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=1 3x255 e2")
      greens=() ;;
    rmsnorm-eps-outside-sqrt)
      reds=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm fused bf16->f32 shape=1 3x255 e2")
      greens=() ;;
    rmsnorm-narrow-acc)
      reds=("rmsnorm pure bf16->f32 shape=3 17x257 e4" "rmsnorm pure f16->f32 shape=3 17x257 e4-overflow" "rmsnorm fused f16->f32 shape=1 3x255 e4-overflow")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1") ;;
    rmsnorm-drop-gamma)
      reds=("rmsnorm pure bf16->f32 shape=3 17x257 e6" "rmsnorm fused bf16->f32 shape=1 3x255 e6")
      greens=("rmsnorm pure bf16->f32 shape=3 17x257 e1") ;;
    rmsnorm-early-narrow)
      reds=("rmsnorm fused bf16->f32 shape=8 4x2 e3" "rmsnorm fused f16->f32 shape=8 4x2 e3" "rmsnorm pure bf16->bf16 shape=0 1x1 e5" "rmsnorm pure f16->f16 shape=0 1x1 e5")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1" "rmsnorm fused bf16->f32 shape=2 65x256 e1") ;;
    rmsnorm-drop-residual)
      reds=("rmsnorm fused bf16->f32 shape=1 3x255 e1" "rmsnorm fused bf16->f32 shape=1 3x255 e2")
      greens=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=3 17x257 e4" "rmsnorm pure bf16->f32 shape=6 4x5120 e1") ;;
    rmsnorm-out-roundup)
      reds=("rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=3 17x257 e1")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1") ;;
    rmsnorm-pad-posinf)
      reds=("rmsnorm pure bf16->f32 shape=0 1x1 e1" "rmsnorm pure bf16->f32 shape=1 3x255 e1" "rmsnorm pure bf16->f32 shape=3 17x257 e1" "rmsnorm pure bf16->f32 shape=7 3x1539 e1")
      greens=("rmsnorm pure bf16->f32 shape=2 65x256 e1" "rmsnorm pure bf16->f32 shape=4 8x3072 e1" "rmsnorm pure bf16->f32 shape=5 4x4096 e1" "rmsnorm pure bf16->f32 shape=6 4x5120 e1") ;;
    rmsnorm-use-rsqrt)
      reds=("rmsnorm pure f32->f32 shape=2 65x256 sqrt-div")
      greens=("rmsnorm pure f32->f32 shape=2 65x256 e1") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/rms-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/rms-$m-out/device.out" || fail "$m broke $want"
  done
  if [ "$m" = rmsnorm-drop-residual ]; then
    ! grep -q '^FAIL rmsnorm pure ' "$work/rms-$m-out/device.out" ||
      fail "$m broke a pure RMSNorm case"
  fi
  if [ "$m" = rmsnorm-drop-eps ]; then
    grep -Eq '^FAIL rmsnorm pure bf16->f32 shape=1 3x255 e2 .* nonfinite=[1-9]' "$work/rms-$m-out/device.out" ||
      fail "$m did not produce nonfinite on zero rows"
  fi
  if [ "$m" = rmsnorm-narrow-acc ]; then
    grep -Eq '^FAIL rmsnorm pure f16->f32 shape=3 17x257 e4-overflow different=4369 .* max-error=0\.5 ' "$work/rms-$m-out/device.out" ||
      fail "$m did not collapse F16 256^2 overflow to 0.0 via rms=+Inf"
  fi
  if [ "$m" = rmsnorm-drop-gamma ]; then
    grep -Eq '^FAIL rmsnorm pure bf16->f32 shape=3 17x257 e6 .* last-column=17 ' "$work/rms-$m-out/device.out" ||
      fail "$m missed last-column check on E6"
  fi
  if [ "$m" = rmsnorm-out-roundup ]; then
    python3 - "$work/rms-$m-out/device.out" <<'PYRMSROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
for pat, want in [
    (r'^FAIL rmsnorm pure bf16->f32 shape=1 3x255 e1 .* sentinel=(\d+) ', 3 * (256 - 255)),
    (r'^FAIL rmsnorm pure bf16->f32 shape=3 17x257 e1 .* sentinel=(\d+) ', 17 * (512 - 257)),
]:
    m = re.search(pat, text, re.M)
    if not m or int(m.group(1)) != want:
        raise SystemExit(f'rmsnorm-out-roundup expected sentinel={want}, got {m.group(1) if m else None}')
PYRMSROUNDUP
  fi
  echo "PASS  mutant: $m (legal RMSNorm cubins rejected by ${reds[0]})"
done
rmsnorm_record "$work/rmsnorm"
rc=0
device "$work/rmsnorm.bin" "$gpu_name" "${rmsnorm_args[@]}" > "$work/rmsnorm.out" 2> "$work/rmsnorm.err" || rc=$?
cat "$work/rmsnorm.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/rmsnorm.out")" = pass ] ||
  { cat "$work/rmsnorm.err" >&2; fail "rmsnorm independent reference disagreed"; }
for want in \
  "rmsnorm pure bf16->f32 shape=3 17x257 e4" \
  "rmsnorm pure f16->f32 shape=3 17x257 e4-overflow" \
  "rmsnorm pure f32->f32 shape=2 65x256 sqrt-div" \
  "rmsnorm pure bf16->bf16 shape=0 1x1 e5" \
  "rmsnorm pure f16->f16 shape=0 1x1 e5" \
  "rmsnorm fused bf16->f32 shape=8 4x2 e3" \
  "rmsnorm fused f16->f32 shape=8 4x2 e3" \
  "rmsnorm fused f32->f32 shape=8 4x2 e3" \
  "rmsnorm fused bf16->f32 shape=4 8x3072 e6" \
  "rmsnorm fused f32->f32 shape=6 4x5120 e1"; do
  grep -Eq "^PASS $want different=0 sentinel=0 last-column=0 nonfinite=0 max-error=0\.0 " "$work/rmsnorm.out" ||
    fail "rmsnorm: $want must be bit-exact"
done
echo "PASS  rmsnorm: pure and fused mixed-precision RMSNorm exact and bounded on $gpu_name"

# Mixed-precision row Softmax and causal masked Softmax (GPU P0 N4). The
# contract holds F32 reduction, IEEE exp(rounding<full>) and div(nearest_even),
# PadNegInf tail masking, online (m, l) rescaling and single narrow output
# conversion against an independent host oracle. Every plan's geometry arrives
# from the recorder's receipt.
softmax_record() { # output directory; fills softmax_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --softmax-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "softmax recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "softmax recording reported no kernel count"
  softmax_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    softmax_args+=("$out/$k.cubin" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#softmax_args[@]}" = "$((6 * count))" ] ||
    fail "softmax recording named plans for $((${#softmax_args[@]} / 6)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/softmax.bin" "$here/softmax_diff.dawn"
softmax_record "$work/softmax-ref"
for m in softmax-no-max-subtract softmax-pad-zero softmax-pad-posinf softmax-no-pad \
  softmax-online-drop-alpha softmax-online-zero-alpha softmax-causal-drop-mask \
  softmax-causal-strict-lt softmax-causal-drop-offset softmax-narrow-acc softmax-out-roundup; do
  variant="$work/smx-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  softmax_record "$work/smx-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  if [ "$m" = softmax-no-pad ]; then
    moved=0
    for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$work/softmax-ref/record.out"); do
      cmp -s "$work/softmax-ref/$k.tilebc" "$work/smx-$m-out/$k.tilebc" || moved=1
    done
    [ "$moved" = 1 ] || fail "$m left every Softmax .tilebc unchanged on $gpu_name: the mutation did not compile"
  fi
  rc=0
  device "$work/softmax.bin" "$gpu_name" "${softmax_args[@]}" > "$work/smx-$m-out/device.out" 2> "$work/smx-$m-out/device.err" || rc=$?
  cat "$work/smx-$m-out/device.out"
  if [ "$m" = softmax-no-pad ]; then
    if [ "$rc" != 0 ] && [ "$(verdict_of "$work/smx-$m-out/device.out")" = fail ]; then
      grep -Eq '^FAIL softmax (pure|causal) .* shape=(0|1|3|7) ' "$work/smx-$m-out/device.out" ||
        { cat "$work/smx-$m-out/device.err" >&2; fail "$m failed without naming a tail shape on $gpu_name"; }
      grep -q '^PASS softmax pure bf16->f32 shape=2 65x256 e1 ' "$work/smx-$m-out/device.out" ||
        fail "$m broke cols=256 control on $gpu_name"
      echo "PASS  mutant: $m (tail shape read poison sentinel on $gpu_name)"
    elif [ "$rc" = 0 ] && [ "$(verdict_of "$work/smx-$m-out/device.out")" = pass ]; then
      echo "SKIP  mutant: $m (.tilebc moved on $gpu_name but boundary-load codegen masked NoPadding; softmax-pad-zero and softmax-pad-posinf hold padding to a hard numeric fail on every card)"
    else
      cat "$work/smx-$m-out/device.err" >&2
      fail "$m produced an unexpected verdict on $gpu_name (rc=$rc)"
    fi
    continue
  fi
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/smx-$m-out/device.out")" = fail ] ||
    { cat "$work/smx-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    softmax-no-max-subtract)
      reds=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=5 4x4096 e1" "softmax pure bf16->f32 shape=2 65x256 e3")
      greens=("softmax pure bf16->f32 shape=2 65x256 e6") ;;
    softmax-pad-zero)
      reds=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=3 17x257 e2" "softmax pure bf16->f32 shape=7 3x1539 e2")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=5 4x4096 e1") ;;
    softmax-pad-posinf)
      reds=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=3 17x257 e2" "softmax pure bf16->f32 shape=7 3x1539 e2")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=5 4x4096 e1") ;;
    softmax-online-drop-alpha)
      reds=("softmax pure bf16->f32 shape=4 8x3072 g-online" "softmax pure bf16->f32 shape=5 4x4096 g-online" "softmax pure bf16->f32 shape=6 4x5120 g-online")
      greens=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=2 65x256 general" "softmax pure bf16->f32 shape=3 17x257 e2") ;;
    softmax-online-zero-alpha)
      reds=("softmax pure bf16->f32 shape=4 8x3072 e4" "softmax pure bf16->f32 shape=5 4x4096 e4" "softmax pure bf16->f32 shape=4 8x3072 g-online")
      greens=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=2 65x256 general" "softmax pure bf16->f32 shape=3 17x257 e2") ;;
    softmax-causal-drop-mask)
      reds=("softmax causal bf16->f32 shape=1 4x255 e5-off0" "softmax causal bf16->f32 shape=2 65x256 e5-off0" "softmax causal bf16->f32 shape=4 8x3072 e5-prefill")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=4 8x3072 g-online") ;;
    softmax-causal-strict-lt)
      reds=("softmax causal bf16->f32 shape=0 1x1 e1" "softmax causal bf16->f32 shape=1 4x255 e5-off0" "softmax causal bf16->f32 shape=2 65x256 e1")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=4 8x3072 g-online") ;;
    softmax-causal-drop-offset)
      reds=("softmax causal bf16->f32 shape=1 4x255 e5-prefill" "softmax causal bf16->f32 shape=4 8x3072 e5-prefill")
      greens=("softmax causal bf16->f32 shape=1 4x255 e5-off0" "softmax causal bf16->f32 shape=2 65x256 e5-off0" "softmax causal bf16->f32 shape=4 8x3072 e5-off0") ;;
    softmax-narrow-acc)
      reds=("softmax pure bf16->f32 shape=3 17x257 g-acc-bf16" "softmax pure f16->f32 shape=5 4x4096 g-acc-f16" "softmax pure f16->f32 shape=1 4x255 general")
      greens=("softmax pure bf16->f32 shape=0 1x1 e1" "softmax pure bf16->bf16 shape=0 1x1 e1" "softmax pure f16->f16 shape=0 1x1 e1" "softmax pure f32->f32 shape=2 65x256 g-acc-f32") ;;
    softmax-out-roundup)
      reds=("softmax pure bf16->f32 shape=1 4x255 e2" "softmax pure bf16->f32 shape=3 17x257 e2" "softmax pure bf16->f32 shape=7 3x1539 e2")
      greens=("softmax pure bf16->f32 shape=2 65x256 e1" "softmax pure bf16->f32 shape=5 4x4096 e1") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/smx-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/smx-$m-out/device.out" || fail "$m broke $want"
  done
  if [ "$m" = softmax-causal-drop-mask ] || [ "$m" = softmax-causal-strict-lt ] || [ "$m" = softmax-causal-drop-offset ]; then
    ! grep -q '^FAIL softmax pure ' "$work/smx-$m-out/device.out" ||
      fail "$m broke a pure Softmax case"
  fi
  if [ "$m" = softmax-no-max-subtract ]; then
    grep -Eq '^FAIL softmax pure bf16->f32 shape=2 65x256 e1 .* nonfinite=[1-9]' "$work/smx-$m-out/device.out" ||
      fail "$m did not produce nonfinite on +100.0 E1"
  fi
  if [ "$m" = softmax-pad-posinf ]; then
    grep -Eq '^FAIL softmax pure bf16->f32 shape=1 4x255 e2 .* nonfinite=[1-9]' "$work/smx-$m-out/device.out" ||
      fail "$m did not produce nonfinite on PadPosInf tail"
    grep -Eq '^FAIL softmax pure bf16->f32 shape=7 3x1539 e2 .* nonfinite=[1-9]' "$work/smx-$m-out/device.out" ||
      fail "$m did not produce nonfinite on 2-pass PadPosInf tail"
  fi
  if [ "$m" = softmax-causal-strict-lt ]; then
    grep -Eq '^FAIL softmax causal bf16->f32 shape=1 4x255 e5-off0 .* nonfinite=[1-9]' "$work/smx-$m-out/device.out" ||
      fail "$m did not produce nonfinite on all-masked row 0"
  fi
  if [ "$m" = softmax-out-roundup ]; then
    python3 - "$work/smx-$m-out/device.out" <<'PYSMXROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
for pat, want in [
    (r'^FAIL softmax pure bf16->f32 shape=1 4x255 e2 .* sentinel=(\d+) ', 4 * (256 - 255)),
    (r'^FAIL softmax pure bf16->f32 shape=3 17x257 e2 .* sentinel=(\d+) ', 17 * (512 - 257)),
    (r'^FAIL softmax pure bf16->f32 shape=7 3x1539 e2 .* sentinel=(\d+) ', 3 * (2048 - 1539)),
]:
    m = re.search(pat, text, re.M)
    if not m or int(m.group(1)) != want:
        raise SystemExit(f'softmax-out-roundup expected sentinel={want}, got {m.group(1) if m else None}')
PYSMXROUNDUP
  fi
  echo "PASS  mutant: $m (legal Softmax cubins rejected by ${reds[0]})"
done
softmax_record "$work/softmax"
rc=0
device "$work/softmax.bin" "$gpu_name" "${softmax_args[@]}" > "$work/softmax.out" 2> "$work/softmax.err" || rc=$?
cat "$work/softmax.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/softmax.out")" = pass ] ||
  { cat "$work/softmax.err" >&2; fail "softmax independent reference disagreed"; }
for want in \
  "softmax pure bf16->f32 shape=0 1x1 e1" \
  "softmax pure bf16->f32 shape=1 4x255 e2" \
  "softmax pure bf16->f32 shape=2 65x256 e6" \
  "softmax pure bf16->f32 shape=3 17x257 g-acc-bf16" \
  "softmax pure bf16->f32 shape=4 8x3072 e4" \
  "softmax pure bf16->f32 shape=5 4x4096 e1" \
  "softmax pure bf16->f32 shape=7 3x1539 e2" \
  "softmax pure f16->f32 shape=5 4x4096 e4" \
  "softmax pure f16->f32 shape=5 4x4096 g-acc-f16" \
  "softmax pure f32->f32 shape=6 4x5120 e4" \
  "softmax causal bf16->f32 shape=1 4x255 e5-off0" \
  "softmax causal bf16->f32 shape=4 8x3072 e5-prefill" \
  "softmax causal f16->f32 shape=5 4x4096 e5-prefill" \
  "softmax causal f32->f32 shape=4 8x3072 e5-prefill"; do
  grep -Eq "^PASS $want different=0 sentinel=0 last-column=0 nonfinite=0 max-error=0\.0 " "$work/softmax.out" ||
    fail "softmax: $want must be bit-exact"
done
echo "PASS  softmax: pure and causal mixed-precision Softmax exact and bounded on $gpu_name"

# Mixed-precision RoPE Half-Split and Interleaved (GPU P0 N5). The contract
# holds F32 rotation over 3D [bh, seq, head_dim] tensors, strided_view cos/sin
# loading at arbitrary pos_offset, Half-Split vs Interleaved separation and
# single narrow output conversion against an independent host oracle. Every
# plan's geometry arrives from the recorder's receipt.
rope_record() { # output directory; fills rope_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --rope-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "rope recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "rope recording reported no kernel count"
  rope_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    rope_args+=("$out/$k.cubin" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#rope_args[@]}" = "$((7 * count))" ] ||
    fail "rope recording named plans for $((${#rope_args[@]} / 7)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/rope.bin" "$here/rope_diff.dawn"
for m in rope-sign-flip-y0 rope-sign-flip-y1 rope-swap-cos-sin rope-drop-pos-offset \
  rope-offset-as-tile rope-half-as-interleaved rope-interleaved-as-half \
  rope-narrow-rotate rope-out-roundup rope-trig-narrow-bf16 rope-drop-y1-store; do
  variant="$work/rope-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rope_record "$work/rope-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/rope.bin" "$gpu_name" "${rope_args[@]}" > "$work/rope-$m-out/device.out" 2> "$work/rope-$m-out/device.err" || rc=$?
  cat "$work/rope-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/rope-$m-out/device.out")" = fail ] ||
    { cat "$work/rope-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    rope-sign-flip-y0)
      reds=("rope half bf16->f32 shape=0 8x1x64 e2" "rope half bf16->f32 shape=0 8x1x64 e4" "rope interleaved bf16->f32 shape=1 32x17x128 e2")
      greens=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=0 8x1x64 e3" "rope interleaved bf16->f32 shape=1 32x17x128 e1") ;;
    rope-sign-flip-y1)
      reds=("rope half bf16->f32 shape=0 8x1x64 e2" "rope half bf16->f32 shape=0 8x1x64 e4" "rope interleaved bf16->f32 shape=1 32x17x128 e2")
      greens=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=0 8x1x64 e3" "rope interleaved bf16->f32 shape=1 32x17x128 e1") ;;
    rope-swap-cos-sin)
      reds=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=0 8x1x64 e2" "rope interleaved bf16->f32 shape=1 32x17x128 e3")
      greens=() ;;
    rope-drop-pos-offset)
      reds=("rope half bf16->f32 shape=0 8x1x64 e5-off13" "rope half bf16->f32 shape=1 32x17x128 e5-off37" "rope interleaved bf16->f32 shape=2 4x255x128 e5-off257")
      greens=("rope half bf16->f32 shape=0 8x1x64 e5-off0" "rope half bf16->f32 shape=1 32x17x128 e5-off0" "rope interleaved bf16->f32 shape=2 4x255x128 e5-off0") ;;
    rope-offset-as-tile)
      reds=("rope half bf16->f32 shape=0 8x1x64 e5-off13" "rope half bf16->f32 shape=1 32x17x128 e5-off37" "rope interleaved bf16->f32 shape=0 8x1x64 e5-off13")
      greens=("rope half bf16->f32 shape=0 8x1x64 e5-off0" "rope half bf16->f32 shape=1 32x17x128 e5-off0" "rope half bf16->f32 shape=4 8x64x256 general-off192") ;;
    rope-half-as-interleaved)
      reds=("rope half bf16->f32 shape=0 8x1x64 e4" "rope half bf16->f32 shape=1 32x17x128 e4" "rope half bf16->f32 shape=0 8x1x64 e2")
      greens=("rope interleaved bf16->f32 shape=0 8x1x64 e4" "rope interleaved bf16->f32 shape=1 32x17x128 e4") ;;
    rope-interleaved-as-half)
      reds=("rope interleaved bf16->f32 shape=0 8x1x64 e4" "rope interleaved bf16->f32 shape=1 32x17x128 e4" "rope interleaved bf16->f32 shape=0 8x1x64 e2")
      greens=("rope half bf16->f32 shape=0 8x1x64 e4" "rope half bf16->f32 shape=1 32x17x128 e4") ;;
    rope-narrow-rotate)
      reds=("rope half bf16->f32 shape=0 8x1x64 e6-prec" "rope half f16->f32 shape=0 8x1x64 e6-prec" "rope interleaved bf16->f32 shape=1 32x17x128 general-off0")
      greens=("rope half bf16->f32 shape=0 8x1x64 e1" "rope interleaved bf16->f32 shape=1 32x17x128 e1") ;;
    rope-out-roundup)
      reds=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=1 32x17x128 e1" "rope half bf16->f32 shape=2 4x255x128 e1" "rope half bf16->f32 shape=3 4x257x64 e1" "rope half bf16->f32 shape=6 1x3x64 e1")
      greens=("rope half bf16->f32 shape=4 8x64x256 e1" "rope half bf16->f32 shape=5 2x1024x128 e1") ;;
    rope-trig-narrow-bf16)
      reds=("rope half bf16->f32 shape=0 8x1x64 e6-trig" "rope interleaved bf16->f32 shape=0 8x1x64 e6-trig" "rope half bf16->f32 shape=1 32x17x128 general-off0")
      greens=("rope half bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=0 8x1x64 e2") ;;
    rope-drop-y1-store)
      reds=("rope half bf16->f32 shape=0 8x1x64 e1" "rope interleaved bf16->f32 shape=0 8x1x64 e1" "rope half bf16->f32 shape=1 32x17x128 e4")
      greens=() ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/rope-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/rope-$m-out/device.out" || fail "$m broke $want"
  done
  if [ "$m" = rope-half-as-interleaved ]; then
    ! grep -q '^FAIL rope interleaved ' "$work/rope-$m-out/device.out" ||
      fail "$m broke an Interleaved RoPE case"
  fi
  if [ "$m" = rope-interleaved-as-half ]; then
    ! grep -q '^FAIL rope half ' "$work/rope-$m-out/device.out" ||
      fail "$m broke a Half-Split RoPE case"
  fi
  if [ "$m" = rope-out-roundup ]; then
    python3 - "$work/rope-$m-out/device.out" <<'PYROPEROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
for pat, want in [
    (r'^FAIL rope half bf16->f32 shape=0 8x1x64 e1 .* sentinel=(\d+) ', 8 * (16 - 1) * 64),
    (r'^FAIL rope half bf16->f32 shape=1 32x17x128 e1 .* sentinel=(\d+) ', 32 * (32 - 17) * 128),
    (r'^FAIL rope half bf16->f32 shape=2 4x255x128 e1 .* sentinel=(\d+) ', 4 * (256 - 255) * 128),
    (r'^FAIL rope half bf16->f32 shape=3 4x257x64 e1 .* sentinel=(\d+) ', 4 * (320 - 257) * 64),
    (r'^FAIL rope half bf16->f32 shape=6 1x3x64 e1 .* sentinel=(\d+) ', 1 * (16 - 3) * 64),
]:
    m = re.search(pat, text, re.M)
    if not m or int(m.group(1)) != want:
        raise SystemExit(f'rope-out-roundup expected sentinel={want}, got {m.group(1) if m else None}')
PYROPEROUNDUP
  fi
  echo "PASS  mutant: $m (legal RoPE cubins rejected by ${reds[0]})"
done
rope_record "$work/rope"
rc=0
device "$work/rope.bin" "$gpu_name" "${rope_args[@]}" > "$work/rope.out" 2> "$work/rope.err" || rc=$?
cat "$work/rope.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/rope.out")" = pass ] ||
  { cat "$work/rope.err" >&2; fail "rope independent reference disagreed"; }
for want in \
  "rope half bf16->f32 shape=0 8x1x64 e1" \
  "rope half bf16->f32 shape=0 8x1x64 e4" \
  "rope half bf16->f32 shape=0 8x1x64 e5-off13" \
  "rope half bf16->f32 shape=0 8x1x64 e6-prec" \
  "rope half bf16->f32 shape=0 8x1x64 e6-trig" \
  "rope half bf16->bf16 shape=0 8x1x64 e6-midpoint" \
  "rope half f16->f16 shape=0 8x1x64 e6-midpoint" \
  "rope interleaved bf16->f32 shape=1 32x17x128 e4" \
  "rope interleaved bf16->f32 shape=2 4x255x128 e5-off257" \
  "rope interleaved f16->f32 shape=0 8x1x64 e6-prec" \
  "rope interleaved bf16->bf16 shape=0 8x1x64 e6-midpoint" \
  "rope interleaved f16->f16 shape=0 8x1x64 e6-midpoint"; do
  grep -Eq "^PASS $want different=0 sentinel=0 last-column=0 nonfinite=0 max-error=0\.0 " "$work/rope.out" ||
    fail "rope: $want must be bit-exact"
done
echo "PASS  rope: Half-Split and Interleaved mixed-precision RoPE exact and bounded on $gpu_name"

# Mixed-precision SwiGLU split and packed [M, 2*D] (GPU P0 N6). The contract
# holds F32 (g / (1.0 + exp(-g))) * u across the full finite domain, dual
# offset tensor_views for odd non-pow2 packed dimensions and single narrow
# output conversion against an independent host oracle. Every plan's geometry
# arrives from the recorder's receipt.
swiglu_record() { # output directory; fills swiglu_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --swiglu-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "swiglu recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "swiglu recording reported no kernel count"
  swiglu_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    swiglu_args+=("$out/$k.cubin" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#swiglu_args[@]}" = "$((6 * count))" ] ||
    fail "swiglu recording named plans for $((${#swiglu_args[@]} / 6)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/swiglu.bin" "$here/swiglu_diff.dawn"
for m in swiglu-drop-silu swiglu-swap-gate-up swiglu-exp-pos-sign swiglu-drop-one \
  swiglu-drop-up swiglu-packed-pad-offset swiglu-packed-wrong-stride \
  swiglu-narrow-silu swiglu-early-narrow-mul swiglu-narrow-trunc swiglu-out-roundup; do
  variant="$work/swg-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  swiglu_record "$work/swg-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/swiglu.bin" "$gpu_name" "${swiglu_args[@]}" > "$work/swg-$m-out/device.out" 2> "$work/swg-$m-out/device.err" || rc=$?
  cat "$work/swg-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/swg-$m-out/device.out")" = fail ] ||
    { cat "$work/swg-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    swiglu-drop-silu)
      reds=("swiglu split bf16->f32 shape=1 3x255 e3" "swiglu packed bf16->f32 shape=1 3x255 e3" "swiglu split bf16->f32 shape=1 3x255 general")
      greens=("swiglu split bf16->f32 shape=1 3x255 e1" "swiglu split bf16->f32 shape=1 3x255 e2") ;;
    swiglu-swap-gate-up)
      reds=("swiglu split bf16->f32 shape=1 3x255 e2" "swiglu split bf16->f32 shape=1 3x255 e3" "swiglu packed bf16->f32 shape=1 3x255 e2")
      greens=("swiglu split bf16->f32 shape=1 3x255 e2-sym" "swiglu packed bf16->f32 shape=1 3x255 e2-sym") ;;
    swiglu-exp-pos-sign)
      reds=("swiglu split bf16->f32 shape=1 3x255 e2" "swiglu split bf16->f32 shape=1 3x255 e3" "swiglu packed bf16->f32 shape=1 3x255 e2")
      greens=("swiglu split bf16->f32 shape=1 3x255 e1" "swiglu packed bf16->f32 shape=1 3x255 e1") ;;
    swiglu-drop-one)
      reds=("swiglu split bf16->f32 shape=1 3x255 e2" "swiglu packed bf16->f32 shape=1 3x255 e2" "swiglu split bf16->f32 shape=1 3x255 general")
      greens=() ;;
    swiglu-drop-up)
      reds=("swiglu split bf16->f32 shape=1 3x255 e2" "swiglu packed bf16->f32 shape=1 3x255 e4")
      greens=("swiglu split bf16->f32 shape=1 3x255 e2-up1" "swiglu packed bf16->f32 shape=1 3x255 e2-up1") ;;
    swiglu-packed-pad-offset)
      reds=("swiglu packed bf16->f32 shape=1 3x255 e4" "swiglu packed bf16->f32 shape=3 17x257 e4" "swiglu packed bf16->f32 shape=4 8x3072 e4" "swiglu packed bf16->f32 shape=5 4x5120 e4" "swiglu packed bf16->f32 shape=6 4x11008 e4")
      greens=("swiglu packed bf16->f32 shape=2 65x256 e4" "swiglu split bf16->f32 shape=1 3x255 e2") ;;
    swiglu-packed-wrong-stride)
      reds=("swiglu packed bf16->f32 shape=1 3x255 e4" "swiglu packed bf16->f32 shape=2 65x256 e4" "swiglu packed bf16->f32 shape=3 17x257 e4")
      greens=("swiglu packed bf16->f32 shape=0 1x1 e4" "swiglu split bf16->f32 shape=1 3x255 e2") ;;
    swiglu-narrow-silu)
      reds=("swiglu split f16->f32 shape=1 3x255 g-f16-ovf" "swiglu packed f16->f32 shape=1 3x255 g-f16-ovf" "swiglu split bf16->f32 shape=1 3x255 general")
      greens=("swiglu split bf16->f32 shape=1 3x255 e1" "swiglu split f16->f32 shape=1 3x255 e1") ;;
    swiglu-early-narrow-mul)
      reds=("swiglu split bf16->f32 shape=1 3x255 e5" "swiglu split f16->f32 shape=1 3x255 e5" "swiglu packed bf16->f32 shape=3 17x257 e5")
      greens=("swiglu split bf16->f32 shape=1 3x255 e1" "swiglu packed bf16->f32 shape=1 3x255 e1") ;;
    swiglu-narrow-trunc)
      reds=("swiglu split bf16->bf16 shape=0 1x1 e6" "swiglu split f16->f16 shape=0 1x1 e6" "swiglu packed bf16->bf16 shape=1 3x255 e6")
      greens=("swiglu split bf16->f32 shape=1 3x255 e5" "swiglu split f32->f32 shape=2 65x256 general") ;;
    swiglu-out-roundup)
      reds=("swiglu split bf16->f32 shape=0 1x1 e1" "swiglu split bf16->f32 shape=1 3x255 e1" "swiglu split bf16->f32 shape=2 65x256 e1" "swiglu split bf16->f32 shape=3 17x257 e1")
      greens=("swiglu split bf16->f32 shape=4 8x3072 e1" "swiglu split bf16->f32 shape=5 4x5120 e1" "swiglu split bf16->f32 shape=6 4x11008 e1") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/swg-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/swg-$m-out/device.out" || fail "$m broke $want"
  done
  if [ "$m" = swiglu-packed-pad-offset ] || [ "$m" = swiglu-packed-wrong-stride ]; then
    ! grep -q '^FAIL swiglu split ' "$work/swg-$m-out/device.out" ||
      fail "$m broke a split SwiGLU case"
  fi
  if [ "$m" = swiglu-narrow-trunc ]; then
    ! grep -q '^FAIL swiglu .* ->f32 ' "$work/swg-$m-out/device.out" ||
      fail "$m broke an F32 output SwiGLU case"
  fi
  if [ "$m" = swiglu-drop-one ]; then
    grep -Eq '^FAIL swiglu split bf16->f32 shape=1 3x255 e2 .* nonfinite=[1-9]' "$work/swg-$m-out/device.out" ||
      fail "$m did not produce nonfinite on +100.0 E2"
  fi
  if [ "$m" = swiglu-out-roundup ]; then
    python3 - "$work/swg-$m-out/device.out" <<'PYSWGROUNDUP'
import re, sys
text = open(sys.argv[1]).read()
for pat, want in [
    (r'^FAIL swiglu split bf16->f32 shape=0 1x1 e1 .* sentinel=(\d+) ', 1 * 32 - 1 * 1),
    (r'^FAIL swiglu split bf16->f32 shape=1 3x255 e1 .* sentinel=(\d+) ', 4 * 256 - 3 * 255),
    (r'^FAIL swiglu split bf16->f32 shape=2 65x256 e1 .* sentinel=(\d+) ', 96 * 256 - 65 * 256),
    (r'^FAIL swiglu split bf16->f32 shape=3 17x257 e1 .* sentinel=(\d+) ', 32 * 384 - 17 * 257),
]:
    m = re.search(pat, text, re.M)
    if not m or int(m.group(1)) != want:
        raise SystemExit(f'swiglu-out-roundup expected sentinel={want}, got {m.group(1) if m else None}')
PYSWGROUNDUP
  fi
  echo "PASS  mutant: $m (legal SwiGLU cubins rejected by ${reds[0]})"
done
swiglu_record "$work/swiglu"
rc=0
device "$work/swiglu.bin" "$gpu_name" "${swiglu_args[@]}" > "$work/swiglu.out" 2> "$work/swiglu.err" || rc=$?
cat "$work/swiglu.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/swiglu.out")" = pass ] ||
  { cat "$work/swiglu.err" >&2; fail "swiglu independent reference disagreed"; }
for want in \
  "swiglu split bf16->f32 shape=1 3x255 e1" \
  "swiglu split bf16->f32 shape=1 3x255 e2" \
  "swiglu split bf16->f32 shape=1 3x255 e3" \
  "swiglu split bf16->f32 shape=1 3x255 e5" \
  "swiglu split f16->f32 shape=1 3x255 e5" \
  "swiglu split f32->f32 shape=2 65x256 e5" \
  "swiglu split bf16->bf16 shape=0 1x1 e6" \
  "swiglu split f16->f16 shape=0 1x1 e6" \
  "swiglu packed bf16->f32 shape=1 3x255 e4" \
  "swiglu packed bf16->f32 shape=3 17x257 e4" \
  "swiglu packed bf16->f32 shape=6 4x11008 e4" \
  "swiglu packed bf16->bf16 shape=1 3x255 e6"; do
  grep -Eq "^PASS $want different=0 sentinel=0 last-column=0 nonfinite=0 max-error=0\.0 " "$work/swiglu.out" ||
    fail "swiglu: $want must be bit-exact"
done
echo "PASS  swiglu: split and packed mixed-precision SwiGLU exact and bounded on $gpu_name"

# Production GQA/MQA FlashAttention (GPU P0 N7). Zero-copy multi-batch
# Grouped(2, hq / hkv) over trace6 (q, k, v, o, scale, kv_len) with natural
# scale, dynamic kv_len prefix, bottom-right causal offset (kv_len - seq_q) and
# causal block-sparse early exit, held against an independent F64 host oracle.
gqafa_record() { # output directory; fills gqafa_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --gqa-fa-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "gqafa recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "gqafa recording reported no kernel count"
  gqafa_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    gqafa_args+=("$out/$k.cubin" "$k" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#gqafa_args[@]}" = "$((13 * count))" ] ||
    fail "gqafa recording named plans for $((${#gqafa_args[@]} / 13)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/gqafa.bin" "$here/gqa_fa_diff.dawn"
for m in gqa-fa-drop-scale gqa-fa-drop-log2e gqa-fa-drop-prefix-mask gqa-fa-drop-causal-mask \
  gqa-fa-causal-strict-lt gqa-fa-causal-drop-offset gqa-fa-causal-early-stop-short \
  gqa-fa-drop-online-alpha gqa-fa-drop-v-rescale gqa-fa-ignore-kv-len gqa-fa-out-roundup; do
  variant="$work/gqa-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  gqafa_record "$work/gqa-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/gqafa.bin" "$gpu_name" "${gqafa_args[@]}" > "$work/gqa-$m-out/device.out" 2> "$work/gqa-$m-out/device.err" || rc=$?
  cat "$work/gqa-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/gqa-$m-out/device.out")" = fail ] ||
    { cat "$work/gqa-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    gqa-fa-drop-scale)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 g-scale" "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 g-scale" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 general")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e1-p2") ;;
    gqa-fa-drop-log2e)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 g-scale" "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 g-scale" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e5-online")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e1-p2") ;;
    gqa-fa-drop-prefix-mask)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 g-scale" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e3-onehot" "gqafa pure f16->f32 gqafa_pure_f16_f32_s2 g-scale")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e1-p2" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal") ;;
    gqa-fa-drop-causal-mask)
      reds=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s0 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal" "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 general") ;;
    gqa-fa-causal-strict-lt)
      reds=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s0 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s3 e4-causal")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e3-onehot") ;;
    gqa-fa-causal-drop-offset)
      reds=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s3 e4-causal" "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal")
      greens=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s0 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s4 e4-causal") ;;
    gqa-fa-causal-early-stop-short)
      reds=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s4 e4-causal" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s3 e4-causal" "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal")
      greens=("gqafa causal bf16->f32 gqafa_causal_bf16_f32_s6 e4-causal" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e1-p2") ;;
    gqa-fa-drop-online-alpha)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e5-online" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e5-online" "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 e5-online")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s6 e5-online" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s6 general") ;;
    gqa-fa-drop-v-rescale)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e5-online" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e5-online" "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 e5-online")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s6 e5-online" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s6 general") ;;
    gqa-fa-ignore-kv-len)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e2-prefix64" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s2 e2-prefix64" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal-dyn")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e1-p2" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s4 e4-causal") ;;
    gqa-fa-out-roundup)
      reds=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e1-p2" "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s3 e1-p2" "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal")
      greens=("gqafa pure bf16->f32 gqafa_pure_bf16_f32_s4 e1-p2" "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s4 e4-causal") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/gqa-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/gqa-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal GQA FA cubins rejected by ${reds[0]})"
done
gqafa_record "$work/gqafa"
rc=0
device "$work/gqafa.bin" "$gpu_name" "${gqafa_args[@]}" > "$work/gqafa.out" 2> "$work/gqafa.err" || rc=$?
cat "$work/gqafa.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/gqafa.out")" = pass ] ||
  { cat "$work/gqafa.err" >&2; fail "gqafa independent reference disagreed"; }
for want in \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s0 e1-p2" \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e1-p2" \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s1 e2-prefix64" \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s2 e1-p2" \
  "gqafa pure bf16->f32 gqafa_pure_bf16_f32_s3 e1-p2" \
  "gqafa pure f16->f32 gqafa_pure_f16_f32_s1 e3-onehot" \
  "gqafa pure bf16->bf16 gqafa_pure_bf16_bf16_s1 e1-p2" \
  "gqafa pure f16->f16 gqafa_pure_f16_f16_s2 e1-p2" \
  "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s0 e4-causal" \
  "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal" \
  "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s1 e4-causal-dyn" \
  "gqafa causal bf16->f32 gqafa_causal_bf16_f32_s3 e4-causal" \
  "gqafa causal f16->f32 gqafa_causal_f16_f32_s5 e4-causal" \
  "gqafa causal bf16->bf16 gqafa_causal_bf16_bf16_s1 e4-causal" \
  "gqafa causal f16->f16 gqafa_causal_f16_f16_s5 e4-causal"; do
  grep -Eq "^PASS $want different=0 sentinel=0 nonfinite=0 max-error=0\.0 " "$work/gqafa.out" ||
    fail "gqafa: $want must be bit-exact"
done
echo "PASS  gqafa: pure and causal mixed-precision GQA/MQA FlashAttention exact and bounded on $gpu_name"

# Production FlashDecoding / Split-KV GQA Decode Attention (GPU P0 N8).
# Two-stage split_kv_part (GQA group-packed Tensor Core MMA with dynamic kv_len
# and empty-split guard) + split_kv_combine (two-pass O(1)-register LSE
# reduction) launched back-to-back over shared O_part/LSE_part device buffers,
# held against an independent F64 host oracle and S=1 vs S=4 invariance.
splitkv_record() { # output directory; fills splitkv_args
  local out="$1" count id p_name c_name rest
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --split-kv-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "splitkv recording failed"; }
  count="$(sed -n 's/^pairs //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "splitkv recording reported no pair count"
  splitkv_args=()
  while read -r _tag id p_name c_name rest; do
    assemble_golden "$p_name" "$out/$p_name.tilebc" "$out/$p_name.cubin"
    assemble_golden "$c_name" "$out/$c_name.tilebc" "$out/$c_name.cubin"
    # shellcheck disable=SC2206
    splitkv_args+=("$out/$p_name.cubin" "$p_name" "$out/$c_name.cubin" "$c_name" "$id" $rest)
  done < <(grep '^pair ' "$out/record.out")
  [ "${#splitkv_args[@]}" = "$((15 * count))" ] ||
    fail "splitkv recording named plans for $((${#splitkv_args[@]} / 15)) of the $count pairs it recorded"
}
build_native "$root/std" "$work/splitkv.bin" "$here/splitkv_diff.dawn"
for m in splitkv-bad-kv-start splitkv-short-kv-end splitkv-drop-scale splitkv-drop-log2e \
  splitkv-drop-tail-mask splitkv-ignore-kv-len splitkv-drop-empty-guard \
  splitkv-part-drop-online-alpha splitkv-part-wrong-lse \
  splitkv-combine-drop-lse-max splitkv-combine-unweighted-avg; do
  variant="$work/splitkv-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  splitkv_record "$work/splitkv-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/splitkv.bin" "$gpu_name" "${splitkv_args[@]}" > "$work/splitkv-$m-out/device.out" 2> "$work/splitkv-$m-out/device.err" || rc=$?
  cat "$work/splitkv-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/splitkv-$m-out/device.out")" = fail ] ||
    { cat "$work/splitkv-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    splitkv-bad-kv-start)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s2 e1-p2")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s3 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2") ;;
    splitkv-short-kv-end)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s4 e2-empty") ;;
    splitkv-drop-scale)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e4-scale" "splitkv bf16->f32 splitkv_bf16_f32_s1 e4-scale" "splitkv bf16->f32 splitkv_bf16_f32_s0 general")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2") ;;
    splitkv-drop-log2e)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e4-scale" "splitkv bf16->f32 splitkv_bf16_f32_s1 e4-scale" "splitkv bf16->f32 splitkv_bf16_f32_s4 e3b-split-weight")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2") ;;
    splitkv-drop-tail-mask)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s1 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s2 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s3 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s5 e3c-unequal-lse")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2") ;;
    splitkv-ignore-kv-len)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s1 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s2 e2-empty")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2") ;;
    splitkv-drop-empty-guard)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s1 e2-empty" "splitkv bf16->f32 splitkv_bf16_f32_s2 e2-empty")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s3 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e2-empty") ;;
    splitkv-part-drop-online-alpha)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s3 e3b-split-weight" "splitkv bf16->f32 splitkv_bf16_f32_s4 e3b-split-weight")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e3b-split-weight" "splitkv bf16->f32 splitkv_bf16_f32_s5 e3b-split-weight") ;;
    splitkv-part-wrong-lse)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s5 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s1 e3c-unequal-lse" "splitkv bf16->f32 splitkv_bf16_f32_s2 e3c-unequal-lse")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s3 e3c-unequal-lse") ;;
    splitkv-combine-drop-lse-max)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e3a-high-offset" "splitkv bf16->f32 splitkv_bf16_f32_s1 e3a-high-offset" "splitkv bf16->f32 splitkv_bf16_f32_s4 e3a-high-offset")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2") ;;
    splitkv-combine-unweighted-avg)
      reds=("splitkv bf16->f32 splitkv_bf16_f32_s0 e3b-split-weight" "splitkv bf16->f32 splitkv_bf16_f32_s1 e3b-split-weight" "splitkv bf16->f32 splitkv_bf16_f32_s5 e3b-split-weight")
      greens=("splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" "splitkv bf16->f32 splitkv_bf16_f32_s4 e3b-split-weight") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/splitkv-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/splitkv-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal Split-KV cubins rejected by ${reds[0]})"
done
splitkv_record "$work/splitkv"
rc=0
device "$work/splitkv.bin" "$gpu_name" "${splitkv_args[@]}" > "$work/splitkv.out" 2> "$work/splitkv.err" || rc=$?
cat "$work/splitkv.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/splitkv.out")" = pass ] ||
  { cat "$work/splitkv.err" >&2; fail "splitkv independent reference disagreed"; }
for want in \
  "splitkv bf16->f32 splitkv_bf16_f32_s0 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s0 e2-empty" \
  "splitkv bf16->f32 splitkv_bf16_f32_s0 e3a-high-offset" \
  "splitkv bf16->bf16 splitkv_bf16_bf16_s0 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s1 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s1 e2-empty" \
  "splitkv bf16->bf16 splitkv_bf16_bf16_s1 e1-p2" \
  "splitkv f16->f32 splitkv_f16_f32_s1 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s2 e2-empty" \
  "splitkv f16->f16 splitkv_f16_f16_s2 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s3 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s4 e1-p2" \
  "splitkv bf16->f32 splitkv_bf16_f32_s5 e1-p2"; do
  grep -Eq "^PASS $want different=0 sentinel=0 nonfinite=0 max-error=0\.0 " "$work/splitkv.out" ||
    fail "splitkv: $want must be bit-exact"
done
grep -q "^PASS splitkv bf16->f32 splitkv_invariance s0-vs-s4 different=0 sentinel=0 nonfinite=0 " "$work/splitkv.out" ||
  fail "splitkv: S=1 vs S=4 invariance check did not pass"
echo "PASS  splitkv: two-stage mixed-precision Split-KV GQA decode exact, split-invariant, and bounded on $gpu_name"

# Production Fused Online Cross-Entropy Loss (GPU P0 N9).
# Single-pass chunked log-sum-exp over 64-bit PartitionView with PadNegInf,
# CTA-uniform ignore_index zero-read early exit, single-chunk target logit
# extraction via select, single-pass label smoothing, and Stage 2 reduction.
crossentropy_record() { # output directory; fills ce_args
  local out="$1" k count
  mkdir -p "$out"
  "$root/bin/dawn" run "$asm_proj" -- --cross-entropy-record "$gpu_name" "$out" > "$out/record.out" 2> "$out/record.err" ||
    { cat "$out/record.err" >&2; fail "crossentropy recording failed"; }
  count="$(sed -n 's/^kernels //p' "$out/record.out" | tail -n 1)"
  [ -n "$count" ] || fail "crossentropy recording reported no kernel count"
  ce_args=()
  for k in $(sed -n 's/^plan \([^ ]*\) .*/\1/p' "$out/record.out"); do
    assemble_golden "$k" "$out/$k.tilebc" "$out/$k.cubin"
    ce_args+=("$out/$k.cubin" "$k" $(sed -n "s/^plan $k //p" "$out/record.out"))
  done
  [ "${#ce_args[@]}" = "$((7 * count))" ] ||
    fail "crossentropy recording named plans for $((${#ce_args[@]} / 7)) of the $count kernels it recorded"
}
build_native "$root/std" "$work/crossentropy.bin" "$here/crossentropy_diff.dawn"
for m in ce-drop-pad-neginf ce-drop-online-alpha ce-drop-shift-m ce-drop-target-sub \
  ce-bad-tgt-block ce-drop-tgt-col-mask ce-drop-ignore-guard ce-hardcode-ignore-100 \
  ce-lse-wrong-sign ce-smooth-drop-tail-mask ce-reduce-count-ignored; do
  variant="$work/ce-$m-tree"
  mkdir -p "$variant/scripts/tile-golden"
  cp "$golden/kernels.dawn" "$variant/scripts/tile-golden/kernels.dawn"
  python3 "$golden/mutate.py" "$m" "$variant"
  cp "$variant/scripts/tile-golden/kernels.dawn" "$asm_proj/src/main.dawn"
  crossentropy_record "$work/ce-$m-out"
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
  rc=0
  device "$work/crossentropy.bin" "$gpu_name" "${ce_args[@]}" > "$work/ce-$m-out/device.out" 2> "$work/ce-$m-out/device.err" || rc=$?
  cat "$work/ce-$m-out/device.out"
  [ "$rc" != 0 ] && [ "$(verdict_of "$work/ce-$m-out/device.out")" = fail ] ||
    { cat "$work/ce-$m-out/device.err" >&2; fail "$m stayed green on $gpu_name"; }
  case "$m" in
    ce-drop-pad-neginf)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 g-neg-tail" "crossentropy ce bf16->f32 ce_bf16_s4 g-neg-tail")
      greens=("crossentropy ce bf16->f32 ce_bf16_s2 g-neg-tail" "crossentropy ce bf16->f32 ce_bf16_s2 general") ;;
    ce-drop-online-alpha)
      reds=("crossentropy ce bf16->f32 ce_bf16_s3 g-rising-peak" "crossentropy ce bf16->f32 ce_bf16_s4 g-rising-peak" "crossentropy ce bf16->f32 ce_bf16_s5 g-rising-peak")
      greens=("crossentropy ce bf16->f32 ce_bf16_s2 g-rising-peak" "crossentropy ce bf16->f32 ce_bf16_s1 general") ;;
    ce-drop-shift-m)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 g-high-offset" "crossentropy ce bf16->f32 ce_bf16_s3 g-high-offset" "crossentropy ce bf16->f32 ce_bf16_s4 g-high-offset")
      greens=("crossentropy ce bf16->f32 ce_bf16_s0 e3-v1-zero" "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100") ;;
    ce-drop-target-sub)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s3 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot")
      greens=("crossentropy ce bf16->f32 ce_bf16_s0 e3-v1-zero" "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100") ;;
    ce-bad-tgt-block)
      reds=("crossentropy ce bf16->f32 ce_bf16_s3 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s5 e2-onehot")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s2 e2-onehot") ;;
    ce-drop-tgt-col-mask)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 e5-oob-tail" "crossentropy ce bf16->f32 ce_bf16_s3 e5-oob-tail" "crossentropy ce bf16->f32 ce_bf16_s4 e5-oob-tail")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 general") ;;
    ce-drop-ignore-guard)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100" "crossentropy ce bf16->f32 ce_bf16_s4 e1-ignore-neg100" "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-custom")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot") ;;
    ce-hardcode-ignore-100)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-custom" "crossentropy ce bf16->f32 ce_bf16_s4 e1-ignore-custom" "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-custom-ign")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100" "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-half-ignored") ;;
    ce-lse-wrong-sign)
      reds=("crossentropy ce bf16->f32 ce_bf16_s1 general" "crossentropy ce bf16->f32 ce_bf16_s3 general" "crossentropy ce bf16->f32 ce_bf16_s4 general")
      greens=("crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot") ;;
    ce-smooth-drop-tail-mask)
      reds=("crossentropy smooth bf16->f32 ce_smooth_bf16_s4 smooth-eps01" "crossentropy smooth bf16->f32 ce_smooth_bf16_s4 smooth-eps10")
      greens=("crossentropy smooth bf16->f32 ce_smooth_bf16_s2 smooth-eps01" "crossentropy ce bf16->f32 ce_bf16_s4 general") ;;
    ce-reduce-count-ignored)
      reds=("crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-half-ignored" "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-custom-ign" "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-all-ignored")
      greens=("crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-all-valid" "crossentropy reduce_sum f32->f32 ce_reduce_sum_s2 e4-half-ignored") ;;
  esac
  for want in "${reds[@]}"; do
    grep -q "^FAIL $want " "$work/ce-$m-out/device.out" || fail "$m missed $want"
  done
  for want in "${greens[@]}"; do
    grep -q "^PASS $want " "$work/ce-$m-out/device.out" || fail "$m broke $want"
  done
  echo "PASS  mutant: $m (legal Cross-Entropy cubins rejected by ${reds[0]})"
done
crossentropy_record "$work/crossentropy"
rc=0
device "$work/crossentropy.bin" "$gpu_name" "${ce_args[@]}" > "$work/crossentropy.out" 2> "$work/crossentropy.err" || rc=$?
cat "$work/crossentropy.out"
[ "$rc" = 0 ] && [ "$(verdict_of "$work/crossentropy.out")" = pass ] ||
  { cat "$work/crossentropy.err" >&2; fail "crossentropy independent reference disagreed"; }
for want in \
  "crossentropy ce bf16->f32 ce_bf16_s0 e3-v1-zero" \
  "crossentropy ce bf16->f32 ce_bf16_s0 e3-v1-nonzero" \
  "crossentropy ce bf16->f32 ce_bf16_s0 e1-ignore-zero" \
  "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-neg100" \
  "crossentropy ce bf16->f32 ce_bf16_s1 e1-ignore-custom" \
  "crossentropy ce bf16->f32 ce_bf16_s1 e2-onehot" \
  "crossentropy ce bf16->f32 ce_bf16_s1 e5-oob-tail" \
  "crossentropy ce bf16->f32 ce_bf16_s3 e2-onehot" \
  "crossentropy ce bf16->f32 ce_bf16_s4 e2-onehot" \
  "crossentropy ce bf16->f32 ce_bf16_s5 e2-onehot" \
  "crossentropy ce f16->f32 ce_f16_s6 e2-onehot" \
  "crossentropy ce f32->f32 ce_f32_s3 e2-onehot" \
  "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-all-valid" \
  "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-half-ignored" \
  "crossentropy reduce_mean f32->f32 ce_reduce_mean_s2 e4-all-ignored" \
  "crossentropy reduce_sum f32->f32 ce_reduce_sum_s2 e4-all-ignored"; do
  grep -Eq "^PASS $want different=0 sentinel=0 nonfinite=0 max-error=0\.0 " "$work/crossentropy.out" ||
    fail "crossentropy: $want must be bit-exact"
done
echo "PASS  crossentropy: fused online Cross-Entropy, label smoothing, and reduction exact and bounded on $gpu_name"

# ---- mutants: a copy of std with one anchor rewritten in std/gpu.dawn
if command -v md5sum > /dev/null 2>&1; then
  digest() { md5sum "$1" | cut -d' ' -f1; }
else
  digest() { md5 -q "$1"; }
fi

mutant_std() { # name, old, new [, old, new ...]  -> prints the std copy's path
  local dir="$work/std-$1"
  rm -rf "$dir"
  cp -r "$root/std" "$dir"
  local before after
  before=$(digest "$dir/gpu.dawn")
  python3 - "$dir/gpu.dawn" "$@" <<'PY'
import pathlib
import sys

path, label, *pairs = sys.argv[1:]
p = pathlib.Path(path)
text = p.read_text()
# One or more (old, new) pairs; each anchor must be unique on its own.
for old, new in zip(pairs[0::2], pairs[1::2]):
    if text.count(old) != 1:
        raise SystemExit(f"mutant {label}: anchor is not unique in std/gpu.dawn ({text.count(old)} matches)")
    text = text.replace(old, new)
p.write_text(text)
PY
  after=$(digest "$dir/gpu.dawn")
  echo "      $1: std/gpu.dawn md5 $before -> $after" >&2
  echo "$dir"
}

# A memory-path mutant: the program says `fail` with exit 1, and exactly
# the sets of <dtype> (all <count> of them) say differ:roundtrip, the
# other format's sets being untouched. Required on every driver: alloc,
# upload and download are the part a pre-r580 driver can already run.
roundtrip_mutant_checks() { # name, std-dir, dtype, count
  local name="$1" std_dir="$2" dtype="$3" count="$4" rc=0 hit
  build_native "$std_dir" "$work/m-$name.bin"
  "$work/m-$name.bin" "${cubins[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  if [ "$(verdict_of "$work/m-$name.out")" != fail ] || [ "$rc" != 1 ]; then
    cat "$work/m-$name.out" >&2
    fail "$name mutant stayed green: the $dtype round trips should differ (verdict $(verdict_of "$work/m-$name.out"), exit $rc)"
  fi
  hit=$(grep -c '^  verdict differ:roundtrip$' "$work/m-$name.out" || true)
  [ "$hit" = "$count" ] ||
    { cat "$work/m-$name.out" >&2; fail "$name: expected all $count $dtype sets and no other to say differ:roundtrip, got $hit"; }
  # every differing set is one of the format's: the other format is untouched
  awk -v dt="$dtype" '/^set /{cur=$3} /^  verdict differ:roundtrip$/ && cur != dt {bad=1} END {exit bad}' "$work/m-$name.out" ||
    { cat "$work/m-$name.out" >&2; fail "$name: a set of the other format moved"; }
  echo "PASS  mutant: $name (every $dtype set's round trip differs, the other format's do not; verdict fail, exit 1)"
}

# 1. download-short: the real handler asks the device for one f64 element
#    fewer than the buffer holds (eight bytes, only for the f64 format). The
#    round trip is then one element short in every f64 set; the bf16 sets
#    are untouched.
std_ds="$(mutant_std download-short \
  '        gpu_memcpy_dtoh_host(p, n * unwrap_or(element_bytes(dt), 1))' \
  '        gpu_memcpy_dtoh_host(p, n * unwrap_or(element_bytes(dt), 1) - (if dt == "f64" { 8 } else { 0 }))')"
roundtrip_mutant_checks download-short "$std_ds" f64 4

# 2. pack-truncates: the bf16 packer no longer rounds, so narrow.bf16_bits
#    truncates each Float's extra significand bits instead of rounding them
#    (the mistake a bit-cast of the high half of a binary32 makes). Every
#    bf16 set carries Floats off the grid, so every bf16 round trip differs
#    from what the format holds; the f64 sets are untouched.
std_pt="$(mutant_std pack-truncates \
  '  "bf16" -> x => narrow.bf16_bits(narrow.round_bf16(x))' \
  '  "bf16" -> x => narrow.bf16_bits(x)')"
roundtrip_mutant_checks pack-truncates "$std_pt" bf16 3

# 2b. f32-pack-truncates: pack-truncates for the f32 packer. Every f32 set
#     carries Floats off the binary32 grid, so every f32 round trip differs
#     from what the format holds; the f64 and bf16 sets are untouched.
std_ft="$(mutant_std f32-pack-truncates \
  '  "f32" -> x => narrow.f32_bits(narrow.round_f32(x))' \
  '  "f32" -> x => narrow.f32_bits(x)')"
roundtrip_mutant_checks f32-pack-truncates "$std_ft" f32 3

# 3. grid-zero: the real handler launches over zero tile blocks. Where the
#    clean run passed, the driver must refuse the launch and the verdict must
#    move off `pass`. Where the clean run is blocked before or at the launch,
#    the mutant cannot be told from it, and saying PASS would be the green
#    with no information in it; it is a SKIP with the reason.
std_gz="$(mutant_std grid-zero \
  '                  gpu_launch_host(m, kernel, gx, gy, gz, device_pointers(table, launched))' \
  '                  gpu_launch_host(m, kernel, 0, gy, gz, device_pointers(table, launched))')"
build_native "$std_gz" "$work/m-grid-zero.bin"
rc=0
device "$work/m-grid-zero.bin" "${cubins[@]}" > "$work/m-grid-zero.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-grid-zero.out")"
if [ "$verdict" = pass ]; then
  [ "$mverdict" != pass ] ||
    { cat "$work/m-grid-zero.out" >&2; fail "grid-zero mutant stayed green: a launch over zero blocks still matched the fake device"; }
  echo "PASS  mutant: grid-zero (verdict moved from pass to $mverdict)"
else
  [ "$mverdict" = "$verdict" ] ||
    { cat "$work/m-grid-zero.out" >&2; fail "grid-zero: the clean run is $verdict but the mutant is $mverdict; a mutant before the launch should be indistinguishable"; }
  echo "SKIP  mutant: grid-zero not verifiable on this driver: the clean run is $verdict, before any launch reaches the device"
fi

# 4. mask-all-true: the package's lowering answers an all-true `i1` constant
#    where it should answer the comparison, so every kernel still carries a
#    mask operand and every lane of it is 1. The text and the bytes move (a
#    `--record` would take them) and `tileiras` accepts them (an all-true mask
#    is a mask).
#
#    Until tileir 0.8.0 this ran on the six boundary kernels, whose tail was a
#    mask: every one wrote past the end of its vector. Since the batch's PR-3
#    their tail is a cell's extent and they build no mask at all, so the
#    mutant cannot touch them; 4b below is their boundary mutant now. Here it
#    runs on the strided family, which still masks its pointer reads and some
#    of its writes. All ten kernels' bytes move; on the device FOUR differ,
#    and the split is the new boundary's, measured: transpose_tail and
#    interleave write through the pointer path and the mask was their only
#    bound, and jacobi and gaussian_blur choose interior lanes with the mask
#    itself. conv1d, conv2d, max_pool, rgb_gray, depthwise_conv1d and, since
#    tileir 0.8.1 writes its plane as a cell, conv3d read past their tails
#    too, but only into lanes their Out cell does not write: the extent
#    bounds the write whatever the mask says. (conv3d was the fifth red
#    until then.)
mutant_pkg="$work/pkg-mask-all-true"
rm -rf "$mutant_pkg"
cp -r "$root/packages/tileir" "$mutant_pkg"
before=$(digest "$mutant_pkg/src/lower.dawn")
python3 "$here/mutate.py" "$mutant_pkg/src/lower.dawn" mask-all-true \
  'emit(l1, CmpInt(d, pred, i32_tile(shape), i1_tile(shape), a, b))' \
  'emit(l1, ConstInt(d, i1_tile(shape), 1))'
after=$(digest "$mutant_pkg/src/lower.dawn")
echo "      mask-all-true: packages/tileir/src/lower.dawn md5 $before -> $after"

# The kernels of a mutated package, encoded and assembled into $work/<tag>-<k>.cubin.
mutant_kernels() { # tag, pkgdir, kernels...
  local tag="$1" pkg="$2"
  shift 2
  mkdir -p "$work/proj-$tag/src"
  cp "$golden/kernels.dawn" "$work/proj-$tag/src/main.dawn"
  cat > "$work/proj-$tag/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$pkg"
tileref = "$root/packages/tileref"
TOML
  local k
  for k in "$@"; do
    "$root/bin/dawn" run "$work/proj-$tag" -- "$k" --bytecode "$work/$tag-$k.tilebc" > "$work/proj-$tag.$k.log" 2>&1 ||
      { cat "$work/proj-$tag.$k.log" >&2; fail "$tag: $k did not encode"; }
    assemble_golden "$k" "$work/$tag-$k.tilebc" "$work/$tag-$k.cubin"
  done
}

# The existing architecture family is the numerical judge for each temporary
# lowering copy. Successful assembly, a named wrong lane and unaffected
# architecture controls are required; a refusal is never a killed mutant.
# The direct-conversion probe has a separate measured verdict: 13.5
# implements the signed FP8 rounding correctly for this corpus itself.
rounding_controls() {
  local name pkg k rc args=() expected lane
  if [ "$(arch_level "$gpu_name")" -lt 90 ]; then
    echo "SKIP  rounding controls: signed fp8 requires sm_90 (this ledger is $gpu_name)"
    return
  fi
  for name in narrow-odd-missing narrow-rne-intermediate narrow-rtz-only narrow-unconditional-jam narrow-sign-cleared narrow-e2m1-nan-unselected; do
    if [ "$name" = narrow-e2m1-nan-unselected ] && [ "$(arch_level "$gpu_name")" -lt 100 ]; then
      echo "SKIP  mutant: $name requires sm_100"
      continue
    fi
    pkg="$work/pkg-$name"
    cp -r "$root/packages/tileir" "$pkg"
    case "$name" in
      narrow-odd-missing)
        python3 "$here/mutate.py" "$pkg/src/lower.dawn" "$name" \
          '      narrow_from_f64(l0, dst, to, shape, a)' \
          $'      let ty = num_tile(shape, to)\n      let (l1, d) = define(l0, dst, ty)\n      emit(l1, Cast(d, op, num_tile(shape, from), ty, a))'
        lane=29 ;;
      narrow-rne-intermediate)
        python3 "$here/mutate.py" "$pkg/src/lower.dawn" "$name" \
          'Cast(d, "ftof_zero", f64, f32, x)' 'Cast(d, "ftof", f64, f32, x)'
        python3 "$here/mutate.py" "$pkg/src/lower.dawn" "$name" \
          'SelectTile(d, mask, i32, jam, odd_bits, u)' 'SelectTile(d, mask, i32, jam, u, u)'
        lane=29 ;;
      narrow-rtz-only)
        python3 "$here/mutate.py" "$pkg/src/lower.dawn" "$name" \
          'SelectTile(d, mask, i32, jam, odd_bits, u)' 'SelectTile(d, mask, i32, jam, u, u)'
        lane=29 ;;
      narrow-unconditional-jam)
        python3 "$here/mutate.py" "$pkg/src/lower.dawn" "$name" \
          'SelectTile(d, mask, i32, jam, odd_bits, u)' 'SelectTile(d, mask, i32, jam, odd_bits, odd_bits)'
        lane=4 ;;
      narrow-sign-cleared)
        python3 "$here/mutate.py" "$pkg/src/lower.dawn" "$name" \
          '  let (l13, odd) = temporary(l12, d => Cast(d, "bitcast", i32, f32, chosen))' \
          $'  let (ls, sign_mask) = temporary(l12, d => ConstInt(d, i32, 0x7fffffff))\n  let (lc, cleared) = temporary(ls, d => IntBin(d, "andi", i32, chosen, sign_mask))\n  let (l13, odd) = temporary(lc, d => Cast(d, "bitcast", i32, f32, cleared))'
        lane=1 ;;
      narrow-e2m1-nan-unselected)
        python3 "$here/mutate.py" "$pkg/src/lower.dawn" "$name" \
          '    temporary(lb, d => SelectTile(d, mask, f32, nan, zero, odd))' '(lb, odd)'
        lane=nan ;;
    esac
    cp "$pkg/src/lower.dawn" "$work/$name.source"
    mutant_kernels "$name" "$pkg" "${arch_ran[@]}"
    args=()
    for k in "${arch_ran[@]}"; do args+=("$k" "$work/$name-$k.cubin"); done
    rc=0
    device "$work/arch.bin" "${args[@]}" > "$work/$name.out" 2> "$work/$name.err" || rc=$?
    if [ "$name" = narrow-odd-missing ]; then
      # The same direct F64->FP8 bytes now get RTZ, a round-trip comparison
      # and a sticky bit in 13.5 SASS. Do not require a compiler's old
      # double-rounding error. Removing Dawn's entire helper still loses
      # its E2M1 NaN-to-positive-zero policy, independently of that fix.
      local fp4=0 want_rc=0 want_verdict=pass
      if [ "$(arch_level "$gpu_name")" -ge 100 ]; then fp4=1; want_rc=1; want_verdict=fail; fi
      [ "$arch_verdict" = pass ] && [ "$rc" = "$want_rc" ] && [ "$(verdict_of "$work/$name.out")" = "$want_verdict" ] || {
        cat "$work/$name.out" "$work/$name.err" >&2
        fail "$name: direct conversion measurement has an unexpected execution verdict"
      }
      awk -v fp4="$fp4" -v names="${arch_ran[*]}" 'BEGIN {
        n=split(names, kernels, " "); for (i=1; i<=n; i++) expected[kernels[i]]=1
      } /^kernel /{k=$2} /^  verdict / {
        if (!(k in expected) || seen[k]++) bad=1
        want = (fp4 && k == "dtype_e2m1") ? "differ:result" : "identical:exact"
        if ($2 != want) bad=1
      } END {for (k in expected) if (seen[k] != 1) bad=1; exit bad}' "$work/$name.out" ||
        { cat "$work/$name.out" >&2; fail "$name: signed FP8 or an unrelated architecture control moved"; }
      if [ "$fp4" = 1 ]; then
        awk '/^kernel /{k=$2} k == "dtype_e2m1" && /^  oracle device seg=1 lane=40 bits=4018000000000000 expected=0000000000000000$/ {seen=1} END {exit !seen}' "$work/$name.out" ||
          fail "$name: missing the independent E2M1 NaN-to-positive-zero difference"
        awk '/^kernel /{k=$2} k == "dtype_e2m1" && /^  diffs 1 lanes: \[seg 1 lane 40 device 6.0 host 0.0\]$/ {seen=1} END {exit !seen}' "$work/$name.out" ||
          fail "$name: the direct conversion moved more than the E2M1 NaN lane"
        echo "PASS  measurement: $name (signed FP8 exact; only E2M1 NaN lane 40 differs; other architecture controls exact)"
      else
        echo "PASS  measurement: $name (direct signed FP8 conversion and all architecture controls exact; no numerical mutant killed)"
      fi
      continue
    fi
    [ "$arch_verdict" = pass ] && [ "$rc" = 1 ] && [ "$(verdict_of "$work/$name.out")" = fail ] || {
      cat "$work/$name.out" "$work/$name.err" >&2
      fail "$name: expected a clean pass and an executed numerical failure"
    }
    if [ "$lane" = nan ]; then
      expected=dtype_e2m1
      awk '/^kernel /{k=$2} k == "dtype_e2m1" && /^  oracle device seg=1 lane=40 bits=.* expected=0000000000000000$/ {seen=1} END {exit !seen}' "$work/$name.out" || fail "$name: missing the NaN-to-positive-zero verdict at lane 40"
    else
      expected=dtype_e5m2
      awk -v lane="$lane" '/^kernel /{k=$2} k == "dtype_e5m2" && $0 ~ "^  oracle device seg=1 lane="lane" " {seen=1} END {exit !seen}' "$work/$name.out" || {
        cat "$work/$name.out" >&2; fail "$name: did not reject the specified E5M2 lane $lane"
      }
    fi
    awk -v only="$expected" -v nan="$lane" '/^kernel /{k=$2} /^  verdict / {
      if (k == only) {if ($2 != "differ:result") bad=1; seen=1}
      else if (nan == "nan" || (k != "dtype_e4m3" && k != "dtype_e2m1")) {if ($2 != "identical:exact") bad=1}
    } END {exit bad || !seen}' "$work/$name.out" || fail "$name: a control kernel moved or target stayed green"
    echo "PASS  mutant: $name (assembled; $expected lane=$lane differs; architecture controls agree)"
  done

  # Explicit two-step source is a positive control with a different oracle.
  name=narrow-explicit-f32
  local proj="$work/proj-$name"
  mkdir -p "$proj/src"
  cp "$golden/kernels.dawn" "$proj/src/main.dawn"
  python3 "$here/mutate.py" "$proj/src/main.dawn" "$name" \
    '  seg(1, float_to_float(float_to_float(load_cell(y), F8E5M2), F64))' \
    '  seg(1, float_to_float(float_to_float(float_to_float(load_cell(y), F32), F8E5M2), F64))'
  cat > "$proj/dawn.toml" <<TOML
schema = 1
name = "explicit_rounding"
[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
  "$root/bin/dawn" run "$proj" -- dtype_e5m2 --bytecode "$work/$name.tilebc" > "$work/$name.record.out" 2> "$work/$name.record.err" || fail "$name: recording failed"
  assemble_golden dtype_e5m2 "$work/$name.tilebc" "$work/$name.cubin"
  device "$work/arch.bin" --explicit-f32 dtype_e5m2 "$work/$name.cubin" > "$work/$name.out" 2> "$work/$name.err" || {
    cat "$work/$name.out" "$work/$name.err" >&2; fail "$name: explicit two-rounding source lost its semantics"
  }
  [ "$(verdict_of "$work/$name.out")" = pass ] && grep -q '^  oracle device pass$' "$work/$name.out" || fail "$name: independent two-rounding oracle disagrees"
  echo "PASS  control: $name (the explicit two-rounding source agrees with its distinct literal oracle)"
}

rounding_controls

# The unsigned-source contract is checked structurally in tile-golden.
# These four mutations keep its source legal and must produce a numerical
# failure against the frozen source-value oracle after successful assembly.
if [ "$(arch_level "$gpu_name")" -ge 100 ]; then
  for tag in e8m0-lower-rne32 e8m0-lower-low e8m0-lower-high e8m0-lower-nan; do
    tree="$work/tree-$tag"
    pkg="$tree/packages/tileir"
    mkdir -p "$tree/packages"
    cp -r "$root/packages/tileir" "$pkg"
    python3 "$golden/mutate.py" "$tag" "$tree"
    cp "$pkg/src/lower.dawn" "$work/$tag.source"
    mutant_kernels "$tag" "$pkg" e8m0_source
    rc=0
    device "$work/arch.bin" e8m0_source "$work/$tag-e8m0_source.cubin" > "$work/$tag.out" 2> "$work/$tag.err" || rc=$?
    [ "$arch_verdict" = pass ] && [ "$rc" = 1 ] && [ "$(verdict_of "$work/$tag.out")" = fail ] &&
      grep -q '^  verdict differ:result$' "$work/$tag.out" &&
      grep -q '^  oracle tileref pass$' "$work/$tag.out" &&
      grep -q '^  oracle device seg=' "$work/$tag.out" || {
        cat "$work/$tag.out" "$work/$tag.err" >&2; fail "$tag: expected an assembled, executed E8M0 oracle disagreement"
      }
    if [ "$tag" = e8m0-lower-rne32 ]; then
      grep -q '^  oracle device seg=0 lane=0 bits=4000000000000000 expected=3ff0000000000000$' "$work/$tag.out" ||
        fail "$tag: missing the binary64 predecessor-of-two witness"
    fi
    echo "PASS  mutant: $tag (assembled; the independent E8M0 source oracle reports a wrong answer)"
  done
else
  echo "SKIP  E8M0 source numerical mutants: require sm_100 (this ledger is $gpu_name)"
fi

# N2: a same-width E5M2 writer replacement for the dtype corpus. Other
# architecture kernels use clean cubins; N6 covers scaled E5M2 separately.
if [ "$(arch_level "$gpu_name")" -ge 90 ]; then
  name=e5m2-tag-as-e4m3
  pkg="$work/pkg-$name"
  cp -r "$root/packages/tileir" "$pkg"
  python3 "$here/mutate.py" "$pkg/src/bytecode.dawn" "$name" \
    '  "f8E5M2" -> 11' '  "f8E5M2" -> 10'
  cp "$pkg/src/bytecode.dawn" "$work/$name.writer"
  mutant_kernels "$name" "$pkg" dtype_e5m2
  args=()
  for k in "${arch_ran[@]}"; do
    if [ "$k" = dtype_e5m2 ]; then
      python3 - "$golden/$k.tilebc" "$work/$name-$k.tilebc" <<'PY_BYTES'
from pathlib import Path
import sys
before, after = [Path(p).read_bytes() for p in sys.argv[1:]]
changes = [(i, a, b) for i, (a, b) in enumerate(zip(before, after)) if a != b]
if len(before) != len(after) or not changes or any((a, b) != (11, 10) for _, a, b in changes):
    raise SystemExit("E5M2 writer: expected only same-width type-tag bytes 0b -> 0a")
print("E5M2 writer offsets " + ",".join(str(i) for i, _, _ in changes) + ": 0b -> 0a")
PY_BYTES
    else
      cp "$work/$k.cubin" "$work/$name-$k.cubin"
    fi
    args+=("$k" "$work/$name-$k.cubin")
  done
  rc=0
  device "$work/arch.bin" "${args[@]}" > "$work/$name.out" 2> "$work/$name.err" || rc=$?
  [ "$arch_verdict" = pass ] && [ "$rc" = 1 ] && [ "$(verdict_of "$work/$name.out")" = fail ] || {
    cat "$work/$name.out" "$work/$name.err" >&2
    fail "$name: expected a clean pass and an executed wrong answer"
  }
  awk '/^kernel /{k=$2} /^  verdict /{if (k == "dtype_e5m2") {if ($2 != "differ:result") bad=1; red++}
      else if ($2 != "identical:exact") bad=1} END {exit bad || red != 1}' "$work/$name.out" || {
    cat "$work/$name.out" >&2; fail "$name: target/control verdicts differ from the frozen set"
  }
  grep -q '^  oracle device seg=0 lane=1 ' "$work/$name.out" || fail "$name: expected storage lane 1 to expose the changed exponent split"
  echo "PASS  mutant: $name (assembled; dtype_e5m2 seg=0 lane=1 differs; all other architecture types agree)"
else
  echo "SKIP  mutant: e5m2-tag-as-e4m3 requires sm_90 (this ledger is $gpu_name)"
fi

# N6: every scaled combination must expose a valid writer mistake as a
# wrong answer. Only the named targets are re-encoded; all other architecture
# kernels keep their clean cubins and must remain identical:exact.
scaled_writer_verdict() { # tag, comma-separated red set
  local tag="$1" reds="$2" rc=0 k args=()
  for k in "${arch_ran[@]}"; do
    case ",$reds," in
      *",$k,"*) args+=("$k" "$work/$tag-$k.cubin") ;;
      *) args+=("$k" "$work/$k.cubin") ;;
    esac
  done
  device "$work/arch.bin" "${args[@]}" > "$work/$tag.out" 2> "$work/$tag.err" || rc=$?
  [ "$arch_verdict" = pass ] && [ "$rc" = 1 ] && [ "$(verdict_of "$work/$tag.out")" = fail ] || {
    cat "$work/$tag.out" "$work/$tag.err" >&2; fail "$tag: missing executed numerical failure"
  }
  awk -v reds="$reds" '
    BEGIN {n=split(reds,r,","); for(i=1;i<=n;i++) want[r[i]]=1}
    /^kernel / {k=$2}
    /^  verdict / {
      if (k in want) {if($2 != "differ:result") bad=1; seen[k]=1}
      else if($2 != "identical:exact") bad=1
    }
    /^  diffs / && k in want && $0 ~ /\[seg 0 lane / {lane[k]=1}
    END {for(k in want) if(!seen[k] || !lane[k]) bad=1; exit bad}
  ' "$work/$tag.out" || { cat "$work/$tag.out" >&2; fail "$tag: wrong lane or target/control verdicts"; }
  echo "PASS  mutant: $tag (assembled; $reds answer at named lanes differs; architecture controls agree)"
}
if [ "$(arch_level "$gpu_name")" -ge 100 ]; then
  tag=scaled-square-operands-swapped
  pkg="$work/pkg-$tag"
  cp -r "$root/packages/tileir" "$pkg"
  python3 "$here/mutate.py" "$pkg/src/bytecode.dawn" "$tag" \
    '    emit_ref(emit_ref(emit_ref(emit_ref(emit_ref(w1, lhs), rhs), acc), lhs_scale), rhs_scale)' \
    '    emit_ref(emit_ref(emit_ref(emit_ref(emit_ref(w1, rhs), lhs), acc), lhs_scale), rhs_scale)'
  cp "$pkg/src/bytecode.dawn" "$work/$tag.writer"
  scaled_targets=(mmaf_scaled_e5m2 mmaf_scaled_fp4_e8m0_v16 mmaf_scaled_fp4_e8m0_v32 mmaf_scaled_fp4_e4m3_v16)
  mutant_kernels "$tag" "$pkg" "${scaled_targets[@]}"
  for k in "${scaled_targets[@]}"; do
    [ "$(wc -c < "$golden/$k.tilebc")" = "$(wc -c < "$work/$tag-$k.tilebc")" ] &&
      ! cmp -s "$golden/$k.tilebc" "$work/$tag-$k.tilebc" || fail "$tag: expected changed bytes at the same size for $k"
  done
  scaled_writer_verdict "$tag" "$(IFS=,; printf '%s' "${scaled_targets[*]}")"
  for pair in 'e4m3 e5m2 10 11' 'e5m2 e4m3 11 10'; do
    read -r old new old_tag new_tag <<< "$pair"
    tag="scaled-$old-as-$new"
    pkg="$work/pkg-$tag"
    cp -r "$root/packages/tileir" "$pkg"
    if [ "$old" = e4m3 ]; then
      python3 "$here/mutate.py" "$pkg/src/bytecode.dawn" "$tag" \
        '  "f8E4M3FN" -> 10' '  "f8E4M3FN" -> 11'
    else
      python3 "$here/mutate.py" "$pkg/src/bytecode.dawn" "$tag" \
        '  "f8E5M2" -> 11' '  "f8E5M2" -> 10'
    fi
    cp "$pkg/src/bytecode.dawn" "$work/$tag.writer"
    k="mmaf_scaled_$old"
    mutant_kernels "$tag" "$pkg" "$k"
    python3 - "$golden/$k.tilebc" "$work/$tag-$k.tilebc" "$old_tag" "$new_tag" <<'PY_SCALED_BYTES'
from pathlib import Path
import sys
before, after = [Path(p).read_bytes() for p in sys.argv[1:3]]
a, b = map(int, sys.argv[3:])
changes = [(i, x, y) for i, (x, y) in enumerate(zip(before, after)) if x != y]
if len(before) != len(after) or not changes or any((x, y) != (a, b) for _, x, y in changes):
    raise SystemExit("scaled writer: expected only the named same-width type-tag replacement")
print("scaled type writer offsets " + ",".join(str(i) for i, _, _ in changes))
PY_SCALED_BYTES
    scaled_writer_verdict "$tag" "$k"
  done
else
  echo "SKIP  scaled writer numerical controls: all scaled MMA combinations require sm_100"
fi

# Keep the five argument interface and change only the generated accumulator.
# Every fault is a legal f32 tile, so assembly rejection cannot kill it.
if [ "$(arch_level "$gpu_name")" -ge 100 ]; then
  scaled_acc_targets=(mmaf_scaled_e5m2_acc mmaf_scaled_fp4_e8m0_v16_acc)
  for tag in scaled-acc-dropped scaled-acc-transposed scaled-acc-negated; do
    case "$tag" in
      scaled-acc-dropped) replacement='  broadcast(f_const(F32, 0.0), [SMM_D, SMM_D])' ;;
      scaled-acc-transposed) replacement='  c.transpose()' ;;
      scaled-acc-negated) replacement='  f_const(F32, 0.0) - c' ;;
    esac
    cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
    python3 "$here/mutate.py" "$asm_proj/src/main.dawn" "$tag" \
      $'  c\n}\n\nfn scaled_e5m2_acc' "$(printf '%s\n}\n\nfn scaled_e5m2_acc' "$replacement")"
    cp "$asm_proj/src/main.dawn" "$work/$tag.source"
    for k in "${scaled_acc_targets[@]}"; do
      "$root/bin/dawn" run "$asm_proj" -- "$k" --bytecode "$work/$tag-$k.tilebc" > "$work/$tag-$k.record.log" 2>&1 ||
        { cat "$work/$tag-$k.record.log" >&2; fail "$tag: $k failed recording"; }
      assemble_golden "$k" "$work/$tag-$k.tilebc" "$work/$tag-$k.cubin"
    done
    scaled_writer_verdict "$tag" "$(IFS=,; printf '%s' "${scaled_acc_targets[*]}")"
    awk '
      /^kernel / {k=$2; target=(k=="mmaf_scaled_e5m2_acc" || k=="mmaf_scaled_fp4_e8m0_v16_acc")}
      /^  oracle tileref / && target {if($3!="pass") bad=1; ref[k]=1}
      /^  oracle device / && target {if($3!~/^lane=/) bad=1; wrong[k]=1}
      END {for(k in ref) if(!wrong[k]) bad=1; if(length(ref)!=2 || length(wrong)!=2) bad=1; exit bad}
    ' "$work/$tag.out" || fail "$tag: both independent accumulator oracles must reject named device lanes"
  done
  cp "$golden/kernels.dawn" "$asm_proj/src/main.dawn"
else
  echo "SKIP  scaled accumulator numerical controls: require sm_100"
fi

# Rejecting signed inputs models a missing magnitude step without feeding
# negative values to exponent(), whose precondition is positive input.
# Mutating the reference itself proves the oracle is independent. These
# copies are compiled and executed; a syntax error or a crash is not a kill.
for name in e8m0-no-magnitude e8m0-underflow-zero e8m0-underflow-nan; do
  dir="$work/std-$name"
  cp -r "$root/std" "$dir"
  if [ "$name" = e8m0-no-magnitude ]; then
    python3 "$here/mutate.py" "$dir/narrow.dawn" "$name" \
      $'pub fn round_f8e8m0(x: Float) -> Float =\n  if x != x {\n    x\n  } else {\n    let a = magnitude(x)' \
      $'pub fn round_f8e8m0(x: Float) -> Float =\n  if x != x || x < 0.0 {\n    0.0 / 0.0\n  } else {\n    let a = x'
    lane=1
  else
    replacement='0.0'
    [ "$name" != e8m0-underflow-nan ] || replacement='0.0 / 0.0'
    python3 "$here/mutate.py" "$dir/narrow.dawn" "$name" \
      $'      } else if e < -127 {\n        pow2(-127)' \
      "$(printf '      } else if e < -127 {\n        %s' "$replacement")"
    lane=0
  fi
  cp "$dir/narrow.dawn" "$work/$name.source"
  build_native "$dir" "$work/$name.bin" "$here/arch_diff.dawn"
  rc=0
  "$work/$name.bin" --oracle-selftest > "$work/$name.out" 2>&1 || rc=$?
  [ "$rc" = 1 ] && grep -q "^oracle tileref dtype_e8m0 seg=1 lane=$lane " "$work/$name.out" &&
    grep -q '^oracle tileref dtype_e5m2 pass$' "$work/$name.out" || {
      cat "$work/$name.out" >&2; fail "$name: expected the specific E8M0 lane and a green E5M2 control"
    }
  echo "PASS  mutant: $name (tileref oracle rejects seg=1 lane=$lane; E5M2 control agrees)"
done
for name in short-input short-output; do
  rc=0
  "$work/arch.bin" --oracle-control "$name" > "$work/oracle-$name.out" 2>&1 || rc=$?
  if [ "$name" = short-input ]; then pattern='^oracle input dtype_e8m0 arg=1 length=511 first_missing=511$'
  else pattern='^oracle tileref dtype_e8m0 length=1023 expected=1032 first_missing=1023$'; fi
  [ "$rc" = 1 ] && grep -q "$pattern" "$work/oracle-$name.out" || {
    cat "$work/oracle-$name.out" >&2; fail "$name: expected an explicit truncation lane"
  }
  echo "PASS  mutant: narrow-$name (oracle reports the first missing lane)"
done

# A package mutant held to one family: every kernel's bytes move, and on the
# device exactly the named red set differs and the rest do not.
family_pkg_verdict() { # name, bin, clean-verdict, red-kernels-separated-by-spaces, kernels...
  local name="$1" bin="$2" clean="$3" red="$4" k cubs=() rc mverdict differ
  shift 4
  for k in "$@"; do
    cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" &&
      fail "$name mutant stayed green: $k.tilebc is unchanged"
    cubs+=("$work/$name-$k.cubin")
  done
  echo "      $name: the $# .tilebc files differ from the goldens and tileiras still accepts them"
  rc=0
  device "$bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  if [ "$clean" = pass ]; then
    local want
    want=$(echo $red | wc -w)
    differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
    if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "$want" ]; then
      cat "$work/m-$name.out" >&2
      fail "$name mutant stayed green: expected verdict fail (exit 1) with exactly $want kernels saying differ:result, got $mverdict (exit $rc, $differ differing)"
    fi
    for k in $red; do
      awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
        "$work/m-$name.out" ||
        { cat "$work/m-$name.out" >&2; fail "$name: $k should differ"; }
    done
    echo "PASS  mutant: $name (on the device exactly $red differ; verdict fail, exit 1)"
  else
    [ "$mverdict" = "$clean" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $clean but the mutant is $mverdict; a mutant the driver never runs should be indistinguishable"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $clean, before any launch reaches the device"
  fi
}

# Boundary counts must change both the bytecode and real numerical answers
# when the surface mask is removed. Every width is tested independently.
for shift_mutant in shift-count-unmasked shift-signed-as-logical; do
  shift_pkg="$work/pkg-$shift_mutant"
  cp -r "$root/packages/tileir" "$shift_pkg"
  if [ "$shift_mutant" = shift-count-unmasked ]; then
    python3 "$here/mutate.py" "$shift_pkg/src/dev.dawn" shift-count-unmasked \
      '  let count = t_binaryi("andi", dt, shape_of(y), y, limit)' \
      '  let count = y'
  else
    python3 "$here/mutate.py" "$shift_pkg/src/bytecode.dawn" shift-signed-as-logical \
      '  "shri" -> [SIGNED]' \
      '  "shri" -> [UNSIGNED]'
  fi
  mutant_kernels "$shift_mutant" "$shift_pkg" "${shift_kernels[@]}"
  family_pkg_verdict "$shift_mutant" "$work/shift.bin" "$shift_verdict" \
    "shift_i8 shift_i16 shift_i32 shift_i64 shift_i64_big" "${shift_kernels[@]}"
done

mutant_kernels mask-all-true "$mutant_pkg" "${strided[@]}"
family_pkg_verdict mask-all-true "$work/strided.bin" "$strided_verdict" \
  "transpose_tail interleave jacobi gaussian_blur" "${strided[@]}"

# 4b. cell-extent-rounded-up: the recording rounds a cell view's static extent
#    up to a whole number of tiles, so the view a boundary kernel reads and
#    writes through ends at the last tile's end rather than at the tensor's.
#    The text and the bytes move (`tensor_view<1024xf64>` where the extent is
#    1000), `tileiras` accepts them, and on the device the last block writes
#    the lanes past the end: the sentinel in each output buffer's tail is
#    overwritten and every one of the six kernels differs. This is the claim
#    mask-all-true made of the same six kernels before the batch's PR-3: the
#    boundary is the extent now, and this is the mutant that takes it away.
mutant_pkg_ce="$work/pkg-cell-extent-rounded-up"
rm -rf "$mutant_pkg_ce"
cp -r "$root/packages/tileir" "$mutant_pkg_ce"
before=$(digest "$mutant_pkg_ce/src/prog.dawn")
python3 "$here/mutate.py" "$mutant_pkg_ce/src/prog.dawn" cell-extent-rounded-up \
  '    ops = ops ++ [CellViewOf(tv, param, dtype, align, extent, strides, dyn_shape, dyn_strides)]' \
  '    let rounded = list.map(range(0, len(extent)), j => if extent[j] == DYN_DIM { DYN_DIM } else { (extent[j] + tile[j] - 1) / tile[j] * tile[j] })
    ops = ops ++ [CellViewOf(tv, param, dtype, align, rounded, strides, dyn_shape, dyn_strides)]'
after=$(digest "$mutant_pkg_ce/src/prog.dawn")
echo "      cell-extent-rounded-up: packages/tileir/src/prog.dawn md5 $before -> $after"
mutant_kernels cell-extent-rounded-up "$mutant_pkg_ce" "${masked[@]}"
family_pkg_verdict cell-extent-rounded-up "$work/masked.bin" "$masked_verdict" "${masked[*]}" "${masked[@]}"

# 5. reduce-identity-wrong: the named float sum (`reduce_sum`, and since
#    tileir 0.8.0 every sum here is one) takes 1.0 as its identity instead
#    of 0.0. Until 0.8.0 the anchor was `d_reduce` handing on its identity
#    plus one, which left a maximum's -inf alone; the named maximum's
#    identity is a separate branch now, so the mutant still lands on the
#    sums alone. Layer 0 MOVES (the text prints
#    `identities=[1.0 : f64]`, and a `--record` would take it), layer 1
#    ACCEPTS it -- tileiras checks the identity's format against the
#    operand's and never its value, measured -- and only the device says the
#    answer is wrong. This is the claim of knife 7b, and the reason a
#    reduction knife needs a device.
#
#    Nine of the fourteen kernels hold a sum reduction, and EIGHT of those
#    nine go red. Knife 19's `agent_step` does not, and that is a
#    measurement rather than an oversight: with a wrong identity it still
#    answers exactly what the clean kernel answers, so on this assembler its
#    reduction never folds the identity in at all.
#
#    Under tileiras 13.3.36 it was SIX of nine: `reduce_sum` and
#    `monte_carlo` were green beside `agent_step`. Knife U1 moved the pin to
#    13.4.92, which runs a Tile IR canonicalize/CSE/LICM pipeline before
#    codegen, and those two now fold the identity in and go red. That is
#    the case the last paragraph below was written for, observed: the
#    assembler changed which kernels fold it in, this line went red on the
#    old lists (`exactly 6 kernels saying differ:result, got ... 8
#    differing`), and the lists were restated from the run.
#
#    Knife 18's reading of this table was that the six that move are the
#    six whose reduction operand is a COMPUTED tile and the two that do not
#    are the two that reduce the loaded tile itself. `agent_step` REFUTES
#    that: all three of its sums fold a `select`, which is as computed as a
#    product, and it is green. What still separates it from the reds is the
#    tile's WIDTH -- every red reduces 1024 lanes and its reductions are 64
#    -- and that is an observation and not a mechanism; 13.4.92 left it the
#    only green sum, which is consistent with it and proves nothing more.
#    So the gate names the red ones and nothing else does; the standing
#    claim is only that a
#    semantically wrong identity is invisible on some kernels even at layer
#    2, which is worth knowing before anyone reads "layer 2 catches it" as
#    "layer 2 catches it everywhere".
#
#    So the gate names the eight, and requires the other six to be
#    untouched. A tileiras upgrade that changes which kernels fold the
#    identity in will red this line, and that is the point: the evidence
#    would have moved.
mutant_pkg_id="$work/pkg-reduce-identity-wrong"
rm -rf "$mutant_pkg_id"
cp -r "$root/packages/tileir" "$mutant_pkg_id"
before=$(digest "$mutant_pkg_id/src/dev.dawn")
python3 "$here/mutate.py" "$mutant_pkg_id/src/dev.dawn" reduce-identity-wrong \
  '    IdF(dtype, if kind == "sum" { 0.0 } else if kind == "max" {' \
  '    IdF(dtype, if kind == "sum" { 1.0 } else if kind == "max" {'
after=$(digest "$mutant_pkg_id/src/dev.dawn")
echo "      reduce-identity-wrong: packages/tileir/src/dev.dawn md5 $before -> $after"

mutant_kernels reduce-identity-wrong "$mutant_pkg_id" "${reduced[@]}"
# the eight kernels with a sum reduction move at layer 0; the five without
# one do not, and that is the mutant's own control
moved=0
for k in "${reduced[@]}"; do
  if cmp -s "$golden/$k.tilebc" "$work/reduce-identity-wrong-$k.tilebc"; then :; else moved=$((moved + 1)); fi
done
[ "$moved" = 9 ] ||
  fail "reduce-identity-wrong: expected exactly 9 of the ${#reduced[@]} kernels' bytecode to move, got $moved"
echo "      reduce-identity-wrong: 9 of ${#reduced[@]} .tilebc files differ from the goldens and tileiras still accepts every one"
id_cubins=()
for k in "${reduced[@]}"; do id_cubins+=("$work/reduce-identity-wrong-$k.cubin"); done
rc=0
device "$work/reduced.bin" "${id_cubins[@]}" > "$work/m-reduce-identity-wrong.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-reduce-identity-wrong.out")"
identity_red=(reduce_sum softmax dot mse monte_carlo rms_norm ppo_loss dpo_loss)
identity_green=(silu sigmoid mathops foldif argmax agent_step)
if [ "$reduced_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-reduce-identity-wrong.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#identity_red[@]}" ]; then
    cat "$work/m-reduce-identity-wrong.out" >&2
    fail "reduce-identity-wrong mutant stayed green: expected verdict fail (exit 1) with exactly ${#identity_red[@]} kernels saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${identity_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-reduce-identity-wrong.out" ||
      { cat "$work/m-reduce-identity-wrong.out" >&2; fail "reduce-identity-wrong: $k reduces a computed tile and should differ"; }
  done
  for k in "${identity_green[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-reduce-identity-wrong.out" ||
      { cat "$work/m-reduce-identity-wrong.out" >&2; fail "reduce-identity-wrong: $k should be untouched"; }
  done
  echo "PASS  mutant: reduce-identity-wrong (layer 1 accepts it; on the device ${identity_red[*]} differ and the other ${#identity_green[@]} do not)"
else
  [ "$mverdict" = "$reduced_verdict" ] ||
    { cat "$work/m-reduce-identity-wrong.out" >&2; fail "reduce-identity-wrong: the clean run is $reduced_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: reduce-identity-wrong not verifiable on this driver: the clean run is $reduced_verdict, before any launch reaches the device"
fi

# 6. softmax-no-max-subtract: the softmax kernel stops subtracting the
#    maximum before exponentiating. Every layer below the device is happy --
#    the text and the bytes are a legal, shorter kernel and tileiras
#    assembles it -- and it is even numerically identical on a corpus of
#    small values. On red_diff's corpus, which is around 1000, the device
#    computes exp(1000), overflows to +inf, divides inf by inf and answers
#    NaN, while the reference (which subtracts) is finite. The corpus is
#    part of the claim, which is why it lives beside the kernel.
mutant_kernels_src="$work/kernels-softmax.dawn"
cp "$golden/kernels.dawn" "$mutant_kernels_src"
before=$(digest "$mutant_kernels_src")
python3 "$here/mutate.py" "$mutant_kernels_src" softmax-no-max-subtract \
  'fn softmax(x: Param[Float], out: Param[Float]) -> Unit !Dev = {
  let t = load_cell(x)
  let ex = exp(t - reduce_max(t))' \
  'fn softmax(x: Param[Float], out: Param[Float]) -> Unit !Dev = {
  let t = load_cell(x)
  let ex = exp(t)'
after=$(digest "$mutant_kernels_src")
echo "      softmax-no-max-subtract: scripts/tile-golden/kernels.dawn md5 $before -> $after"
mkdir -p "$work/proj-softmax/src"
cp "$mutant_kernels_src" "$work/proj-softmax/src/main.dawn"
cat > "$work/proj-softmax/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
"$root/bin/dawn" run "$work/proj-softmax" -- softmax --bytecode "$work/softmax-nomax.tilebc" > "$work/proj-softmax.log" 2>&1 ||
  { cat "$work/proj-softmax.log" >&2; fail "softmax-no-max-subtract: softmax did not encode"; }
cmp -s "$golden/softmax.tilebc" "$work/softmax-nomax.tilebc" &&
  fail "softmax-no-max-subtract mutant stayed green: softmax.tilebc is unchanged"
assemble_golden softmax "$work/softmax-nomax.tilebc" "$work/softmax-nomax.cubin"
echo "      softmax-no-max-subtract: softmax.tilebc differs from the golden and tileiras still accepts it"
nomax_cubins=()
for k in "${reduced[@]}"; do
  if [ "$k" = softmax ]; then nomax_cubins+=("$work/softmax-nomax.cubin"); else nomax_cubins+=("$work/$k.cubin"); fi
done
rc=0
device "$work/reduced.bin" "${nomax_cubins[@]}" > "$work/m-softmax-no-max.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-softmax-no-max.out")"
if [ "$reduced_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-softmax-no-max.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-softmax-no-max.out" >&2
    fail "softmax-no-max-subtract mutant stayed green: expected verdict fail (exit 1) with softmax alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != "softmax" {bad=1} END {exit bad}' \
    "$work/m-softmax-no-max.out" ||
    { cat "$work/m-softmax-no-max.out" >&2; fail "softmax-no-max-subtract: a kernel other than softmax moved"; }
  grep -q 'kernel softmax' "$work/m-softmax-no-max.out" ||
    fail "softmax-no-max-subtract: softmax is not in the transcript"
  echo "PASS  mutant: softmax-no-max-subtract (softmax alone overflows to NaN on a corpus around 1000; the other 12 kernels are untouched)"
else
  [ "$mverdict" = "$reduced_verdict" ] ||
    { cat "$work/m-softmax-no-max.out" >&2; fail "softmax-no-max-subtract: the clean run is $reduced_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: softmax-no-max-subtract not verifiable on this driver: the clean run is $reduced_verdict, before any launch reaches the device"
fi

# 7. grid-y-ignored: the C RUNTIME launches with gridDimY forced to 1. This
#    is the first mutant here below the Dawn source entirely: layer 0 and
#    layer 1 cannot see it (a grid is not in the bytecode, and `tileiras`
#    never launches anything), and the earlier layer-2 programs cannot
#    either, because every kernel before this knife runs on a
#    one-dimensional grid where gridDimY is already 1. Only the four
#    kernels here whose grid has a second axis go red, and they go red by
#    leaving the sentinel where the blocks that were never launched should
#    have written.
mutant_rt="$work/rt-grid-y-ignored"
rm -rf "$mutant_rt"
cp -r "$root/runtime/c" "$mutant_rt"
before=$(digest "$mutant_rt/dawn_rt.c")
python3 "$here/mutate.py" "$mutant_rt/dawn_rt.c" grid-y-ignored \
  '  r = dawn_gpu.launch_kernel(fn, (unsigned int)gx, (unsigned int)gy, (unsigned int)gz, 1, 1, 1, 0,' \
  '  r = dawn_gpu.launch_kernel(fn, (unsigned int)gx, 1, (unsigned int)gz, 1, 1, 1, 0,'
after=$(digest "$mutant_rt/dawn_rt.c")
echo "      grid-y-ignored: runtime/c/dawn_rt.c md5 $before -> $after"
"$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  -I "$mutant_rt" -c -o "$work/m-grid-y.o" "$mutant_rt/dawn_rt.c" ||
  fail "grid-y-ignored: the mutated C runtime does not compile"
"$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  -I "$mutant_rt" -o "$work/m-grid-y.bin" "$work/twod.bin.c" "$work/m-grid-y.o" -lm ||
  fail "grid-y-ignored: mm_diff does not link against the mutated runtime"
rc=0
device "$work/m-grid-y.bin" "${twod_cubins[@]}" > "$work/m-grid-y.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-grid-y.out")"
# the four kernels whose grid has a second axis, and the three that do not
gridy_red=(matmul batched_matmul transpose group_norm)
gridy_green=(layer_norm batch_norm fused_rms_norm matvec)
if [ "$twod_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-grid-y.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#gridy_red[@]}" ]; then
    cat "$work/m-grid-y.out" >&2
    fail "grid-y-ignored mutant stayed green: expected verdict fail (exit 1) with exactly ${#gridy_red[@]} kernels saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${gridy_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-grid-y.out" ||
      { cat "$work/m-grid-y.out" >&2; fail "grid-y-ignored: $k has a second grid axis and should differ"; }
  done
  for k in "${gridy_green[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-grid-y.out" ||
      { cat "$work/m-grid-y.out" >&2; fail "grid-y-ignored: $k has a one-dimensional grid and should be untouched"; }
  done
  echo "PASS  mutant: grid-y-ignored (only the ${#gridy_red[@]} kernels with a second grid axis differ: ${gridy_red[*]})"
else
  [ "$mverdict" = "$twod_verdict" ] ||
    { cat "$work/m-grid-y.out" >&2; fail "grid-y-ignored: the clean run is $twod_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: grid-y-ignored not verifiable on this driver: the clean run is $twod_verdict, before any launch reaches the device"
fi

# 8. mma-acc-not-carried: the GEMM's K loop stops carrying its accumulator
#    and starts each iteration from a fresh zero tile, so the answer is the
#    LAST 32-wide slice of the product instead of the whole sum. Layer 0
#    moves (a `--record` would take it), layer 1 accepts it -- it is a
#    legal, equally well typed kernel -- and only the device says the
#    matrix product is wrong. `matmul` alone is edited, so the other six
#    kernels are the mutant's own control.
mutant_mma_src="$work/kernels-mma.dawn"
cp "$golden/kernels.dawn" "$mutant_mma_src"
before=$(digest "$mutant_mma_src")
python3 "$here/mutate.py" "$mutant_mma_src" mma-acc-not-carried \
  '  for k in d_range(0, k_blocks(shape.k, cfg.tk)) { acc = mma(load_at(a, [k]), load_at(b, [k]), acc) }' \
  '  for k in d_range(0, k_blocks(shape.k, cfg.tk)) { acc = mma(load_at(a, [k]), load_at(b, [k]), zeros(c)) }'
after=$(digest "$mutant_mma_src")
echo "      mma-acc-not-carried: scripts/tile-golden/kernels.dawn md5 $before -> $after"
mkdir -p "$work/proj-mma/src"
cp "$mutant_mma_src" "$work/proj-mma/src/main.dawn"
cat > "$work/proj-mma/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
"$root/bin/dawn" run "$work/proj-mma" -- matmul --bytecode "$work/matmul-noacc.tilebc" > "$work/proj-mma.log" 2>&1 ||
  { cat "$work/proj-mma.log" >&2; fail "mma-acc-not-carried: matmul did not encode"; }
cmp -s "$golden/matmul.tilebc" "$work/matmul-noacc.tilebc" &&
  fail "mma-acc-not-carried mutant stayed green: matmul.tilebc is unchanged"
assemble_golden matmul "$work/matmul-noacc.tilebc" "$work/matmul-noacc.cubin"
echo "      mma-acc-not-carried: matmul.tilebc differs from the golden and tileiras still accepts it"
noacc_cubins=()
for k in "${twod[@]}"; do
  if [ "$k" = matmul ]; then noacc_cubins+=("$work/matmul-noacc.cubin"); else noacc_cubins+=("$work/$k.cubin"); fi
done
rc=0
device "$work/twod.bin" "${noacc_cubins[@]}" > "$work/m-mma-noacc.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-mma-noacc.out")"
if [ "$twod_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-mma-noacc.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-mma-noacc.out" >&2
    fail "mma-acc-not-carried mutant stayed green: expected verdict fail (exit 1) with matmul alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != "matmul" {bad=1} END {exit bad}' \
    "$work/m-mma-noacc.out" ||
    { cat "$work/m-mma-noacc.out" >&2; fail "mma-acc-not-carried: a kernel other than matmul moved"; }
  echo "PASS  mutant: mma-acc-not-carried (matmul alone answers the last K slice instead of the sum; the other 6 kernels are untouched)"
else
  [ "$mverdict" = "$twod_verdict" ] ||
    { cat "$work/m-mma-noacc.out" >&2; fail "mma-acc-not-carried: the clean run is $twod_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: mma-acc-not-carried not verifiable on this driver: the clean run is $twod_verdict, before any launch reaches the device"
fi

# 9. stride-row-major-swapped: the transpose kernel writes its tile with
#    the two stride dimensions of the OUTPUT layout swapped -- it takes
#    `row_major([rows, cols])` where the output is `cols` by `rows`, so the
#    store's column stride is 60 instead of 100. Layer 0 moves (one
#    constant) and layer 1 accepts it -- a stride is a stride -- so only the
#    device says the values land in the wrong place.
#
#    A SQUARE matrix would not catch this at all: with rows == cols the two
#    expressions are the same list and the mutant is not even a change to
#    the bytes. That is why stride_diff's matrix is 100 by 60, and it is
#    written down beside the corpus (`distinct`, stride_diff.dawn) as well
#    as here.
mutant_ts_src="$work/kernels-transpose.dawn"
cp "$golden/kernels.dawn" "$mutant_ts_src"
before=$(digest "$mutant_ts_src")
python3 "$here/mutate.py" "$mutant_ts_src" stride-row-major-swapped \
  '  store(out, base_out, t, strides = Some(permute(row_major([TT_COLS, TT_ROWS]), [1, 0])), mask = Some(m))' \
  '  store(out, base_out, t, strides = Some(permute(row_major([TT_ROWS, TT_COLS]), [1, 0])), mask = Some(m))'
after=$(digest "$mutant_ts_src")
echo "      stride-row-major-swapped: scripts/tile-golden/kernels.dawn md5 $before -> $after"
mkdir -p "$work/proj-transpose/src"
cp "$mutant_ts_src" "$work/proj-transpose/src/main.dawn"
cat > "$work/proj-transpose/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
"$root/bin/dawn" run "$work/proj-transpose" -- transpose_tail --bytecode "$work/tt-swapped.tilebc" \
  > "$work/proj-transpose.log" 2>&1 ||
  { cat "$work/proj-transpose.log" >&2; fail "stride-row-major-swapped: transpose_tail did not encode"; }
cmp -s "$golden/transpose_tail.tilebc" "$work/tt-swapped.tilebc" &&
  fail "stride-row-major-swapped mutant stayed green: transpose_tail.tilebc is unchanged (is the matrix square again?)"
assemble_golden transpose_tail "$work/tt-swapped.tilebc" "$work/tt-swapped.cubin"
echo "      stride-row-major-swapped: transpose_tail.tilebc differs from the golden and tileiras still accepts it"
swap_cubins=()
for k in "${strided[@]}"; do
  if [ "$k" = transpose_tail ]; then swap_cubins+=("$work/tt-swapped.cubin"); else swap_cubins+=("$work/$k.cubin"); fi
done
rc=0
device "$work/strided.bin" "${swap_cubins[@]}" > "$work/m-stride-swapped.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-stride-swapped.out")"
if [ "$strided_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-stride-swapped.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-stride-swapped.out" >&2
    fail "stride-row-major-swapped mutant stayed green: expected verdict fail (exit 1) with transpose_tail alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != "transpose_tail" {bad=1} END {exit bad}' \
    "$work/m-stride-swapped.out" ||
    { cat "$work/m-stride-swapped.out" >&2; fail "stride-row-major-swapped: a kernel other than transpose_tail moved"; }
  echo "PASS  mutant: stride-row-major-swapped (transpose_tail alone, and only because the matrix is rectangular)"
else
  [ "$mverdict" = "$strided_verdict" ] ||
    { cat "$work/m-stride-swapped.out" >&2; fail "stride-row-major-swapped: the clean run is $strided_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: stride-row-major-swapped not verifiable on this driver: the clean run is $strided_verdict, before any launch reaches the device"
fi

# 9b. ladder-strides-reversed: the LOWERING takes each dimension's stride
#     from the opposite dimension, so every rank-2 layout in a kernel is
#     swapped at once. Six of the nine kernels' bytecode moves and tileiras
#     accepts every one of them.
#
#     Since tileir 0.8.0 five of the seven go red, and the reason is the
#     line that used to say one: reversing EVERY layout in a kernel is a
#     relabelling of the tile's own two axes, and a relabelling cancels when
#     the TILE is square -- but only when the read and the write are both
#     ladders. conv2d, max_pool, jacobi and gaussian_blur now write their
#     Out cell through a view, which the mutant does not touch, so the
#     swapped read is no longer undone and all four answer the transpose;
#     depthwise_conv1d's 4 by 32 tile was red before and still is. Since
#     tileir 0.8.1 conv3d writes its plane as an Out cell too and is the
#     sixth red, for the same reason; transpose_tail alone still writes
#     through the pointer path (it is Shared), and it is the one the square
#     tile still hides. What
#     the paragraphs below say of the ladder itself stands; this is the
#     measurement before 0.8.0:
#
#     On the device only ONE of the seven goes red, and the reason is worth
#     the line: reversing EVERY layout in a kernel is a relabelling of the
#     tile's own two axes, and a relabelling cancels when the TILE is
#     square. transpose_tail reads a 32 by 32 tile transposed and writes it
#     transposed, and the two swaps compose back to the transpose; the same
#     holds for conv2d, max_pool, jacobi and gaussian_blur, masks included,
#     because each of their masks is built from the same reversed ladder.
#     depthwise_conv1d's tile is 4 by 32, so there is no relabelling to
#     hide behind and it answers the wrong channel.
#
#     Knife 18's conv3d was expected to be the second and MEASURED GREEN,
#     which sharpens "masks included" into something worth writing down.
#     Its tile is square (16 by 16) and its two `axis_mask` limits are NOT
#     equal (10 output rows against 14 output columns), so the guess was
#     that the mask would break the symmetry the tile has. It does not: a
#     mask limit is attached to an AXIS, and `axis_mask` reaches that axis
#     through the same `axis_strides` ladder the loads use, so the mutant
#     swaps which axis each limit applies to along with everything else.
#     The relabelling is total or it is nothing. What defeats it is an
#     unequal tile, and only that.
#
#     So this mutant is not the strong one it looks like, and that is the
#     point of recording it: a stride swap in the lowering is INVISIBLE on
#     square tiles, whatever the masks over them say. The kernel-level swap
#     above is the one that carries the claim.
mutant_pkg_st="$work/pkg-ladder-strides-reversed"
rm -rf "$mutant_pkg_st"
cp -r "$root/packages/tileir" "$mutant_pkg_st"
before=$(digest "$mutant_pkg_st/src/lower.dawn")
python3 "$here/mutate.py" "$mutant_pkg_st/src/lower.dawn" ladder-strides-reversed \
  '        let (le, term) = if strides[k] == 1 {' \
  '        let (le, term) = if strides[len(shape) - 1 - k] == 1 {'
python3 "$here/mutate.py" "$mutant_pkg_st/src/lower.dawn" ladder-strides-reversed \
  '          let ly = emit(lx, ConstInt(c, full, strides[k]))' \
  '          let ly = emit(lx, ConstInt(c, full, strides[len(shape) - 1 - k]))'
after=$(digest "$mutant_pkg_st/src/lower.dawn")
echo "      ladder-strides-reversed: packages/tileir/src/lower.dawn md5 $before -> $after"

mutant_kernels ladder-strides-reversed "$mutant_pkg_st" "${strided[@]}"
# the seven kernels with a rank-2 layout move at layer 0; the three rank-1
# ladders cannot, and that is the mutant's own control at layer 0
moved=0
for k in "${strided[@]}"; do
  if cmp -s "$golden/$k.tilebc" "$work/ladder-strides-reversed-$k.tilebc"; then :; else moved=$((moved + 1)); fi
done
[ "$moved" = 7 ] ||
  fail "ladder-strides-reversed: expected exactly 7 of the ${#strided[@]} kernels' bytecode to move, got $moved"
echo "      ladder-strides-reversed: 7 of ${#strided[@]} .tilebc files differ from the goldens and tileiras still accepts every one"
rev_cubins=()
for k in "${strided[@]}"; do rev_cubins+=("$work/ladder-strides-reversed-$k.cubin"); done
rc=0
device "$work/strided.bin" "${rev_cubins[@]}" > "$work/m-ladder-reversed.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-ladder-reversed.out")"
ladder_red=(conv2d max_pool jacobi depthwise_conv1d gaussian_blur conv3d)
if [ "$strided_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-ladder-reversed.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#ladder_red[@]}" ]; then
    cat "$work/m-ladder-reversed.out" >&2
    fail "ladder-strides-reversed mutant stayed green: expected verdict fail (exit 1) with exactly ${#ladder_red[@]} kernels saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${ladder_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-ladder-reversed.out" ||
      { cat "$work/m-ladder-reversed.out" >&2; fail "ladder-strides-reversed: $k should differ"; }
  done
  awk -v reds="${ladder_red[*]}" 'BEGIN{split(reds, r, " "); for (i in r) red[r[i]]=1}
       /^kernel /{cur=$2} /^  verdict differ:result$/ && !(cur in red) {bad=1} END {exit bad}' \
    "$work/m-ladder-reversed.out" ||
    { cat "$work/m-ladder-reversed.out" >&2; fail "ladder-strides-reversed: a kernel outside the red set moved; a square tile read and written through ladders should have hidden it, masks and all"; }
  echo "PASS  mutant: ladder-strides-reversed (seven kernels' bytes move; on the device ${ladder_red[*]} differ, and the square tile written through the pointer path hides it)"
else
  [ "$mverdict" = "$strided_verdict" ] ||
    { cat "$work/m-ladder-reversed.out" >&2; fail "ladder-strides-reversed: the clean run is $strided_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: ladder-strides-reversed not verifiable on this driver: the clean run is $strided_verdict, before any launch reaches the device"
fi

# 10. halo-one-lane-short: the gaussian blur's tap bound stops one lane
#     early, so the last row (or column) of the image counts as padding for
#     the tap that reaches past it and its contribution is dropped. Layer 0
#     moves (one constant in a mask) and layer 1 accepts it -- an off-by-one
#     mask is a mask -- and only the device says the image is wrong along
#     two of its four edges. `gaussian_blur` is the only kernel here with a
#     halo, so the other eight are the control.
#
#     A boundary claim needs a shape with a boundary INSIDE the tile: the
#     image is 20 by 24 in 16 by 16 tiles, so the edge the mutant drops is
#     not the tile's edge and the per-axis masks are already doing work
#     there.
mutant_blur_src="$work/kernels-blur.dawn"
cp "$golden/kernels.dawn" "$mutant_blur_src"
before=$(digest "$mutant_blur_src")
python3 "$here/mutate.py" "$mutant_blur_src" halo-one-lane-short \
  'fn gb_hi(n: Int, t: Int) -> Int = if t > gb_half() { n - (t - gb_half()) } else { n }' \
  'fn gb_hi(n: Int, t: Int) -> Int = if t > gb_half() { n - (t - gb_half()) - 1 } else { n }'
after=$(digest "$mutant_blur_src")
echo "      halo-one-lane-short: scripts/tile-golden/kernels.dawn md5 $before -> $after"
mkdir -p "$work/proj-blur/src"
cp "$mutant_blur_src" "$work/proj-blur/src/main.dawn"
cat > "$work/proj-blur/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
"$root/bin/dawn" run "$work/proj-blur" -- gaussian_blur --bytecode "$work/blur-short.tilebc" > "$work/proj-blur.log" 2>&1 ||
  { cat "$work/proj-blur.log" >&2; fail "halo-one-lane-short: gaussian_blur did not encode"; }
cmp -s "$golden/gaussian_blur.tilebc" "$work/blur-short.tilebc" &&
  fail "halo-one-lane-short mutant stayed green: gaussian_blur.tilebc is unchanged"
assemble_golden gaussian_blur "$work/blur-short.tilebc" "$work/blur-short.cubin"
echo "      halo-one-lane-short: gaussian_blur.tilebc differs from the golden and tileiras still accepts it"
short_cubins=()
for k in "${strided[@]}"; do
  if [ "$k" = gaussian_blur ]; then short_cubins+=("$work/blur-short.cubin"); else short_cubins+=("$work/$k.cubin"); fi
done
rc=0
device "$work/strided.bin" "${short_cubins[@]}" > "$work/m-halo-short.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-halo-short.out")"
if [ "$strided_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-halo-short.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-halo-short.out" >&2
    fail "halo-one-lane-short mutant stayed green: expected verdict fail (exit 1) with gaussian_blur alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != "gaussian_blur" {bad=1} END {exit bad}' \
    "$work/m-halo-short.out" ||
    { cat "$work/m-halo-short.out" >&2; fail "halo-one-lane-short: a kernel other than gaussian_blur moved"; }
  echo "PASS  mutant: halo-one-lane-short (gaussian_blur alone drops the far edge of every tap; the other 8 kernels are untouched)"
else
  [ "$mverdict" = "$strided_verdict" ] ||
    { cat "$work/m-halo-short.out" >&2; fail "halo-one-lane-short: the clean run is $strided_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: halo-one-lane-short not verifiable on this driver: the clean run is $strided_verdict, before any launch reaches the device"
fi

# 11. shri-always-logical: the WRITER gives `shri` the unsigned signedness,
#     so every arithmetic right shift in the package becomes a logical one.
#
#     This is the first mutant here that layer 0 cannot see AT ALL: the
#     renderer keeps its own spelling table, so every .mlir still prints
#     `signed` and a `--record` would take nothing. Layer 1 accepts it --
#     `signedness<unsigned>` is as legal as `signedness<signed>` and
#     tileiras has no opinion on which a kernel meant. Only the device
#     answers, and only where an operand is NEGATIVE: the two shifts agree
#     on every non-negative value, so int_diff's corpus spanning the whole
#     i32 range is half of this claim and the mutant would be invisible
#     without it.
#
#     Two of the six kernels shift right arithmetically and go red;
#     count_eq and the three subarray sums shift nothing and are the
#     control, at layer 0 (their bytes do not move) and on the device
#     both.
mutant_pkg_shr="$work/pkg-shri-always-logical"
rm -rf "$mutant_pkg_shr"
cp -r "$root/packages/tileir" "$mutant_pkg_shr"
before=$(digest "$mutant_pkg_shr/src/bytecode.dawn")
python3 "$here/mutate.py" "$mutant_pkg_shr/src/bytecode.dawn" shri-always-logical \
  '  "shri" -> [SIGNED]' \
  '  "shri" -> [UNSIGNED]'
after=$(digest "$mutant_pkg_shr/src/bytecode.dawn")
echo "      shri-always-logical: packages/tileir/src/bytecode.dawn md5 $before -> $after"

mutant_kernels shri-always-logical "$mutant_pkg_shr" "${integers[@]}"
# the two kernels with an arithmetic right shift move at layer 0; the two
# without one cannot, and that is the mutant's own control in the bytes
shri_red=(rainbow int_ops)
moved=0
for k in "${integers[@]}"; do
  if cmp -s "$golden/$k.tilebc" "$work/shri-always-logical-$k.tilebc"; then :; else moved=$((moved + 1)); fi
done
[ "$moved" = "${#shri_red[@]}" ] ||
  fail "shri-always-logical: expected exactly ${#shri_red[@]} of the ${#integers[@]} kernels' bytecode to move, got $moved"
echo "      shri-always-logical: ${#shri_red[@]} of ${#integers[@]} .tilebc files differ from the goldens and tileiras still accepts every one"
shri_cubins=()
for k in "${integers[@]}"; do shri_cubins+=("$work/shri-always-logical-$k.cubin"); done
rc=0
device "$work/ints.bin" "${shri_cubins[@]}" > "$work/m-shri-logical.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-shri-logical.out")"
if [ "$int_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-shri-logical.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#shri_red[@]}" ]; then
    cat "$work/m-shri-logical.out" >&2
    fail "shri-always-logical mutant stayed green: expected verdict fail (exit 1) with exactly ${#shri_red[@]} kernels saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${shri_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-shri-logical.out" ||
      { cat "$work/m-shri-logical.out" >&2; fail "shri-always-logical: $k shifts right arithmetically over negative lanes and should differ"; }
  done
  for k in count_eq subarray_sum subarray_sum2d subarray_sum3d; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-shri-logical.out" ||
      { cat "$work/m-shri-logical.out" >&2; fail "shri-always-logical: $k shifts nothing and should be untouched"; }
  done
  echo "PASS  mutant: shri-always-logical (layer 0 blind, layer 1 accepts; on the device ${shri_red[*]} differ and the other four do not)"
else
  [ "$mverdict" = "$int_verdict" ] ||
    { cat "$work/m-shri-logical.out" >&2; fail "shri-always-logical: the clean run is $int_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: shri-always-logical not verifiable on this driver: the clean run is $int_verdict, before any launch reaches the device"
fi

# 12. exti-sign-extends: the writer gives `exti` the signed signedness where
#     it widens a comparison mask, so each selected lane becomes -1 instead
#     of 1. Layer 0 is blind (the renderer prints `unsigned` from its own
#     table) and layer 1 accepts it -- a signed widening is a legal
#     operation, just not this one's -- so the device is again the only
#     place the difference exists: `count_eq` answers the negated count and
#     `int_ops`'s parity term flips sign on every odd lane. The three
#     subarray sums and `rainbow` widen no mask and are the control, at
#     layer 0 (their bytes do not move) and on the device both.
#
#     The conversion mutant the coverage memo named first,
#     ftoi-rounds-instead-of-truncates, is a LAYER 1 mutant rather than a
#     layer 2 one: `nearest_int_to_zero` is the only integer rounding mode
#     `ftoi` accepts and tileiras refuses any other, so it is registered in
#     scripts/tile-golden/run.sh with the other writer mutants. Measured
#     while writing this one.
mutant_pkg_exti="$work/pkg-exti-sign-extends"
rm -rf "$mutant_pkg_exti"
cp -r "$root/packages/tileir" "$mutant_pkg_exti"
before=$(digest "$mutant_pkg_exti/src/bytecode.dawn")
python3 "$here/mutate.py" "$mutant_pkg_exti/src/bytecode.dawn" exti-sign-extends \
  '  "exti" -> [UNSIGNED]' \
  '  "exti" -> [SIGNED]'
after=$(digest "$mutant_pkg_exti/src/bytecode.dawn")
echo "      exti-sign-extends: packages/tileir/src/bytecode.dawn md5 $before -> $after"

mutant_kernels exti-sign-extends "$mutant_pkg_exti" "${integers[@]}"
exti_red=(count_eq int_ops)
moved=0
for k in "${integers[@]}"; do
  if cmp -s "$golden/$k.tilebc" "$work/exti-sign-extends-$k.tilebc"; then :; else moved=$((moved + 1)); fi
done
[ "$moved" = "${#exti_red[@]}" ] ||
  fail "exti-sign-extends: expected exactly ${#exti_red[@]} of the ${#integers[@]} kernels' bytecode to move, got $moved"
echo "      exti-sign-extends: ${#exti_red[@]} of ${#integers[@]} .tilebc files differ from the goldens and tileiras still accepts every one"
exti_cubins=()
for k in "${integers[@]}"; do exti_cubins+=("$work/exti-sign-extends-$k.cubin"); done
rc=0
device "$work/ints.bin" "${exti_cubins[@]}" > "$work/m-exti-signed.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-exti-signed.out")"
if [ "$int_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-exti-signed.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#exti_red[@]}" ]; then
    cat "$work/m-exti-signed.out" >&2
    fail "exti-sign-extends mutant stayed green: expected verdict fail (exit 1) with exactly ${#exti_red[@]} kernels saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${exti_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-exti-signed.out" ||
      { cat "$work/m-exti-signed.out" >&2; fail "exti-sign-extends: $k widens a mask and should differ"; }
  done
  for k in subarray_sum subarray_sum2d subarray_sum3d rainbow; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-exti-signed.out" ||
      { cat "$work/m-exti-signed.out" >&2; fail "exti-sign-extends: $k widens nothing and should be untouched"; }
  done
  echo "PASS  mutant: exti-sign-extends (layer 0 blind, layer 1 accepts; on the device ${exti_red[*]} differ and the other four do not)"
else
  [ "$mverdict" = "$int_verdict" ] ||
    { cat "$work/m-exti-signed.out" >&2; fail "exti-sign-extends: the clean run is $int_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: exti-sign-extends not verifiable on this driver: the clean run is $int_verdict, before any launch reaches the device"
fi

# 13. inplace-writes-copy: the fake device applies a reference's write-back
#     to a handle nobody has (a negative one, which `gpu_alloc` never mints)
#     instead of the argument position the reference named. This is the
#     mistake a device makes when it "writes the answer somewhere": every
#     buffer the launch was given comes back holding what it held before.
#
#     Layers 0 and 1 are blind BY CONSTRUCTION rather than by measurement:
#     std/gpu is the host side and emits no Tile IR at all, so not one
#     golden byte can move. That is worth saying out loud, because the
#     earlier mutants here earned their blindness (the renderer's own
#     spelling table, an all-true mask being a legal mask) and this one
#     simply has nowhere to show.
#
#     All eight wide kernels differ, and the two readings are not the same
#     reading: `reverse` and `invert` read back the buffer they were HANDED,
#     so it still holds the corpus, and the other six read back an output
#     buffer that still holds the sentinel. The gate requires both.
std_iw="$(mutant_std inplace-writes-copy \
  '                        store = map.insert(store, args[pos], (dt, encode_floats(dt, v)))' \
  '                        store = map.insert(store, 0 - 1 - pos, (dt, encode_floats(dt, v)))')"
build_native "$std_iw" "$work/m-inplace-writes-copy.bin" "$here/wide_diff.dawn"
rc=0
device "$work/m-inplace-writes-copy.bin" "${wide_cubins[@]}" > "$work/m-inplace.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-inplace.out")"
if [ "$wide_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-inplace.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#wide[@]}" ]; then
    cat "$work/m-inplace.out" >&2
    fail "inplace-writes-copy mutant stayed green: expected verdict fail (exit 1) with all ${#wide[@]} kernels saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  # the in-place pair reads back its INPUT, not the sentinel: the fake
  # device's line for reverse starts at the corpus's first value (3.0) and
  # invert's at its first octet (0.0)
  grep -q '^kernel reverse ' "$work/m-inplace.out" ||
    { cat "$work/m-inplace.out" >&2; fail "inplace-writes-copy: the transcript has no reverse case"; }
  awk '/^kernel /{cur=$2} /^  fake /&&cur=="reverse"{print}' "$work/m-inplace.out" | grep 'head=\[3\.0' >/dev/null ||
    { cat "$work/m-inplace.out" >&2; fail "inplace-writes-copy: reverse should read back its own input under the mutant"; }
  awk '/^kernel /{cur=$2} /^  fake /&&cur=="invert"{print}' "$work/m-inplace.out" | grep 'head=\[0\.0' >/dev/null ||
    { cat "$work/m-inplace.out" >&2; fail "inplace-writes-copy: invert should read back its own input under the mutant"; }
  echo "PASS  mutant: inplace-writes-copy (all ${#wide[@]} wide kernels differ; the two in-place buffers come back holding the corpus)"
else
  [ "$mverdict" = "$wide_verdict" ] ||
    { cat "$work/m-inplace.out" >&2; fail "inplace-writes-copy: the clean run is $wide_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: inplace-writes-copy not verifiable on this driver: the clean run is $wide_verdict, before any launch reaches the device"
fi

# 14. f16-rounds-like-bf16: the f16 encoder rounds with `narrow.round_bf16`
#     and then lays down the binary16 pattern of THAT. It is the mistake of
#     copying the bf16 arm and changing only the codec, and it is invisible
#     to the device-against-fake comparison: since the codec is one function
#     (`encode_floats`) both devices are handed the same wrong bytes. What sees it
#     is wide_diff's host-only codec probe, which holds `encode_floats` /
#     `decode_floats` to `round_to("f16", ..)`, the independent statement of
#     what an f16 buffer holds.
#
#     Exactly ONE of the eight goes red, and the other three f16 kernels are
#     the reason to say it: `dot_f16` uploads small integers and the two
#     GEMMs upload multiples of a half, all of which have eight significand
#     bits and pack the same under both roundings. Only `f16_ops`, whose
#     corpus is tenths rounded to the f16 grid, is off the bf16 grid, and
#     that is why its corpus is written the way it is.
std_f16="$(mutant_std f16-rounds-like-bf16 \
  '  "f16" -> x => narrow.f16_bits(narrow.round_f16(x))' \
  '  "f16" -> x => narrow.f16_bits(narrow.round_bf16(x))')"
build_native "$std_f16" "$work/m-f16-bf16.bin" "$here/wide_diff.dawn"
rc=0
"$work/m-f16-bf16.bin" "${wide_cubins[@]}" > "$work/m-f16-bf16.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-f16-bf16.out")"
f16_red=(f16_ops)
f16_green=(sum_diff reverse invert dot_f16 matmul_f16 batched_matmul_f16 matmul_i8)
if [ "$wide_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-f16-bf16.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#f16_red[@]}" ]; then
    cat "$work/m-f16-bf16.out" >&2
    fail "f16-rounds-like-bf16 mutant stayed green: expected verdict fail (exit 1) with exactly ${#f16_red[@]} kernel saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${f16_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-f16-bf16.out" ||
      { cat "$work/m-f16-bf16.out" >&2; fail "f16-rounds-like-bf16: $k uploads values off the bf16 grid and should differ"; }
  done
  for k in "${f16_green[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-f16-bf16.out" ||
      { cat "$work/m-f16-bf16.out" >&2; fail "f16-rounds-like-bf16: $k uploads nothing off the bf16 grid and should be untouched"; }
  done
  echo "PASS  mutant: f16-rounds-like-bf16 (layers 0 and 1 blind; ${f16_red[*]} differs and the other three f16 kernels do not, because their corpora are on the bf16 grid)"
else
  [ "$mverdict" = "$wide_verdict" ] ||
    { cat "$work/m-f16-bf16.out" >&2; fail "f16-rounds-like-bf16: the clean run is $wide_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: f16-rounds-like-bf16 not verifiable on this driver: the clean run is $wide_verdict, before any launch reaches the device"
fi

# 15. u8-reads-signed: the u8 reader (`decode_floats`'s u8 arm) reads an octet
#     the way the i8 one does, so an octet above 127 comes back negative. The
#     bytes on the device are the same bytes; what moves is the reading,
#     which is the whole of the difference between the two 8-bit formats.
#     Reader and writer are one function on both sides, so what reds is
#     wide_diff's codec probe against `round_to("u8", ..)`.
#
#     `invert` alone is over an 8-bit buffer and it alone reds -- and only
#     because its corpus covers the WHOLE octet range. Half the lanes of
#     that corpus are above 127; a picture of dark pixels would forgive
#     this mutant completely, which is knife 10's shri-always-logical
#     lesson at another width.
std_u8="$(mutant_std u8-reads-signed \
  '  "u8" -> bits => to_float(bits)' \
  '  "u8" -> bits => to_float(wrap_i8(bits))')"
build_native "$std_u8" "$work/m-u8-signed.bin" "$here/wide_diff.dawn"
rc=0
"$work/m-u8-signed.bin" "${wide_cubins[@]}" > "$work/m-u8-signed.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-u8-signed.out")"
if [ "$wide_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-u8-signed.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-u8-signed.out" >&2
    fail "u8-reads-signed mutant stayed green: expected verdict fail (exit 1) with invert alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != "invert" {bad=1} END {exit bad}' \
    "$work/m-u8-signed.out" ||
    { cat "$work/m-u8-signed.out" >&2; fail "u8-reads-signed: a kernel other than invert moved, and only invert has an 8-bit buffer"; }
  echo "PASS  mutant: u8-reads-signed (invert alone reds; its corpus spans the whole octet range, and half of it is above 127)"
else
  [ "$mverdict" = "$wide_verdict" ] ||
    { cat "$work/m-u8-signed.out" >&2; fail "u8-reads-signed: the clean run is $wide_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: u8-reads-signed not verifiable on this driver: the clean run is $wide_verdict, before any launch reaches the device"
fi

# 16. gather-mask-dropped: the package's `gather_masked` stops handing the
#     handler the mask and the padding value, so every gather reads every
#     lane of its index tile. Layer 0 MOVES (the load loses two operands and
#     a `--record` would take it) and layer 1 ACCEPTS it -- an unmasked load
#     is a load -- so the device is again the only place the difference
#     exists.
#
#     `token_embed` alone gathers, and it reds because eleven of its 104 ids
#     are outside the table: under the mutant those lanes read the row the
#     kernel's address clamp put them on instead of the miss value, sixteen
#     lanes each. That it answers a WRONG NUMBER rather than faulting is the
#     kernel's clamp doing its job, and the reason this is a layer-2 mutant
#     and not a crash: a gather that read past the allocation would be
#     reported here as `blocked`, which is not a difference.
#
#     The other four kernels gather nothing THROUGH A MASK; their bytes do
#     not move and they are the control on the device too. Knife 18's
#     `dequant` is the sharpest of the four: it DOES gather, with an index
#     it computes from each lane's own coordinates, and the mutant cannot
#     reach it because every index it forms is inside the buffer and its
#     gather is therefore unmasked. A control that gathers says more than
#     three that do not.
mutant_pkg_gm="$work/pkg-gather-mask-dropped"
rm -rf "$mutant_pkg_gm"
cp -r "$root/packages/tileir" "$mutant_pkg_gm"
before=$(digest "$mutant_pkg_gm/src/dev.dawn")
python3 "$here/mutate.py" "$mutant_pkg_gm/src/dev.dawn" gather-mask-dropped \
  '  let h: Tile[D] = t_gather(position(p), param_dtype(p), hi, shape_of(hi), handle_of(mask), handle_of(pad))' \
  '  let h: Tile[D] = t_gather(position(p), param_dtype(p), hi, shape_of(hi), None, None)'
after=$(digest "$mutant_pkg_gm/src/dev.dawn")
echo "      gather-mask-dropped: packages/tileir/src/dev.dawn md5 $before -> $after"

mutant_kernels gather-mask-dropped "$mutant_pkg_gm" "${gathered[@]}"
gather_red=(token_embed)
moved=0
for k in "${gathered[@]}"; do
  if cmp -s "$golden/$k.tilebc" "$work/gather-mask-dropped-$k.tilebc"; then :; else moved=$((moved + 1)); fi
done
[ "$moved" = "${#gather_red[@]}" ] ||
  fail "gather-mask-dropped: expected exactly ${#gather_red[@]} of the ${#gathered[@]} kernels' bytecode to move, got $moved"
echo "      gather-mask-dropped: ${#gather_red[@]} of ${#gathered[@]} .tilebc files differ from the goldens and tileiras still accepts every one"
gm_cubins=()
for k in "${gathered[@]}"; do gm_cubins+=("$work/gather-mask-dropped-$k.cubin"); done
rc=0
device "$work/gath.bin" "${gm_cubins[@]}" > "$work/m-gather-mask.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-gather-mask.out")"
if [ "$gath_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-gather-mask.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#gather_red[@]}" ]; then
    cat "$work/m-gather-mask.out" >&2
    fail "gather-mask-dropped mutant stayed green: expected verdict fail (exit 1) with exactly ${#gather_red[@]} kernel saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${gather_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-gather-mask.out" ||
      { cat "$work/m-gather-mask.out" >&2; fail "gather-mask-dropped: $k gathers out-of-range ids and should differ"; }
  done
  for k in sort_rank merge_rank scatter_perm dequant nearest_idx; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-gather-mask.out" ||
      { cat "$work/m-gather-mask.out" >&2; fail "gather-mask-dropped: $k gathers through no mask and should be untouched"; }
  done
  echo "PASS  mutant: gather-mask-dropped (layer 1 accepts it; on the device ${gather_red[*]} differs and the other five do not)"
else
  [ "$mverdict" = "$gath_verdict" ] ||
    { cat "$work/m-gather-mask.out" >&2; fail "gather-mask-dropped: the clean run is $gath_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: gather-mask-dropped not verifiable on this driver: the clean run is $gath_verdict, before any launch reaches the device"
fi

# A kernel-source mutant: one anchor rewritten in a copy of
# scripts/tile-golden/kernels.dawn, that kernel re-encoded and assembled,
# and gath_diff run with it in place of the clean cubin. The shape
# softmax-no-max-subtract and halo-one-lane-short use.
gath_kernel_mutant() { # name, kernel, old, new
  local name="$1" k="$2" src="$work/kernels-$1.dawn" before after
  cp "$golden/kernels.dawn" "$src"
  before=$(digest "$src")
  python3 "$here/mutate.py" "$src" "$name" "$3" "$4"
  after=$(digest "$src")
  echo "      $name: scripts/tile-golden/kernels.dawn md5 $before -> $after"
  mkdir -p "$work/proj-$name/src"
  cp "$src" "$work/proj-$name/src/main.dawn"
  cat > "$work/proj-$name/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
  "$root/bin/dawn" run "$work/proj-$name" -- "$k" --bytecode "$work/$name.tilebc" > "$work/proj-$name.log" 2>&1 ||
    { cat "$work/proj-$name.log" >&2; fail "$name: $k did not encode"; }
  cmp -s "$golden/$k.tilebc" "$work/$name.tilebc" &&
    fail "$name mutant stayed green: $k.tilebc is unchanged"
  assemble_golden "$k" "$work/$name.tilebc" "$work/$name.cubin"
  echo "      $name: $k.tilebc differs from the golden and tileiras still accepts it"
}

# Run gath_diff with `kernel`'s cubin replaced by the mutant's, and require
# that kernel and no other to differ.
gath_kernel_check() { # name, kernel
  local name="$1" k="$2" rc=0 mverdict differ cubs=()
  local one
  for one in "${gathered[@]}"; do
    if [ "$one" = "$k" ]; then cubs+=("$work/$name.cubin"); else cubs+=("$work/$one.cubin"); fi
  done
  device "$work/gath.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  if [ "$gath_verdict" = pass ]; then
    differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
    if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
      cat "$work/m-$name.out" >&2
      fail "$name mutant stayed green: expected verdict fail (exit 1) with $k alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
    fi
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != want {bad=1} END {exit bad}' \
      "$work/m-$name.out" ||
      { cat "$work/m-$name.out" >&2; fail "$name: a kernel other than $k moved"; }
    echo "PASS  mutant: $name ($k alone reds; the other $(( ${#gathered[@]} - 1 )) gather and scatter kernels are untouched)"
  else
    [ "$mverdict" = "$gath_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $gath_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $gath_verdict, before any launch reaches the device"
  fi
}

# 17. scatter-unpermuted: `scatter_perm` writes each lane at its own index
#     instead of at the destination it read out of a buffer. The mask is
#     still the one the destinations decided, so the same lanes are written
#     and the same ones are left alone; only WHERE moves. Layer 0 moves,
#     layer 1 accepts it (one index tile is as legal as another), and the
#     device says 255 of 264 lanes hold the wrong value.
gath_kernel_mutant scatter-unpermuted scatter_perm \
  '  scatter(out, dst, load_cell(x), mask = Some(in_range(p, 0, SC_N)))' \
  '  scatter(out, lanes(tile_at(block_id(0), SC_TILE), [SC_TILE]), load_cell(x), mask = Some(in_range(p, 0, SC_N)))'
gath_kernel_check scatter-unpermuted scatter_perm

# 18. rank-scatter-in-lane-order: `sort_rank` still computes every rank and
#     then stores its values contiguously instead of scattering them there.
#     The comparison tile, the reduction and the conversion are all
#     untouched and all still right; what is gone is the one instruction
#     that turns a rank into a sort. The scatter here carries NO mask, which
#     is the half of the surface scatter-unpermuted does not reach.
gath_kernel_mutant rank-scatter-in-lane-order sort_rank \
  '  scatter(out, float_to_int(rank, I32), load(x, zero, s1))' \
  '  store(out, zero, load(x, zero, s1))'
gath_kernel_check rank-scatter-in-lane-order sort_rank

# A kernel-source mutant for the scan family: the gath_ pair above with
# scan_diff's kernel list. Two helpers rather than one generic pair because
# each closes over its own program's cubin order, and a wrong order here
# would be a silently weaker gate rather than a failure.
scan_kernel_mutant() { # name, kernel, old, new
  local name="$1" k="$2" src="$work/kernels-$1.dawn" before after
  cp "$golden/kernels.dawn" "$src"
  before=$(digest "$src")
  python3 "$here/mutate.py" "$src" "$name" "$3" "$4"
  after=$(digest "$src")
  echo "      $name: scripts/tile-golden/kernels.dawn md5 $before -> $after"
  mkdir -p "$work/proj-$name/src"
  cp "$src" "$work/proj-$name/src/main.dawn"
  cat > "$work/proj-$name/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
  "$root/bin/dawn" run "$work/proj-$name" -- "$k" --bytecode "$work/$name.tilebc" > "$work/proj-$name.log" 2>&1 ||
    { cat "$work/proj-$name.log" >&2; fail "$name: $k did not encode"; }
  cmp -s "$golden/$k.tilebc" "$work/$name.tilebc" &&
    fail "$name mutant stayed green: $k.tilebc is unchanged"
  assemble_golden "$k" "$work/$name.tilebc" "$work/$name.cubin"
  echo "      $name: $k.tilebc differs from the golden and tileiras still accepts it"
}

# Run scan_diff with `kernel`'s cubin replaced by the mutant's, and require
# that kernel and no other to differ.
scan_kernel_check() { # name, kernel
  local name="$1" k="$2" rc=0 mverdict differ cubs=()
  local one
  for one in "${scanned[@]}"; do
    if [ "$one" = "$k" ]; then cubs+=("$work/$name.cubin"); else cubs+=("$work/$one.cubin"); fi
  done
  device "$work/scan.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  if [ "$scan_verdict" = pass ]; then
    differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
    if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
      cat "$work/m-$name.out" >&2
      fail "$name mutant stayed green: expected verdict fail (exit 1) with $k alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
    fi
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != want {bad=1} END {exit bad}' \
      "$work/m-$name.out" ||
      { cat "$work/m-$name.out" >&2; fail "$name: a kernel other than $k moved"; }
    echo "PASS  mutant: $name ($k alone reds; the other $(( ${#scanned[@]} - 1 )) scan kernels are untouched)"
  else
    [ "$mverdict" = "$scan_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $scan_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $scan_verdict, before any launch reaches the device"
  fi
}

# 19. scan-reverse-ignored: the WRITER pins a scan's `reverse` attribute to
#     false, whatever the record says. Layer 0 is blind by construction (the
#     renderer prints `reverse=true` from the record, not from the byte) and
#     layer 1 accepts it -- a forward scan is a legal scan -- so only the
#     device can say the prefix now runs the wrong way.
#
#     Exactly ONE of the seven kernels sets the attribute, and it is the only
#     one whose bytes move: `gae` accumulates from the end of its row, which
#     is what leetgpu 110 asks for and what `reverse` exists for. The other
#     six already wrote a zero there, so they are the control in the bytes
#     as well as on the device -- a stronger statement than six that red.
mutant_pkg_rev="$work/pkg-scan-reverse-ignored"
rm -rf "$mutant_pkg_rev"
cp -r "$root/packages/tileir" "$mutant_pkg_rev"
before=$(digest "$mutant_pkg_rev/src/bytecode.dawn")
python3 "$here/mutate.py" "$mutant_pkg_rev/src/bytecode.dawn" scan-reverse-ignored \
  '    let w3 = emit(emit(emit(w2, dim), if reverse { 1 } else { 0 }), len(identities))' \
  '    let w3 = emit(emit(emit(w2, dim), 0), len(identities))'
after=$(digest "$mutant_pkg_rev/src/bytecode.dawn")
echo "      scan-reverse-ignored: packages/tileir/src/bytecode.dawn md5 $before -> $after"

mutant_kernels scan-reverse-ignored "$mutant_pkg_rev" "${scanned[@]}"
reverse_red=(gae)
moved=0
for k in "${scanned[@]}"; do
  if cmp -s "$golden/$k.tilebc" "$work/scan-reverse-ignored-$k.tilebc"; then :; else moved=$((moved + 1)); fi
done
[ "$moved" = "${#reverse_red[@]}" ] ||
  fail "scan-reverse-ignored: expected exactly ${#reverse_red[@]} of the ${#scanned[@]} kernels' bytecode to move, got $moved"
echo "      scan-reverse-ignored: ${#reverse_red[@]} of ${#scanned[@]} .tilebc files differ from the goldens and tileiras still accepts every one"
rev_cubins=()
for k in "${scanned[@]}"; do rev_cubins+=("$work/scan-reverse-ignored-$k.cubin"); done
rc=0
device "$work/scan.bin" "${rev_cubins[@]}" > "$work/m-scan-reverse.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-scan-reverse.out")"
if [ "$scan_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-scan-reverse.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#reverse_red[@]}" ]; then
    cat "$work/m-scan-reverse.out" >&2
    fail "scan-reverse-ignored mutant stayed green: expected verdict fail (exit 1) with exactly ${#reverse_red[@]} kernel saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${reverse_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-scan-reverse.out" ||
      { cat "$work/m-scan-reverse.out" >&2; fail "scan-reverse-ignored: $k scans in reverse and should differ"; }
  done
  for k in prefix_sum max_subarray seg_scan compact linrec ssm_scan; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-scan-reverse.out" ||
      { cat "$work/m-scan-reverse.out" >&2; fail "scan-reverse-ignored: $k scans forward and should be untouched"; }
  done
  echo "PASS  mutant: scan-reverse-ignored (layer 1 accepts it; on the device ${reverse_red[*]} differs and the other six do not, and their bytes do not move either)"
else
  [ "$mverdict" = "$scan_verdict" ] ||
    { cat "$work/m-scan-reverse.out" >&2; fail "scan-reverse-ignored: the clean run is $scan_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: scan-reverse-ignored not verifiable on this driver: the clean run is $scan_verdict, before any launch reaches the device"
fi

# 20. exclusive-scan-as-inclusive: `compact` scatters each kept value at the
#     INCLUSIVE count of kept lanes instead of the exclusive one, which is
#     the count with the lane's own bit still in it. Every value moves one
#     place late and element 0 of the output is never written at all.
#
#     This is the one boundary a scan has that a reduction does not. The
#     dialect's scan is inclusive and there is no attribute to make it
#     exclusive; a kernel that wants the exclusive prefix subtracts its own
#     element, and getting that wrong is a legal kernel with a wrong answer.
#     Layer 0 moves (one `subi` disappears), layer 1 accepts it, and only
#     the device says where the values landed. `seg_scan` makes the same
#     step in floats and is untouched here: its exclusive prefix is a
#     different expression, which is why the red set is one kernel and not
#     two.
scan_kernel_mutant exclusive-scan-as-inclusive compact \
  '  scatter(out, sub_i(incl, ones), t, mask = Some(keep))' \
  '  scatter(out, incl, t, mask = Some(keep))'
scan_kernel_check exclusive-scan-as-inclusive compact

# 21. atomic-as-plain-store: the PACKAGE's `atomic_add_masked` issues a
#     gather, an addi and a scatter where it issued an atomic. That is
#     exactly the program an atomic add would be if no two lanes ever met,
#     and layer 1 has no way to prefer one to the other: a masked load and
#     a masked store are as legal as the atomic they replace.
#
#     On the device the histogram loses every increment but one per bin per
#     block, because the lanes of one store are not ordered against each
#     other. `cas_swap` does not go through this surface, so its bytes do
#     not move and it is the control at layer 0 as well as at layer 2.
mutant_pkg_atom="$work/pkg-atomic-as-plain-store"
rm -rf "$mutant_pkg_atom"
cp -r "$root/packages/tileir" "$mutant_pkg_atom"
before=$(digest "$mutant_pkg_atom/src/dev.dawn")
python3 "$here/mutate.py" "$mutant_pkg_atom/src/dev.dawn" atomic-as-plain-store \
  '  let _old = atomic_rmw(p, "add", index, v, mask = mask)
  ()' \
  '  let old = gather(p, index, mask = mask, pad = Some(i_const(0)))
  scatter(p, index, add_i(old, v), mask = mask)'
after=$(digest "$mutant_pkg_atom/src/dev.dawn")
echo "      atomic-as-plain-store: packages/tileir/src/dev.dawn md5 $before -> $after"

mutant_kernels atomic-as-plain-store "$mutant_pkg_atom" "${atomic[@]}"
atom_red=(histogram)
moved=0
for k in "${atomic[@]}"; do
  if cmp -s "$golden/$k.tilebc" "$work/atomic-as-plain-store-$k.tilebc"; then :; else moved=$((moved + 1)); fi
done
[ "$moved" = "${#atom_red[@]}" ] ||
  fail "atomic-as-plain-store: expected exactly ${#atom_red[@]} of the ${#atomic[@]} kernels' bytecode to move, got $moved"
echo "      atomic-as-plain-store: ${#atom_red[@]} of ${#atomic[@]} .tilebc files differ from the goldens and tileiras still accepts every one"
atom_mut_cubins=()
for k in "${atomic[@]}"; do atom_mut_cubins+=("$work/atomic-as-plain-store-$k.cubin"); done
rc=0
device "$work/atom.bin" "${atom_mut_cubins[@]}" > "$work/m-atomic-as-plain-store.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-atomic-as-plain-store.out")"
if [ "$atom_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-atomic-as-plain-store.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#atom_red[@]}" ]; then
    cat "$work/m-atomic-as-plain-store.out" >&2
    fail "atomic-as-plain-store mutant stayed green: expected verdict fail (exit 1) with exactly ${#atom_red[@]} kernel saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${atom_red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-atomic-as-plain-store.out" ||
      { cat "$work/m-atomic-as-plain-store.out" >&2; fail "atomic-as-plain-store: $k has colliding lanes and should differ"; }
  done
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == "cas_swap" {bad=1} END {exit bad}' \
    "$work/m-atomic-as-plain-store.out" ||
    { cat "$work/m-atomic-as-plain-store.out" >&2; fail "atomic-as-plain-store: cas_swap does not add and should be untouched"; }
  # THE CONTROL. The same mutant on a corpus with one lane a bin: the
  # atomic and the load-add-store are then the same program, so it must be
  # green. This is what says the mutant is caught by the collisions and
  # not by anything else the kernel does.
  rc=0
  device "$work/atom.bin" --corpus unique "${atom_mut_cubins[@]}" > "$work/m-atomic-as-plain-store-unique.out" 2>&1 || rc=$?
  cverdict="$(verdict_of "$work/m-atomic-as-plain-store-unique.out")"
  if [ "$cverdict" != pass ] || [ "$rc" != 0 ]; then
    cat "$work/m-atomic-as-plain-store-unique.out" >&2
    fail "atomic-as-plain-store: the control corpus should forgive the mutant entirely, got $cverdict (exit $rc)"
  fi
  echo "PASS  mutant: atomic-as-plain-store (layer 1 accepts it; on the device ${atom_red[*]} differs, cas_swap does not, and the collision-free corpus forgives it)"
else
  [ "$mverdict" = "$atom_verdict" ] ||
    { cat "$work/m-atomic-as-plain-store.out" >&2; fail "atomic-as-plain-store: the clean run is $atom_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: atomic-as-plain-store not verifiable on this driver: the clean run is $atom_verdict, before any launch reaches the device"
fi

# A kernel-source mutant for the atomic family: the gath_ and scan_ pair
# with atom_diff's kernel list.
atom_kernel_mutant() { # name, kernel, old, new
  local name="$1" k="$2" src="$work/kernels-$1.dawn" before after
  cp "$golden/kernels.dawn" "$src"
  before=$(digest "$src")
  python3 "$here/mutate.py" "$src" "$name" "$3" "$4"
  after=$(digest "$src")
  echo "      $name: scripts/tile-golden/kernels.dawn md5 $before -> $after"
  mkdir -p "$work/proj-$name/src"
  cp "$src" "$work/proj-$name/src/main.dawn"
  cat > "$work/proj-$name/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
  "$root/bin/dawn" run "$work/proj-$name" -- "$k" --bytecode "$work/$name.tilebc" > "$work/proj-$name.log" 2>&1 ||
    { cat "$work/proj-$name.log" >&2; fail "$name: $k did not encode"; }
  cmp -s "$golden/$k.tilebc" "$work/$name.tilebc" &&
    fail "$name mutant stayed green: $k.tilebc is unchanged"
  assemble_golden "$k" "$work/$name.tilebc" "$work/$name.cubin"
  echo "      $name: $k.tilebc differs from the golden and tileiras still accepts it"
}

# Run atom_diff with `kernel`'s cubin replaced by the mutant's, and require
# that kernel and no other to differ.
atom_kernel_check() { # name, kernel
  local name="$1" k="$2" rc=0 mverdict differ cubs=()
  local one
  for one in "${atomic[@]}"; do
    if [ "$one" = "$k" ]; then cubs+=("$work/$name.cubin"); else cubs+=("$work/$one.cubin"); fi
  done
  device "$work/atom.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  if [ "$atom_verdict" = pass ]; then
    differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
    if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
      cat "$work/m-$name.out" >&2
      fail "$name mutant stayed green: expected verdict fail (exit 1) with $k alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
    fi
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != want {bad=1} END {exit bad}' \
      "$work/m-$name.out" ||
      { cat "$work/m-$name.out" >&2; fail "$name: a kernel other than $k moved"; }
    echo "PASS  mutant: $name ($k alone reds; the other $(( ${#atomic[@]} - 1 )) atomic kernel is untouched)"
  else
    [ "$mverdict" = "$atom_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $atom_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $atom_verdict, before any launch reaches the device"
  fi
}

# 22. cas-compare-ignored: `cas_swap` hands the compare-and-swap the value
#     it is about to write as the value it expects to find. The comparison
#     then always fails on this corpus (no slot holds a value near 1000),
#     so no slot takes a new value and the 34 that should have are wrong.
#
#     The comparison is the whole of what separates a compare-and-swap from
#     an exchange, and nothing below the device knows which of the two tile
#     operands is which: `AllTypesMatch<["cmp", "val", "result"]>` is
#     satisfied either way, which is why tileiras accepts it.
atom_kernel_mutant cas-compare-ignored cas_swap \
  '[CAS_TILE]), c, load_cell(val), mask = Some(active))' \
  '[CAS_TILE]), load_cell(val), load_cell(val), mask = Some(active))'
atom_kernel_check cas-compare-ignored cas_swap

# The two mutants of the error function family (knife 15). Both live in the
# PACKAGE's `erf` and therefore move the two kernels that call it; what
# tells them apart is the corpus, so each is run twice, once on erf_diff's
# main corpus and once on its `--corpus positive` control, and the pair of
# verdicts is the claim.
#
# Knife 18 put a third kernel in that program, `swiglu_half`, which has
# `geglu`'s shape and a swish gate instead of an error function. It is this
# family's first KERNEL-LEVEL control: neither mutant may move it, at layer
# 0 or on the device. Until now the only control here was a second corpus,
# which is why the old spelling of these checks was "all of them move".
#
# `want_main` and `want_positive` are `fail` or `pass`.
erf_pkg_mutant() { # name, old, new, want_main, want_positive
  local name="$1" old="$2" new="$3" want_main="$4" want_positive="$5"
  local pkg="$work/pkg-$name" before after k moved=0 rc=0 mverdict differ cubs=()
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/dev.dawn")
  python3 "$here/mutate.py" "$pkg/src/dev.dawn" "$name" "$old" "$new"
  after=$(digest "$pkg/src/dev.dawn")
  echo "      $name: packages/tileir/src/dev.dawn md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${erfs[@]}"
  for k in "${erf_red[@]}"; do
    if cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc"; then :; else moved=$((moved + 1)); fi
  done
  [ "$moved" = "${#erf_red[@]}" ] ||
    fail "$name: the ${#erf_red[@]} kernels that go through the composition should move at layer 0, got $moved"
  for k in "${erf_green[@]}"; do
    cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
      fail "$name: $k calls no erf, so its bytecode must not move"
  done
  echo "      $name: ${#erf_red[@]} of ${#erfs[@]} .tilebc files differ from the goldens (${erf_green[*]} does not) and tileiras still accepts every one"

  for k in "${erfs[@]}"; do cubs+=("$work/$name-$k.cubin"); done
  if [ "$erf_verdict" != pass ]; then
    rc=0
    device "$work/erf.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$erf_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $erf_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $erf_verdict, before any launch reaches the device"
    return 0
  fi

  erf_mutant_corpus "$name" main "$want_main" "${cubs[@]}"
  erf_mutant_corpus "$name" positive "$want_positive" "${cubs[@]}"
  if [ "$want_main" = fail ] && [ "$want_positive" = pass ]; then
    echo "PASS  mutant: $name (layer 1 accepts it; on the device ${erf_red[*]} differ and ${erf_green[*]} does not, and the corpus with no negative lane forgives it entirely)"
  else
    echo "PASS  mutant: $name (layer 1 accepts it; on the device ${erf_red[*]} differ on both corpora and ${erf_green[*]} on neither, so the tolerance tier is not what is forgiving it)"
  fi
}

# One mutant against one corpus: `want` is the verdict the run must reach,
# and when it is `fail` exactly the kernels of `erf_red` must be the ones
# that red -- both go through the composition, so a mutant that moved only
# one of them would be a mutant of something else, and one that moved
# `swiglu_half` too would be a mutant of something wider than `erf`.
erf_mutant_corpus() { # name, corpus, want, cubins...
  local name="$1" corpus="$2" want="$3"
  shift 3
  local out="$work/m-$name-$corpus.out" rc=0 mverdict differ
  if [ "$corpus" = positive ]; then
    device "$work/erf.bin" --corpus positive "$@" > "$out" 2>&1 || rc=$?
  else
    device "$work/erf.bin" "$@" > "$out" 2>&1 || rc=$?
  fi
  mverdict="$(verdict_of "$out")"
  differ=$(grep -c '^  verdict differ:result$' "$out" || true)
  if [ "$want" = fail ]; then
    if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#erf_red[@]}" ]; then
      cat "$out" >&2
      fail "$name on the $corpus corpus stayed green: expected fail (exit 1) with ${#erf_red[@]} kernels saying differ:result, got $mverdict (exit $rc, $differ differing)"
    fi
    for k in "${erf_green[@]}"; do
      awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
        "$out" || { cat "$out" >&2; fail "$name: $k calls no erf and should be untouched"; }
    done
  else
    if [ "$mverdict" != pass ] || [ "$rc" != 0 ]; then
      cat "$out" >&2
      fail "$name on the $corpus corpus should be forgiven entirely, got $mverdict (exit $rc, $differ differing)"
    fi
  fi
  echo "      $name: the $corpus corpus answers $mverdict ($differ of ${#erfs[@]} kernels differ)"
}

# 23. erf-tanh-approx: the package's `erf` runs the tanh formula PyTorch
#     calls `gelu(approximate="tanh")` instead of Abramowitz-Stegun 7.1.26.
#     Written in terms of erf rather than gelu it is
#     `tanh(1.1283791670955128 x + 0.10091094891335171 x^3)`, and it is
#     what leetgpu 74 (GPT-2 Block) actually asks for -- so this is not a
#     straw man, it is the other formula a reader might reach for.
#
#     It is out by about 3.6e-4, 36 times the atol these kernels are
#     compared under, so both of them red on BOTH corpora. That is the
#     point of it: a tolerance tier wide enough to forgive this would be a
#     tier that had stopped saying anything, and the sign mutant below
#     would have no way to show that its own greenness on the control
#     corpus means something.
erf_pkg_mutant erf-tanh-approx \
  '  let one = k(1.0)
  let t = div(one, fma(k(AS_P), ax, one))
  let inner = fma(t, fma(t, fma(t, fma(t, k(AS_A5), k(AS_A4)), k(AS_A3)), k(AS_A2)), k(AS_A1))
  let m = sub(one, mul(mul(t, inner), exp(neg(mul(ax, ax)))))' \
  '  let m = tanh(fma(mul(ax, mul(ax, ax)), k(0.10091094891335171), mul(k(1.1283791670955128), ax)))' \
  fail fail

# 24. erf-sign-not-flipped: the package's `erf` drops the odd symmetry and
#     answers `erf(|x|)` on every lane. 7.1.26 is stated for `x >= 0` and
#     for nothing else, and the `select` is the whole of what covers the
#     other half; without it a negative lane gets the positive answer, out
#     by up to 2.
#
#     THE CONTROL IS THE POINT. On erf_diff's `--corpus positive`, where no
#     lane is negative, this mutant is a no-op and the run must pass. That
#     is what says the negative lanes in the main corpus are doing the
#     catching -- the same argument atomic-as-plain-store's collision-free
#     corpus makes for knife 14, run the other way round.
erf_pkg_mutant erf-sign-not-flipped \
  '  select(lt(a, k(0.0)), neg(m), m)' \
  '  m' \
  fail pass

# The two mutants of the trigonometric family (knife T1). Both live in the
# WRITER (packages/tileir/src/bytecode.dawn) rather than in a kernel or in
# the package's arithmetic, because what this knife added is a way of
# spelling seven operations and the writer is where they are spelled.
# Neither is visible at layer 0 -- the renderer prints an operation's name
# from its own table and its operands from the lowered instruction -- and
# `tileiras` accepts both, because both produce a well formed program that
# computes something else. Only the device can tell.
#
# `rope` is the kernel-level control and takes no argument: it is in the
# family, it is not in `trig_red`, and both mutants have to leave its
# bytecode and its verdict alone.
trig_writer_mutant() { # name, old, new
  local name="$1" old="$2" new="$3"
  local pkg="$work/pkg-$name" before after k moved=0 rc=0 mverdict differ cubs=()
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/bytecode.dawn")
  python3 "$here/mutate.py" "$pkg/src/bytecode.dawn" "$name" "$old" "$new"
  after=$(digest "$pkg/src/bytecode.dawn")
  echo "      $name: packages/tileir/src/bytecode.dawn md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${trigs[@]}"
  for k in "${trig_red[@]}"; do
    if cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc"; then :; else moved=$((moved + 1)); fi
  done
  [ "$moved" = "${#trig_red[@]}" ] ||
    fail "$name: the ${#trig_red[@]} kernels that spell the operation should move at layer 0, got $moved"
  for k in "${trig_green[@]}"; do
    cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
      fail "$name: $k spells no trigonometric operation, so its bytecode must not move"
  done
  # the same length, which is what says this is a wrong spelling and not a
  # malformed one: an opcode byte for an opcode byte, an operand index for
  # an operand index
  for k in "${trig_red[@]}"; do
    [ "$(wc -c < "$golden/$k.tilebc")" = "$(wc -c < "$work/$name-$k.tilebc")" ] ||
      fail "$name: $k.tilebc changed length, so tileiras is refusing a shape rather than accepting a lie"
  done
  echo "      $name: ${#trig_red[@]} of ${#trigs[@]} .tilebc files differ from the goldens at the same length (${trig_green[*]} does not) and tileiras still accepts every one"

  for k in "${trigs[@]}"; do cubs+=("$work/$name-$k.cubin"); done
  if [ "$trig_verdict" != pass ]; then
    rc=0
    device "$work/trig.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$trig_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $trig_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $trig_verdict, before any launch reaches the device"
    return 0
  fi
  rc=0
  device "$work/trig.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#trig_red[@]}" ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with ${#trig_red[@]} kernel(s) saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${trig_green[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $k spells none of the seven and should be untouched"; }
  done
  echo "PASS  mutant: $name (layer 1 accepts it; on the device ${trig_red[*]} differs and ${trig_green[*]} does not)"
}

# 25. sin-as-cos: the writer gives `sin` the opcode of `cos`. One byte for
#     another, so the file is the same length; the renderer has its own
#     spelling table, so trig_sweep.mlir still says `sin`; and `cos` is a
#     unary operation over a float tile answering a float tile of the same
#     type, so `tileiras` has nothing to object to. The device answers the
#     cosine in the segment that should hold the sine, and only the first
#     of the seven segments moves.
trig_writer_mutant sin-as-cos \
  '  "sin" -> OP_SIN' \
  '  "sin" -> OP_COS'

# 26. atan2-operands-swapped: the writer emits `atan2`'s two operands the
#     other way round. This is not a straw man, it is the reading of the
#     dialect a careful person reaches by looking at the OPERAND NAMES: the
#     record calls them `x` and `y`, in that order, and C's `atan2` takes
#     `y` first. What settles it is the sentence next to them, "the arc
#     tangent of the ratio of first and second input arguments x / y", so
#     the numerator is first and the names are the trap.
#
#     `atan2(a, b)` and `atan2(b, a)` agree only where `|a| = |b|` and both
#     are on the same side, so the corpus reddens this everywhere else. The
#     file is the same length: two operand indices exchanged.
trig_writer_mutant atan2-operands-swapped \
  '    emit_ref(emit_ref(w2, lhs), rhs)' \
  '    if op == "atan2" { emit_ref(emit_ref(w2, rhs), lhs) } else { emit_ref(emit_ref(w2, lhs), rhs) }'

# ---- knife T2's four writer mutants
#
# Every one of them rewrites HOW ONE OPCODE IS WRITTEN and nothing else,
# which is what the feature ledger (scripts/tileir-features/features.txt)
# counts as layer-3 evidence for that opcode. All four are accepted by
# `tileiras`, so layer 1 sees nothing; the device is the only judge.
#
# The four opcodes that are NOT here are `cat`'s dimension and the three
# pointer conversions, and the reason is the same in every case: what those
# say is a TYPE. `cat`'s `dim` decides the result shape, and `ptr_to_int`,
# `int_to_ptr` and `ptr_to_ptr` decide the element format, so any wrong
# writing of one is refused by the assembler before a device sees it. Their
# mutants are in scripts/tile-golden/run.sh, where a refusal is the verdict.
shape_pkg_mutant() { # name, module, old, new, red-kernels...
  local name="$1" module="$2" old="$3" new="$4"
  shift 4
  local pkg="$work/pkg-$name" before after k rc mverdict differ moved
  local want=$#
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$pkg/src/$module" "$name" "$old" "$new"
  after=$(digest "$pkg/src/$module")
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"
  mutant_kernels "$name" "$pkg" "${shaped[@]}"
  moved=0
  for k in "${shaped[@]}"; do
    cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" || moved=$((moved + 1))
  done
  # each of these four opcodes is emitted by exactly the kernels that go
  # red, so the bytes that move and the answers that move are one set
  [ "$moved" = "$want" ] ||
    fail "$name: expected exactly $want of the ${#shaped[@]} kernels' bytecode to move, got $moved"
  local cubins=()
  for k in "${shaped[@]}"; do cubins+=("$work/$name-$k.cubin"); done
  rc=0
  device "$work/shape.bin" "${cubins[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  if [ "$shape_verdict" = pass ]; then
    differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
    if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "$want" ]; then
      cat "$work/m-$name.out" >&2
      fail "$name mutant stayed green: expected verdict fail (exit 1) with exactly $want kernel(s) saying differ:result, got $mverdict (exit $rc, $differ differing)"
    fi
    for k in "$@"; do
      awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
        "$work/m-$name.out" ||
        { cat "$work/m-$name.out" >&2; fail "$name: $k carries the mutated opcode and should differ"; }
    done
    echo "PASS  mutant: $name (layer 1 accepts it; on the device $* differ and the other kernels do not)"
  else
    [ "$mverdict" = "$shape_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $shape_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $shape_verdict, before any launch reaches the device"
  fi
}

# 27. permute-identity: the writer sends the identity permutation instead of
#     the kernel's own. `shape_ops` permutes a 4 by 4 by 8 tile by
#     [1, 0, 2], whose first two dimensions are EQUAL, so the identity
#     gives the same result TYPE and the assembler has nothing to object
#     to. On a tile whose dimensions differed this would be a shape error
#     and never reach the device, which is why the kernel's shape is what
#     it is (kernels.dawn says so beside it).
shape_pkg_mutant permute-identity bytecode.dawn \
  'let w1 = emit_i32_array(emit_op(w0, OP_PERMUTE, to), perm)' \
  'let w1 = emit_i32_array(emit_op(w0, OP_PERMUTE, to), list.map(range(0, len(perm)), k => k))' \
  shape_ops

# 28. cat-operands-swapped: the writer concatenates the two operands the
#     other way round. Both have the same type, so the result type is
#     unchanged and layer 1 is happy; `shape_ops` puts the tile's lower
#     half above its upper one, so swapping them puts it back and the
#     answer is the source tile rather than the exchange.
shape_pkg_mutant cat-operands-swapped bytecode.dawn \
  'emit_ref(emit_ref(emit(emit_op(w0, OP_CAT, to), dim), lhs), rhs)' \
  'emit_ref(emit_ref(emit(emit_op(w0, OP_CAT, to), dim), rhs), lhs)' \
  shape_ops

# 29. extract-indices-reversed: the writer emits `extract`'s slice indices
#     in the opposite order. Every index is a rank-0 i32 tile, so the types
#     are the same and layer 1 accepts it; `shape_ops` extracts with
#     [1, 0] from a tile that has two slices along BOTH dimensions, so [0, 1]
#     names a different quarter and is still in bounds. A source whose
#     second dimension had one slice would make the reversed pair
#     out of bounds, and out of bounds is undefined rather than wrong.
#     Knife T16's `insert_tile` extracts the same quarter of the same shape
#     before it inserts it, so it is in the red set too: the wrong quarter
#     goes back into both places.
shape_pkg_mutant extract-indices-reversed bytecode.dawn \
  'list.fold(indices, emit_ref(w1, src), emit_ref)' \
  'list.fold(list.reverse(indices), emit_ref(w1, src), emit_ref)' \
  shape_ops insert_tile

# 30. num-tile-blocks-as-block-id: the writer emits `get_tile_block_id`
#     where `get_num_tile_blocks` belongs. The two operations have exactly
#     the same shape -- three rank-0 i32 results, no operands, no
#     attributes -- so the file is the same length and every layer below
#     the device reads a legal program. `grid_stride` then strides by its
#     own block index instead of the grid's extent, so three blocks cover
#     seven of the twelve tiles and five keep the sentinel.
#
#     Since tileir 0.8.0 five more kernels of the family read the opcode:
#     a cell of `DYN_DIM` extent (`run_of`) is the grid's blocks times the
#     tile, so token_join, ptr_roundtrip, ptr_recast, insert_tile and
#     powi_sweep size their Out view with it. Under the mutant block b's
#     view is b tiles long and ends exactly where its own cell begins, so no
#     block writes anything; shape_ops, a Shared output, is the one that
#     does not read it.
shape_pkg_mutant num-tile-blocks-as-block-id bytecode.dawn \
  'emit(emit(emit(emit(w1, OP_GET_NUM_TILE_BLOCKS), ti), ti), ti)' \
  'emit(emit(emit(emit(w1, OP_GET_TILE_BLOCK_ID), ti), ti), ti)' \
  grid_stride token_join ptr_roundtrip ptr_recast insert_tile powi_sweep

# The element format family's one mutant (knife T3). It lives in the WRITER
# (packages/tileir/src/bytecode.dawn), because what this knife added is a
# way of spelling six element formats and the writer's type table is where
# they are spelled. It is not visible at layer 0 (the renderer prints a
# format's name from the lowered type, and the lowering takes it from the
# kernel) and `tileiras` accepts it, because a tile of f32 is as well formed
# as a tile of tf32. Only the device can tell.
dtype_writer_mutant() { # name, old, new
  local name="$1" old="$2" new="$3"
  local pkg="$work/pkg-$name" before after k moved=0 rc=0 mverdict differ cubs=()
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/bytecode.dawn")
  python3 "$here/mutate.py" "$pkg/src/bytecode.dawn" "$name" "$old" "$new"
  after=$(digest "$pkg/src/bytecode.dawn")
  echo "      $name: packages/tileir/src/bytecode.dawn md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${dtypes[@]}"
  for k in "${dtype_red[@]}"; do
    if cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc"; then :; else moved=$((moved + 1)); fi
  done
  [ "$moved" = "${#dtype_red[@]}" ] ||
    fail "$name: the ${#dtype_red[@]} kernel(s) of that format should move at layer 0, got $moved"
  for k in "${dtype_green[@]}"; do
    cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
      fail "$name: $k names another format, so its bytecode must not move"
  done
  for k in "${dtype_red[@]}"; do
    [ "$(wc -c < "$golden/$k.tilebc")" = "$(wc -c < "$work/$name-$k.tilebc")" ] ||
      fail "$name: $k.tilebc changed length, so tileiras is refusing a shape rather than accepting a lie"
  done
  echo "      $name: ${#dtype_red[@]} of ${#dtypes[@]} .tilebc files differ from the goldens at the same length (${dtype_green[*]} does not) and tileiras still accepts every one"

  for k in "${dtypes[@]}"; do cubs+=("$work/$name-$k.cubin"); done
  if [ "$dtype_verdict" != pass ]; then
    rc=0
    device "$work/dtype.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$dtype_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $dtype_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $dtype_verdict, before any launch reaches the device"
    return 0
  fi
  rc=0
  device "$work/dtype.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#dtype_red[@]}" ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with ${#dtype_red[@]} kernel(s) saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${dtype_green[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $k names another format and should be untouched"; }
  done
  # WHICH SEGMENT MOVED is the measurement, and for both callers it is
  # segment 1 rather than segment 0. For tf32: segment 0 reads the BUFFER
  # and widens it, and a tf32 word read as an f32 word is the same number,
  # so it does not move at all; segment 1 is where an f64 goes into the
  # format and back and twenty-four significand bits survive where eleven
  # should. For i4: segment 0 is a nibble-wise SUM, which agrees modulo 16
  # whichever widening produced its operands, and segment 1 is the
  # arithmetic shift, which does not.
  grep -q '^  first seg 1 ' "$work/m-$name.out" ||
    { cat "$work/m-$name.out" >&2; fail "$name: expected the first difference in segment 1, not in segment 0"; }
  echo "PASS  mutant: $name (layer 1 accepts it; on the device ${dtype_red[*]} differs from segment 1 on and ${dtype_green[*]} does not)"
}

# 31. tf32-tag-as-f32: the writer's type table gives tf32 the f32 tag. Four
#     bytes for four, so the file is the same length; the renderer prints
#     the format the lowering handed it, so dtype_tf32.mlir still says
#     `tf32`; and every operation in the kernel is as legal over f32 as
#     over tf32, so tileiras has nothing to object to.
#
#     What the device says is the whole of what tf32 IS: eleven significand
#     bits where f32 has twenty-four. The corpus is off the tf32 grid on
#     510 of its 512 lanes, so the conversion segment differs almost
#     everywhere, and the buffer segment does not differ at all -- a tf32
#     word is a binary32 word with thirteen zero bits, and reading one as
#     the other is the same number. That asymmetry is why this mutant
#     checks WHICH segment moved and not only that one did.
dtype_writer_mutant tf32-tag-as-f32 \
  '  "tf32" -> 8' \
  '  "tf32" -> 7'

# 32. exti-i4-zero-extends: the writer stops writing the SIGNED widening
#     the `extis` name asks for and writes the unsigned one, which is the
#     other value of the same one-byte attribute. Knife T9's format has no
#     arithmetic of its own, so every kernel over it widens first, and this
#     is the byte that says which value a nibble has.
#
#     Nothing below layer 2 can see it. The renderer prints ` signed` from
#     its own table, so dtype_i4.mlir does not move; `tileiras` takes both
#     values, because both are legal for an `exti`; and the file is the
#     same length, because one enum byte replaces another. On the device
#     the two shift segments become one segment written twice, and the
#     corpus has 2048 of its 4096 lanes with the top bit set.
#
#     pack_roundtrip is the kernel-level control: it converts nothing at
#     all, so it holds no `exti` and must not move.
dtype_red=("${i4_red[@]}")
dtype_green=("${i4_green[@]}")
dtype_writer_mutant exti-i4-zero-extends \
  '  "extis" -> [SIGNED]' \
  '  "extis" -> [UNSIGNED]'

# 33. pack-halves-swapped: the HOST's reading of which nibble is lane k
#     exchanges the two halves of every byte. Types.td says the even lane
#     is in bits 3..0 and the odd one in bits 7..4, and this is the only
#     place in the tree where that sentence is written down as code; the
#     device's `unpack` is the second opinion on it.
#
#     THE SWAP IS CONSISTENT, which is what makes this mutant sharp: one
#     function says where lane k sits and both directions read it, so the
#     mutant relabels the lanes rather than corrupting them. Every segment
#     that applies ONE function to every lane therefore still agrees with
#     the device -- a uniform function composed with a relabelling and its
#     inverse is the same function -- and the only thing that moves is
#     dtype_i4's segment 4, which takes a's nibble on even lanes and b's
#     on odd ones. That segment exists for this mutant.
#
#     pack_roundtrip is the kernel-level control for the same reason and
#     names no lane at all.
std_nib="$(mutant_std pack-halves-swapped \
  'fn nibble_shift(k: Int) -> Int = 4 * k' \
  'fn nibble_shift(k: Int) -> Int = 4 * (k ^ 1)')"
build_native "$std_nib" "$work/m-pack-halves.bin" "$here/dtype_diff.dawn"
rc=0
device "$work/m-pack-halves.bin" "${dtype_cubins[@]}" > "$work/m-pack-halves.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-pack-halves.out")"
if [ "$dtype_verdict" = pass ]; then
  differ=$(grep -c '^  verdict differ:result$' "$work/m-pack-halves.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-pack-halves.out" >&2
    fail "pack-halves-swapped mutant stayed green: expected verdict fail (exit 1) with dtype_i4 alone saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur != "dtype_i4" {bad=1} END {exit bad}' \
    "$work/m-pack-halves.out" ||
    { cat "$work/m-pack-halves.out" >&2; fail "pack-halves-swapped: a kernel other than dtype_i4 moved, and only dtype_i4 names a lane"; }
  awk '/^kernel dtype_i4 /{f=1} f && /^  first /{sub(/^  first /, ""); print; exit}' \
    "$work/m-pack-halves.out" | grep '^seg 4 ' >/dev/null ||
    { cat "$work/m-pack-halves.out" >&2; fail "pack-halves-swapped: expected the first difference in segment 4, the one that names a lane index; the relabelling is consistent, so no uniform segment may move"; }
  echo "PASS  mutant: pack-halves-swapped (dtype_i4's segment 4 alone reds; the four uniform segments and pack_roundtrip are blind to a consistent relabelling)"
else
  [ "$mverdict" = "$dtype_verdict" ] ||
    { cat "$work/m-pack-halves.out" >&2; fail "pack-halves-swapped: the clean run is $dtype_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: pack-halves-swapped not verifiable on this driver: the clean run is $dtype_verdict, before any launch reaches the device"
fi
# wire-big-endian: both byte assemblies (typed upload and the Float view) ask bytes.pack_ints for big-endian.
# Every multi-byte case goes red, and for two different reasons. The Float-view
# cases upload the swapped bytes to both devices, but the real device writes
# its answer little-endian while the fake device's write-back goes through the
# same swapped writer, so the two answers disagree. dtype_i64_big is the one
# case whose expectation (tileref's Int twin) does not pass through the writer
# at all, so it is red even if both devices were swapped alike; it is required
# by name.
std_be="$(mutant_std wire-big-endian \
  'bytes.pack_ints(list.map(data, v => to_bits(v)), w)' \
  'bytes.pack_ints(list.map(data, v => to_bits(v)), w, bytes.Big)' \
  'bytes.pack_ints(list.map(xs, x => enc(x)), unwrap_or(element_bytes(dtype), 1))' \
  'bytes.pack_ints(list.map(xs, x => enc(x)), unwrap_or(element_bytes(dtype), 1), bytes.Big)')"
build_native "$std_be" "$work/m-wire-be.bin" "$here/dtype_diff.dawn"
rc=0
device "$work/m-wire-be.bin" "${dtype_cubins[@]}" > "$work/m-wire-be.out" 2>&1 || rc=$?
mverdict="$(verdict_of "$work/m-wire-be.out")"
if [ "$dtype_verdict" = pass ]; then
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ]; then
    cat "$work/m-wire-be.out" >&2
    fail "wire-big-endian mutant stayed green: expected verdict fail (exit 1), got $mverdict (exit $rc)"
  fi
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == "dtype_i64_big" {hit=1} END {exit !hit}' \
    "$work/m-wire-be.out" ||
    { cat "$work/m-wire-be.out" >&2; fail "wire-big-endian: dtype_i64_big did not say differ:result"; }
  echo "PASS  mutant: wire-big-endian (every multi-byte case reds, dtype_i64_big included: its expectation does not pass through the writer)"
else
  [ "$mverdict" = "$dtype_verdict" ] ||
    { cat "$work/m-wire-be.out" >&2; fail "wire-big-endian: the clean run is $dtype_verdict but the mutant is $mverdict"; }
  echo "SKIP  mutant: wire-big-endian not verifiable on this driver: the clean run is $dtype_verdict, before any launch reaches the device"
fi
# ---- knife T4's six package mutants
#
# Every one of them rewrites HOW ONE ATTRIBUTE VALUE IS WRITTEN and nothing
# else, which is what the attribute ledger
# (scripts/tileir-features/attrs.txt) counts as layer-3 evidence for that
# value. All six are accepted by `tileiras` -- every value they write
# instead is a legal one -- so layer 1 sees nothing and the device is the
# only judge.
#
# Five of them move a kernel's ANSWER and go red the ordinary way. The
# sixth, sqrt-approx-as-nearest-even, cannot: the approximate root and the
# correctly rounded one are both inside the tolerance the tier compares
# with, so the verdict stays `close:tolerance` whichever the device
# computed. What it drives to zero is the probe count above, and the pin on
# that count is what makes it red. That is the reason the count is a pin and
# not a print.
attr_pkg_mutant() { # name, module, old, new, red-kernel-or-probe...
  local name="$1" module="$2" old="$3" new="$4"
  shift 4
  local pkg="$work/pkg-$name" before after k rc mverdict differ probe_line
  local want=$#
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$pkg/src/$module" "$name" "$old" "$new"
  after=$(digest "$pkg/src/$module")
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"
  mutant_kernels "$name" "$pkg" "${attrs[@]}"
  local cubins=()
  for k in "${attrs[@]}"; do cubins+=("$work/$name-$k.cubin"); done
  rc=0
  device "$work/attr.bin" "${cubins[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  if [ "$attr_verdict" != pass ]; then
    [ "$mverdict" = "$attr_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $attr_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $attr_verdict, before any launch reaches the device"
    return 0
  fi
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  probe_line="$(sed -n 's/^probe attrs //p' "$work/m-$name.out" | tail -n 1)"
  for k in "$@"; do
    case "$k" in
      probe:*)
        # the claim is a probe count that must have fallen to zero
        printf '%s\n' "$probe_line" | tr ' ' '\n' | grep -xF "${k#probe:}" >/dev/null ||
          { printf '%s\n' "$probe_line" >&2; fail "$name: expected the probe to say ${k#probe:}"; }
        ;;
      *)
        awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
          "$work/m-$name.out" ||
          { cat "$work/m-$name.out" >&2; fail "$name: $k carries the mutated attribute and should differ"; }
        ;;
    esac
  done
  local reds=0
  for k in "$@"; do case "$k" in probe:*) ;; *) reds=$((reds + 1)) ;; esac; done
  [ "$differ" = "$reds" ] ||
    { cat "$work/m-$name.out" >&2; fail "$name: expected exactly $reds kernel(s) to say differ:result, got $differ"; }
  if [ "$reds" -gt 0 ]; then
    [ "$mverdict" = fail ] && [ "$rc" = 1 ] ||
      { cat "$work/m-$name.out" >&2; fail "$name mutant stayed green: expected verdict fail (exit 1), got $mverdict (exit $rc)"; }
  fi
  echo "PASS  mutant: $name (layer 1 accepts it; on the device $want claim(s) hold and no other kernel moved)"
}

# 34. directed-rounding-as-nearest-even: the writer rounds to nearest even
#     where the kernel asked for negative or positive infinity. Every
#     rounding mode is a legal byte in that position, so the assembler has
#     nothing to object to; attr_round's six segments collapse into three
#     pairs of equals and the answer moves on every lane whose exact result
#     is off the binary32 grid.
attr_pkg_mutant directed-rounding-as-nearest-even bytecode.dawn \
  '  "addf_neg_inf" | "mulf_neg_inf" | "divf_neg_inf" -> Some(ROUND_NEGATIVE_INF)
  "addf_pos_inf" | "mulf_pos_inf" | "divf_pos_inf" -> Some(ROUND_POSITIVE_INF)' \
  '  "addf_neg_inf" | "mulf_neg_inf" | "divf_neg_inf" -> Some(ROUND_NEAREST_EVEN)
  "addf_pos_inf" | "mulf_pos_inf" | "divf_pos_inf" -> Some(ROUND_NEAREST_EVEN)' \
  attr_round probe:attr_round:add=0

# 35. ftz-bit-dropped: the writer clears `flush_to_zero`'s flag bit. A unit
#     attribute is nothing BUT that bit -- no payload is written for it --
#     so this is the whole of the attribute, the file is the same length,
#     and attr_ftz's subnormal sums and products stop being flushed.
attr_pkg_mutant ftz-bit-dropped bytecode.dawn \
  '  "addf_ftz" | "mulf_ftz" | "divf_approx_ftz" -> FLOAT_FLAG_FTZ' \
  '  "addf_ftz" | "mulf_ftz" | "divf_approx_ftz" -> 0' \
  attr_ftz probe:attr_ftz:add=0

# 35a. exp2-ftz-bit-dropped (knife P3): the same bit on `exp2`, which has
#     its own table row. attr_exp2 is tolerance tier and a subnormal answer
#     is inside the tolerance of the zero it flushes to, so the verdict
#     stays `close:tolerance`; what moves is the probe, whose two segments
#     become the same number on every lane (and `flushed`, the lanes taken
#     from a subnormal to zero, falls to zero with them).
attr_pkg_mutant exp2-ftz-bit-dropped bytecode.dawn \
  '  "exp2_ftz" -> FLOAT_FLAG_FTZ' \
  '  "exp2_ftz" -> 0' \
  probe:attr_exp2:lanes=0 probe:attr_exp2:flushed=0

# 36. propagate-nan-bit-dropped: the same for `propagate_nan`. Without it
#     `maxf` answers the non-NaN operand where the kernel asked for a NaN,
#     which is IEEE 754-2019's maximumNumber where it asked for maximum.
attr_pkg_mutant propagate-nan-bit-dropped bytecode.dawn \
  '  "maxf_nan" | "minf_nan" -> MINMAX_FLAG_PROPAGATE_NAN' \
  '  "maxf_nan" | "minf_nan" -> 0' \
  attr_nan probe:attr_nan:maxf=0

# 37. cmpf-always-ordered: the writer gives every float comparison the
#     `ordered` comparison ordering. The two orderings agree on every pair
#     of numbers, so this is invisible on any corpus without a NaN in it;
#     attr_nan has NaNs on one side of 128 lanes, and its six unordered
#     predicates answer false there instead of true.
attr_pkg_mutant cmpf-always-ordered bytecode.dawn \
  '  if one_of_op(pred, ["ueq", "une", "ult", "ule", "ugt", "uge"]) { CMP_UNORDERED } else { CMP_ORDERED }' \
  '  if one_of_op(pred, ["ueq", "une", "ult", "ule", "ugt", "uge"]) { CMP_ORDERED } else { CMP_ORDERED }' \
  attr_nan probe:attr_nan:ordering=0

# 38. for-unsigned-bit-dropped: the writer clears the loop's `unsignedCmp`
#     bit, so both of attr_ucmp's loops compare their bound as a signed
#     i32 and neither runs. The answer is a lane COUNT rather than a
#     rounding: 32 becomes 0.
attr_pkg_mutant for-unsigned-bit-dropped bytecode.dawn \
  'if for_has_flags() { emit(w2, if unsigned { FOR_FLAG_UNSIGNED } else { 0 }) } else { w2 }' \
  'if for_has_flags() { emit(w2, 0) } else { w2 }' \
  attr_ucmp

# 39. sqrt-approx-as-nearest-even: the writer asks for the correctly
#     rounded square root where the kernel asked for the approximate one.
#     This is the mutant the VERDICT cannot catch: both roots are inside
#     the tolerance tier's distance of the host reference, so attr_approx
#     still says close:tolerance. What it does catch is the probe, whose
#     two segments become the same number on all 512 lanes.
attr_pkg_mutant sqrt-approx-as-nearest-even bytecode.dawn \
  '  } else if op == "sqrt_approx" {
    Some(ROUND_APPROX)' \
  '  } else if op == "sqrt_approx" {
    Some(ROUND_NEAREST_EVEN)' \
  probe:attr_approx:lanes=0 probe:attr_approx:distance=0.0

# ---- knife T17's three, the same shape as the six above
#
# 39a. ftoi-saturating-bit-dropped: the writer clears `saturating`'s flag
#     bit. The word is still written (13.4 has it whether or not the bit is
#     set), so the file is the same length and the assembler has nothing to
#     object to. On THIS device the plain conversion clamps an out-of-range
#     lane exactly as the saturating one does, so those lanes do not move;
#     what moves is every NaN lane, which the plain conversion answers with
#     0x80000000 and the saturating one with 0 (measured, knife T17). The
#     research note expected the out-of-range lanes to move instead; the
#     clamp is what sm_86's conversion does anyway, and the dialect only
#     calls it undefined.
attr_pkg_mutant ftoi-saturating-bit-dropped bytecode.dawn \
  '  "ftoi_sat" -> FTOI_FLAG_SATURATING' \
  '  "ftoi_sat" -> 0' \
  attr_sat probe:attr_sat:nan_zero=0

# 39b. ftof-away-as-nearest-even: the writer rounds f32 to tf32 to nearest
#     EVEN where the kernel asked for ties away. Both are legal on that pair,
#     so layer 1 sees nothing; on the device attr_ftof's ties whose lower
#     neighbour is even go down instead of up, and its away segment becomes
#     its even one.
attr_pkg_mutant ftof-away-as-nearest-even bytecode.dawn \
  '  "ftof_away" -> ROUND_NEAREST_AWAY' \
  '  "ftof_away" -> ROUND_NEAREST_EVEN' \
  attr_ftof probe:attr_ftof:tf32_away=0

# 39c. rmw-xchg-as-add: the writer spells the exchange as the add (3 for 9).
#     Both modes take an i32 tile, so the file is the same length and
#     `tileiras` accepts it; on the device every slot holds its old value
#     plus the lane's instead of the lane's, and only attr_xchg asks for the
#     mode. The value answered back (what the slot held before) is the same
#     under both, which is why the first half of the buffer, not the second,
#     is what goes red.
attr_pkg_mutant rmw-xchg-as-add bytecode.dawn \
  '  "xchg" -> 9' \
  '  "xchg" -> 3' \
  attr_xchg

# ---- knife T5's mutant: which side of the condition breaks
#
# It lives in the RECORDING HANDLER (packages/tileir/src/prog.dawn), which
# is where the loop's exit is built: the handler writes
# `if cond { break <entering> } else { yield }` in front of the `continue`,
# and the mutant exchanges the two branches. Layer 0 moves (the .mlir shows
# them the other way round) and `tileiras` accepts it, because a loop that
# stops on the other condition is a perfectly well formed loop. Only the
# device can say the answer is wrong.
#
# WHY IT TERMINATES, kernel by kernel, which is the thing that had to be
# designed rather than checked afterwards. Negated, the loop stops on the
# first iteration whose condition is FALSE.
#
#   loop_count  its condition ("every lane is 1") is false on entry, so the
#               mutant breaks on the first test and answers zero steps
#   loop_until  its condition ("the largest residual is under eps") is
#               false on entry, same
#   loop_none   its condition is TRUE on entry -- that is the whole point
#               of the kernel -- so the mutant does not break there. It
#               takes one step, and the step is 1000 against a threshold of
#               1, so the condition is false on the second test and it
#               stops there. A smaller step would have made this mutant a
#               kernel that never returns, and the corpus is what rules
#               that out
#   loop_return its break condition ("the count has reached 100") is false
#               on every block's first iteration, so the mutant breaks
#               there, or returns first where the block returns on its first
#               iteration; nothing it does can run past iteration 1. And it
#               bounds itself under loop-return-dropped too: with no return
#               every block breaks at iteration 100
#
# `loop_bound` has no `loop`, so its bytes and its verdict are untouched:
# it is the control that separates "the mutant broke the loop" from "the
# mutant broke the tree".
loop_pkg_mutant() { # name, module, old, new, red-kernels...
  local name="$1" module="$2" old="$3" new="$4"
  shift 4
  local loop_red=("$@") loop_green=() k2 red
  for k2 in "${loops[@]}"; do
    red=no
    for k in "${loop_red[@]}"; do [ "$k" = "$k2" ] && red=yes; done
    [ "$red" = yes ] || loop_green+=("$k2")
  done
  local pkg="$work/pkg-$name" before after k moved=0 rc=0 mverdict differ cubs=()
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$pkg/src/$module" "$name" "$old" "$new"
  after=$(digest "$pkg/src/$module")
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${loops[@]}"
  for k in "${loop_red[@]}"; do
    if cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc"; then :; else moved=$((moved + 1)); fi
  done
  [ "$moved" = "${#loop_red[@]}" ] ||
    fail "$name: the ${#loop_red[@]} kernels with a loop should move at layer 0, got $moved"
  for k in "${loop_green[@]}"; do
    cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
      fail "$name: $k has no loop, so its bytecode must not move"
  done
  # the same length, which is what says this is a different program and not
  # a malformed one: two regions exchanged, byte for byte
  for k in "${loop_red[@]}"; do
    [ "$(wc -c < "$golden/$k.tilebc")" = "$(wc -c < "$work/$name-$k.tilebc")" ] ||
      fail "$name: $k.tilebc changed length, so tileiras is refusing a shape rather than accepting a lie"
  done
  echo "      $name: ${#loop_red[@]} of ${#loops[@]} .tilebc files differ from the goldens at the same length (${loop_green[*]} does not) and tileiras still accepts every one"

  for k in "${loops[@]}"; do cubs+=("$work/$name-$k.cubin"); done
  if [ "$loop_verdict" != pass ]; then
    rc=0
    device "$work/loop.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$loop_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $loop_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $loop_verdict, before any launch reaches the device"
    return 0
  fi
  rc=0
  device "$work/loop.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#loop_red[@]}" ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with ${#loop_red[@]} kernel(s) saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${loop_green[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {bad=1} END {exit bad}' \
      "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $k has no loop and should be untouched"; }
  done
  echo "PASS  mutant: $name (layer 1 accepts it; on the device ${loop_red[*]} differs and ${loop_green[*]} does not)"
}

# 40. loop-break-condition-inverted. Every kernel with a `loop` is red:
#     loop_return's break condition is false on every block's first
#     iteration, so negated it breaks there (block 2, which returns on its
#     first iteration, returns before the break is tested and is the one
#     block that does not move).
loop_pkg_mutant loop-break-condition-inverted prog.dawn \
  '            let exit = If([], cond, [Break(if drop { but_last(carried) } else { but_last(carried) ++ [tok] })], [Yield([])])' \
  '            let exit = If([], cond, [Yield([])], [Break(if drop { but_last(carried) } else { but_last(carried) ++ [tok] })])' \
  loop_count loop_until loop_none loop_return

# 40a. loop-return-dropped (knife T17): the handler writes the early exit's
#     then-branch as an empty `yield`, so the `if` does nothing and no block
#     returns. The record is the same length (a `yield` and a `return` with
#     no operands are one shape) and `tileiras` takes it. On the device the
#     three blocks that should have returned run to iteration 100 and store
#     after the loop; the block that breaks anyway is unchanged, and the
#     four kernels without a `return` are the control.
loop_pkg_mutant loop-return-dropped prog.dawn \
  '        ops = ops ++ [If([], cond, [Return], [Yield([])])]' \
  '        ops = ops ++ [If([], cond, [Yield([])], [Yield([])])]' \
  loop_return

# ---- knife T6's two mutants: which side of the assertion fires, and which
# bytes the print puts on standard output
#
# The first is a KERNEL-SOURCE mutant, because what it has to invert is the
# CONDITION and the condition is written in scripts/tile-golden/kernels.dawn,
# not in the package. `assert_guard` is one function instantiated at two
# limits: 1000, which every lane of the corpus is under, and 0, which no
# lane is under. So `v < limit` is all-true at one and all-false at the
# other, and turning it into `v >= limit` swaps the two kernels' fates
# exactly:
#
#   assert_pass  held before, fires after  -> the launch must now fail
#   assert_fail  fired before, holds after -> the launch must now succeed
#
# BOTH DIRECTIONS ARE IN THE RED SET, which is the thing this mutant is for:
# a gate that only knew how to notice a failing launch would be satisfied by
# a kernel that always fires, and one that only knew how to notice a
# succeeding launch would be satisfied by a kernel that never does.
#
# The second is a PACKAGE mutant and its whole point is that the BUFFER
# stays right. `d_print`'s operands are reversed, so `print_tile` prints
# `sum=128 max=8256` where the host reference says `sum=8256 max=128`, while
# the three stores after it are untouched and the download still agrees bit
# for bit. Only the byte judgement moves, which is the demonstration that
# the byte judgement carries something no buffer comparison has.

# One copy of scripts/tile-golden/kernels.dawn with one anchor rewritten,
# as a project the kernels below are re-encoded from. Two kernels come out
# of this one mutation, which is why building it and using it are two
# functions rather than one.
dbg_kernel_mutant() { # name, old, new
  local name="$1" src="$work/kernels-$1.dawn" before after
  cp "$golden/kernels.dawn" "$src"
  before=$(digest "$src")
  python3 "$here/mutate.py" "$src" "$name" "$2" "$3"
  after=$(digest "$src")
  echo "      $name: scripts/tile-golden/kernels.dawn md5 $before -> $after"
  mkdir -p "$work/proj-$name/src"
  cp "$src" "$work/proj-$name/src/main.dawn"
  cat > "$work/proj-$name/dawn.toml" <<TOML
schema = 1
name = "tile_golden"

[deps]
tileir = "$root/packages/tileir"
tileref = "$root/packages/tileref"
TOML
}

# One kernel re-encoded from that project: its bytes must MOVE and tileiras
# must still take them, or the mutant is not a different program.
dbg_kernel_moved() { # name, kernel
  local name="$1" k="$2"
  "$root/bin/dawn" run "$work/proj-$name" -- "$k" --bytecode "$work/$name-$k.tilebc" > "$work/proj-$name.$k.log" 2>&1 ||
    { cat "$work/proj-$name.$k.log" >&2; fail "$name: $k did not encode"; }
  cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" &&
    fail "$name mutant stayed green: $k.tilebc is unchanged"
  assemble_golden "$k" "$work/$name-$k.tilebc" "$work/$name-$k.cubin"
  echo "      $name: $k.tilebc differs from the golden and tileiras still accepts it"
}

# The kernels the mutant must NOT move: it is anchored in `assert_guard`,
# which only the two assertion kernels call.
dbg_kernel_control() { # name, kernels...
  local name="$1" k
  shift
  for k in "$@"; do
    "$root/bin/dawn" run "$work/proj-$name" -- "$k" --bytecode "$work/$name-$k.tilebc" > "$work/proj-$name.$k.log" 2>&1 ||
      { cat "$work/proj-$name.$k.log" >&2; fail "$name: $k did not encode"; }
    cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
      fail "$name: $k does not go through the mutated anchor, so its bytecode must not move"
  done
  echo "      $name: $* are untouched at layer 0"
}

if [ "$dbg_verdict" = pass ] && [ "$dbg_fail_verdict" = pass ] && [ "$dbg_print_verdict" = pass ]; then
  dbg_kernel_mutant assert-condition-inverted \
    '  d_assert(lt_i(v, i_const(limit)), "tile-golden: a lane reached the limit")' \
    '  d_assert(ge_i(v, i_const(limit)), "tile-golden: a lane reached the limit")'
  dbg_kernel_moved assert-condition-inverted assert_pass
  dbg_kernel_moved assert-condition-inverted assert_fail
  dbg_kernel_control assert-condition-inverted "${dbg_green[@]}" print_tile

  # direction one: the assertion that held now fires, so the default case
  # is blocked at the sync of its LAST kernel and the three that come
  # before it still agree
  mut_cubins=()
  for k in "${dbg[@]}"; do
    if [ "$k" = assert_pass ]; then
      mut_cubins+=("$work/assert-condition-inverted-assert_pass.cubin")
    else
      mut_cubins+=("$work/$k.cubin")
    fi
  done
  rc=0
  device "$work/assert.bin" "${mut_cubins[@]}" > "$work/m-assert-inverted.stdout" 2> "$work/m-assert-inverted.out" || rc=$?
  mverdict="$(verdict_of "$work/m-assert-inverted.out")"
  [ "$mverdict" = "blocked:cuda.CUDA_ERROR_LAUNCH_FAILED@sync" ] ||
    { cat "$work/m-assert-inverted.out" >&2; fail "assert-condition-inverted stayed green: assert_pass's assertion should now fire, got $mverdict"; }
  identical=$(grep -c '^  verdict identical:exact$' "$work/m-assert-inverted.out" || true)
  [ "$identical" = "${#dbg_green[@]}" ] ||
    { cat "$work/m-assert-inverted.out" >&2; fail "assert-condition-inverted: ${dbg_green[*]} should be untouched, $identical of ${#dbg_green[@]} agreed"; }
  grep -q 'tile-golden: a lane reached the limit' "$work/m-assert-inverted.stdout" ||
    fail "assert-condition-inverted: assert_pass fired without printing its message"

  # direction two: the assertion that fired now holds, so the fail case has
  # nothing to report and says so
  rc=0
  device "$work/assert.bin" --case fail "$work/assert-condition-inverted-assert_fail.cubin" \
    > "$work/m-assert-inverted-fail.stdout" 2> "$work/m-assert-inverted-fail.out" || rc=$?
  mverdict="$(verdict_of "$work/m-assert-inverted-fail.out")"
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ]; then
    cat "$work/m-assert-inverted-fail.out" >&2
    fail "assert-condition-inverted stayed green: assert_fail's assertion should no longer fire, got $mverdict (exit $rc)"
  fi
  grep -q '^  verdict assert-did-not-fire$' "$work/m-assert-inverted-fail.out" ||
    { cat "$work/m-assert-inverted-fail.out" >&2; fail "assert-condition-inverted: the fail case went red for something other than the assertion holding"; }
  [ ! -s "$work/m-assert-inverted-fail.stdout" ] ||
    fail "assert-condition-inverted: assert_fail's assertion held, so nothing should have reached standard output"
  echo "PASS  mutant: assert-condition-inverted (layer 1 accepts both; on the device ${dbg_red[*]} now fails and assert_fail now succeeds, ${dbg_green[*]} untouched)"

  # print-format-wrong: the package's `d_print` hands the operands over
  # backwards. The stores are untouched, so the buffer still agrees bit for
  # bit and the program's own verdict is still `pass`; the only thing that
  # moves is the line on standard output.
  pkg="$work/pkg-print-format-wrong"
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/dev.dawn")
  python3 "$here/mutate.py" "$pkg/src/dev.dawn" print-format-wrong \
    '  t_print(fmt, dt, none, hs)' \
    '  t_print(fmt, dt, none, list.reverse(hs))'
  after=$(digest "$pkg/src/dev.dawn")
  echo "      print-format-wrong: packages/tileir/src/dev.dawn md5 $before -> $after"
  mutant_kernels print-format-wrong "$pkg" print_tile "${dbg[@]}"
  cmp -s "$golden/print_tile.tilebc" "$work/print-format-wrong-print_tile.tilebc" &&
    fail "print-format-wrong mutant stayed green: print_tile.tilebc is unchanged"
  for k in "${dbg[@]}"; do
    cmp -s "$golden/$k.tilebc" "$work/print-format-wrong-$k.tilebc" ||
      fail "print-format-wrong: $k does not print, so its bytecode must not move"
  done
  echo "      print-format-wrong: print_tile.tilebc differs, ${dbg[*]} do not, and tileiras accepts every one"
  rc=0
  device "$work/assert.bin" --case print "$work/print-format-wrong-print_tile.cubin" \
    > "$work/m-print.stdout" 2> "$work/m-print.out" || rc=$?
  mverdict="$(verdict_of "$work/m-print.out")"
  [ "$mverdict" = pass ] ||
    { cat "$work/m-print.out" >&2; fail "print-format-wrong: the BUFFER should be untouched, and the program's verdict with it, got $mverdict"; }
  m_want_hex="$(sed -n 's/^print-expect-hex //p' "$work/m-print.out" | tail -n 1)"
  m_got_hex="$(od -An -tx1 "$work/m-print.stdout" | tr -d ' \n')"
  [ "$m_got_hex" != "$m_want_hex" ] ||
    { cat "$work/m-print.stdout" >&2; fail "print-format-wrong stayed green: the printed bytes still match the reference"; }
  echo "PASS  mutant: print-format-wrong (the buffer still agrees bit for bit and the program still says pass; the printed bytes are $m_got_hex against $m_want_hex)"
else
  echo "SKIP  mutant: assert-condition-inverted and print-format-wrong are not verifiable on this driver: the clean runs are $dbg_verdict / $dbg_fail_verdict / $dbg_print_verdict"
fi

# ---- knife T7's mutants: the two the writer owns and the one the handler does
#
# The two package mutants below are the layer-3 evidence for `global` and
# `get_global`: each changes HOW THAT OPCODE IS WRITTEN (the initializer
# the Global section carries, the symbol the instruction names) and
# nothing else, `tileiras` accepts the result because a different table
# and a different symbol are both legal Tile IR, and only the device says
# the answer moved. `global_ctl` holds neither opcode, so its bytes and
# its verdict must not move under either.
#
# `global_scratch` is the second control and a different kind: its one
# global is initialized to zeros and its module declares one symbol, so an
# initializer written backwards and a `get_global` that always names the
# first global BOTH leave its bytes exactly as they were. That is not luck,
# it is what a corpus of one all-zero global means, and it is why the
# green set below is two kernels and not one.
global_pkg_mutant() { # name, module, old, new, red-kernel
  local name="$1" module="$2" old="$3" new="$4" red="$5"
  local pkg="$work/pkg-$name" before after k rc=0 mverdict differ cubs=()
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$pkg/src/$module" "$name" "$old" "$new"
  after=$(digest "$pkg/src/$module")
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${globals_[@]}"
  if cmp -s "$golden/$red.tilebc" "$work/$name-$red.tilebc"; then
    fail "$name: $red should move at layer 0 and its bytecode is unchanged"
  fi
  for k in "${globals_[@]}"; do
    if [ "$k" != "$red" ]; then
      cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
        fail "$name: $k does not carry what this mutant changes, so its bytecode must not move"
    fi
  done
  [ "$(wc -c < "$golden/$red.tilebc")" = "$(wc -c < "$work/$name-$red.tilebc")" ] ||
    fail "$name: $red.tilebc changed length, so tileiras is refusing a shape rather than accepting a lie"
  echo "      $name: $red.tilebc differs from its golden at the same length, the other $(( ${#globals_[@]} - 1 )) do not, and tileiras still accepts every one"

  for k in "${globals_[@]}"; do cubs+=("$work/$name-$k.cubin"); done
  if [ "$global_verdict" != pass ]; then
    rc=0
    device "$work/global.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$global_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $global_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $global_verdict, before any launch reaches the device"
    return 0
  fi
  rc=0
  device "$work/global.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with exactly $red saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk -v want="$red" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
    "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $red is the kernel that should differ"; }
  echo "PASS  mutant: $name (layer 1 accepts it; on the device $red differs and the other $(( ${#globals_[@]} - 1 )) do not)"
}

# 41. global-initializer-reversed: the Global section carries the
#     initializer's elements back to front. Same length, same type, same
#     alignment, and `tileiras` has nothing to object to -- a table is a
#     table. Only the device says global_table answers the mirror of what
#     the host declared. The corpus's `asymmetric=128` is what makes this
#     visible on every lane, and global_scratch's all-zero global is what
#     makes it invisible there.
global_pkg_mutant global-initializer-reversed bytecode.dawn \
  '  bytes.freeze(list.fold(values, bytes.buf(), (b, x) => bytes.put_bytes(b, global_elem(dtype, x))))' \
  '  bytes.freeze(list.fold(list.map(range(0, len(values)), k => values[len(values) - 1 - k]), bytes.buf(), (b, x) => bytes.put_bytes(b, global_elem(dtype, x))))' \
  global_table

# 42. get-global-wrong-symbol: every `get_global` names the module's FIRST
#     global whatever it was asked for. The bytes stay the same length (a
#     symbol is one string index and both strings are interned either way,
#     because the Global section names them too) and `tileiras` accepts it,
#     because naming a declared symbol twice is a legal program. Only the
#     device says global_table's second segment is its first. The corpus's
#     `distinct=128` is what makes that visible; global_scratch declares one
#     global, so for it the mutant is the identity.
global_pkg_mutant get-global-wrong-symbol prog.dawn \
  '        ops = ops ++ [GetGlobal(d, sym, dtype, shape)]' \
  '        ops = ops ++ [GetGlobal(d, seen[0].sym, dtype, shape)]' \
  global_table

# 43. module-reloaded-per-launch: the real handler stops keeping the module
#     it loaded and loads the cubin again for every launch. This is a
#     HANDLER mutant and moves no bytes at all: the layers below cannot see
#     it, because nothing in a Tile IR file says how long a module lives.
#     What it takes away is the dialect's own sentence about `global` --
#     "the lifetime of the allocation is the same as the lifetime of the
#     module" -- so global_scratch's second launch starts from the
#     initializer again and answers its input instead of twice its input.
#     global_table and global_ctl read no mutable state and are untouched,
#     which is what separates "the mutant broke the lifetime" from "the
#     mutant broke the handler".
std_reload="$(mutant_std module-reloaded-per-launch \
  '              let loaded: Result[Int, ForeignError] = match map.get(mods, kernel) {
                Some(m) -> Ok(m)
                None -> gpu_load_module_host(cubin)
              }' \
  '              let loaded: Result[Int, ForeignError] = gpu_load_module_host(cubin)')"
if [ "$global_verdict" = pass ]; then
  build_native "$std_reload" "$work/m-module-reloaded-per-launch.bin" "$here/global_diff.dawn"
  rc=0
  device "$work/m-module-reloaded-per-launch.bin" "${global_cubins[@]}" \
    > "$work/m-module-reloaded-per-launch.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-module-reloaded-per-launch.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-module-reloaded-per-launch.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-module-reloaded-per-launch.out" >&2
    fail "module-reloaded-per-launch stayed green: expected fail (exit 1) with exactly global_scratch saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == "global_scratch" {seen=1} END {exit !seen}' \
    "$work/m-module-reloaded-per-launch.out" ||
    { cat "$work/m-module-reloaded-per-launch.out" >&2; fail "module-reloaded-per-launch: global_scratch is the kernel that should differ"; }
  echo "PASS  mutant: module-reloaded-per-launch (no byte moves; on the device global_scratch loses the first launch's sum and the other two do not)"
else
  echo "SKIP  mutant: module-reloaded-per-launch not verifiable on this driver: the clean run is $global_verdict, before any launch reaches the device"
fi

# 44. alloca-aliased: the recording handler hands every `alloca` after the
#     first the FIRST one's address, which is what a compiler that treated
#     the operation as pure and common-subexpressioned it would do. The
#     bytes move (alloca_two's second `offset` names the first allocation's
#     broadcast) and `tileiras` accepts them, because two pointers into one
#     allocation is a legal program; only the device says alloca_two's
#     answer is 0 on every lane instead of `2 * x + 1`, because the second
#     store overwrote the first. alloca_scratch makes ONE allocation and
#     alloca_ctl makes none, so for both the mutant is the identity, and
#     that is what separates "the mutant took the allocations apart" from
#     "the mutant broke the tree".
#
#     THE FILE LENGTH DOES NOT MOVE, which is worth naming: the dead second
#     allocation is still emitted, and what changes is one operand index.
alloca_pkg_mutant() { # name, module, old, new, red-kernel
  local name="$1" module="$2" old="$3" new="$4" red="$5"
  local pkg="$work/pkg-$name" before after k rc=0 mverdict differ cubs=()
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$pkg/src/$module" "$name" "$old" "$new"
  after=$(digest "$pkg/src/$module")
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${allocas[@]}"
  if cmp -s "$golden/$red.tilebc" "$work/$name-$red.tilebc"; then
    fail "$name: $red should move at layer 0 and its bytecode is unchanged"
  fi
  for k in "${allocas[@]}"; do
    if [ "$k" != "$red" ]; then
      cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
        fail "$name: $k does not carry what this mutant changes, so its bytecode must not move"
    fi
  done
  [ "$(wc -c < "$golden/$red.tilebc")" = "$(wc -c < "$work/$name-$red.tilebc")" ] ||
    fail "$name: $red.tilebc changed length, so tileiras is refusing a shape rather than accepting a lie"
  echo "      $name: $red.tilebc differs from its golden at the same length, the other $(( ${#allocas[@]} - 1 )) do not, and tileiras still accepts every one"

  for k in "${allocas[@]}"; do cubs+=("$work/$name-$k.cubin"); done
  if [ "$alloca_verdict" != pass ]; then
    rc=0
    device "$work/alloca.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$alloca_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $alloca_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $alloca_verdict, before any launch reaches the device"
    return 0
  fi
  rc=0
  device "$work/alloca.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != 1 ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with exactly $red saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  awk -v want="$red" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
    "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $red is the kernel that should differ"; }
  echo "PASS  mutant: $name (layer 1 accepts it; on the device $red differs and the other $(( ${#allocas[@]} - 1 )) do not)"
}

alloca_pkg_mutant alloca-aliased prog.dawn \
  '        let d = next
        next = mint(name, next, 1)
        ops = ops ++ [Alloca(d, dtype, num_elem, align, shared, shape)]
        d' \
  '        let d = next
        next = mint(name, next, 1)
        let earlier = list.filter(ops, o => match o {
          Alloca(_e, _dt, _ne, _al, _sh, _s) -> true
          _ -> false
        })
        ops = ops ++ [Alloca(d, dtype, num_elem, align, shared, shape)]
        if len(earlier) == 0 {
          d
        } else {
          match earlier[0] {
            Alloca(e, _dt, _ne, _al, _sh, _s) -> e
            _ -> d
          }
        }' \
  alloca_two

# 45 to 48. The view family's four device mutants (knife T11). All four are
#     one anchor in the TYPE WRITER, all four are accepted by `tileiras`,
#     and all four are the same shape: a partition view that says something
#     slightly different about where its tiles are or what an out-of-bounds
#     lane reads. The bytes are the same length in every case, so what is
#     being caught is a lie the assembler believes and the device does not.
#
#     Each names two sets. `moved` is the kernels whose bytecode this
#     anchor touches at all, and the rest are held BYTE FOR BYTE to their
#     goldens: a mutant that moved a kernel it has nothing to do with is
#     not measuring what it says. `red` is the kernels whose answer the
#     device changes, and it is a subset of `moved` -- the difference
#     between the two is where the anchor reached the file and the device
#     could not tell.
#
#     `transpose_tail` is in none of them: it is view_transpose's
#     pointer-ladder twin, it holds no view type at all, and its cubin is
#     never re-encoded here. A mutant that reddened it would have broken
#     the tree.
view_pkg_mutant() { # name, module, old, new, moved..., --red, red...
  local name="$1" module="$2" old="$3" new="$4"
  shift 4
  local moved=() red=() seen_red=no a k rc=0 mverdict differ cubs=()
  for a in "$@"; do
    if [ "$a" = --red ]; then seen_red=yes; continue; fi
    if [ "$seen_red" = yes ]; then red+=("$a"); else moved+=("$a"); fi
  done
  local pkg="$work/pkg-$name" before after
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$pkg/src/$module" "$name" "$old" "$new"
  after=$(digest "$pkg/src/$module")
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${views[@]}"
  for k in "${views[@]}"; do
    if printf '%s\n' "${moved[@]}" | grep -xF "$k" >/dev/null; then
      cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" &&
        fail "$name: $k carries what this mutant changes and its bytecode is unchanged"
      [ "$(wc -c < "$golden/$k.tilebc")" = "$(wc -c < "$work/$name-$k.tilebc")" ] ||
        fail "$name: $k.tilebc changed length, so tileiras is refusing a shape rather than accepting a lie"
    else
      cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
        fail "$name: $k does not carry what this mutant changes, so its bytecode must not move"
    fi
  done
  echo "      $name: ${#moved[@]} of ${#views[@]} .tilebc differ from their goldens at the same length, and tileiras still accepts every one"

  for k in "${view_order[@]}"; do
    if printf '%s\n' "${views[@]}" | grep -xF "$k" >/dev/null; then
      cubs+=("$work/$name-$k.cubin")
    else
      cubs+=("$work/$k.cubin")
    fi
  done
  if [ "$view_verdict" != pass ]; then
    rc=0
    device "$work/view.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$view_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $view_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $view_verdict, before any launch reaches the device"
    return 0
  fi
  rc=0
  device "$work/view.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#red[@]}" ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with exactly ${red[*]} saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $k is one of the kernels that should differ"; }
  done
  echo "PASS  mutant: $name (layer 1 accepts it; on the device ${red[*]} differ and the other $(( ${#view_order[@]} - ${#red[@]} )) do not)"
}

# 45. view-strides-swapped: a `tensor_view` writes its strides in the
#     REVERSE order. Nothing about the type's shape moves, so the tensor
#     still has the same extent and the same rank, and every index is still
#     in the index space; what moves is where each index LANDS. This is the
#     view family's answer to knife 9's stride-row-major-swapped, and it
#     needs the same corpus property: a rectangular extent, because a
#     square tensor read with its two strides exchanged is its own
#     transpose and the relabelling cancels.
#
#     The two rank-1 kernels are its control inside the family: reversing
#     a one-element list is the identity, so their bytecode does not move
#     at all.
view_pkg_mutant view-strides-swapped bytecode.dawn \
  'let b2 = list.fold(strides, put_varint(b1, len(strides)), put_dim)' \
  'let b2 = list.fold(list.reverse(strides), put_varint(b1, len(strides)), put_dim)' \
  view_transpose view_max_pool view_conv2d \
  --red view_transpose view_max_pool view_conv2d

# 46. partition-dim-map-reversed: the `dim_map` is written in the reverse
#     order, so tile dimension k runs along the tensor dimension tile
#     dimension `rank-1-k` should. The type still verifies (a reversed
#     permutation is a permutation) and `tileiras` still accepts it.
#
#     `view_conv2d` is in `moved` and NOT in `red`, and that is the reading
#     this mutant bought rather than assumed: its index space is 3 by 3, so
#     reversing every dim_map in the kernel relabels the two block ids
#     consistently on the way in and on the way out and the answer is the
#     same. `view_max_pool`'s index space is 2 by 1 and `view_transpose`'s
#     is 4 by 2, and neither relabelling cancels.
view_pkg_mutant partition-dim-map-reversed bytecode.dawn \
  'let b3 = list.fold(dim_map, put_varint(put_varint(b2, tvi), len(dim_map)), (b, k) => put_le(b, k, 4))' \
  'let b3 = list.fold(list.reverse(dim_map), put_varint(put_varint(b2, tvi), len(dim_map)), (b, k) => put_le(b, k, 4))' \
  view_transpose view_max_pool view_conv2d \
  --red view_transpose view_max_pool

# 47. padding-value-bit-cleared: bit 0 of the unified optional-parameter
#     bitfield is written CLEAR while the padding value itself is still
#     written after `dim_map`. A type-table entry is addressed by its own
#     offset, so the reader stops at the end of the parameters it knows
#     about and the extra byte is never looked at: the file is the same
#     length, `tileiras` accepts it, and the partition view it builds has
#     no padding at all. What an out-of-bounds lane then reads is
#     unspecified, and the device was measured to leave whatever was in the
#     register (0 on the first output and 7 on the rest, 2026-09-06).
#
#     The three geometry kernels are green: their padded lanes are masked
#     away by the store, so a padding value they never write out cannot be
#     seen. That is not a weakness of the mutant, it is why `view_padding`
#     exists.
view_pkg_mutant padding-value-bit-cleared bytecode.dawn \
  'let b1 = if partition_view_has_bitfield() { put_varint(b0, present) } else { b0 }' \
  'let b1 = if partition_view_has_bitfield() { put_varint(b0, 0) } else { b0 }' \
  view_transpose view_max_pool view_conv2d view_padding view_pad_i32 \
  --red view_padding view_pad_i32

# 48. padding-enum-off-by-one: the four SPECIAL padding values are rotated
#     one place on (`neg_zero` to `nan` to `pos_inf` to `neg_inf` to
#     `neg_zero`) and `zero` is left where it is. Leaving `zero` alone is
#     not tidiness: rotating it to `neg_zero` would make `view_pad_i32` a
#     LAYER-1 refusal (a special value over an integer element type), which
#     the golden mutant padding-nan-on-integer-elements already holds, and
#     a refused cubin never reaches the device. So `view_pad_i32` is this
#     mutant's control instead, and what is left is a rotation the
#     assembler accepts and only the bit patterns on the padded lanes can
#     tell apart.
view_pkg_mutant padding-enum-off-by-one bytecode.dawn \
  'Some(c) -> put_varint(b4, c)' \
  'Some(c) -> put_varint(b4, if c == 0 { 0 } else { c % 4 + 1 })' \
  view_max_pool view_padding \
  --red view_padding

# The knife T12 mutants, in the shape view_pkg_mutant has: one anchor in the
# package, the bytecode of the kernels that carry it required to MOVE at the
# same length (so `tileiras` is accepting a lie rather than refusing a
# shape), and the device required to disagree on exactly the named kernels.
#
# `view_transpose` is in `dyn_order` and not in `dyns`, so its cubin is
# never rebuilt: it is the family's kernel-level control on both halves,
# the .tilebc half (a static view carries none of this) and the device half.
dyn_pkg_mutant() { # name, module, old, new, moved..., --red, red...
  local name="$1" module="$2" old="$3" new="$4"
  shift 4
  local moved=() red=() seen_red=no a k rc=0 mverdict differ cubs=()
  for a in "$@"; do
    if [ "$a" = --red ]; then seen_red=yes; continue; fi
    if [ "$seen_red" = yes ]; then red+=("$a"); else moved+=("$a"); fi
  done
  local pkg="$work/pkg-$name" before after
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$pkg/src/$module" "$name" "$old" "$new"
  after=$(digest "$pkg/src/$module")
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${dyns[@]}"
  for k in "${dyns[@]}"; do
    if printf '%s\n' "${moved[@]}" | grep -xF "$k" >/dev/null; then
      cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" &&
        fail "$name: $k carries what this mutant changes and its bytecode is unchanged"
      [ "$(wc -c < "$golden/$k.tilebc")" = "$(wc -c < "$work/$name-$k.tilebc")" ] ||
        fail "$name: $k.tilebc changed length, so tileiras is refusing a shape rather than accepting a lie"
    else
      cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
        fail "$name: $k does not carry what this mutant changes, so its bytecode must not move"
    fi
  done
  echo "      $name: ${#moved[@]} of ${#dyns[@]} .tilebc differ from their goldens at the same length, and tileiras still accepts every one"

  for k in "${dyn_order[@]}"; do
    if printf '%s\n' "${dyns[@]}" | grep -xF "$k" >/dev/null; then
      cubs+=("$work/$name-$k.cubin")
    else
      cubs+=("$work/$k.cubin")
    fi
  done
  if [ "$dyn_verdict" != pass ]; then
    rc=0
    device "$work/dyn.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$dyn_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $dyn_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $dyn_verdict, before any launch reaches the device"
    return 0
  fi
  rc=0
  device "$work/dyn.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#red[@]}" ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with exactly ${red[*]} saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $k is one of the cases that should differ"; }
  done
  echo "PASS  mutant: $name (layer 1 accepts it; on the device ${red[*]} differ and the other $(( DYN_CASES - ${#red[@]} )) do not)"
}

# How many CASES dyn_diff runs. It is not the number of kernels: every
# dynamic cubin is launched twice, on two different tensors, and a mutant's
# red set is counted in cases.
DYN_CASES=7

# 49. dynamic-shape-and-stride-operands-swapped: `make_tensor_view` writes
#     its two variadic operand groups the other way round, so the values
#     meant for the extents fill the strides and the other way about. Both
#     groups are TWO long in every kernel here (which is why the dimension
#     buffer carries a 1 the kernels do not spell as a constant), so the
#     counts still agree with the type's question marks, the file is the
#     same length, and `tileiras` accepts it.
#
#     Every dynamic kernel goes red and the static `view_transpose` does
#     not, which is the whole shape of this family: the operand is what the
#     device uses, and a kernel with no operands cannot notice.
dyn_pkg_mutant dynamic-shape-and-stride-operands-swapped bytecode.dawn \
  'emit_group(emit_group(w1, dyn_shape), dyn_strides)' \
  'emit_group(emit_group(w1, dyn_strides), dyn_shape)' \
  view_dyn_transpose view_tensor_shape view_index_space \
  --red view_dyn_transpose view_dyn_transpose view_tensor_shape view_tensor_shape \
  view_index_space view_index_space

# 50. shape-query-dim-reversed: the lowering binds a shape query's handle to
#     the result for dimension `rank - 1 - dim` instead of `dim`. Both
#     queries answer one result per dimension and the whole operation is
#     issued whichever one a kernel asked for, so what this changes is which
#     result the kernel READS: the claim that result k is dimension k, and
#     nothing else.
#
#     `view_dyn_transpose` asks neither query, so its bytecode must not move
#     at all; that is the mutant's control inside the family, and
#     `view_transpose` is its control outside it.
dyn_pkg_mutant shape-query-dim-reversed lower.dawn \
  'bind(l3, dst, Val(ds[dim]), res)' \
  'bind(l3, dst, Val(ds[rank - 1 - dim]), res)' \
  view_tensor_shape view_index_space \
  --red view_tensor_shape view_tensor_shape view_index_space view_index_space

# The knife T13 mutants, in the shape view_pkg_mutant has: one anchor in the
# package, the bytecode of the kernels that carry it required to MOVE at the
# same length (so `tileiras` is accepting a lie rather than refusing a
# shape), and the device required to disagree on exactly the named kernels.
#
# `conv1d` is in `gsview_order` and not in `gsviews`, so its cubin is never
# rebuilt: it is the family's kernel-level control on both halves, the
# .tilebc half (a pointer ladder carries none of this) and the device half.
gsview_pkg_mutant() { # name, module, old, new, moved..., --red, red...
  local name="$1" module="$2" old="$3" new="$4"
  shift 4
  local moved=() red=() seen_red=no a k rc=0 mverdict differ cubs=()
  for a in "$@"; do
    if [ "$a" = --red ]; then seen_red=yes; continue; fi
    if [ "$seen_red" = yes ]; then red+=("$a"); else moved+=("$a"); fi
  done
  local pkg="$work/pkg-$name" before after
  rm -rf "$pkg"
  cp -r "$root/packages/tileir" "$pkg"
  before=$(digest "$pkg/src/$module")
  python3 "$here/mutate.py" "$pkg/src/$module" "$name" "$old" "$new"
  after=$(digest "$pkg/src/$module")
  echo "      $name: packages/tileir/src/$module md5 $before -> $after"

  mutant_kernels "$name" "$pkg" "${gsviews[@]}"
  for k in "${gsviews[@]}"; do
    if printf '%s\n' "${moved[@]}" | grep -xF "$k" >/dev/null; then
      cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" &&
        fail "$name: $k carries what this mutant changes and its bytecode is unchanged"
      [ "$(wc -c < "$golden/$k.tilebc")" = "$(wc -c < "$work/$name-$k.tilebc")" ] ||
        fail "$name: $k.tilebc changed length, so tileiras is refusing a shape rather than accepting a lie"
    else
      cmp -s "$golden/$k.tilebc" "$work/$name-$k.tilebc" ||
        fail "$name: $k does not carry what this mutant changes, so its bytecode must not move"
    fi
  done
  echo "      $name: ${#moved[@]} of ${#gsviews[@]} .tilebc differ from their goldens at the same length, and tileiras still accepts every one"

  for k in "${gsview_order[@]}"; do
    if printf '%s\n' "${gsviews[@]}" | grep -xF "$k" >/dev/null; then
      cubs+=("$work/$name-$k.cubin")
    else
      cubs+=("$work/$k.cubin")
    fi
  done
  if [ "$gsview_verdict" != pass ]; then
    rc=0
    device "$work/gsview.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
    mverdict="$(verdict_of "$work/m-$name.out")"
    [ "$mverdict" = "$gsview_verdict" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the clean run is $gsview_verdict but the mutant is $mverdict"; }
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $gsview_verdict, before any launch reaches the device"
    return 0
  fi
  rc=0
  device "$work/gsview.bin" "${cubs[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#red[@]}" ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with exactly ${red[*]} saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for k in "${red[@]}"; do
    awk -v want="$k" '/^kernel /{cur=$2} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $k is one of the kernels that should differ"; }
  done
  echo "PASS  mutant: $name (layer 1 accepts it; on the device ${red[*]} differ and the other $(( ${#gsview_order[@]} - ${#red[@]} )) do not)"
}

# 51. strided-traversal-as-one: every strided view's traversal strides are
#     written as ONES. The type still verifies (a traversal of one is
#     strictly positive) and the index space only GROWS, so every index a
#     kernel names is still inside it and there is no undefined behaviour to
#     read the answer through; what moves is where each index LANDS.
#
#     Two of the three kernels whose bytes move are GREEN, and that is the
#     reading this mutant bought rather than assumed: a view whose only
#     index is zero covers `[0, tile)` whatever the traversal is, and both
#     `view_conv1d`'s weight view and `view_atomic`'s float view are read at
#     index zero and nowhere else. `view_stride_pad` is the one that walks
#     its grid, and it is the one that reds.
gsview_pkg_mutant strided-traversal-as-one bytecode.dawn \
  'let b1 = put_i32_array(put_i32_array(b0, tile_shape), traversal)' \
  'let b1 = put_i32_array(put_i32_array(b0, tile_shape), list.map(traversal, _t => 1))' \
  view_conv1d view_atomic view_stride_pad \
  --red view_stride_pad

# 52. view-padding-bitfield-cleared: bit 0 of the unified optional-parameter
#     bitfield is written CLEAR on the two 13.3 view types while the padding
#     value itself is still written at its own position. A type-table entry
#     is addressed by its own offset, so the reader stops at the end of the
#     parameters it knows about and never looks at the extra byte: the file
#     is the same length, `tileiras` accepts it, and the views it builds
#     have no padding at all. This is knife T11's padding-value-bit-cleared
#     on the two types that have NO other spelling of the flag.
#
#     Only the two padded kernels move at all: every other view here has no
#     padding value, so its bitfield is already zero.
gsview_pkg_mutant view-padding-bitfield-cleared bytecode.dawn \
  'Some(_c) -> put_varint(b, 1)' \
  'Some(_c) -> put_varint(b, 0)' \
  view_stride_pad view_gather_pad \
  --red view_stride_pad view_gather_pad

# 53. atomic-red-mode-rotated: the seven atomic modes `view_atomic` runs
#     beside `add` and `addf` are rotated one place on within their own
#     kind (`and` to `or` to `xor` to `and`, and `max` to `min` to `umax` to
#     `umin` to `max`), and the two arithmetic ones are left where they are.
#     Leaving those two alone is not tidiness: `addf` is the only mode a
#     float tile takes and `add` the only integer one an f64 view would
#     refuse, so rotating either would be a LAYER-1 refusal and a refused
#     cubin never reaches the device. What is left is a rotation the
#     assembler accepts and only the seven answers can tell apart.
gsview_pkg_mutant atomic-red-mode-rotated bytecode.dawn \
  '    rmw_mode_value(mode)' \
  '    {
      let v = rmw_mode_value(mode)
      if v == 2 { 0 } else if v == 8 { 5 } else if v == 3 || v == 4 { v } else { v + 1 }
    }' \
  view_atomic \
  --red view_atomic

# 54. insert-indices-reversed: the writer emits `insert`'s slice indices in
#     the opposite order (knife T16). The same argument as `extract`'s in 29,
#     on the same 16 by 8 tile cut into 8 by 4 quarters: both dimensions have
#     two slices, so [0, 1] and [1, 0] are two different quarters and both in
#     bounds, every index is a rank-0 i32 tile, and the assembler has
#     nothing to object to. `insert_tile` puts one quarter back where it
#     came from and over another one, so the mutant moves BOTH halves of its
#     answer: the round trip stops being the tile, and the moved quarter
#     lands where the round trip should have. `shape_ops` extracts and does
#     not insert, so it is the control.
shape_pkg_mutant insert-indices-reversed bytecode.dawn \
  'list.fold(indices, emit_ref(emit_ref(w1, src), dest), emit_ref)' \
  'list.fold(list.reverse(indices), emit_ref(emit_ref(w1, src), dest), emit_ref)' \
  insert_tile

# ---- the scalar-parameter mutants (tileir 0.12.0): the real handler's argument
# words. Each is a copy of std with one anchor rewritten in std/gpu.dawn's
# `device_pointers`, the function that turns a launch's arguments into the
# 8-byte words `cuLaunchKernel` reads.
#
# What a scalar_diff mutant must do: a control stays pass and its probe line
# stays what the clean run's is, and a red mutant says `differ:result` for
# exactly the named cases and for no other.
scalar_std_mutant() { # name, std-dir, red tags...
  local name="$1" std_dir="$2" rc=0 mverdict differ
  shift 2
  local red=("$@")
  build_native "$std_dir" "$work/m-$name.bin" "$here/scalar_diff.dawn"
  if [ "$scalar_verdict" != pass ]; then
    echo "SKIP  mutant: $name not verifiable on this driver: the clean run is $scalar_verdict, before any launch reaches the device"
    return 0
  fi
  device "$work/m-$name.bin" "${scalar_cubins[@]}" > "$work/m-$name.out" 2>&1 || rc=$?
  mverdict="$(verdict_of "$work/m-$name.out")"
  if [ "${#red[@]}" = 0 ]; then
    [ "$mverdict" = pass ] && [ "$rc" = 0 ] ||
      { cat "$work/m-$name.out" >&2; fail "$name is a control and must stay green, got $mverdict (exit $rc)"; }
    [ "$(sed -n 's/^probe scalars //p' "$work/m-$name.out" | tail -n 1)" = "$scalar_probe" ] ||
      { cat "$work/m-$name.out" >&2; fail "$name: the control's probe line moved"; }
    echo "PASS  mutant: $name (control: the host clearing the upper half of an i32 or f32 word changes nothing, so the device never read it; verdict pass)"
    return 0
  fi
  differ=$(grep -c '^  verdict differ:result$' "$work/m-$name.out" || true)
  if [ "$mverdict" != fail ] || [ "$rc" != 1 ] || [ "$differ" != "${#red[@]}" ]; then
    cat "$work/m-$name.out" >&2
    fail "$name stayed green: expected fail (exit 1) with exactly ${red[*]} saying differ:result, got $mverdict (exit $rc, $differ differing)"
  fi
  for t in "${red[@]}"; do
    awk -v want="$t" '/^kernel /{cur=$3} /^  verdict differ:result$/ && cur == want {seen=1} END {exit !seen}' \
      "$work/m-$name.out" || { cat "$work/m-$name.out" >&2; fail "$name: $t is one of the cases that should differ"; }
  done
  echo "PASS  mutant: $name (on the device ${red[*]} differ and the other cases do not)"
}

# 55. word-high-bits-cleared: the real handler clears the upper 32 bits of an
#     i32 or f32 word before it is passed. This is the CONTROL for the
#     assumption in docs/tileir-k4-design.md 3.6: if the device read the upper
#     half, clearing it would change the garbage-word cases' answers; it does
#     not, so the clean run and this one agree on every case and the
#     garbage-high-half cases do not owe their pass to the host.
std_hb="$(mutant_std word-high-bits-cleared \
  '      Word(_d, bits) -> {
        a = array_push(a, bits)
      }' \
  '      Word(d, bits) -> {
        a = array_push(a, if d == "i32" || d == "f32" { bits & 0xFFFFFFFF } else { bits })
      }')"
scalar_std_mutant word-high-bits-cleared "$std_hb"

# 56. scalar-passed-as-handle: the real handler treats a scalar's value as a
#     buffer handle first, and passes that buffer's device POINTER when it
#     is one. The only case whose value is a live handle is scalar_len n=2
#     (its buffers are handles 1 and 2): every lane's mask then opens,
#     because a pointer is a very large length, and its answer is the whole
#     input. No other case's value names a buffer, which is also why no trip
#     count in the corpus is 1 or 2.
std_ph="$(mutant_std scalar-passed-as-handle \
  '      Word(_d, bits) -> {
        a = array_push(a, bits)
      }' \
  '      Word(_d, bits) -> match map.get(table, bits) {
        Some(b) -> {
          let (p, _n, _dt) = b
          a = array_push(a, p)
        }
        None -> {
          a = array_push(a, bits)
        }
      }')"
scalar_std_mutant scalar-passed-as-handle "$std_ph" n2

# 57. scalars-swapped: the real handler passes the launch's scalars in the
#     opposite order among themselves. Only scalar_wide takes two (an f64 and
#     an i64), so the two cases of it are red and every other case, with one
#     scalar, is the identity.
std_sw="$(mutant_std scalars-swapped \
  '  var a: Array[Int] = array_new()
  for arg in args {
    match arg {
      Buffer(h) -> match map.get(table, h) {
        Some(b) -> {
          let (p, _n, _dt) = b
          a = array_push(a, p)
        }
        None -> ()
      }
      Word(_d, bits) -> {
        a = array_push(a, bits)
      }
    }
  }
  a' \
  '  var a: Array[Int] = array_new()
  var seen = 0
  let words = list.filter(args, w => match w {
    Word(_d, _b) -> true
    Buffer(_h) -> false
  })
  for arg in args {
    match arg {
      Buffer(h) -> match map.get(table, h) {
        Some(b) -> {
          let (p, _n, _dt) = b
          a = array_push(a, p)
        }
        None -> ()
      }
      Word(_d, _bits) -> {
        match words[len(words) - 1 - seen] {
          Word(_d2, other) -> {
            a = array_push(a, other)
          }
          Buffer(_h2) -> ()
        }
        seen = seen + 1
      }
    }
  }
  a')"
scalar_std_mutant scalars-swapped "$std_sw" a-big a-3

# ---- ledger
if [ "$append" = no ]; then
  echo "      --dry: ledger not written (would record: $verdict)"
  echo "tile-gpu-diff: $verdict"
  exit 0
fi
[ "$pinned_driver" = "$driver" ] ||
  fail "toolchain.txt says driver $pinned_driver and nvidia-smi says $driver: the run must use its exact recorded device identity; a ledger update records an actual run"
dirty="$(git status --porcelain -- packages/tileir packages/tileref std/gpu.dawn std/narrow.dawn runtime/c/dawn_rt.c \
  scripts/tile-golden scripts/tile-gpu-diff/run.sh scripts/tile-gpu-diff/vadd_diff.dawn \
  scripts/tile-gpu-diff/mask_diff.dawn scripts/tile-gpu-diff/red_diff.dawn scripts/tile-gpu-diff/mm_diff.dawn \
  scripts/tile-gpu-diff/stride_diff.dawn scripts/tile-gpu-diff/int_diff.dawn scripts/tile-gpu-diff/wide_diff.dawn \
  scripts/tile-gpu-diff/gath_diff.dawn scripts/tile-gpu-diff/scan_diff.dawn \
  scripts/tile-gpu-diff/atom_diff.dawn scripts/tile-gpu-diff/erf_diff.dawn \
  scripts/tile-gpu-diff/trig_diff.dawn scripts/tile-gpu-diff/shape_diff.dawn \
  scripts/tile-gpu-diff/dtype_diff.dawn scripts/tile-gpu-diff/bitwise_diff.dawn scripts/tile-gpu-diff/shift_diff.dawn scripts/tile-gpu-diff/staged_if_diff.dawn scripts/tile-gpu-diff/loop_diff.dawn \
  scripts/tile-gpu-diff/attr_diff.dawn scripts/tile-gpu-diff/assert_diff.dawn \
  scripts/tile-gpu-diff/global_diff.dawn scripts/tile-gpu-diff/sym_diff.dawn \
  scripts/tile-gpu-diff/hint_diff.dawn \
  scripts/tile-gpu-diff/alloca_diff.dawn scripts/tile-gpu-diff/view_diff.dawn \
  scripts/tile-gpu-diff/dyn_diff.dawn scripts/tile-gpu-diff/gsview_diff.dawn scripts/tile-gpu-diff/scalar_diff.dawn scripts/tile-gpu-diff/entry6_diff.dawn scripts/tile-gpu-diff/read_layout_diff.dawn \
  scripts/tile-gpu-diff/seq_diff.dawn scripts/tile-gpu-diff/flash_output_diff.dawn scripts/tile-gpu-diff/gemm_diff.dawn scripts/tile-gpu-diff/f16gemm_diff.dawn scripts/tile-gpu-diff/f32gemm_diff.dawn scripts/tile-gpu-diff/rmsnorm_diff.dawn scripts/tile-gpu-diff/softmax_diff.dawn scripts/tile-gpu-diff/rope_diff.dawn scripts/tile-gpu-diff/swiglu_diff.dawn scripts/tile-gpu-diff/gqa_fa_diff.dawn scripts/tile-gpu-diff/splitkv_diff.dawn scripts/tile-gpu-diff/crossentropy_diff.dawn scripts/tile-gpu-diff/tail_diff.dawn scripts/tile-gpu-diff/mmtail_diff.dawn scripts/tile-gpu-diff/fatail_diff.dawn scripts/tile-gpu-diff/arch_diff.dawn \
  scripts/tile-gpu-diff/rounding.dawn scripts/tile-gpu-diff/rounding_cases.py \
  scripts/tile-gpu-diff/mutate.py scripts/tile-gpu-diff/inputs.py scripts/tile-gpu-diff/fold_verdict.sh)"
[ -z "$dirty" ] ||
  { printf '%s\n' "$dirty" >&2; fail "tile paths have uncommitted changes: the ledger line would name a tree that was not run. Commit first."; }
commit="$(git rev-parse --short=12 HEAD)"
inputs_digest="$(python3 "$here/inputs.py" HEAD)" || fail "inputs.py could not digest the tile inputs at HEAD"
today="$(date -u +%F)"
line="$commit $today $driver $want_tileiras $gpu_name $verdict"
summary="$tiers fold-order=$probe scan-order=$scan_probe as-error=$erf_probe per-op=$trig_probe"
summary="$summary attrs=$attr_probe hints=$hint_probe_line"
summary="$summary seq-launches=$seq_launch_probe loop-rounds=$loop_probe"
summary="$summary alloca=$alloca_shape symbols=$sym_probe views=$view_shape_line powi=$powi_shape"
summary="$summary dyn=$dyn_shape_line $dyn_probe"
summary="$summary gsview=$gsview_shape_line $gsview_probe"
summary="$summary scalar=$scalar_shape_line $scalar_probe"
summary="$summary $(sed -n 's/^probe entry6 /entry6=/p' "$work/entry6.out")"
summary="$summary $(sed -n 's/^probe read-layout /read-layout=/p' "$work/read-layout.out")"
summary="$summary bitwise:$(sed -n 's/^tiers //p' "$work/bitwise.out" | tail -n 1)"
summary="$summary shift:$(sed -n 's/^tiers //p' "$work/shift.out" | tail -n 1)"
summary="$summary staged:$(sed -n 's/^tiers //p' "$work/staged.out" | tail -n 1)"
summary="$summary f16gemm:$(sed -n 's/^tiers //p' "$work/f16gemm.out" | tail -n 1)"
summary="$summary f32gemm:$(sed -n 's/^tiers //p' "$work/f32gemm.out" | tail -n 1)"
summary="$summary rmsnorm:$(sed -n 's/^tiers //p' "$work/rmsnorm.out" | tail -n 1)"
summary="$summary softmax:$(sed -n 's/^tiers //p' "$work/softmax.out" | tail -n 1)"
summary="$summary rope:$(sed -n 's/^tiers //p' "$work/rope.out" | tail -n 1)"
summary="$summary swiglu:$(sed -n 's/^tiers //p' "$work/swiglu.out" | tail -n 1)"
summary="$summary gqafa:$(sed -n 's/^tiers //p' "$work/gqafa.out" | tail -n 1)"
summary="$summary splitkv:$(sed -n 's/^tiers //p' "$work/splitkv.out" | tail -n 1)"
summary="$summary crossentropy:$(sed -n 's/^tiers //p' "$work/crossentropy.out" | tail -n 1)"
summary="$summary gemm:$(sed -n 's/^tiers //p' "$work/gemm.out" | tail -n 1)"
summary="$summary tail:$(sed -n 's/^tiers //p' "$work/tail.out" | tail -n 1)"
summary="$summary mmtail:$(sed -n 's/^tiers //p' "$work/mmtail.out" | tail -n 1)"
summary="$summary fatail:$(sed -n 's/^tiers //p' "$work/fatail.out" | tail -n 1)"
summary="$summary arch=$arch_probe"
summary="$summary asm=$asm_probe"
if [ -n "$note" ]; then line="$line # inputs=$inputs_digest $note; $summary"; else line="$line # inputs=$inputs_digest $summary"; fi
printf '%s\n' "$line" >> "$ledger"
echo "      ledger: appended: $line"
echo "tile-gpu-diff: $verdict"
