;; v4 — ground-up rewrite of the diff engine for makefun-diff 1.0.0.
;;
;; What changed vs v3 (the whole point of this file):
;;  * FUSED SIMD split+intern. One pass over the raw JSON-escaped bytes:
;;    a v128 scan finds backslashes 16 bytes at a time, and the moment a
;;    line ends the line is interned on the spot. No per-byte hash: a line's
;;    fingerprint is O(1) — its first 8 bytes, last 8 bytes and length,
;;    mixed (rotations keep short lines byte-dependent: for len<8 the first
;;    and last 8 bytes are the same bytes, so a plain XOR would cancel them
;;    and the fingerprint would depend on the length alone). Byte equality
;;    still decides identity, so fingerprint collisions cost a probe, never
;;    correctness. No line table reload: intern writes ids straight away.
;;  * PATIENCE LIS instead of a BIT LIS: binary search over a tails array
;;    (sequential-ish loads) instead of O(log M) scattered BIT updates.
;;  * CHEAPER Pareto pass: cost-only Myers (no trace, no run lists) decides
;;    the drop test; full run lists are built only when the merged gap costs
;;    exactly the split gaps (the tie case that needs the alignment
;;    comparison). After a drop the scan steps back one run instead of
;;    restarting from the top. Both the W=8 crossed-anchor drop and the
;;    Pareto pass are load-bearing (ablation: removing either fails 1/120
;;    generated cases; removing both fails nearly all of them), so both stay.
;;    The Pareto left gap's run list is carried forward from the previous
;;    right gap (same rectangle, deterministic algorithm) — the tie branch
;;    reuses it instead of recomputing the left gap's Myers every run.
;;  * Scalar Myers for gaps (the anchor scheme means Myers only ever runs
;;    on small gaps; the SIMD-4 group bought ~10% on v2 and is not worth
;;    its lane-shuffle overhead here). Full exact Myers stays as the
;;    fallback for any anchor failure (-2) — exactness is never traded.
;;
;; Measured (Nov 28 2026, this VM, Node v24.22.1, median of 3):
;;   runCases total CPU ~33 ms (session range 32.1-35.9 ms), wall ~39 ms;
;;   v3 was 41.1 ms. Breakdown: split+intern ~11 ms, render ~4.6 ms,
;;   Pareto ~8 ms, crossed-drop (W=8) ~3.5 ms, LIS/extension/assembly ~2 ms,
;;   findRanges+memcpy ~3 ms. The <10 ms target was NOT reached: split+intern
;;   alone exceeds 10 ms in Liftoff on this throttled VM. A Pareto cross-match
;;   pre-filter was validated in the JS prototype (120/120 + 4/4 + 27/27)
;;   but REVERTED from this file: in WASM it costs +7.5 ms (mark-array random
;;   access + Liftoff loop overhead exceeds the cost-only Pareto work it
;;   skips). A first4/last4 fingerprint was also tried and fails nearly every
;;   generated case (fp collisions ~145k/case) — the first8+last8 fingerprint
;;   is load-bearing. See ~/workspace/makefun/diff-speed-v4-study.md.
;;
;; Memory map (bytes):
;;   0x0000000 input buffer (32 MiB cap)   0x22F0000 Myers trace (64 MiB, u16)
;;   0x2000000 params (nCases + ranges)   0x62F0000 (trace ends)
;;   0x2000800 writeU32 scratch           0x66F0000 output (8 MiB)
;;   0x2010000 line table A (8 B/entry)   0x6EF0000 constant strings
;;   0x2090000 line table B (8 B/entry)   0x6F00000 anchor scratch:
;;   0x2110000 ids A (256 KiB)              cntA/cntB/firstB (256 KiB each),
;;   0x2150000 ids B (256 KiB)              anchors (512 KiB), tails/prev
;;   0x2190000 hash table (65536 x 16 B)    (256 KiB each), chain (512 KiB),
;;   0x2290000 mid runs (128 KiB)           runs (192 KiB), mark (256 KiB)
;;   0x22B0000 full runs (128 KiB)
;;   0x22D0000 changes (128 KiB) + Pareto slots at 0x22D0000/0x22D2000/
;;     0x22D4000/0x22D6000 (8 KiB each, rebuilt by $render afterwards)
;; Line table entry: +0 start u32, +4 len u32 with bit31 = ends with newline.
;; Hash slot: +0 fingerprint u32, +4 start u32, +8 len u32, +12 id u32
;;   (0xFFFFFFFF = empty).
;; Anchor scratch addresses (fixed):
;;   0x6F00000 cntA (u32 x 65536)   0x7040000 tails (i32 x 65536)
;;   0x6F40000 cntB (u32 x 65536)   0x7080000 prev (i32 x 65536)
;;   0x6F80000 firstB (i32 x 65536) 0x70C0000 chain (i32 x 2 x 65536)
;;   0x6FC0000 anchors (i32 x 2 x 65536) 0x7140000 runs (i32 x 3 x 16384)
;;   0x7170000 mark (u32 x 65536, crossed-drop generations)
(module
  (memory (export "memory") 1824 4096)

  ;; constant strings for the patch header / hunk headers
  (data (i32.const 0x6EF0000) "makefun-diff/1 old=")
  (data (i32.const 0x6EF0020) " new=")
  (data (i32.const 0x6EF0030) " hunks=")
  (data (i32.const 0x6EF0040) " deleted=")
  (data (i32.const 0x6EF0050) " inserted=")
  (data (i32.const 0x6EF0060) "@ ")

  ;; tri(d) = d*(d+1)/2 : entries in Myers trace rows 0..d-1
  (func $tri (param $d i32) (result i32)
    (i32.div_u (i32.mul (local.get $d) (i32.add (local.get $d) (i32.const 1))) (i32.const 2)))

  ;; copy len bytes from src to dst (unaligned i64 chunks + tail). Returns dst+len.
  (func $copy (param $dst i32) (param $src i32) (param $len i32) (result i32)
    (local $d i32) (local $s i32) (local $n i32)
    (local.set $d (local.get $dst)) (local.set $s (local.get $src)) (local.set $n (local.get $len))
    (block $done
      (loop $w
        (br_if $done (i32.lt_u (local.get $n) (i32.const 8)))
        (i64.store (local.get $d) (i64.load (local.get $s)))
        (local.set $d (i32.add (local.get $d) (i32.const 8)))
        (local.set $s (i32.add (local.get $s) (i32.const 8)))
        (local.set $n (i32.sub (local.get $n) (i32.const 8)))
        (br $w)))
    (block $tdone
      (loop $t
        (br_if $tdone (i32.eqz (local.get $n)))
        (i32.store8 (local.get $d) (i32.load8_u (local.get $s)))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (local.set $s (i32.add (local.get $s) (i32.const 1)))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $t)))
    (local.get $d))

  ;; write unsigned decimal of v at out. Returns out + digits.
  (func $writeU32 (param $out i32) (param $v i32) (result i32)
    (local $tmp i32) (local $n i32) (local $x i32) (local $d i32) (local $p i32)
    (local.set $tmp (i32.const 0x2000800))
    (local.set $n (i32.const 0))
    (local.set $x (local.get $v))
    (block $z
      (loop $dig
        (local.set $d (i32.rem_u (local.get $x) (i32.const 10)))
        (i32.store8 (i32.add (local.get $tmp) (local.get $n)) (i32.add (local.get $d) (i32.const 48)))
        (local.set $n (i32.add (local.get $n) (i32.const 1)))
        (local.set $x (i32.div_u (local.get $x) (i32.const 10)))
        (br_if $dig (i32.ne (local.get $x) (i32.const 0)))))
    (local.set $p (local.get $out))
    (block $rdone
      (loop $rev
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (i32.store8 (local.get $p) (i32.load8_u (i32.add (local.get $tmp) (local.get $n))))
        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        (br_if $rev (i32.ne (local.get $n) (i32.const 0)))))
    (local.get $p))

  ;; murmur3 fmix32: finalizer for one 32-bit word.
  (func $fmix32 (param $x i32) (result i32)
    (local.set $x (i32.xor (local.get $x) (i32.shr_u (local.get $x) (i32.const 16))))
    (local.set $x (i32.mul (local.get $x) (i32.const 0x7feb352d)))
    (local.set $x (i32.xor (local.get $x) (i32.shr_u (local.get $x) (i32.const 15))))
    (local.set $x (i32.mul (local.get $x) (i32.const 0x846ca68b)))
    (local.set $x (i32.xor (local.get $x) (i32.shr_u (local.get $x) (i32.const 16))))
    (local.get $x))

  ;; O(1) fingerprint of the escaped line bytes [start, start+len):
  ;; first 8 bytes, last 8 bytes, length. For len<8 the load is masked to
  ;; the line's own bytes (bytes past the end are zeroed, never read as
  ;; content); the rotations keep the mix byte-dependent when first==last.
  (func $fingerprint (param $start i32) (param $len i32) (result i32)
    (local $f i64) (local $l i64) (local $f0 i32) (local $f1 i32) (local $l0 i32) (local $l1 i32)
    (if (i32.ge_u (local.get $len) (i32.const 8))
      (then
        (local.set $f (i64.load (local.get $start)))
        (local.set $l (i64.load (i32.sub (i32.add (local.get $start) (local.get $len)) (i32.const 8)))))
      (else
        ;; mask = (1 << (len*8)) - 1 over the bytes at start
        (local.set $f (i64.and (i64.load (local.get $start))
          (i64.sub (i64.shl (i64.const 1) (i64.extend_i32_u (i32.mul (local.get $len) (i32.const 8)))) (i64.const 1))))
        (local.set $l (local.get $f))))
    (local.set $f0 (i32.wrap_i64 (local.get $f)))
    (local.set $f1 (i32.wrap_i64 (i64.shr_u (local.get $f) (i64.const 32))))
    (local.set $l0 (i32.wrap_i64 (local.get $l)))
    (local.set $l1 (i32.wrap_i64 (i64.shr_u (local.get $l) (i64.const 32))))
    (i32.xor
      (call $fmix32 (i32.xor (i32.xor (local.get $f0) (i32.rotl (local.get $l0) (i32.const 13))) (local.get $len)))
      (call $fmix32 (i32.xor (i32.xor (local.get $f1) (i32.rotl (local.get $l1) (i32.const 29))) (i32.mul (local.get $len) (i32.const 2654435761))))))

  ;; exact byte equality of two ranges (lengths already known equal by the caller).
  (func $linesEq (param $a i32) (param $b i32) (param $len i32) (result i32)
    (local $p i32) (local $q i32) (local $n i32)
    (local.set $p (local.get $a)) (local.set $q (local.get $b)) (local.set $n (local.get $len))
    (block $done
      (loop $w
        (br_if $done (i32.lt_u (local.get $n) (i32.const 8)))
        (if (i64.ne (i64.load (local.get $p)) (i64.load (local.get $q))) (then (return (i32.const 0))))
        (local.set $p (i32.add (local.get $p) (i32.const 8)))
        (local.set $q (i32.add (local.get $q) (i32.const 8)))
        (local.set $n (i32.sub (local.get $n) (i32.const 8)))
        (br $w)))
    (block $tdone
      (loop $t
        (br_if $tdone (i32.eqz (local.get $n)))
        (if (i32.ne (i32.load8_u (local.get $p)) (i32.load8_u (local.get $q))) (then (return (i32.const 0))))
        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        (local.set $q (i32.add (local.get $q) (i32.const 1)))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $t)))
    (i32.const 1))

  ;; Fused split+intern: scan JSON-escaped text [start,end) for lines and
  ;; intern each line the moment it ends. Returns the line count, or a
  ;; negative error (-1 truncated escape, -2 \u escape, -4 table full,
  ;; -5 too many lines). When $clear is nonzero the hash table is emptied
  ;; first; otherwise interning continues into the shared table (A then B
  ;; share one id namespace). $nextId is the first fresh id.
  ;; Line table entry (8 B): +0 start, +4 len with bit31 = ends with newline.
  (func $splitIntern (param $start i32) (param $end i32) (param $tab i32) (param $ids i32) (param $clear i32) (param $nextId i32) (result i32)
    (local $pos i32) (local $lineStart i32) (local $count i32)
    (local $mask i32) (local $k i32) (local $p i32) (local $e i32)
    (local $ls i32) (local $ll i32) (local $fp i32) (local $slot i32) (local $tries i32) (local $sid i32)
    (if (local.get $clear) (then (memory.fill (i32.const 0x2190000) (i32.const 255) (i32.const 1048576))))
    (local.set $pos (local.get $start)) (local.set $lineStart (local.get $start)) (local.set $count (i32.const 0))
    ;; SIMD main loop: 16 bytes per vector; every backslash in the vector
    ;; is handled low to high, clearing its mask bits (an escape consumes
    ;; its 2 bytes, so the next byte is never re-read as a backslash).
    (block $main
      (loop $vec
        (br_if $main (i32.lt_u (i32.sub (local.get $end) (local.get $pos)) (i32.const 16)))
        (local.set $mask (i8x16.bitmask (i8x16.eq (v128.load (local.get $pos)) (i8x16.splat (i32.const 0x5c)))))
        (if (i32.eqz (local.get $mask))
          (then (local.set $pos (i32.add (local.get $pos) (i32.const 16))) (br $vec)))
        (block $vdone
          (loop $bits
            (br_if $vdone (i32.eqz (local.get $mask)))
            (local.set $k (i32.wrap_i64 (i64.ctz (i64.extend_i32_u (local.get $mask)))))
            (local.set $p (i32.add (local.get $pos) (local.get $k)))
            (if (i32.ge_u (i32.add (local.get $p) (i32.const 1)) (local.get $end)) (then (return (i32.const -1))))
            (local.set $e (i32.load8_u (i32.add (local.get $p) (i32.const 1))))
            (if (i32.eq (local.get $e) (i32.const 0x6e)) ;; 'n': line ends here
              (then
                (local.set $ls (local.get $lineStart))
                (local.set $ll (i32.sub (i32.add (local.get $p) (i32.const 2)) (local.get $ls)))
                (if (i32.ge_u (local.get $count) (i32.const 65536)) (then (return (i32.const -5))))
                ;; intern the line
                (local.set $fp (call $fingerprint (local.get $ls) (local.get $ll)))
                (local.set $slot (i32.and (local.get $fp) (i32.const 65535)))
                (local.set $tries (i32.const 0))
                (block $found
                  (loop $probe
                    (if (i32.ge_u (local.get $tries) (i32.const 65536)) (then (return (i32.const -4))))
                    (local.set $sid (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 12)))))
                    (if (i32.eq (local.get $sid) (i32.const -1))
                      (then
                        (i32.store (i32.add (i32.const 0x2190000) (i32.mul (local.get $slot) (i32.const 16))) (local.get $fp))
                        (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 4))) (local.get $ls))
                        (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 8))) (local.get $ll))
                        (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 12))) (local.get $nextId))
                        (i32.store (i32.add (local.get $ids) (i32.mul (local.get $count) (i32.const 4))) (local.get $nextId))
                        (local.set $nextId (i32.add (local.get $nextId) (i32.const 1)))
                        (br $found)))
                    (if (i32.and
                          (i32.eq (i32.load (i32.add (i32.const 0x2190000) (i32.mul (local.get $slot) (i32.const 16)))) (local.get $fp))
                          (i32.and
                            (i32.eq (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 8)))) (local.get $ll))
                            (call $linesEq
                              (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 4))))
                              (local.get $ls) (local.get $ll))))
                      (then
                        (i32.store (i32.add (local.get $ids) (i32.mul (local.get $count) (i32.const 4))) (local.get $sid))
                        (br $found)))
                    (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (i32.const 65535)))
                    (local.set $tries (i32.add (local.get $tries) (i32.const 1)))
                    (br $probe)))
                (i32.store (i32.add (local.get $tab) (i32.mul (local.get $count) (i32.const 8))) (local.get $ls))
                (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 8)) (i32.const 4))) (i32.or (local.get $ll) (i32.const 0x80000000)))
                (local.set $count (i32.add (local.get $count) (i32.const 1)))
                (local.set $lineStart (i32.add (local.get $p) (i32.const 2))))
              (else
                (if (i32.eq (local.get $e) (i32.const 0x75)) (then (return (i32.const -2)))))) ;; 'u'
            ;; consume this escape's 2 bytes from the mask and continue in-vector
            (local.set $mask (i32.and (local.get $mask)
              (i32.xor (i32.sub (i32.shl (i32.const 1) (i32.add (local.get $k) (i32.const 2))) (i32.const 1)) (i32.const -1))))
            (br $bits)))
        (local.set $pos (i32.add (local.get $pos) (i32.const 16)))
        (br $vec)))
    ;; scalar tail (<16 bytes left)
    (block $tdone
      (loop $tail
        (br_if $tdone (i32.ge_u (local.get $pos) (local.get $end)))
        (if (i32.ne (i32.load8_u (local.get $pos)) (i32.const 0x5c))
          (then (local.set $pos (i32.add (local.get $pos) (i32.const 1))) (br $tail)))
        (if (i32.ge_u (i32.add (local.get $pos) (i32.const 1)) (local.get $end)) (then (return (i32.const -1))))
        (local.set $e (i32.load8_u (i32.add (local.get $pos) (i32.const 1))))
        (if (i32.eq (local.get $e) (i32.const 0x6e))
          (then
            (local.set $ls (local.get $lineStart))
            (local.set $ll (i32.sub (i32.add (local.get $pos) (i32.const 2)) (local.get $ls)))
            (if (i32.ge_u (local.get $count) (i32.const 65536)) (then (return (i32.const -5))))
            (local.set $fp (call $fingerprint (local.get $ls) (local.get $ll)))
            (local.set $slot (i32.and (local.get $fp) (i32.const 65535)))
            (local.set $tries (i32.const 0))
            (block $found2
              (loop $probe2
                (if (i32.ge_u (local.get $tries) (i32.const 65536)) (then (return (i32.const -4))))
                (local.set $sid (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 12)))))
                (if (i32.eq (local.get $sid) (i32.const -1))
                  (then
                    (i32.store (i32.add (i32.const 0x2190000) (i32.mul (local.get $slot) (i32.const 16))) (local.get $fp))
                    (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 4))) (local.get $ls))
                    (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 8))) (local.get $ll))
                    (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 12))) (local.get $nextId))
                    (i32.store (i32.add (local.get $ids) (i32.mul (local.get $count) (i32.const 4))) (local.get $nextId))
                    (local.set $nextId (i32.add (local.get $nextId) (i32.const 1)))
                    (br $found2)))
                (if (i32.and
                      (i32.eq (i32.load (i32.add (i32.const 0x2190000) (i32.mul (local.get $slot) (i32.const 16)))) (local.get $fp))
                      (i32.and
                        (i32.eq (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 8)))) (local.get $ll))
                        (call $linesEq
                          (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 4))))
                          (local.get $ls) (local.get $ll))))
                  (then
                    (i32.store (i32.add (local.get $ids) (i32.mul (local.get $count) (i32.const 4))) (local.get $sid))
                    (br $found2)))
                (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (i32.const 65535)))
                (local.set $tries (i32.add (local.get $tries) (i32.const 1)))
                (br $probe2)))
            (i32.store (i32.add (local.get $tab) (i32.mul (local.get $count) (i32.const 8))) (local.get $ls))
            (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 8)) (i32.const 4))) (i32.or (local.get $ll) (i32.const 0x80000000)))
            (local.set $count (i32.add (local.get $count) (i32.const 1)))
            (local.set $lineStart (i32.add (local.get $pos) (i32.const 2)))
            (local.set $pos (i32.add (local.get $pos) (i32.const 2))))
          (else
            (if (i32.eq (local.get $e) (i32.const 0x75)) (then (return (i32.const -2))))
            (local.set $pos (i32.add (local.get $pos) (i32.const 2)))))
        (br $tail)))
    ;; final bare line, if any bytes remain
    (if (i32.lt_u (local.get $lineStart) (local.get $end))
      (then
        (if (i32.ge_u (local.get $count) (i32.const 65536)) (then (return (i32.const -5))))
        (local.set $ls (local.get $lineStart))
        (local.set $ll (i32.sub (local.get $end) (local.get $ls)))
        (local.set $fp (call $fingerprint (local.get $ls) (local.get $ll)))
        (local.set $slot (i32.and (local.get $fp) (i32.const 65535)))
        (local.set $tries (i32.const 0))
        (block $found3
          (loop $probe3
            (if (i32.ge_u (local.get $tries) (i32.const 65536)) (then (return (i32.const -4))))
            (local.set $sid (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 12)))))
            (if (i32.eq (local.get $sid) (i32.const -1))
              (then
                (i32.store (i32.add (i32.const 0x2190000) (i32.mul (local.get $slot) (i32.const 16))) (local.get $fp))
                (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 4))) (local.get $ls))
                (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 8))) (local.get $ll))
                (i32.store (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 12))) (local.get $nextId))
                (i32.store (i32.add (local.get $ids) (i32.mul (local.get $count) (i32.const 4))) (local.get $nextId))
                (local.set $nextId (i32.add (local.get $nextId) (i32.const 1)))
                (br $found3)))
            (if (i32.and
                  (i32.eq (i32.load (i32.add (i32.const 0x2190000) (i32.mul (local.get $slot) (i32.const 16)))) (local.get $fp))
                  (i32.and
                    (i32.eq (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 8)))) (local.get $ll))
                    (call $linesEq
                      (i32.load (i32.add (i32.const 0x2190000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 4))))
                      (local.get $ls) (local.get $ll))))
              (then
                (i32.store (i32.add (local.get $ids) (i32.mul (local.get $count) (i32.const 4))) (local.get $sid))
                (br $found3)))
            (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (i32.const 65535)))
            (local.set $tries (i32.add (local.get $tries) (i32.const 1)))
            (br $probe3)))
        (i32.store (i32.add (local.get $tab) (i32.mul (local.get $count) (i32.const 8))) (local.get $ls))
        (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 8)) (i32.const 4))) (local.get $ll))
        (local.set $count (i32.add (local.get $count) (i32.const 1)))))
    ;; NOTE: the caller needs the final nextId, but WAT returns one value:
    ;; the count is the return; nextId is stashed at params+0x1000.
    (i32.store (i32.const 0x2001000) (local.get $nextId))
    (local.get $count))

  ;; Cost-only Myers: the shortest edit distance D between id arrays
  ;; A[0..n) and B[0..m). No trace, no run list — just D. Two V rows
  ;; alternate in the trace region (row0 at 0x22F0000, row1 at 0x24F0000).
  (func $myersCost (param $a i32) (param $n i32) (param $b i32) (param $m i32) (result i32)
    (local $max i32) (local $off i32) (local $d i32) (local $ki i32) (local $k i32)
    (local $vDel i32) (local $vIns i32) (local $canDel i32) (local $canIns i32)
    (local $del i32) (local $ins i32) (local $xx i32) (local $y i32)
    (local $rowA i32) (local $rowB i32) (local $tmp i32) (local $x i32)
    (if (i32.eqz (local.get $n)) (then (return (local.get $m))))
    (if (i32.eqz (local.get $m)) (then (return (local.get $n))))
    (local.set $max (i32.add (local.get $n) (local.get $m)))
    (local.set $off (local.get $max))
    (local.set $rowA (i32.const 0x22F0000))
    (local.set $rowB (i32.const 0x24F0000))
    ;; d = 0 snake
    (local.set $x (i32.const 0))
    (block $s0
      (loop $sn0
        (br_if $s0 (i32.or (i32.ge_u (local.get $x) (local.get $n)) (i32.ge_u (local.get $x) (local.get $m))))
        (br_if $s0 (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $x) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $x) (i32.const 4))))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $sn0)))
    (if (i32.and (i32.ge_u (local.get $x) (local.get $n)) (i32.ge_u (local.get $x) (local.get $m))) (then (return (i32.const 0))))
    (i32.store (i32.add (local.get $rowA) (i32.mul (local.get $off) (i32.const 4))) (local.get $x))
    (local.set $d (i32.const 1))
    (block $outer
      (loop $dl
        (local.set $ki (i32.const 0))
        (block $kdone
          (loop $kl
            (br_if $kdone (i32.gt_u (local.get $ki) (local.get $d)))
            (local.set $k (i32.sub (i32.mul (local.get $ki) (i32.const 2)) (local.get $d)))
            (local.set $vDel (if (result i32) (i32.gt_u (local.get $ki) (i32.const 0)) (then (i32.load (i32.add (local.get $rowA) (i32.mul (i32.add (local.get $off) (i32.sub (local.get $k) (i32.const 1))) (i32.const 4))))) (else (i32.const -1))))
            (local.set $vIns (if (result i32) (i32.lt_u (local.get $ki) (local.get $d)) (then (i32.load (i32.add (local.get $rowA) (i32.mul (i32.add (local.get $off) (i32.add (local.get $k) (i32.const 1))) (i32.const 4))))) (else (i32.const -1))))
            (local.set $canDel (i32.and (i32.ge_s (local.get $vDel) (i32.const 0)) (i32.lt_u (local.get $vDel) (local.get $n))))
            (local.set $canIns (i32.and (i32.ge_s (local.get $vIns) (i32.const 0)) (i32.le_u (i32.sub (local.get $vIns) (local.get $k)) (local.get $m))))
            (if (i32.or (local.get $canDel) (local.get $canIns))
              (then
                (local.set $del (if (result i32) (local.get $canDel) (then (i32.add (local.get $vDel) (i32.const 1))) (else (i32.const -2))))
                (local.set $ins (if (result i32) (local.get $canIns) (then (local.get $vIns)) (else (i32.const -2))))
                (local.set $xx (if (result i32) (i32.ge_s (local.get $del) (local.get $ins)) (then (local.get $del)) (else (local.get $ins))))
                (local.set $y (i32.sub (local.get $xx) (local.get $k)))
                (block $sn
                  (loop $snl
                    (br_if $sn (i32.or (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
                    (br_if $sn (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $xx) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $y) (i32.const 4))))))
                    (local.set $xx (i32.add (local.get $xx) (i32.const 1)))
                    (local.set $y (i32.add (local.get $y) (i32.const 1)))
                    (br $snl)))
                (i32.store (i32.add (local.get $rowB) (i32.mul (i32.add (local.get $off) (local.get $k)) (i32.const 4))) (local.get $xx))
                (if (i32.and (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))) (then (return (local.get $d)))))
              (else
                (i32.store (i32.add (local.get $rowB) (i32.mul (i32.add (local.get $off) (local.get $k)) (i32.const 4))) (i32.const -1))))
            (local.set $ki (i32.add (local.get $ki) (i32.const 1)))
            (br $kl)))
        (local.set $tmp (local.get $rowA)) (local.set $rowA (local.get $rowB)) (local.set $rowB (local.get $tmp))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $dl)))
    (local.get $max))

  ;; Exact greedy Myers on id arrays A[0..n), B[0..m) (n>0, m>0).
  ;; Writes runs (kind u32, count u32) to runsPtr, returns run count, or -1
  ;; if D exceeds 8000 (trace cap). kind: 0 keep, 1 delete, 2 insert.
  ;; Trace rows packed u16 at 0x22F0000, row d at tri(d), k step 2.
  ;; Tie rule (the reference's): deletion wins when del >= ins.
  (func $myers (param $a i32) (param $n i32) (param $b i32) (param $m i32) (param $runs i32) (result i32)
    (local $d i32) (local $ki i32) (local $k i32) (local $x i32) (local $y i32)
    (local $vDel i32) (local $vIns i32) (local $canDel i32) (local $canIns i32)
    (local $del i32) (local $ins i32) (local $xx i32)
    (local $row i32) (local $prev i32) (local $D i32)
    (local $rc i32) (local $isDel i32) (local $prevX i32) (local $stepX i32) (local $keep i32)
    (local $i i32) (local $j i32) (local $tmpK i32) (local $tmpC i32)
    ;; d = 0 snake
    (local.set $x (i32.const 0))
    (block $s0
      (loop $sn0
        (br_if $s0 (i32.or (i32.ge_u (local.get $x) (local.get $n)) (i32.ge_u (local.get $x) (local.get $m))))
        (br_if $s0 (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $x) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $x) (i32.const 4))))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $sn0)))
    (i32.store16 (i32.const 0x22F0000) (local.get $x))
    (if (i32.and (i32.ge_u (local.get $x) (local.get $n)) (i32.ge_u (local.get $x) (local.get $m)))
      (then
        (i32.store (local.get $runs) (i32.const 0))
        (i32.store (i32.add (local.get $runs) (i32.const 4)) (local.get $x))
        (return (i32.const 1))))
    (local.set $D (i32.const -1))
    (local.set $d (i32.const 1))
    (block $outer
      (loop $dl
        (if (i32.gt_u (local.get $d) (i32.const 8000)) (then (return (i32.const -1))))
        (if (i32.gt_u (i32.add (call $tri (local.get $d)) (i32.add (local.get $d) (i32.const 1))) (i32.const 33554432)) (then (return (i32.const -1))))
        (local.set $row (i32.add (i32.const 0x22F0000) (i32.mul (call $tri (local.get $d)) (i32.const 2))))
        (local.set $prev (i32.add (i32.const 0x22F0000) (i32.mul (call $tri (i32.sub (local.get $d) (i32.const 1))) (i32.const 2))))
        (local.set $ki (i32.const 0))
        (block $kdone
          (loop $kl
            (br_if $kdone (i32.gt_u (local.get $ki) (local.get $d)))
            (local.set $k (i32.sub (i32.mul (local.get $ki) (i32.const 2)) (local.get $d)))
            (local.set $vDel (if (result i32) (i32.gt_u (local.get $ki) (i32.const 0)) (then (i32.load16_u (i32.add (local.get $prev) (i32.mul (i32.sub (local.get $ki) (i32.const 1)) (i32.const 2))))) (else (i32.const 65535))))
            (local.set $vIns (if (result i32) (i32.lt_u (local.get $ki) (local.get $d)) (then (i32.load16_u (i32.add (local.get $prev) (i32.mul (local.get $ki) (i32.const 2))))) (else (i32.const 65535))))
            (local.set $canDel (i32.and (i32.ne (local.get $vDel) (i32.const 65535)) (i32.lt_u (local.get $vDel) (local.get $n))))
            (local.set $canIns (i32.and (i32.ne (local.get $vIns) (i32.const 65535)) (i32.and (i32.ge_s (i32.sub (local.get $vIns) (local.get $k)) (i32.const 0)) (i32.le_s (i32.sub (local.get $vIns) (local.get $k)) (local.get $m)))))
            (if (i32.or (local.get $canDel) (local.get $canIns))
              (then
                (local.set $del (if (result i32) (local.get $canDel) (then (i32.add (local.get $vDel) (i32.const 1))) (else (i32.const -2))))
                (local.set $ins (if (result i32) (local.get $canIns) (then (local.get $vIns)) (else (i32.const -2))))
                (local.set $xx (if (result i32) (i32.ge_s (local.get $del) (local.get $ins)) (then (local.get $del)) (else (local.get $ins))))
                (local.set $y (i32.sub (local.get $xx) (local.get $k)))
                (block $sn
                  (loop $snl
                    (br_if $sn (i32.or (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
                    (br_if $sn (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $xx) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $y) (i32.const 4))))))
                    (local.set $xx (i32.add (local.get $xx) (i32.const 1)))
                    (local.set $y (i32.add (local.get $y) (i32.const 1)))
                    (br $snl)))
                (i32.store16 (i32.add (local.get $row) (i32.mul (local.get $ki) (i32.const 2))) (local.get $xx))
                (if (i32.and (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))) (then (local.set $D (local.get $d)) (br $outer))))
              (else
                (i32.store16 (i32.add (local.get $row) (i32.mul (local.get $ki) (i32.const 2))) (i32.const 65535))))
            (local.set $ki (i32.add (local.get $ki) (i32.const 1)))
            (br $kl)))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $dl)))
    ;; backtrack from (n, m) at level D, runs stored reversed
    (local.set $x (local.get $n)) (local.set $y (local.get $m)) (local.set $rc (i32.const 0))
    (local.set $d (local.get $D))
    (block $bdone
      (loop $bl
        (br_if $bdone (i32.eqz (local.get $d)))
        (local.set $k (i32.sub (local.get $x) (local.get $y)))
        (local.set $prev (i32.add (i32.const 0x22F0000) (i32.mul (call $tri (i32.sub (local.get $d) (i32.const 1))) (i32.const 2))))
        (local.set $vDel (i32.const 65535)) (local.set $vIns (i32.const 65535))
        (if (i32.and (i32.ge_s (i32.sub (local.get $k) (i32.const 1)) (i32.sub (i32.const 0) (i32.sub (local.get $d) (i32.const 1)))) (i32.le_s (i32.sub (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))))
          (then (local.set $vDel (i32.load16_u (i32.add (local.get $prev) (i32.mul (i32.div_s (i32.add (i32.sub (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))) (i32.const 2)) (i32.const 2)))))))
        (if (i32.and (i32.ge_s (i32.add (local.get $k) (i32.const 1)) (i32.sub (i32.const 0) (i32.sub (local.get $d) (i32.const 1)))) (i32.le_s (i32.add (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))))
          (then (local.set $vIns (i32.load16_u (i32.add (local.get $prev) (i32.mul (i32.div_s (i32.add (i32.add (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))) (i32.const 2)) (i32.const 2)))))))
        (local.set $canDel (i32.and (i32.ne (local.get $vDel) (i32.const 65535)) (i32.lt_u (local.get $vDel) (local.get $n))))
        (local.set $canIns (i32.and (i32.ne (local.get $vIns) (i32.const 65535)) (i32.and (i32.ge_s (i32.sub (local.get $vIns) (local.get $k)) (i32.const 0)) (i32.le_s (i32.sub (local.get $vIns) (local.get $k)) (local.get $m)))))
        (local.set $del (if (result i32) (local.get $canDel) (then (i32.add (local.get $vDel) (i32.const 1))) (else (i32.const -2))))
        (local.set $ins (if (result i32) (local.get $canIns) (then (local.get $vIns)) (else (i32.const -2))))
        (local.set $isDel (if (result i32) (i32.ge_s (local.get $del) (local.get $ins)) (then (i32.const 1)) (else (i32.const 0))))
        (local.set $prevX (if (result i32) (local.get $isDel) (then (local.get $vDel)) (else (local.get $vIns))))
        (local.set $stepX (if (result i32) (local.get $isDel) (then (i32.add (local.get $prevX) (i32.const 1))) (else (local.get $prevX))))
        (local.set $keep (i32.sub (local.get $x) (local.get $stepX)))
        (if (i32.gt_s (local.get $keep) (i32.const 0))
          (then
            (i32.store (i32.add (local.get $runs) (i32.mul (local.get $rc) (i32.const 8))) (i32.const 0))
            (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $rc) (i32.const 8)) (i32.const 4))) (local.get $keep))
            (local.set $rc (i32.add (local.get $rc) (i32.const 1)))))
        (i32.store (i32.add (local.get $runs) (i32.mul (local.get $rc) (i32.const 8))) (if (result i32) (local.get $isDel) (then (i32.const 1)) (else (i32.const 2))))
        (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $rc) (i32.const 8)) (i32.const 4))) (i32.const 1))
        (local.set $rc (i32.add (local.get $rc) (i32.const 1)))
        (local.set $x (local.get $prevX))
        (local.set $y (i32.sub (local.get $prevX) (if (result i32) (local.get $isDel) (then (i32.sub (local.get $k) (i32.const 1))) (else (i32.add (local.get $k) (i32.const 1))))))
        (local.set $d (i32.sub (local.get $d) (i32.const 1)))
        (br $bl)))
    (if (i32.gt_s (local.get $x) (i32.const 0))
      (then
        (i32.store (i32.add (local.get $runs) (i32.mul (local.get $rc) (i32.const 8))) (i32.const 0))
        (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $rc) (i32.const 8)) (i32.const 4))) (local.get $x))
        (local.set $rc (i32.add (local.get $rc) (i32.const 1)))))
    ;; reverse runs in place
    (local.set $i (i32.const 0))
    (block $rvdone
      (loop $rv
        (br_if $rvdone (i32.ge_u (local.get $i) (i32.div_u (local.get $rc) (i32.const 2))))
        (local.set $j (i32.sub (i32.sub (local.get $rc) (i32.const 1)) (local.get $i)))
        (local.set $tmpK (i32.load (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $tmpC (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (i32.store (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8))) (i32.load (i32.add (local.get $runs) (i32.mul (local.get $j) (i32.const 8)))))
        (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4))) (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4)))))
        (i32.store (i32.add (local.get $runs) (i32.mul (local.get $j) (i32.const 8))) (local.get $tmpK))
        (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4))) (local.get $tmpC))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $rv)))
    ;; merge adjacent same-kind runs, compacting in place
    (local.set $i (i32.const 0)) (local.set $j (i32.const 0))
    (block $mgdone
      (loop $mg
        (br_if $mgdone (i32.ge_u (local.get $i) (local.get $rc)))
        (local.set $tmpK (i32.load (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $tmpC (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (if (i32.and (i32.gt_u (local.get $j) (i32.const 0)) (i32.eq (i32.load (i32.add (local.get $runs) (i32.mul (i32.sub (local.get $j) (i32.const 1)) (i32.const 8)))) (local.get $tmpK)))
          (then
            (i32.store
              (i32.add (local.get $runs) (i32.add (i32.mul (i32.sub (local.get $j) (i32.const 1)) (i32.const 8)) (i32.const 4)))
              (i32.add
                (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (i32.sub (local.get $j) (i32.const 1)) (i32.const 8)) (i32.const 4))))
                (local.get $tmpC))))
          (else
            (i32.store (i32.add (local.get $runs) (i32.mul (local.get $j) (i32.const 8))) (local.get $tmpK))
            (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4))) (local.get $tmpC))
            (local.set $j (i32.add (local.get $j) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $mg)))
    (local.get $j))

  ;; Gap Myers helper: runs for the id rectangle (aPtr[0..n), bPtr[0..m))
  ;; into runsPtr. Handles empty sides directly; otherwise delegates to
  ;; $myers. Returns run count, or -1 when $myers fails.
  (func $gapRuns (param $a i32) (param $n i32) (param $b i32) (param $m i32) (param $runs i32) (result i32)
    (if (result i32) (i32.and (i32.eqz (local.get $n)) (i32.eqz (local.get $m)))
      (then (i32.const 0))
      (else
        (if (result i32) (i32.eqz (local.get $n))
          (then
            (i32.store (local.get $runs) (i32.const 2))
            (i32.store (i32.add (local.get $runs) (i32.const 4)) (local.get $m))
            (i32.const 1))
          (else
            (if (result i32) (i32.eqz (local.get $m))
              (then
                (i32.store (local.get $runs) (i32.const 1))
                (i32.store (i32.add (local.get $runs) (i32.const 4)) (local.get $n))
                (i32.const 1))
              (else (call $myers (local.get $a) (local.get $n) (local.get $b) (local.get $m) (local.get $runs)))))))))

  ;; Sum of non-keep counts in a run list (its D).
  (func $runsD (param $runs i32) (param $rc i32) (result i32)
    (local $i i32) (local $d i32)
    (local.set $i (i32.const 0)) (local.set $d (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $rc)))
        (if (i32.ne (i32.load (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8)))) (i32.const 0))
          (then (local.set $d (i32.add (local.get $d) (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4))))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (local.get $d))

  ;; Are two run lists identical (same count, same kind+count pairs)?
  (func $runsEq (param $a i32) (param $an i32) (param $b i32) (param $bn i32) (result i32)
    (local $i i32)
    (if (i32.ne (local.get $an) (local.get $bn)) (then (return (i32.const 0))))
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $an)))
        (if (i32.or
              (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 8)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $i) (i32.const 8)))))
              (i32.ne (i32.load (i32.add (local.get $a) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4))))))
          (then (return (i32.const 0))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (i32.const 1))

  ;; Append one run to a run list, merging with the last run when same kind.
  ;; Returns the new run count.
  (func $appendRun (param $runs i32) (param $rc i32) (param $kind i32) (param $count i32) (result i32)
    (if (result i32) (i32.and (i32.gt_u (local.get $rc) (i32.const 0))
        (i32.eq (i32.load (i32.add (local.get $runs) (i32.mul (i32.sub (local.get $rc) (i32.const 1)) (i32.const 8)))) (local.get $kind)))
      (then
        (i32.store
          (i32.add (local.get $runs) (i32.add (i32.mul (i32.sub (local.get $rc) (i32.const 1)) (i32.const 8)) (i32.const 4)))
          (i32.add
            (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (i32.sub (local.get $rc) (i32.const 1)) (i32.const 8)) (i32.const 4))))
            (local.get $count)))
        (local.get $rc))
      (else
        (i32.store (i32.add (local.get $runs) (i32.mul (local.get $rc) (i32.const 8))) (local.get $kind))
        (i32.store (i32.add (local.get $runs) (i32.add (i32.mul (local.get $rc) (i32.const 8)) (i32.const 4))) (local.get $count))
        (i32.add (local.get $rc) (i32.const 1)))))

  ;; Build the split alignment [left..., [0,keepLen], right...] (merged) into
  ;; $out; returns its run count.
  (func $splitRuns (param $left i32) (param $ln i32) (param $keep i32) (param $right i32) (param $rn i32) (param $out i32) (result i32)
    (local $i i32) (local $rc i32)
    (local.set $rc (i32.const 0)) (local.set $i (i32.const 0))
    (block $ld
      (loop $ll
        (br_if $ld (i32.ge_u (local.get $i) (local.get $ln)))
        (local.set $rc (call $appendRun (local.get $out) (local.get $rc)
          (i32.load (i32.add (local.get $left) (i32.mul (local.get $i) (i32.const 8))))
          (i32.load (i32.add (local.get $left) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $ll)))
    (local.set $rc (call $appendRun (local.get $out) (local.get $rc) (i32.const 0) (local.get $keep)))
    (local.set $i (i32.const 0))
    (block $rd
      (loop $rl
        (br_if $rd (i32.ge_u (local.get $i) (local.get $rn)))
        (local.set $rc (call $appendRun (local.get $out) (local.get $rc)
          (i32.load (i32.add (local.get $right) (i32.mul (local.get $i) (i32.const 8))))
          (i32.load (i32.add (local.get $right) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $rl)))
    (local.get $rc))

  ;; Anchor diff (v4): unique-line anchors -> patience LIS -> W=16
  ;; crossed-anchor drop -> forward run extension -> monotonicity filter ->
  ;; Pareto drop pass (cost-only Myers decides; full run lists only on an
  ;; exact-cost tie) -> gap Myers assembly.
  ;; Same contract as $myers: writes runs to runsPtr, returns run count.
  ;; Returns -2 when the anchor path cannot handle this input (caller falls
  ;; back to full $myers); it never returns -1. Inputs are the MIDDLE id
  ;; arrays (after global prefix/suffix strip).
  (func $anchorDiff (param $a i32) (param $n i32) (param $b i32) (param $m i32) (param $nextId i32) (param $runs i32) (result i32)
    (local $i i32) (local $j i32) (local $id i32) (local $nAnchors i32) (local $bestA i32)
    (local $chainLen i32) (local $nRuns i32) (local $gen i32) (local $crossed i32)
    (local $a1 i32) (local $b1 i32) (local $len i32) (local $na1 i32) (local $nb1 i32)
    (local $best i32) (local $who i32) (local $idx i32) (local $tmp i32) (local $tmp2 i32)
    (local $d i32) (local $t i32) (local $x i32) (local $y i32) (local $w i32) (local $r i32)
    (local $pa i32) (local $pb i32) (local $outRc i32) (local $grc i32) (local $gi i32) (local $la0 i32) (local $lb0 i32) (local $llen i32)
    (local $peA i32) (local $peB i32) (local $nsA i32) (local $nsB i32)
    (local $lCost i32) (local $rCost i32) (local $mCost i32) (local $drop i32)
    (local $lRc i32) (local $rRc i32) (local $mRc i32) (local $sRc i32)
    (local $lo i32) (local $hi i32) (local $mid i32) (local $tailsLen i32) (local $cur i32)
    (local $cA0 i32) (local $cN i32) (local $cB0 i32) (local $cM i32) (local $leftValid i32) (local $lRcCarried i32) (local $k i32) (local $xmatch i32) (local $stamp i32)
    ;; caps: id-indexed arrays hold 65536 ids; patience needs m <= 65534.
    (if (i32.or (i32.gt_u (local.get $nextId) (i32.const 65536)) (i32.gt_u (local.get $m) (i32.const 65534)))
      (then (return (i32.const -2))))
    ;; counts + firstB
    (memory.fill (i32.const 0x6F00000) (i32.const 0) (i32.const 262144))
    (memory.fill (i32.const 0x6F40000) (i32.const 0) (i32.const 262144))
    (memory.fill (i32.const 0x6F80000) (i32.const 255) (i32.const 262144))
    (local.set $i (i32.const 0))
    (block $cAdone
      (loop $cA
        (br_if $cAdone (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $id (i32.load (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 4)))))
        (i32.store (i32.add (i32.const 0x6F00000) (i32.mul (local.get $id) (i32.const 4)))
          (i32.add (i32.load (i32.add (i32.const 0x6F00000) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $cA)))
    (local.set $j (i32.const 0))
    (block $cBdone
      (loop $cB
        (br_if $cBdone (i32.ge_u (local.get $j) (local.get $m)))
        (local.set $id (i32.load (i32.add (local.get $b) (i32.mul (local.get $j) (i32.const 4)))))
        (i32.store (i32.add (i32.const 0x6F40000) (i32.mul (local.get $id) (i32.const 4)))
          (i32.add (i32.load (i32.add (i32.const 0x6F40000) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1)))
        (if (i32.eq (i32.load (i32.add (i32.const 0x6F80000) (i32.mul (local.get $id) (i32.const 4)))) (i32.const -1))
          (then (i32.store (i32.add (i32.const 0x6F80000) (i32.mul (local.get $id) (i32.const 4))) (local.get $j))))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $cB)))
    ;; anchors: unique in both (cntA==1 && cntB==1), in increasing i order
    (local.set $nAnchors (i32.const 0))
    (local.set $i (i32.const 0))
    (block $anDone
      (loop $an
        (br_if $anDone (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $id (i32.load (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 4)))))
        (if (i32.and
              (i32.eq (i32.load (i32.add (i32.const 0x6F00000) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1))
              (i32.eq (i32.load (i32.add (i32.const 0x6F40000) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1)))
          (then
            (i32.store (i32.add (i32.const 0x6FC0000) (i32.mul (local.get $nAnchors) (i32.const 8))) (local.get $i))
            (i32.store (i32.add (i32.const 0x6FC0000) (i32.add (i32.mul (local.get $nAnchors) (i32.const 8)) (i32.const 4)))
              (i32.load (i32.add (i32.const 0x6F80000) (i32.mul (local.get $id) (i32.const 4)))))
            (local.set $nAnchors (i32.add (local.get $nAnchors) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $an)))
    ;; Patience LIS (strictly increasing j): tails[k] = anchor index ending
    ;; a chain of length k+1 with the smallest tail j; prev[i] links back.
    (local.set $tailsLen (i32.const 0))
    (local.set $i (i32.const 0))
    (block $lisDone
      (loop $lis
        (br_if $lisDone (i32.ge_u (local.get $i) (local.get $nAnchors)))
        (local.set $j (i32.load (i32.add (i32.const 0x6FC0000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (local.set $lo (i32.const 0)) (local.set $hi (local.get $tailsLen))
        (block $bsDone
          (loop $bs
            (br_if $bsDone (i32.ge_u (local.get $lo) (local.get $hi)))
            (local.set $mid (i32.shr_u (i32.add (local.get $lo) (local.get $hi)) (i32.const 1)))
            (local.set $tmp (i32.load (i32.add (i32.const 0x7040000) (i32.mul (local.get $mid) (i32.const 4)))))
            (if (i32.lt_u (i32.load (i32.add (i32.const 0x6FC0000) (i32.add (i32.mul (local.get $tmp) (i32.const 8)) (i32.const 4)))) (local.get $j))
              (then (local.set $lo (i32.add (local.get $mid) (i32.const 1))))
              (else (local.set $hi (local.get $mid))))
            (br $bs)))
        (if (i32.gt_u (local.get $lo) (i32.const 0))
          (then (i32.store (i32.add (i32.const 0x7080000) (i32.mul (local.get $i) (i32.const 4)))
                  (i32.load (i32.add (i32.const 0x7040000) (i32.mul (i32.sub (local.get $lo) (i32.const 1)) (i32.const 4))))))
          (else (i32.store (i32.add (i32.const 0x7080000) (i32.mul (local.get $i) (i32.const 4))) (i32.const -1))))
        (if (i32.eq (local.get $lo) (local.get $tailsLen))
          (then
            (i32.store (i32.add (i32.const 0x7040000) (i32.mul (local.get $tailsLen) (i32.const 4))) (local.get $i))
            (local.set $tailsLen (i32.add (local.get $tailsLen) (i32.const 1))))
          (else
            (i32.store (i32.add (i32.const 0x7040000) (i32.mul (local.get $lo) (i32.const 4))) (local.get $i))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lis)))
    ;; chain: walk prev from tails[tailsLen-1], reverse in place
    (local.set $chainLen (i32.const 0))
    (if (i32.gt_u (local.get $tailsLen) (i32.const 0))
      (then
        (local.set $cur (i32.load (i32.add (i32.const 0x7040000) (i32.mul (i32.sub (local.get $tailsLen) (i32.const 1)) (i32.const 4)))))
        (block $wkDone
          (loop $wk
            (br_if $wkDone (i32.lt_s (local.get $cur) (i32.const 0)))
            (i32.store (i32.add (i32.const 0x70C0000) (i32.mul (local.get $chainLen) (i32.const 8)))
              (i32.load (i32.add (i32.const 0x6FC0000) (i32.mul (local.get $cur) (i32.const 8)))))
            (i32.store (i32.add (i32.const 0x70C0000) (i32.add (i32.mul (local.get $chainLen) (i32.const 8)) (i32.const 4)))
              (i32.load (i32.add (i32.const 0x6FC0000) (i32.add (i32.mul (local.get $cur) (i32.const 8)) (i32.const 4)))))
            (local.set $chainLen (i32.add (local.get $chainLen) (i32.const 1)))
            (local.set $cur (i32.load (i32.add (i32.const 0x7080000) (i32.mul (local.get $cur) (i32.const 4)))))
            (br $wk)))
        (local.set $i (i32.const 0))
        (block $rvDone
          (loop $rv
            (br_if $rvDone (i32.ge_u (local.get $i) (i32.div_u (local.get $chainLen) (i32.const 2))))
            (local.set $j (i32.sub (i32.sub (local.get $chainLen) (i32.const 1)) (local.get $i)))
            (local.set $tmp (i32.load (i32.add (i32.const 0x70C0000) (i32.mul (local.get $i) (i32.const 8)))))
            (local.set $tmp2 (i32.load (i32.add (i32.const 0x70C0000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
            (i32.store (i32.add (i32.const 0x70C0000) (i32.mul (local.get $i) (i32.const 8)))
              (i32.load (i32.add (i32.const 0x70C0000) (i32.mul (local.get $j) (i32.const 8)))))
            (i32.store (i32.add (i32.const 0x70C0000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))
              (i32.load (i32.add (i32.const 0x70C0000) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4)))))
            (i32.store (i32.add (i32.const 0x70C0000) (i32.mul (local.get $j) (i32.const 8))) (local.get $tmp))
            (i32.store (i32.add (i32.const 0x70C0000) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4))) (local.get $tmp2))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $rv)))))
    (if (i32.gt_u (local.get $chainLen) (i32.const 65536)) (then (return (i32.const -2))))
    ;; W=8 crossed-anchor drop: drop (i,j) when some A[i-d]==B[j+d'] for d,d' in 1..8.
    ;; W=8 validated in the JS prototype: 120/120 gen (anchor-proto) + 4/4 practice;
    ;; W=2 and W=4 both FAIL gen case 64, so 8 is the floor. (W=16 was v3's value.)
    ;; Mark array at 0x7170000, generation-stamped per anchor (r+1); filled 0 once.
    (memory.fill (i32.const 0x7170000) (i32.const 0) (i32.const 262144))
    (local.set $w (i32.const 0))
    (local.set $r (i32.const 0))
    (block $wdDone
      (loop $wd
        (br_if $wdDone (i32.ge_u (local.get $r) (local.get $chainLen)))
        (local.set $x (i32.load (i32.add (i32.const 0x70C0000) (i32.mul (local.get $r) (i32.const 8)))))
        (local.set $y (i32.load (i32.add (i32.const 0x70C0000) (i32.add (i32.mul (local.get $r) (i32.const 8)) (i32.const 4)))))
        (local.set $gen (i32.add (local.get $r) (i32.const 1)))
        (local.set $t (i32.const 1))
        (block $mkDone
          (loop $mk
            (br_if $mkDone (i32.or (i32.gt_u (local.get $t) (i32.const 8)) (i32.ge_u (i32.add (local.get $y) (local.get $t)) (local.get $m))))
            (local.set $id (i32.load (i32.add (local.get $b) (i32.mul (i32.add (local.get $y) (local.get $t)) (i32.const 4)))))
            (i32.store (i32.add (i32.const 0x7170000) (i32.mul (local.get $id) (i32.const 4))) (local.get $gen))
            (local.set $t (i32.add (local.get $t) (i32.const 1)))
            (br $mk)))
        (local.set $crossed (i32.const 0))
        (local.set $d (i32.const 1))
        (block $ckDone
          (loop $ck
            (br_if $ckDone (i32.or (i32.gt_u (local.get $d) (i32.const 8)) (i32.lt_s (i32.sub (local.get $x) (local.get $d)) (i32.const 0))))
            (local.set $id (i32.load (i32.add (local.get $a) (i32.mul (i32.sub (local.get $x) (local.get $d)) (i32.const 4)))))
            (if (i32.eq (i32.load (i32.add (i32.const 0x7170000) (i32.mul (local.get $id) (i32.const 4)))) (local.get $gen))
              (then (local.set $crossed (i32.const 1)) (br $ckDone)))
            (local.set $d (i32.add (local.get $d) (i32.const 1)))
            (br $ck)))
        (if (i32.eqz (local.get $crossed))
          (then
            (i32.store (i32.add (i32.const 0x70C0000) (i32.mul (local.get $w) (i32.const 8))) (local.get $x))
            (i32.store (i32.add (i32.const 0x70C0000) (i32.add (i32.mul (local.get $w) (i32.const 8)) (i32.const 4))) (local.get $y))
            (local.set $w (i32.add (local.get $w) (i32.const 1)))))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $wd)))
    (local.set $chainLen (local.get $w))
    ;; forward run extension + merge (with the diagonal-aware skip: an anchor
    ;; already inside the last run on the same diagonal adds nothing).
    (local.set $nRuns (i32.const 0))
    (local.set $r (i32.const 0))
    (block $rxDone
      (loop $rx
        (br_if $rxDone (i32.ge_u (local.get $r) (local.get $chainLen)))
        (local.set $x (i32.load (i32.add (i32.const 0x70C0000) (i32.mul (local.get $r) (i32.const 8)))))
        (local.set $y (i32.load (i32.add (i32.const 0x70C0000) (i32.add (i32.mul (local.get $r) (i32.const 8)) (i32.const 4)))))
        (if (i32.gt_u (local.get $nRuns) (i32.const 0))
          (then
            (local.set $la0 (i32.load (i32.add (i32.const 0x7140000) (i32.mul (i32.sub (local.get $nRuns) (i32.const 1)) (i32.const 12)))))
            (local.set $lb0 (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.sub (local.get $nRuns) (i32.const 1)) (i32.const 12)) (i32.const 4)))))
            (local.set $llen (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.sub (local.get $nRuns) (i32.const 1)) (i32.const 12)) (i32.const 8)))))))
        ;; skip when on the last run's diagonal and inside its span
        (if (i32.and (i32.gt_u (local.get $nRuns) (i32.const 0))
              (i32.and
                (i32.eq (i32.sub (local.get $x) (local.get $y)) (i32.sub (local.get $la0) (local.get $lb0)))
                (i32.and
                  (i32.lt_u (local.get $x) (i32.add (local.get $la0) (local.get $llen)))
                  (i32.lt_u (local.get $y) (i32.add (local.get $lb0) (local.get $llen))))))
          (then
            (local.set $r (i32.add (local.get $r) (i32.const 1)))
            (br $rx)))
        (local.set $a1 (i32.add (local.get $x) (i32.const 1)))
        (local.set $b1 (i32.add (local.get $y) (i32.const 1)))
        (block $exDone
          (loop $ex
            (br_if $exDone (i32.or (i32.ge_u (local.get $a1) (local.get $n)) (i32.ge_u (local.get $b1) (local.get $m))))
            (br_if $exDone (i32.ne
              (i32.load (i32.add (local.get $a) (i32.mul (local.get $a1) (i32.const 4))))
              (i32.load (i32.add (local.get $b) (i32.mul (local.get $b1) (i32.const 4))))))
            (local.set $a1 (i32.add (local.get $a1) (i32.const 1)))
            (local.set $b1 (i32.add (local.get $b1) (i32.const 1)))
            (br $ex)))
        (local.set $len (i32.sub (local.get $a1) (local.get $x)))
        ;; merge with the last run when the rectangle overlaps
        (if (i32.and (i32.gt_u (local.get $nRuns) (i32.const 0))
              (i32.and
                (i32.le_u (local.get $x) (i32.add (local.get $la0) (local.get $llen)))
                (i32.le_u (local.get $y) (i32.add (local.get $lb0) (local.get $llen)))))
          (then
            (local.set $na1 (local.get $a1))
            (if (i32.gt_u (i32.add (local.get $la0) (local.get $llen)) (local.get $a1))
              (then (local.set $na1 (i32.add (local.get $la0) (local.get $llen)))))
            (local.set $nb1 (local.get $b1))
            (if (i32.gt_u (i32.add (local.get $lb0) (local.get $llen)) (local.get $b1))
              (then (local.set $nb1 (i32.add (local.get $lb0) (local.get $llen)))))
            (if (i32.eq (i32.sub (local.get $na1) (local.get $la0)) (i32.sub (local.get $nb1) (local.get $lb0)))
              (then
                (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.sub (local.get $nRuns) (i32.const 1)) (i32.const 12)) (i32.const 8)))
                  (i32.sub (local.get $na1) (local.get $la0))))
              (else
                (if (i32.ge_u (local.get $nRuns) (i32.const 16384)) (then (return (i32.const -2))))
                (i32.store (i32.add (i32.const 0x7140000) (i32.mul (local.get $nRuns) (i32.const 12))) (local.get $x))
                (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $nRuns) (i32.const 12)) (i32.const 4))) (local.get $y))
                (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $nRuns) (i32.const 12)) (i32.const 8))) (local.get $len))
                (local.set $nRuns (i32.add (local.get $nRuns) (i32.const 1))))))
          (else
            (if (i32.ge_u (local.get $nRuns) (i32.const 16384)) (then (return (i32.const -2))))
            (i32.store (i32.add (i32.const 0x7140000) (i32.mul (local.get $nRuns) (i32.const 12))) (local.get $x))
            (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $nRuns) (i32.const 12)) (i32.const 4))) (local.get $y))
            (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $nRuns) (i32.const 12)) (i32.const 8))) (local.get $len))
            (local.set $nRuns (i32.add (local.get $nRuns) (i32.const 1)))))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $rx)))
    ;; monotonicity filter: drop a run overlapping the previous run in A or B
    (local.set $w (i32.const 0))
    (local.set $r (i32.const 0))
    (block $moDone
      (loop $mo
        (br_if $moDone (i32.ge_u (local.get $r) (local.get $nRuns)))
        (local.set $x (i32.load (i32.add (i32.const 0x7140000) (i32.mul (local.get $r) (i32.const 12)))))
        (local.set $y (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 4)))))
        (local.set $len (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 8)))))
        (if (i32.gt_u (local.get $w) (i32.const 0))
          (then
            (local.set $la0 (i32.load (i32.add (i32.const 0x7140000) (i32.mul (i32.sub (local.get $w) (i32.const 1)) (i32.const 12)))))
            (local.set $lb0 (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.sub (local.get $w) (i32.const 1)) (i32.const 12)) (i32.const 4)))))
            (local.set $llen (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.sub (local.get $w) (i32.const 1)) (i32.const 12)) (i32.const 8)))))))
        (if (i32.and (i32.gt_u (local.get $w) (i32.const 0))
              (i32.or
                (i32.lt_u (local.get $x) (i32.add (local.get $la0) (local.get $llen)))
                (i32.lt_u (local.get $y) (i32.add (local.get $lb0) (local.get $llen)))))
          (then)
          (else
            (i32.store (i32.add (i32.const 0x7140000) (i32.mul (local.get $w) (i32.const 12))) (local.get $x))
            (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $w) (i32.const 12)) (i32.const 4))) (local.get $y))
            (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $w) (i32.const 12)) (i32.const 8))) (local.get $len))
            (local.set $w (i32.add (local.get $w) (i32.const 1)))))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $mo)))
    (local.set $nRuns (local.get $w))
    ;; Pareto drop pass: a run is harmful when the merged gap Myers is
    ;; strictly cheaper than the split alignment, or equally cheap but with
    ;; a DIFFERENT alignment. Costs come from $myersCost (no trace); full
    ;; run lists are built only on an exact-cost tie. After a drop the scan
    ;; steps back one run (only neighbours' gaps changed) instead of
    ;; restarting from the top. The left gap's coordinates + cost are
    ;; carried forward in $cA0/$cN/$cB0/$cM + $leftValid, and its RUN LIST
    ;; too (copied from the previous right gap into slot 0x22D0000, count
    ;; in $lRcCarried) — the tie branch reuses it instead of recomputing
    ;; the left gap's Myers every run.
    (local.set $r (i32.const 0))
    (local.set $leftValid (i32.const 0))
    (block $paretoDone
      (loop $pareto
        (br_if $paretoDone (i32.ge_u (local.get $r) (local.get $nRuns)))
        (local.set $x (i32.load (i32.add (i32.const 0x7140000) (i32.mul (local.get $r) (i32.const 12)))))
        (local.set $y (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 4)))))
        (local.set $len (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 8)))))
        ;; prevEnd (peA,peB) / nextStart (nsA,nsB)
        (if (i32.eqz (local.get $r))
          (then (local.set $peA (i32.const 0)) (local.set $peB (i32.const 0)))
          (else
            (local.set $peA (i32.add (i32.load (i32.add (i32.const 0x7140000) (i32.mul (i32.sub (local.get $r) (i32.const 1)) (i32.const 12)))) (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.sub (local.get $r) (i32.const 1)) (i32.const 12)) (i32.const 8))))))
            (local.set $peB (i32.add (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.sub (local.get $r) (i32.const 1)) (i32.const 12)) (i32.const 4)))) (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.sub (local.get $r) (i32.const 1)) (i32.const 12)) (i32.const 8))))))))
        (if (i32.eq (i32.add (local.get $r) (i32.const 1)) (local.get $nRuns))
          (then (local.set $nsA (local.get $n)) (local.set $nsB (local.get $m)))
          (else
            (local.set $nsA (i32.load (i32.add (i32.const 0x7140000) (i32.mul (i32.add (local.get $r) (i32.const 1)) (i32.const 12)))))
            (local.set $nsB (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.add (local.get $r) (i32.const 1)) (i32.const 12)) (i32.const 4)))))))
        ;; left cost: fresh at scan start / after a drop, else carried
        (if (i32.eqz (local.get $leftValid))
          (then
            (local.set $cA0 (local.get $peA)) (local.set $cN (i32.sub (local.get $x) (local.get $peA)))
            (local.set $cB0 (local.get $peB)) (local.set $cM (i32.sub (local.get $y) (local.get $peB)))
            (local.set $lCost (call $myersCost
              (i32.add (local.get $a) (i32.mul (local.get $peA) (i32.const 4))) (i32.sub (local.get $x) (local.get $peA))
              (i32.add (local.get $b) (i32.mul (local.get $peB) (i32.const 4))) (i32.sub (local.get $y) (local.get $peB)))))
          (else (local.set $lCost (local.get $lCost))))
        (local.set $rCost (call $myersCost
          (i32.add (local.get $a) (i32.mul (i32.add (local.get $x) (local.get $len)) (i32.const 4))) (i32.sub (local.get $nsA) (i32.add (local.get $x) (local.get $len)))
          (i32.add (local.get $b) (i32.mul (i32.add (local.get $y) (local.get $len)) (i32.const 4))) (i32.sub (local.get $nsB) (i32.add (local.get $y) (local.get $len)))))
        (local.set $mCost (call $myersCost
          (i32.add (local.get $a) (i32.mul (local.get $peA) (i32.const 4))) (i32.sub (local.get $nsA) (local.get $peA))
          (i32.add (local.get $b) (i32.mul (local.get $peB) (i32.const 4))) (i32.sub (local.get $nsB) (local.get $peB))))
        (local.set $drop (i32.const 0))
        (if (i32.lt_u (local.get $mCost) (i32.add (local.get $lCost) (local.get $rCost)))
          (then (local.set $drop (i32.const 1)))
          (else
            (if (i32.eq (local.get $mCost) (i32.add (local.get $lCost) (local.get $rCost)))
              (then
                ;; tie: build the full run lists and compare alignments.
                ;; The left gap's runs are CARRIED from the previous run's
                ;; right gap (same rectangle, deterministic algorithm) when
                ;; leftValid — skip its gapRuns call (saves ~1/3 of Pareto).
                (if (i32.eqz (local.get $leftValid))
                  (then
                    (local.set $lRc (call $gapRuns
                      (i32.add (local.get $a) (i32.mul (local.get $cA0) (i32.const 4))) (local.get $cN)
                      (i32.add (local.get $b) (i32.mul (local.get $cB0) (i32.const 4))) (local.get $cM)
                      (i32.const 0x22D0000))))
                  (else (local.set $lRc (local.get $lRcCarried))))
                (local.set $rRc (call $gapRuns
                  (i32.add (local.get $a) (i32.mul (i32.add (local.get $x) (local.get $len)) (i32.const 4))) (i32.sub (local.get $nsA) (i32.add (local.get $x) (local.get $len)))
                  (i32.add (local.get $b) (i32.mul (i32.add (local.get $y) (local.get $len)) (i32.const 4))) (i32.sub (local.get $nsB) (i32.add (local.get $y) (local.get $len)))
                  (i32.const 0x22D2000)))
                (local.set $mRc (call $gapRuns
                  (i32.add (local.get $a) (i32.mul (local.get $peA) (i32.const 4))) (i32.sub (local.get $nsA) (local.get $peA))
                  (i32.add (local.get $b) (i32.mul (local.get $peB) (i32.const 4))) (i32.sub (local.get $nsB) (local.get $peB))
                  (i32.const 0x22D4000)))
                (if (i32.or (i32.or (i32.lt_s (local.get $lRc) (i32.const 0)) (i32.lt_s (local.get $rRc) (i32.const 0))) (i32.lt_s (local.get $mRc) (i32.const 0)))
                  (then (return (i32.const -2))))
                (local.set $sRc (call $splitRuns (i32.const 0x22D0000) (local.get $lRc) (local.get $len) (i32.const 0x22D2000) (local.get $rRc) (i32.const 0x22D6000)))
                (if (i32.eqz (call $runsEq (i32.const 0x22D4000) (local.get $mRc) (i32.const 0x22D6000) (local.get $sRc)))
                  (then (local.set $drop (i32.const 1))))))))
        (if (local.get $drop)
          (then
            ;; delete run r: shift runs r+1..nRuns-1 down by 12 bytes
            (local.set $gi (local.get $r))
            (block $shDone
              (loop $sh
                (br_if $shDone (i32.ge_u (i32.add (local.get $gi) (i32.const 1)) (local.get $nRuns)))
                (i32.store (i32.add (i32.const 0x7140000) (i32.mul (local.get $gi) (i32.const 12))) (i32.load (i32.add (i32.const 0x7140000) (i32.mul (i32.add (local.get $gi) (i32.const 1)) (i32.const 12)))))
                (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $gi) (i32.const 12)) (i32.const 4))) (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.add (local.get $gi) (i32.const 1)) (i32.const 12)) (i32.const 4)))))
                (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $gi) (i32.const 12)) (i32.const 8))) (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (i32.add (local.get $gi) (i32.const 1)) (i32.const 12)) (i32.const 8)))))
                (local.set $gi (i32.add (local.get $gi) (i32.const 1)))
                (br $sh)))
            (local.set $nRuns (i32.sub (local.get $nRuns) (i32.const 1)))
            (if (i32.gt_u (local.get $r) (i32.const 0)) (then (local.set $r (i32.sub (local.get $r) (i32.const 1)))))
            (local.set $leftValid (i32.const 0))
            (br $pareto)))
        ;; no drop: carry this right gap forward as the next left gap
        ;; (coordinates + cost + RUN LIST: copy the right gap's runs from
        ;; 0x22D2000 into the left slot 0x22D0000 — the tie branch computed
        ;; them this iteration, and mCost<=lCost+rCost means every non-drop
        ;; iteration is a tie, so $rRc is always set here).
        (local.set $cA0 (i32.add (local.get $x) (local.get $len))) (local.set $cN (i32.sub (local.get $nsA) (i32.add (local.get $x) (local.get $len))))
        (local.set $cB0 (i32.add (local.get $y) (local.get $len))) (local.set $cM (i32.sub (local.get $nsB) (i32.add (local.get $y) (local.get $len))))
        (local.set $lCost (local.get $rCost))
        (memory.copy (i32.const 0x22D0000) (i32.const 0x22D2000) (i32.mul (local.get $rRc) (i32.const 8)))
        (local.set $lRcCarried (local.get $rRc))
        (local.set $leftValid (i32.const 1))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $pareto)))
    ;; final assembly: gap Myers between runs + keeps, into $runs
    (local.set $outRc (i32.const 0))
    (local.set $pa (i32.const 0)) (local.set $pb (i32.const 0))
    (local.set $r (i32.const 0))
    (block $asDone
      (loop $as
        (br_if $asDone (i32.ge_u (local.get $r) (local.get $nRuns)))
        (local.set $x (i32.load (i32.add (i32.const 0x7140000) (i32.mul (local.get $r) (i32.const 12)))))
        (local.set $y (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 4)))))
        (local.set $len (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 8)))))
        (local.set $grc (call $gapRuns
          (i32.add (local.get $a) (i32.mul (local.get $pa) (i32.const 4))) (i32.sub (local.get $x) (local.get $pa))
          (i32.add (local.get $b) (i32.mul (local.get $pb) (i32.const 4))) (i32.sub (local.get $y) (local.get $pb))
          (i32.const 0x22B0000)))
        (if (i32.lt_s (local.get $grc) (i32.const 0)) (then (return (i32.const -2))))
        (local.set $gi (i32.const 0))
        (block $cpDone
          (loop $cp
            (br_if $cpDone (i32.ge_u (local.get $gi) (local.get $grc)))
            (local.set $outRc (call $appendRun (local.get $runs) (local.get $outRc)
              (i32.load (i32.add (i32.const 0x22B0000) (i32.mul (local.get $gi) (i32.const 8))))
              (i32.load (i32.add (i32.const 0x22B0000) (i32.add (i32.mul (local.get $gi) (i32.const 8)) (i32.const 4))))))
            (local.set $gi (i32.add (local.get $gi) (i32.const 1)))
            (br $cp)))
        (local.set $outRc (call $appendRun (local.get $runs) (local.get $outRc) (i32.const 0) (local.get $len)))
        (local.set $pa (i32.add (local.get $x) (local.get $len)))
        (local.set $pb (i32.add (local.get $y) (local.get $len)))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $as)))
    ;; tail gap (pa,pb) -> (n,m)
    (local.set $grc (call $gapRuns
      (i32.add (local.get $a) (i32.mul (local.get $pa) (i32.const 4))) (i32.sub (local.get $n) (local.get $pa))
      (i32.add (local.get $b) (i32.mul (local.get $pb) (i32.const 4))) (i32.sub (local.get $m) (local.get $pb))
      (i32.const 0x22B0000)))
    (if (i32.lt_s (local.get $grc) (i32.const 0)) (then (return (i32.const -2))))
    (local.set $gi (i32.const 0))
    (block $cp2Done
      (loop $cp2
        (br_if $cp2Done (i32.ge_u (local.get $gi) (local.get $grc)))
        (local.set $outRc (call $appendRun (local.get $runs) (local.get $outRc)
          (i32.load (i32.add (i32.const 0x22B0000) (i32.mul (local.get $gi) (i32.const 8))))
          (i32.load (i32.add (i32.const 0x22B0000) (i32.add (i32.mul (local.get $gi) (i32.const 8)) (i32.const 4))))))
        (local.set $gi (i32.add (local.get $gi) (i32.const 1)))
        (br $cp2)))
    (local.get $outRc))

  ;; Emit one patch line: op byte, then the line's raw JSON-escaped bytes verbatim,
  ;; then (bare line only) the escaped "\n%\n". Returns new out pointer.
  ;; Line table entries are 8 bytes: +0 start, +4 len with bit31 = newline-terminated.
  (func $emitLine (param $out i32) (param $op i32) (param $tab i32) (param $idx i32) (result i32)
    (local $base i32) (local $start i32) (local $lenFlag i32) (local $len i32) (local $o i32)
    (local.set $base (i32.add (local.get $tab) (i32.mul (local.get $idx) (i32.const 8))))
    (local.set $start (i32.load (local.get $base)))
    (local.set $lenFlag (i32.load (i32.add (local.get $base) (i32.const 4))))
    (local.set $len (i32.and (local.get $lenFlag) (i32.const 0x7fffffff)))
    (i32.store8 (local.get $out) (local.get $op))
    (local.set $o (call $copy (i32.add (local.get $out) (i32.const 1)) (local.get $start) (local.get $len)))
    (if (i32.eqz (i32.and (local.get $lenFlag) (i32.const 0x80000000)))
      (then
        (i32.store8 (local.get $o) (i32.const 0x5c)) (i32.store8 (i32.add (local.get $o) (i32.const 1)) (i32.const 0x6e))
        (i32.store8 (i32.add (local.get $o) (i32.const 2)) (i32.const 0x25))
        (i32.store8 (i32.add (local.get $o) (i32.const 3)) (i32.const 0x5c)) (i32.store8 (i32.add (local.get $o) (i32.const 4)) (i32.const 0x6e))
        (local.set $o (i32.add (local.get $o) (i32.const 5)))))
    (local.get $o))

  ;; Render the patch for full runs into out (JSON-escaped bytes, no surrounding quotes).
  ;; Returns new out pointer.
  (func $render (param $out i32) (param $runs i32) (param $rc i32) (param $nA i32) (param $nB i32) (result i32)
    (local $o i32) (local $p i32) (local $deleted i32) (local $inserted i32)
    (local $i i32) (local $kind i32) (local $cnt i32)
    (local $nCh i32) (local $co i32) (local $cp i32) (local $cd i32) (local $ci i32)
    (local $hunks i32) (local $hi i32) (local $hj i32)
    (local $firstO i32) (local $firstP i32) (local $lastO i32) (local $lastD i32) (local $lastP i32) (local $lastI i32)
    (local $oldStart i32) (local $newStart i32) (local $after i32) (local $oldEnd i32) (local $newEnd i32)
    (local $at i32) (local $c i32) (local $cc i32) (local $t i32)
    (local.set $o (i32.const 0)) (local.set $p (i32.const 0))
    (local.set $deleted (i32.const 0)) (local.set $inserted (i32.const 0)) (local.set $nCh (i32.const 0))
    ;; pass 1: build changes (16 B each at 0x22D0000: o, p, dels, ins)
    (local.set $i (i32.const 0))
    (block $p1done
      (loop $p1
        (br_if $p1done (i32.ge_u (local.get $i) (local.get $rc)))
        (local.set $kind (i32.load (i32.add (local.get $runs) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $cnt (i32.load (i32.add (local.get $runs) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (if (i32.eq (local.get $kind) (i32.const 0))
          (then
            (local.set $o (i32.add (local.get $o) (local.get $cnt)))
            (local.set $p (i32.add (local.get $p) (local.get $cnt))))
          (else
            (local.set $cc (i32.const 1))
            (if (i32.gt_u (local.get $nCh) (i32.const 0))
              (then
                (local.set $t (i32.mul (i32.sub (local.get $nCh) (i32.const 1)) (i32.const 16)))
                (if (i32.and
                      (i32.eq (i32.add (i32.load (i32.add (i32.const 0x22D0000) (local.get $t))) (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 8))))) (local.get $o))
                      (i32.eq (i32.add (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 4)))) (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 12))))) (local.get $p)))
                  (then (local.set $cc (i32.const 0))))))
            (if (i32.eq (local.get $cc) (i32.const 1))
              (then
                (local.set $t (i32.mul (local.get $nCh) (i32.const 16)))
                (i32.store (i32.add (i32.const 0x22D0000) (local.get $t)) (local.get $o))
                (i32.store (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 4))) (local.get $p))
                (i32.store (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 8))) (i32.const 0))
                (i32.store (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 12))) (i32.const 0))
                (local.set $nCh (i32.add (local.get $nCh) (i32.const 1)))))
            (if (i32.eq (local.get $kind) (i32.const 1))
              (then
                (i32.store
                  (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 8)))
                  (i32.add (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 8)))) (local.get $cnt)))
                (local.set $o (i32.add (local.get $o) (local.get $cnt)))
                (local.set $deleted (i32.add (local.get $deleted) (local.get $cnt))))
              (else
                (i32.store
                  (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 12)))
                  (i32.add (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 12)))) (local.get $cnt)))
                (local.set $p (i32.add (local.get $p) (local.get $cnt)))
                (local.set $inserted (i32.add (local.get $inserted) (local.get $cnt)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $p1)))
    ;; count hunks: new hunk when gap between change runs > 6 kept lines
    (local.set $hunks (i32.const 0))
    (local.set $i (i32.const 0))
    (block $hcdone
      (loop $hc
        (br_if $hcdone (i32.ge_u (local.get $i) (local.get $nCh)))
        (if (i32.eq (local.get $i) (i32.const 0))
          (then (local.set $hunks (i32.const 1)))
          (else
            (local.set $t (i32.mul (i32.sub (local.get $i) (i32.const 1)) (i32.const 16)))
            (local.set $co (i32.load (i32.add (i32.const 0x22D0000) (i32.mul (local.get $i) (i32.const 16)))))
            (if (i32.gt_u (i32.sub (local.get $co) (i32.add (i32.load (i32.add (i32.const 0x22D0000) (local.get $t))) (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 8)))))) (i32.const 6))
              (then (local.set $hunks (i32.add (local.get $hunks) (i32.const 1)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $hc)))
    ;; header line
    (local.set $o (local.get $out))
    (local.set $o (call $copy (local.get $o) (i32.const 0x6EF0000) (i32.const 19)))
    (local.set $o (call $writeU32 (local.get $o) (local.get $nA)))
    (local.set $o (call $copy (local.get $o) (i32.const 0x6EF0020) (i32.const 5)))
    (local.set $o (call $writeU32 (local.get $o) (local.get $nB)))
    (local.set $o (call $copy (local.get $o) (i32.const 0x6EF0030) (i32.const 7)))
    (local.set $o (call $writeU32 (local.get $o) (local.get $hunks)))
    (local.set $o (call $copy (local.get $o) (i32.const 0x6EF0040) (i32.const 9)))
    (local.set $o (call $writeU32 (local.get $o) (local.get $deleted)))
    (local.set $o (call $copy (local.get $o) (i32.const 0x6EF0050) (i32.const 10)))
    (local.set $o (call $writeU32 (local.get $o) (local.get $inserted)))
    (i32.store8 (local.get $o) (i32.const 0x5c)) (i32.store8 (i32.add (local.get $o) (i32.const 1)) (i32.const 0x6e))
    (local.set $o (i32.add (local.get $o) (i32.const 2)))
    ;; hunks: walk changes, grouping gap <= 6
    (local.set $hi (i32.const 0))
    (block $hdone
      (loop $hl
        (br_if $hdone (i32.ge_u (local.get $hi) (local.get $nCh)))
        (local.set $hj (i32.add (local.get $hi) (i32.const 1)))
        (block $hjdone
          (loop $hjl
            (br_if $hjdone (i32.ge_u (local.get $hj) (local.get $nCh)))
            (local.set $t (i32.mul (i32.sub (local.get $hj) (i32.const 1)) (i32.const 16)))
            (local.set $co (i32.load (i32.add (i32.const 0x22D0000) (i32.mul (local.get $hj) (i32.const 16)))))
            (br_if $hjdone (i32.gt_u (i32.sub (local.get $co) (i32.add (i32.load (i32.add (i32.const 0x22D0000) (local.get $t))) (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 8)))))) (i32.const 6)))
            (local.set $hj (i32.add (local.get $hj) (i32.const 1)))
            (br $hjl)))
        (local.set $t (i32.mul (local.get $hi) (i32.const 16)))
        (local.set $firstO (i32.load (i32.add (i32.const 0x22D0000) (local.get $t))))
        (local.set $firstP (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 4)))))
        (local.set $t (i32.mul (i32.sub (local.get $hj) (i32.const 1)) (i32.const 16)))
        (local.set $lastO (i32.load (i32.add (i32.const 0x22D0000) (local.get $t))))
        (local.set $lastD (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 8)))))
        (local.set $lastP (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 4)))))
        (local.set $lastI (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 12)))))
        (local.set $oldStart (if (result i32) (i32.ge_u (local.get $firstO) (i32.const 3)) (then (i32.sub (local.get $firstO) (i32.const 3))) (else (i32.const 0))))
        (local.set $newStart (i32.sub (local.get $firstP) (i32.sub (local.get $firstO) (local.get $oldStart))))
        (local.set $after (if (result i32) (i32.le_u (i32.const 3) (i32.sub (local.get $nA) (i32.add (local.get $lastO) (local.get $lastD)))) (then (i32.const 3)) (else (i32.sub (local.get $nA) (i32.add (local.get $lastO) (local.get $lastD))))))
        (local.set $oldEnd (i32.add (i32.add (local.get $lastO) (local.get $lastD)) (local.get $after)))
        (local.set $newEnd (i32.add (i32.add (local.get $lastP) (local.get $lastI)) (local.get $after)))
        ;; "@ os ol ns nl\n"
        (local.set $o (call $copy (local.get $o) (i32.const 0x6EF0060) (i32.const 2)))
        (local.set $o (call $writeU32 (local.get $o) (i32.add (local.get $oldStart) (i32.const 1))))
        (i32.store8 (local.get $o) (i32.const 0x20)) (local.set $o (i32.add (local.get $o) (i32.const 1)))
        (local.set $o (call $writeU32 (local.get $o) (i32.sub (local.get $oldEnd) (local.get $oldStart))))
        (i32.store8 (local.get $o) (i32.const 0x20)) (local.set $o (i32.add (local.get $o) (i32.const 1)))
        (local.set $o (call $writeU32 (local.get $o) (i32.add (local.get $newStart) (i32.const 1))))
        (i32.store8 (local.get $o) (i32.const 0x20)) (local.set $o (i32.add (local.get $o) (i32.const 1)))
        (local.set $o (call $writeU32 (local.get $o) (i32.sub (local.get $newEnd) (local.get $newStart))))
        (i32.store8 (local.get $o) (i32.const 0x5c)) (i32.store8 (i32.add (local.get $o) (i32.const 1)) (i32.const 0x6e))
        (local.set $o (i32.add (local.get $o) (i32.const 2)))
        ;; lines of the hunk
        (local.set $at (local.get $oldStart))
        (local.set $c (local.get $hi))
        (block $cdone
          (loop $cl
            (br_if $cdone (i32.ge_u (local.get $c) (local.get $hj)))
            (local.set $t (i32.mul (local.get $c) (i32.const 16)))
            (local.set $co (i32.load (i32.add (i32.const 0x22D0000) (local.get $t))))
            (local.set $cp (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 4)))))
            (local.set $cd (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 8)))))
            (local.set $ci (i32.load (i32.add (i32.const 0x22D0000) (i32.add (local.get $t) (i32.const 12)))))
            (block $kdone
              (loop $kl2
                (br_if $kdone (i32.ge_u (local.get $at) (local.get $co)))
                (local.set $o (call $emitLine (local.get $o) (i32.const 0x3d) (i32.const 0x2010000) (local.get $at)))
                (local.set $at (i32.add (local.get $at) (i32.const 1)))
                (br $kl2)))
            (local.set $cc (i32.const 0))
            (block $ddone
              (loop $dl2
                (br_if $ddone (i32.ge_u (local.get $cc) (local.get $cd)))
                (local.set $o (call $emitLine (local.get $o) (i32.const 0x2d) (i32.const 0x2010000) (i32.add (local.get $co) (local.get $cc))))
                (local.set $cc (i32.add (local.get $cc) (i32.const 1)))
                (br $dl2)))
            (local.set $cc (i32.const 0))
            (block $idone
              (loop $il2
                (br_if $idone (i32.ge_u (local.get $cc) (local.get $ci)))
                (local.set $o (call $emitLine (local.get $o) (i32.const 0x2b) (i32.const 0x2090000) (i32.add (local.get $cp) (local.get $cc))))
                (local.set $cc (i32.add (local.get $cc) (i32.const 1)))
                (br $il2)))
            (local.set $at (i32.add (local.get $co) (local.get $cd)))
            (local.set $c (i32.add (local.get $c) (i32.const 1)))
            (br $cl)))
        (block $tkdone
          (loop $tkl
            (br_if $tkdone (i32.ge_u (local.get $at) (local.get $oldEnd)))
            (local.set $o (call $emitLine (local.get $o) (i32.const 0x3d) (i32.const 0x2010000) (local.get $at)))
            (local.set $at (i32.add (local.get $at) (i32.const 1)))
            (br $tkl)))
        (local.set $hi (local.get $hj))
        (br $hl)))
    (local.get $o))

  ;; Diff one case (raw JSON-escaped ranges) and append its JSON string (no quotes) to out.
  ;; Returns new out pointer, or a negative error.
  ;; Note: $splitIntern stashes the running nextId at 0x2001000; read it
  ;; after each call (A shares its table with B).
  (func $diffCase (param $oS i32) (param $oE i32) (param $nS i32) (param $nE i32) (param $out i32) (result i32)
    (local $nA i32) (local $nB i32) (local $nextId i32)
    (local $prefix i32) (local $suffix i32) (local $midN i32) (local $midM i32)
    (local $rc i32) (local $i i32) (local $cnt i32)
    (local.set $nA (call $splitIntern (local.get $oS) (local.get $oE) (i32.const 0x2010000) (i32.const 0x2110000) (i32.const 1) (i32.const 0)))
    (if (i32.lt_s (local.get $nA) (i32.const 0)) (then (return (local.get $nA))))
    (local.set $nextId (i32.load (i32.const 0x2001000)))
    (local.set $nB (call $splitIntern (local.get $nS) (local.get $nE) (i32.const 0x2090000) (i32.const 0x2150000) (i32.const 0) (local.get $nextId)))
    (if (i32.lt_s (local.get $nB) (i32.const 0)) (then (return (local.get $nB))))
    (local.set $nextId (i32.load (i32.const 0x2001000)))
    ;; common prefix then suffix on ids
    (local.set $prefix (i32.const 0))
    (block $pfx
      (loop $pl
        (br_if $pfx (i32.or (i32.ge_u (local.get $prefix) (local.get $nA)) (i32.ge_u (local.get $prefix) (local.get $nB))))
        (br_if $pfx (i32.ne (i32.load (i32.add (i32.const 0x2110000) (i32.mul (local.get $prefix) (i32.const 4)))) (i32.load (i32.add (i32.const 0x2150000) (i32.mul (local.get $prefix) (i32.const 4))))))
        (local.set $prefix (i32.add (local.get $prefix) (i32.const 1)))
        (br $pl)))
    (local.set $suffix (i32.const 0))
    (block $sfx
      (loop $sl
        (br_if $sfx (i32.or (i32.ge_u (local.get $suffix) (i32.sub (local.get $nA) (local.get $prefix))) (i32.ge_u (local.get $suffix) (i32.sub (local.get $nB) (local.get $prefix)))))
        (br_if $sfx (i32.ne (i32.load (i32.add (i32.const 0x2110000) (i32.mul (i32.sub (i32.sub (local.get $nA) (i32.const 1)) (local.get $suffix)) (i32.const 4)))) (i32.load (i32.add (i32.const 0x2150000) (i32.mul (i32.sub (i32.sub (local.get $nB) (i32.const 1)) (local.get $suffix)) (i32.const 4))))))
        (local.set $suffix (i32.add (local.get $suffix) (i32.const 1)))
        (br $sl)))
    (local.set $midN (i32.sub (i32.sub (local.get $nA) (local.get $prefix)) (local.get $suffix)))
    (local.set $midM (i32.sub (i32.sub (local.get $nB) (local.get $prefix)) (local.get $suffix)))
    ;; middle runs at 0x2290000
    (if (i32.and (i32.eqz (local.get $midN)) (i32.eqz (local.get $midM)))
      (then (local.set $rc (i32.const 0)))
      (else
        (if (i32.eqz (local.get $midN))
          (then
            (i32.store (i32.const 0x2290000) (i32.const 2))
            (i32.store (i32.const 0x2290004) (local.get $midM))
            (local.set $rc (i32.const 1)))
          (else
            (if (i32.eqz (local.get $midM))
              (then
                (i32.store (i32.const 0x2290000) (i32.const 1))
                (i32.store (i32.const 0x2290004) (local.get $midN))
                (local.set $rc (i32.const 1)))
              (else
                ;; v4: anchor path first; -2 means "cannot handle", fall back to full Myers.
                (local.set $rc (call $anchorDiff
                  (i32.add (i32.const 0x2110000) (i32.mul (local.get $prefix) (i32.const 4))) (local.get $midN)
                  (i32.add (i32.const 0x2150000) (i32.mul (local.get $prefix) (i32.const 4))) (local.get $midM)
                  (local.get $nextId)
                  (i32.const 0x2290000)))
                (if (i32.eq (local.get $rc) (i32.const -2))
                  (then
                    (local.set $rc (call $myers
                      (i32.add (i32.const 0x2110000) (i32.mul (local.get $prefix) (i32.const 4))) (local.get $midN)
                      (i32.add (i32.const 0x2150000) (i32.mul (local.get $prefix) (i32.const 4))) (local.get $midM)
                      (i32.const 0x2290000)))
                    (if (i32.lt_s (local.get $rc) (i32.const 0)) (then (return (local.get $rc))))))
                (if (i32.lt_s (local.get $rc) (i32.const 0)) (then (return (local.get $rc))))))))))
    ;; full runs at 0x22B0000: [keep prefix] + mid + [keep suffix]
    (local.set $cnt (i32.const 0))
    (if (i32.gt_u (local.get $prefix) (i32.const 0))
      (then
        (i32.store (i32.const 0x22B0000) (i32.const 0))
        (i32.store (i32.const 0x22B0004) (local.get $prefix))
        (local.set $cnt (i32.const 1))))
    (local.set $i (i32.const 0))
    (block $mcdone
      (loop $mc
        (br_if $mcdone (i32.ge_u (local.get $i) (local.get $rc)))
        (i32.store (i32.add (i32.const 0x22B0000) (i32.mul (local.get $cnt) (i32.const 8))) (i32.load (i32.add (i32.const 0x2290000) (i32.mul (local.get $i) (i32.const 8)))))
        (i32.store (i32.add (i32.const 0x22B0000) (i32.add (i32.mul (local.get $cnt) (i32.const 8)) (i32.const 4))) (i32.load (i32.add (i32.const 0x2290000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (local.set $cnt (i32.add (local.get $cnt) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $mc)))
    (if (i32.gt_u (local.get $suffix) (i32.const 0))
      (then
        (i32.store (i32.add (i32.const 0x22B0000) (i32.mul (local.get $cnt) (i32.const 8))) (i32.const 0))
        (i32.store (i32.add (i32.const 0x22B0000) (i32.add (i32.mul (local.get $cnt) (i32.const 8)) (i32.const 4))) (local.get $suffix))
        (local.set $cnt (i32.add (local.get $cnt) (i32.const 1)))))
    (call $render (local.get $out) (i32.const 0x22B0000) (local.get $cnt) (local.get $nA) (local.get $nB)))

  ;; Batch: params at paramsPtr: u32 nCases, then per case oS,oE,nS,nE.
  ;; Writes answers.json bytes at outPtr. Returns byte length, or a negative error.
  (func (export "runAll") (param $inPtr i32) (param $inLen i32) (param $paramsPtr i32) (param $nCases i32) (param $outPtr i32) (result i32)
    (local $out i32) (local $c i32) (local $base i32) (local $oS i32) (local $oE i32) (local $nS i32) (local $nE i32) (local $no i32)
    (if (i32.gt_u (local.get $inLen) (i32.const 33554432)) (then (return (i32.const -1))))
    (local.set $out (local.get $outPtr))
    (i32.store8 (local.get $out) (i32.const 0x5b)) ;; '['
    (local.set $out (i32.add (local.get $out) (i32.const 1)))
    (local.set $c (i32.const 0))
    (block $cdone
      (loop $cl
        (br_if $cdone (i32.ge_u (local.get $c) (local.get $nCases)))
        (if (i32.gt_u (local.get $c) (i32.const 0))
          (then (i32.store8 (local.get $out) (i32.const 0x2c)) (local.set $out (i32.add (local.get $out) (i32.const 1)))))
        (i32.store8 (local.get $out) (i32.const 0x22)) ;; '"'
        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        (local.set $base (i32.add (local.get $paramsPtr) (i32.add (i32.const 4) (i32.mul (local.get $c) (i32.const 16)))))
        (local.set $oS (i32.load (local.get $base)))
        (local.set $oE (i32.load (i32.add (local.get $base) (i32.const 4))))
        (local.set $nS (i32.load (i32.add (local.get $base) (i32.const 8))))
        (local.set $nE (i32.load (i32.add (local.get $base) (i32.const 12))))
        (local.set $no (call $diffCase (local.get $oS) (local.get $oE) (local.get $nS) (local.get $nE) (local.get $out)))
        (if (i32.lt_s (local.get $no) (i32.const 0)) (then (return (local.get $no))))
        (local.set $out (local.get $no))
        (i32.store8 (local.get $out) (i32.const 0x22)) ;; '"'
        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        (local.set $c (i32.add (local.get $c) (i32.const 1)))
        (br $cl)))
    (i32.store8 (local.get $out) (i32.const 0x5d)) ;; ']'
    (local.set $out (i32.add (local.get $out) (i32.const 1)))
    (i32.sub (local.get $out) (local.get $outPtr)))
)
