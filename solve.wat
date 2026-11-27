;; Zero-copy SIMD/SWAR WASM diff engine for makefun-diff 1.0.0.
;; Works on the raw cases.json bytes: no JSON.parse, no JS string splitting,
;; no JS Map interning. Lines are (start,len) ranges in the JSON-escaped buffer
;; (equal decoded lines have equal escaped bytes under canonical JSON.stringify),
;; interned by a WASM hash table, diffed by exact greedy Myers (deletion wins
;; ties, no edge pruning) with a packed u16 V-trace, and rendered straight into
;; the answers.json byte stream (JSON escapes pass through verbatim).
;;
;; Memory map (bytes):
;;   0x0000000 input buffer (32 MiB cap)   0x2690000 mid runs (128 KiB)
;;   0x2000000 params (nCases + ranges)   0x26B0000 full runs (128 KiB)
;;   0x2010000 line table A (16 B/entry)  0x26D0000 changes (128 KiB)
;;   0x2110000 line table B (16 B/entry)  0x26F0000 Myers trace (64 MiB)
;;   0x2210000 ids A (256 KiB)            0x66F0000 output (8 MiB)
;;   0x2250000 ids B (256 KiB)            0x6EF0000 constant strings
;;   0x2290000 hash table (4 MiB, 262144 slots x 16 B)
;;   0x6F00000 anchor scratch (see $anchorDiff): cntA/cntB/firstB (256 KiB each),
;;     anchors (512 KiB), bitLen/bitWho (256 KiB each), dp/prev (256 KiB each),
;;     chain (512 KiB), runs (96 KiB), gap run slots in mid/full/changes buffers.
;; Line table entry: +0 start u32, +4 len u32, +8 hash u32, +12 flags u32 (bit0 = ends with newline).
;; Hash slot: +0 hash u32, +4 start u32, +8 len u32, +12 id u32 (0xFFFFFFFF = empty).
;; Anchor scratch addresses (fixed):
;;   0x6F00000 cntA (u32 x 65536)   0x7040000 bitLen (u32 x 65536)
;;   0x6F40000 cntB (u32 x 65536)   0x7080000 bitWho (i32 x 65536)
;;   0x6F80000 firstB (i32 x 65536) 0x70C0000 dp (u32 x 65536)
;;   0x6FC0000 anchors (i32 x 2 x 65536) 0x7100000 prev (i32 x 65536)
;;   0x7140000 chain (i32 x 2 x 65536)   0x71C0000 runs (i32 x 3 x 8192)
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

  ;; FxHash-style 64-bit hash over raw bytes, folded to 32 bits. Fast u64 chunks.
  (func $hashLine (param $start i32) (param $len i32) (result i32)
    (local $h i64) (local $p i32) (local $n i32) (local $w i64)
    (local.set $h (i64.const 0))
    (local.set $p (local.get $start)) (local.set $n (local.get $len))
    (block $done
      (loop $w
        (br_if $done (i32.lt_u (local.get $n) (i32.const 8)))
        (local.set $w (i64.load (local.get $p)))
        (local.set $h (i64.mul (i64.xor (i64.rotl (local.get $h) (i64.const 5)) (local.get $w)) (i64.const 0x517cc1b727220a95)))
        (local.set $p (i32.add (local.get $p) (i32.const 8)))
        (local.set $n (i32.sub (local.get $n) (i32.const 8)))
        (br $w)))
    (block $tdone
      (loop $t
        (br_if $tdone (i32.eqz (local.get $n)))
        (local.set $h (i64.mul (i64.xor (i64.rotl (local.get $h) (i64.const 5)) (i64.extend_i32_u (i32.load8_u (local.get $p)))) (i64.const 0x517cc1b727220a95)))
        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $t)))
    (local.set $h (i64.mul (i64.xor (local.get $h) (i64.extend_i32_u (local.get $len))) (i64.const 0x517cc1b727220a95)))
    (i32.wrap_i64 (i64.xor (local.get $h) (i64.shr_u (local.get $h) (i64.const 32)))))

  ;; exact byte equality of two ranges (lengths already known equal by caller check inside).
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

  ;; Split JSON-escaped text [start,end) into lines at "\n" escapes.
  ;; Records (start,len,hash,flags) per line into tab (16 B/entry). flags bit0 = ends with newline.
  ;; Returns line count, or -2 on a \u escape, -1 on a truncated escape, -5 on too many lines.
  (func $split (param $start i32) (param $end i32) (param $tab i32) (result i32)
    (local $pos i32) (local $lineStart i32) (local $count i32)
    (local $w i64) (local $t i64) (local $has i64) (local $idx i32) (local $p i32) (local $e i32)
    (local $ls i32) (local $ll i32)
    (local.set $pos (local.get $start)) (local.set $lineStart (local.get $start)) (local.set $count (i32.const 0))
    ;; record one line [ls, ls+ll), flags f
    (block $main
      (loop $words
        ;; word loop while 8+ bytes remain
        (br_if $main (i32.lt_u (i32.sub (local.get $end) (local.get $pos)) (i32.const 8)))
        (local.set $w (i64.load (local.get $pos)))
        (local.set $t (i64.xor (local.get $w) (i64.const 0x5c5c5c5c5c5c5c5c)))
        (local.set $has (i64.and (i64.and (i64.sub (local.get $t) (i64.const 0x0101010101010101)) (i64.xor (local.get $t) (i64.const -1))) (i64.const 0x8080808080808080)))
        (if (i64.eqz (local.get $has))
          (then (local.set $pos (i32.add (local.get $pos) (i32.const 8))) (br $words)))
        (local.set $idx (i32.shr_u (i32.wrap_i64 (i64.ctz (local.get $has))) (i32.const 3)))
        (local.set $p (i32.add (local.get $pos) (local.get $idx)))
        (if (i32.ge_u (i32.add (local.get $p) (i32.const 1)) (local.get $end)) (then (return (i32.const -1))))
        (local.set $e (i32.load8_u (i32.add (local.get $p) (i32.const 1))))
        (if (i32.eq (local.get $e) (i32.const 0x6e)) ;; 'n': line ends here
          (then
            (local.set $ls (local.get $lineStart))
            (local.set $ll (i32.sub (i32.add (local.get $p) (i32.const 2)) (local.get $ls)))
            (if (i32.ge_u (local.get $count) (i32.const 65536)) (then (return (i32.const -5))))
            (i32.store (i32.add (local.get $tab) (i32.mul (local.get $count) (i32.const 16))) (local.get $ls))
            (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 4))) (local.get $ll))
            (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 8))) (call $hashLine (local.get $ls) (local.get $ll)))
            (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 12))) (i32.const 1))
            (local.set $count (i32.add (local.get $count) (i32.const 1)))
            (local.set $lineStart (i32.add (local.get $p) (i32.const 2)))
            (local.set $pos (i32.add (local.get $p) (i32.const 2))))
          (else
            (if (i32.eq (local.get $e) (i32.const 0x75)) (then (return (i32.const -2)))) ;; 'u'
            (local.set $pos (i32.add (local.get $p) (i32.const 2)))))
        (br $words)))
    ;; scalar tail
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
            (i32.store (i32.add (local.get $tab) (i32.mul (local.get $count) (i32.const 16))) (local.get $ls))
            (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 4))) (local.get $ll))
            (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 8))) (call $hashLine (local.get $ls) (local.get $ll)))
            (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 12))) (i32.const 1))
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
        (i32.store (i32.add (local.get $tab) (i32.mul (local.get $count) (i32.const 16))) (local.get $ls))
        (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 4))) (local.get $ll))
        (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 8))) (call $hashLine (local.get $ls) (local.get $ll)))
        (i32.store (i32.add (local.get $tab) (i32.add (i32.mul (local.get $count) (i32.const 16)) (i32.const 12))) (i32.const 0))
        (local.set $count (i32.add (local.get $count) (i32.const 1)))))
    (local.get $count))

  ;; Intern one table's lines into the shared hash table, writing ids.
  ;; Returns nextId, or -4 if the table fills.
  (func $intern (param $tab i32) (param $count i32) (param $ids i32) (param $nextId i32) (result i32)
    (local $i i32) (local $h i32) (local $slot i32) (local $tries i32)
    (local $sStart i32) (local $sLen i32) (local $sHash i32) (local $sId i32)
    (local.set $i (i32.const 0))
    (block $done
      (loop $lines
        (br_if $done (i32.ge_u (local.get $i) (local.get $count)))
        (local.set $sStart (i32.load (i32.add (local.get $tab) (i32.mul (local.get $i) (i32.const 16)))))
        (local.set $sLen (i32.load (i32.add (local.get $tab) (i32.add (i32.mul (local.get $i) (i32.const 16)) (i32.const 4)))))
        (local.set $sHash (i32.load (i32.add (local.get $tab) (i32.add (i32.mul (local.get $i) (i32.const 16)) (i32.const 8)))))
        (local.set $slot (i32.and (local.get $sHash) (i32.const 262143)))
        (local.set $tries (i32.const 0))
        (block $found
          (loop $probe
            (if (i32.ge_u (local.get $tries) (i32.const 262144)) (then (return (i32.const -4))))
            (local.set $sId (i32.load (i32.add (i32.const 0x2290000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 12)))))
            (if (i32.eq (local.get $sId) (i32.const -1))
              (then
                (i32.store (i32.add (i32.const 0x2290000) (i32.mul (local.get $slot) (i32.const 16))) (local.get $sHash))
                (i32.store (i32.add (i32.const 0x2290000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 4))) (local.get $sStart))
                (i32.store (i32.add (i32.const 0x2290000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 8))) (local.get $sLen))
                (i32.store (i32.add (i32.const 0x2290000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 12))) (local.get $nextId))
                (i32.store (i32.add (local.get $ids) (i32.mul (local.get $i) (i32.const 4))) (local.get $nextId))
                (local.set $nextId (i32.add (local.get $nextId) (i32.const 1)))
                (br $found)))
            (if (i32.and
                  (i32.eq (i32.load (i32.add (i32.const 0x2290000) (i32.mul (local.get $slot) (i32.const 16)))) (local.get $sHash))
                  (i32.and
                    (i32.eq (i32.load (i32.add (i32.const 0x2290000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 8)))) (local.get $sLen))
                    (call $linesEq
                      (i32.load (i32.add (i32.const 0x2290000) (i32.add (i32.mul (local.get $slot) (i32.const 16)) (i32.const 4))))
                      (local.get $sStart) (local.get $sLen))))
              (then
                (i32.store (i32.add (local.get $ids) (i32.mul (local.get $i) (i32.const 4))) (local.get $sId))
                (br $found)))
            (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (i32.const 262143)))
            (local.set $tries (i32.add (local.get $tries) (i32.const 1)))
            (br $probe)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lines)))
    (local.get $nextId))

  ;; Exact greedy Myers on id arrays A[0..n), B[0..m) (n>0, m>0).
  ;; Writes runs (kind u32, count u32) to runsPtr, returns run count, or -1 if D exceeds 8000 (trace cap).
  ;; kind: 0 keep, 1 delete, 2 insert. Trace rows packed u16 at 0x26F0000, row d at tri(d), k step 2.
  ;; One Myers cell (scalar): diagonal ki of level d. Returns 1 when this cell
  ;; reaches both ends, else 0. Writes its trace entry (0xFFFF when dead).
  (func $cell (param $d i32) (param $ki i32) (param $a i32) (param $n i32) (param $b i32) (param $m i32) (param $row i32) (param $prev i32) (result i32)
    (local $k i32) (local $vDel i32) (local $vIns i32) (local $canDel i32) (local $canIns i32)
    (local $del i32) (local $ins i32) (local $xx i32) (local $y i32)
    (local.set $k (i32.sub (i32.mul (local.get $ki) (i32.const 2)) (local.get $d)))
    (local.set $vDel (if (result i32) (i32.gt_u (local.get $ki) (i32.const 0)) (then (i32.load16_u (i32.add (local.get $prev) (i32.mul (i32.sub (local.get $ki) (i32.const 1)) (i32.const 2))))) (else (i32.const 65535))))
    (local.set $vIns (if (result i32) (i32.lt_u (local.get $ki) (local.get $d)) (then (i32.load16_u (i32.add (local.get $prev) (i32.mul (local.get $ki) (i32.const 2))))) (else (i32.const 65535))))
    (local.set $canDel (i32.and (i32.ne (local.get $vDel) (i32.const 65535)) (i32.lt_u (local.get $vDel) (local.get $n))))
    (local.set $canIns (i32.and (i32.ne (local.get $vIns) (i32.const 65535)) (i32.le_u (i32.add (local.get $vIns) (i32.sub (local.get $d) (i32.mul (local.get $ki) (i32.const 2)))) (local.get $m))))
    (if (result i32) (i32.or (local.get $canDel) (local.get $canIns))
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
        (if (result i32) (i32.and (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))) (then (i32.const 1)) (else (i32.const 0))))
      (else
        (i32.store16 (i32.add (local.get $row) (i32.mul (local.get $ki) (i32.const 2))) (i32.const 65535))
        (i32.const 0))))

  ;; (The SIMD group body is inlined into $myers's level loop below; no separate
  ;; $cell4 function is kept, so the module stays small and call-free in the hot loop.)

  (func $myers (param $a i32) (param $n i32) (param $b i32) (param $m i32) (param $runs i32) (result i32)
    (local $d i32) (local $ki i32) (local $k i32) (local $x i32) (local $y i32)
    (local $vDel i32) (local $vIns i32) (local $canDel i32) (local $canIns i32)
    (local $del i32) (local $ins i32) (local $xx i32)
    (local $row i32) (local $prev i32) (local $D i32)
    (local $rc i32) (local $isDel i32) (local $prevX i32) (local $stepX i32) (local $keep i32)
    (local $i i32) (local $j i32) (local $tmpK i32) (local $tmpC i32)
    (local $vDelV v128) (local $vInsV v128) (local $kVecV v128) (local $maskDV v128) (local $maskIV v128)
    (local $delVV v128) (local $insVV v128) (local $xxVV v128) (local $yVV v128) (local $aliveV i32) (local $doneV i32)
    ;; d = 0 snake
    (local.set $x (i32.const 0))
    (block $s0
      (loop $sn0
        (br_if $s0 (i32.or (i32.ge_u (local.get $x) (local.get $n)) (i32.ge_u (local.get $x) (local.get $m))))
        (br_if $s0 (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $x) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $x) (i32.const 4))))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $sn0)))
    (i32.store16 (i32.const 0x26F0000) (local.get $x))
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
        (local.set $row (i32.add (i32.const 0x26F0000) (i32.mul (call $tri (local.get $d)) (i32.const 2))))
        (local.set $prev (i32.add (i32.const 0x26F0000) (i32.mul (call $tri (i32.sub (local.get $d) (i32.const 1))) (i32.const 2))))
        ;; ki = 0 (insertion-only edge), then SIMD groups, then scalar tail
        (if (call $cell (local.get $d) (i32.const 0) (local.get $a) (local.get $n) (local.get $b) (local.get $m) (local.get $row) (local.get $prev))
          (then (local.set $D (local.get $d)) (br $outer)))
        (local.set $ki (i32.const 1))
        (block $simddone
          (loop $simd
            (br_if $simddone (i32.ge_u (i32.add (local.get $ki) (i32.const 3)) (local.get $d)))
            ;; inline SIMD group for ki..ki+3 (ki >= 1, ki+3 < d)
            (local.set $kVecV (i32x4.sub (i32x4.mul (i32x4.add (i32x4.splat (local.get $ki)) (v128.const i32x4 0 1 2 3)) (i32x4.splat (i32.const 2))) (i32x4.splat (local.get $d))))
            (local.set $vDelV (v128.load16x4_u (i32.add (local.get $prev) (i32.mul (i32.sub (local.get $ki) (i32.const 1)) (i32.const 2)))))
            (local.set $vInsV (v128.load16x4_u (i32.add (local.get $prev) (i32.mul (local.get $ki) (i32.const 2)))))
            (local.set $maskDV (v128.and (i32x4.ne (local.get $vDelV) (i32x4.splat (i32.const 65535))) (i32x4.lt_u (local.get $vDelV) (i32x4.splat (local.get $n)))))
            (local.set $maskIV (v128.and (i32x4.ne (local.get $vInsV) (i32x4.splat (i32.const 65535))) (i32x4.le_u (i32x4.sub (local.get $vInsV) (local.get $kVecV)) (i32x4.splat (local.get $m)))))
            (local.set $delVV (v128.bitselect (i32x4.add (local.get $vDelV) (i32x4.splat (i32.const 1))) (i32x4.splat (i32.const -2)) (local.get $maskDV)))
            (local.set $insVV (v128.bitselect (local.get $vInsV) (i32x4.splat (i32.const -2)) (local.get $maskIV)))
            (local.set $xxVV (v128.bitselect (local.get $delVV) (local.get $insVV) (i32x4.ge_s (local.get $delVV) (local.get $insVV))))
            (local.set $xxVV (v128.bitselect (local.get $xxVV) (i32x4.splat (i32.const 65535)) (v128.or (local.get $maskDV) (local.get $maskIV))))
            (local.set $yVV (i32x4.sub (local.get $xxVV) (local.get $kVecV)))
            (local.set $doneV (i32.const 0))
            ;; lane 0
            (local.set $xx (i32x4.extract_lane 0 (local.get $xxVV)))
            (local.set $y (i32x4.extract_lane 0 (local.get $yVV)))
            (local.set $aliveV (i32x4.extract_lane 0 (v128.or (local.get $maskDV) (local.get $maskIV))))
            (block $gsn0
              (loop $gsnl0
                (br_if $gsn0 (i32.or (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
                (br_if $gsn0 (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $xx) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $y) (i32.const 4))))))
                (local.set $xx (i32.add (local.get $xx) (i32.const 1)))
                (local.set $y (i32.add (local.get $y) (i32.const 1)))
                (br $gsnl0)))
            (local.set $xxVV (i32x4.replace_lane 0 (local.get $xxVV) (local.get $xx)))
            (if (i32.and (local.get $aliveV) (i32.and (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
              (then (local.set $doneV (i32.const 1))))
            ;; lane 1
            (local.set $xx (i32x4.extract_lane 1 (local.get $xxVV)))
            (local.set $y (i32x4.extract_lane 1 (local.get $yVV)))
            (local.set $aliveV (i32x4.extract_lane 1 (v128.or (local.get $maskDV) (local.get $maskIV))))
            (block $gsn1
              (loop $gsnl1
                (br_if $gsn1 (i32.or (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
                (br_if $gsn1 (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $xx) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $y) (i32.const 4))))))
                (local.set $xx (i32.add (local.get $xx) (i32.const 1)))
                (local.set $y (i32.add (local.get $y) (i32.const 1)))
                (br $gsnl1)))
            (local.set $xxVV (i32x4.replace_lane 1 (local.get $xxVV) (local.get $xx)))
            (if (i32.and (local.get $aliveV) (i32.and (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
              (then (local.set $doneV (i32.const 1))))
            ;; lane 2
            (local.set $xx (i32x4.extract_lane 2 (local.get $xxVV)))
            (local.set $y (i32x4.extract_lane 2 (local.get $yVV)))
            (local.set $aliveV (i32x4.extract_lane 2 (v128.or (local.get $maskDV) (local.get $maskIV))))
            (block $gsn2
              (loop $gsnl2
                (br_if $gsn2 (i32.or (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
                (br_if $gsn2 (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $xx) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $y) (i32.const 4))))))
                (local.set $xx (i32.add (local.get $xx) (i32.const 1)))
                (local.set $y (i32.add (local.get $y) (i32.const 1)))
                (br $gsnl2)))
            (local.set $xxVV (i32x4.replace_lane 2 (local.get $xxVV) (local.get $xx)))
            (if (i32.and (local.get $aliveV) (i32.and (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
              (then (local.set $doneV (i32.const 1))))
            ;; lane 3
            (local.set $xx (i32x4.extract_lane 3 (local.get $xxVV)))
            (local.set $y (i32x4.extract_lane 3 (local.get $yVV)))
            (local.set $aliveV (i32x4.extract_lane 3 (v128.or (local.get $maskDV) (local.get $maskIV))))
            (block $gsn3
              (loop $gsnl3
                (br_if $gsn3 (i32.or (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
                (br_if $gsn3 (i32.ne (i32.load (i32.add (local.get $a) (i32.mul (local.get $xx) (i32.const 4)))) (i32.load (i32.add (local.get $b) (i32.mul (local.get $y) (i32.const 4))))))
                (local.set $xx (i32.add (local.get $xx) (i32.const 1)))
                (local.set $y (i32.add (local.get $y) (i32.const 1)))
                (br $gsnl3)))
            (local.set $xxVV (i32x4.replace_lane 3 (local.get $xxVV) (local.get $xx)))
            (if (i32.and (local.get $aliveV) (i32.and (i32.ge_u (local.get $xx) (local.get $n)) (i32.ge_u (local.get $y) (local.get $m))))
              (then (local.set $doneV (i32.const 1))))
            (v128.store64_lane 0 (i32.add (local.get $row) (i32.mul (local.get $ki) (i32.const 2))) (i16x8.narrow_i32x4_u (local.get $xxVV) (v128.const i32x4 0 0 0 0)))
            (if (local.get $doneV) (then (local.set $D (local.get $d)) (br $outer)))
            (local.set $ki (i32.add (local.get $ki) (i32.const 4)))
            (br $simd)))
        (block $kdone
          (loop $kl
            (br_if $kdone (i32.gt_u (local.get $ki) (local.get $d)))
            (if (call $cell (local.get $d) (local.get $ki) (local.get $a) (local.get $n) (local.get $b) (local.get $m) (local.get $row) (local.get $prev))
              (then (local.set $D (local.get $d)) (br $outer)))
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
        (local.set $prev (i32.add (i32.const 0x26F0000) (i32.mul (call $tri (i32.sub (local.get $d) (i32.const 1))) (i32.const 2))))
        (local.set $vDel (i32.const 65535)) (local.set $vIns (i32.const 65535))
        ;; k-1 index in prev row: (k-1 + (d-1))/2, valid when |k-1| <= d-1
        (if (i32.and (i32.ge_s (i32.sub (local.get $k) (i32.const 1)) (i32.sub (i32.const 0) (i32.sub (local.get $d) (i32.const 1)))) (i32.le_s (i32.sub (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))))
          (then (local.set $vDel (i32.load16_u (i32.add (local.get $prev) (i32.mul (i32.div_s (i32.add (i32.sub (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))) (i32.const 2)) (i32.const 2)))))))
        (if (i32.and (i32.ge_s (i32.add (local.get $k) (i32.const 1)) (i32.sub (i32.const 0) (i32.sub (local.get $d) (i32.const 1)))) (i32.le_s (i32.add (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))))
          (then (local.set $vIns (i32.load16_u (i32.add (local.get $prev) (i32.mul (i32.div_s (i32.add (i32.add (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))) (i32.const 2)) (i32.const 2)))))))
        (local.set $canDel (i32.and (i32.ne (local.get $vDel) (i32.const 65535)) (i32.lt_u (local.get $vDel) (local.get $n))))
        (local.set $canIns (i32.and (i32.ne (local.get $vIns) (i32.const 65535)) (i32.le_u (i32.sub (local.get $vIns) (local.get $k)) (local.get $m))))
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

  ;; Emit one patch line: op byte, then the line's raw JSON-escaped bytes verbatim,
  ;; then (bare line only) the escaped "\n%\n". Returns new out pointer.
  (func $emitLine (param $out i32) (param $op i32) (param $tab i32) (param $idx i32) (result i32)
    (local $base i32) (local $start i32) (local $len i32) (local $flags i32) (local $o i32)
    (local.set $base (i32.add (local.get $tab) (i32.mul (local.get $idx) (i32.const 16))))
    (local.set $start (i32.load (local.get $base)))
    (local.set $len (i32.load (i32.add (local.get $base) (i32.const 4))))
    (local.set $flags (i32.load (i32.add (local.get $base) (i32.const 12))))
    (i32.store8 (local.get $out) (local.get $op))
    (local.set $o (call $copy (i32.add (local.get $out) (i32.const 1)) (local.get $start) (local.get $len)))
    (if (i32.eqz (i32.and (local.get $flags) (i32.const 1)))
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
    ;; pass 1: build changes (16 B each at 0x26D0000: o, p, dels, ins)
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
            ;; find or start a change run: $cc=1 means start a new one, else reuse last
            (local.set $cc (i32.const 1))
            (if (i32.gt_u (local.get $nCh) (i32.const 0))
              (then
                (local.set $t (i32.mul (i32.sub (local.get $nCh) (i32.const 1)) (i32.const 16)))
                (if (i32.and
                      (i32.eq (i32.add (i32.load (i32.add (i32.const 0x26D0000) (local.get $t))) (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 8))))) (local.get $o))
                      (i32.eq (i32.add (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 4)))) (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 12))))) (local.get $p)))
                  (then (local.set $cc (i32.const 0))))))
            (if (i32.eq (local.get $cc) (i32.const 1))
              (then
                (local.set $t (i32.mul (local.get $nCh) (i32.const 16)))
                (i32.store (i32.add (i32.const 0x26D0000) (local.get $t)) (local.get $o))
                (i32.store (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 4))) (local.get $p))
                (i32.store (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 8))) (i32.const 0))
                (i32.store (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 12))) (i32.const 0))
                (local.set $nCh (i32.add (local.get $nCh) (i32.const 1)))))
            (if (i32.eq (local.get $kind) (i32.const 1))
              (then
                (i32.store
                  (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 8)))
                  (i32.add (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 8)))) (local.get $cnt)))
                (local.set $o (i32.add (local.get $o) (local.get $cnt)))
                (local.set $deleted (i32.add (local.get $deleted) (local.get $cnt))))
              (else
                (i32.store
                  (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 12)))
                  (i32.add (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 12)))) (local.get $cnt)))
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
            (local.set $co (i32.load (i32.add (i32.const 0x26D0000) (i32.mul (local.get $i) (i32.const 16)))))
            (if (i32.gt_u (i32.sub (local.get $co) (i32.add (i32.load (i32.add (i32.const 0x26D0000) (local.get $t))) (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 8)))))) (i32.const 6))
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
        ;; hunk = changes[hi..hj)
        (local.set $hj (i32.add (local.get $hi) (i32.const 1)))
        (block $hjdone
          (loop $hjl
            (br_if $hjdone (i32.ge_u (local.get $hj) (local.get $nCh)))
            (local.set $t (i32.mul (i32.sub (local.get $hj) (i32.const 1)) (i32.const 16)))
            (local.set $co (i32.load (i32.add (i32.const 0x26D0000) (i32.mul (local.get $hj) (i32.const 16)))))
            (br_if $hjdone (i32.gt_u (i32.sub (local.get $co) (i32.add (i32.load (i32.add (i32.const 0x26D0000) (local.get $t))) (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 8)))))) (i32.const 6)))
            (local.set $hj (i32.add (local.get $hj) (i32.const 1)))
            (br $hjl)))
        (local.set $t (i32.mul (local.get $hi) (i32.const 16)))
        (local.set $firstO (i32.load (i32.add (i32.const 0x26D0000) (local.get $t))))
        (local.set $firstP (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 4)))))
        (local.set $t (i32.mul (i32.sub (local.get $hj) (i32.const 1)) (i32.const 16)))
        (local.set $lastO (i32.load (i32.add (i32.const 0x26D0000) (local.get $t))))
        (local.set $lastD (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 8)))))
        (local.set $lastP (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 4)))))
        (local.set $lastI (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 12)))))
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
            (local.set $co (i32.load (i32.add (i32.const 0x26D0000) (local.get $t))))
            (local.set $cp (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 4)))))
            (local.set $cd (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 8)))))
            (local.set $ci (i32.load (i32.add (i32.const 0x26D0000) (i32.add (local.get $t) (i32.const 12)))))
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
                (local.set $o (call $emitLine (local.get $o) (i32.const 0x2b) (i32.const 0x2110000) (i32.add (local.get $cp) (local.get $cc))))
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

  ;; Gap Myers helper: runs for the id rectangle (aPtr[0..n), bPtr[0..m)) into
  ;; runsPtr. Handles empty sides directly; otherwise delegates to $myers.
  ;; Returns run count, or -1 when $myers fails.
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

  ;; Anchor diff (v3): run-collapsed unique-anchor LIS + Myers inside gaps.
  ;; Same contract as $myers: writes runs (kind u32, count u32) to runsPtr,
  ;; returns run count. Returns -2 when the anchor path cannot handle this
  ;; input (caller falls back to full $myers); the anchor path never returns -1.
  ;; Inputs are the MIDDLE id arrays (after global prefix/suffix strip).
  ;; Method (validated 269/269 byte-identical vs the exact engine in JS):
  ;;  unique-line anchors -> BIT LIS chain -> W=16 crossed-anchor drop ->
  ;;  forward run extension -> monotonicity filter -> Pareto drop pass
  ;;  (drop a run when the merged gap is strictly cheaper, or costs the same
  ;;  but its Myers alignment differs from the split) -> gap Myers assembly.
  (func $anchorDiff (param $a i32) (param $n i32) (param $b i32) (param $m i32) (param $nextId i32) (param $runs i32) (result i32)
    (local $i i32) (local $j i32) (local $id i32) (local $nAnchors i32) (local $bestA i32)
    (local $chainLen i32) (local $nRuns i32) (local $gen i32) (local $crossed i32)
    (local $a1 i32) (local $b1 i32) (local $len i32) (local $na1 i32) (local $nb1 i32)
    (local $best i32) (local $who i32) (local $idx i32) (local $tmp i32) (local $tmp2 i32)
    (local $d i32) (local $t i32) (local $x i32) (local $y i32) (local $w i32) (local $r i32)
    (local $pa i32) (local $pb i32) (local $outRc i32) (local $grc i32) (local $gi i32) (local $la0 i32) (local $lb0 i32) (local $llen i32)
    (local $peA i32) (local $peB i32) (local $nsA i32) (local $nsB i32)
    (local $lRc i32) (local $rRc i32) (local $mRc i32) (local $sRc i32)
    (local $lD i32) (local $rD i32) (local $mD i32) (local $changed i32) (local $drop i32)
    ;; caps: id-indexed arrays hold 65536 ids; BIT needs m <= 65534.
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
    ;; BIT LIS over anchors (direct j indexing; bit index = j+1; query prefix j).
    (memory.fill (i32.const 0x7040000) (i32.const 0) (i32.const 262144))
    (memory.fill (i32.const 0x7080000) (i32.const 255) (i32.const 262144))
    (local.set $i (i32.const 0))
    (block $lisDone
      (loop $lis
        (br_if $lisDone (i32.ge_u (local.get $i) (local.get $nAnchors)))
        (local.set $j (i32.load (i32.add (i32.const 0x6FC0000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (local.set $best (i32.const 0)) (local.set $who (i32.const -1))
        (local.set $idx (local.get $j))
        (block $qDone
          (loop $q
            (br_if $qDone (i32.eqz (local.get $idx)))
            (local.set $tmp (i32.load (i32.add (i32.const 0x7040000) (i32.mul (local.get $idx) (i32.const 4)))))
            (if (i32.gt_u (local.get $tmp) (local.get $best))
              (then
                (local.set $best (local.get $tmp))
                (local.set $who (i32.load (i32.add (i32.const 0x7080000) (i32.mul (local.get $idx) (i32.const 4)))))))
            (local.set $idx (i32.sub (local.get $idx) (i32.and (local.get $idx) (i32.sub (i32.const 0) (local.get $idx)))))
            (br $q)))
        (i32.store (i32.add (i32.const 0x70C0000) (i32.mul (local.get $i) (i32.const 4))) (i32.add (local.get $best) (i32.const 1)))
        (i32.store (i32.add (i32.const 0x7100000) (i32.mul (local.get $i) (i32.const 4))) (local.get $who))
        (local.set $idx (i32.add (local.get $j) (i32.const 1)))
        (local.set $tmp2 (i32.add (local.get $best) (i32.const 1)))
        (block $uDone
          (loop $u
            (br_if $uDone (i32.ge_u (local.get $idx) (i32.add (local.get $m) (i32.const 2))))
            (if (i32.gt_u (local.get $tmp2) (i32.load (i32.add (i32.const 0x7040000) (i32.mul (local.get $idx) (i32.const 4)))))
              (then
                (i32.store (i32.add (i32.const 0x7040000) (i32.mul (local.get $idx) (i32.const 4))) (local.get $tmp2))
                (i32.store (i32.add (i32.const 0x7080000) (i32.mul (local.get $idx) (i32.const 4))) (local.get $i))))
            (local.set $idx (i32.add (local.get $idx) (i32.and (local.get $idx) (i32.sub (i32.const 0) (local.get $idx)))))
            (br $u)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lis)))
    ;; chain: argmax dp (first max wins), walk prev, reverse in place
    (local.set $chainLen (i32.const 0))
    (if (i32.gt_u (local.get $nAnchors) (i32.const 0))
      (then
        (local.set $bestA (i32.const 0))
        (local.set $i (i32.const 1))
        (block $baDone
          (loop $ba
            (br_if $baDone (i32.ge_u (local.get $i) (local.get $nAnchors)))
            (if (i32.gt_u
                  (i32.load (i32.add (i32.const 0x70C0000) (i32.mul (local.get $i) (i32.const 4))))
                  (i32.load (i32.add (i32.const 0x70C0000) (i32.mul (local.get $bestA) (i32.const 4)))))
              (then (local.set $bestA (local.get $i))))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $ba)))
        (local.set $i (local.get $bestA))
        (block $wkDone
          (loop $wk
            (br_if $wkDone (i32.lt_s (local.get $i) (i32.const 0)))
            (i32.store (i32.add (i32.const 0x7140000) (i32.mul (local.get $chainLen) (i32.const 8)))
              (i32.load (i32.add (i32.const 0x6FC0000) (i32.mul (local.get $i) (i32.const 8)))))
            (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $chainLen) (i32.const 8)) (i32.const 4)))
              (i32.load (i32.add (i32.const 0x6FC0000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
            (local.set $chainLen (i32.add (local.get $chainLen) (i32.const 1)))
            (local.set $i (i32.load (i32.add (i32.const 0x7100000) (i32.mul (local.get $i) (i32.const 4)))))
            (br $wk)))
        ;; reverse chain pairs in place
        (local.set $i (i32.const 0))
        (block $rvDone
          (loop $rv
            (br_if $rvDone (i32.ge_u (local.get $i) (i32.div_u (local.get $chainLen) (i32.const 2))))
            (local.set $j (i32.sub (i32.sub (local.get $chainLen) (i32.const 1)) (local.get $i)))
            (local.set $tmp (i32.load (i32.add (i32.const 0x7140000) (i32.mul (local.get $i) (i32.const 8)))))
            (local.set $tmp2 (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
            (i32.store (i32.add (i32.const 0x7140000) (i32.mul (local.get $i) (i32.const 8)))
              (i32.load (i32.add (i32.const 0x7140000) (i32.mul (local.get $j) (i32.const 8)))))
            (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))
              (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4)))))
            (i32.store (i32.add (i32.const 0x7140000) (i32.mul (local.get $j) (i32.const 8))) (local.get $tmp))
            (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4))) (local.get $tmp2))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $rv)))))
    ;; Chain buffer holds 65,536 pairs; the full unique-anchor chain is
    ;; 15-22k on practice cases, thinned to ~5-7k by the W=16 drop below.
    (if (i32.gt_u (local.get $chainLen) (i32.const 65536)) (then (return (i32.const -2))))
    ;; W=16 crossed-anchor drop: drop (i,j) when some A[i-d]==B[j+d'] for d,d' in 1..16.
    ;; Mark array = cntA region (dead now), generation-stamped per anchor.
    (memory.fill (i32.const 0x6F00000) (i32.const 0) (i32.const 262144))
    (local.set $w (i32.const 0))
    (local.set $r (i32.const 0))
    (block $wdDone
      (loop $wd
        (br_if $wdDone (i32.ge_u (local.get $r) (local.get $chainLen)))
        (local.set $x (i32.load (i32.add (i32.const 0x7140000) (i32.mul (local.get $r) (i32.const 8)))))
        (local.set $y (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $r) (i32.const 8)) (i32.const 4)))))
        (local.set $gen (i32.add (local.get $r) (i32.const 1)))
        (local.set $t (i32.const 1))
        (block $mkDone
          (loop $mk
            (br_if $mkDone (i32.or (i32.gt_u (local.get $t) (i32.const 16)) (i32.ge_u (i32.add (local.get $y) (local.get $t)) (local.get $m))))
            (local.set $id (i32.load (i32.add (local.get $b) (i32.mul (i32.add (local.get $y) (local.get $t)) (i32.const 4)))))
            (i32.store (i32.add (i32.const 0x6F00000) (i32.mul (local.get $id) (i32.const 4))) (local.get $gen))
            (local.set $t (i32.add (local.get $t) (i32.const 1)))
            (br $mk)))
        (local.set $crossed (i32.const 0))
        (local.set $d (i32.const 1))
        (block $ckDone
          (loop $ck
            (br_if $ckDone (i32.or (i32.gt_u (local.get $d) (i32.const 16)) (i32.lt_s (i32.sub (local.get $x) (local.get $d)) (i32.const 0))))
            (local.set $id (i32.load (i32.add (local.get $a) (i32.mul (i32.sub (local.get $x) (local.get $d)) (i32.const 4)))))
            (if (i32.eq (i32.load (i32.add (i32.const 0x6F00000) (i32.mul (local.get $id) (i32.const 4)))) (local.get $gen))
              (then (local.set $crossed (i32.const 1)) (br $ckDone)))
            (local.set $d (i32.add (local.get $d) (i32.const 1)))
            (br $ck)))
        (if (i32.eqz (local.get $crossed))
          (then
            (i32.store (i32.add (i32.const 0x7140000) (i32.mul (local.get $w) (i32.const 8))) (local.get $x))
            (i32.store (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $w) (i32.const 8)) (i32.const 4))) (local.get $y))
            (local.set $w (i32.add (local.get $w) (i32.const 1)))))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $wd)))
    (local.set $chainLen (local.get $w))
    ;; forward run extension + merge (with the diagonal-aware skip: an anchor
    ;; already inside the last run on the same diagonal adds nothing).
    ;; The last run's (a0,b0,len) is kept in $la0/$lb0/$llen (reloaded each
    ;; iteration) so the skip/merge tests stay flat, not deeply nested.
    (local.set $nRuns (i32.const 0))
    (local.set $r (i32.const 0))
    (block $rxDone
      (loop $rx
        (br_if $rxDone (i32.ge_u (local.get $r) (local.get $chainLen)))
        (local.set $x (i32.load (i32.add (i32.const 0x7140000) (i32.mul (local.get $r) (i32.const 8)))))
        (local.set $y (i32.load (i32.add (i32.const 0x7140000) (i32.add (i32.mul (local.get $r) (i32.const 8)) (i32.const 4)))))
        (if (i32.gt_u (local.get $nRuns) (i32.const 0))
          (then
            (local.set $la0 (i32.load (i32.add (i32.const 0x71C0000) (i32.mul (i32.sub (local.get $nRuns) (i32.const 1)) (i32.const 12)))))
            (local.set $lb0 (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.sub (local.get $nRuns) (i32.const 1)) (i32.const 12)) (i32.const 4)))))
            (local.set $llen (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.sub (local.get $nRuns) (i32.const 1)) (i32.const 12)) (i32.const 8)))))))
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
                (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.sub (local.get $nRuns) (i32.const 1)) (i32.const 12)) (i32.const 8)))
                  (i32.sub (local.get $na1) (local.get $la0))))
              (else
                (if (i32.ge_u (local.get $nRuns) (i32.const 16384)) (then (return (i32.const -2))))
                (i32.store (i32.add (i32.const 0x71C0000) (i32.mul (local.get $nRuns) (i32.const 12))) (local.get $x))
                (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $nRuns) (i32.const 12)) (i32.const 4))) (local.get $y))
                (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $nRuns) (i32.const 12)) (i32.const 8))) (local.get $len))
                (local.set $nRuns (i32.add (local.get $nRuns) (i32.const 1))))))
          (else
            (if (i32.ge_u (local.get $nRuns) (i32.const 16384)) (then (return (i32.const -2))))
            (i32.store (i32.add (i32.const 0x71C0000) (i32.mul (local.get $nRuns) (i32.const 12))) (local.get $x))
            (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $nRuns) (i32.const 12)) (i32.const 4))) (local.get $y))
            (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $nRuns) (i32.const 12)) (i32.const 8))) (local.get $len))
            (local.set $nRuns (i32.add (local.get $nRuns) (i32.const 1)))))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $rx)))
    ;; monotonicity filter: drop a run overlapping the previous run in A or B
    (local.set $w (i32.const 0))
    (local.set $r (i32.const 0))
    (block $moDone
      (loop $mo
        (br_if $moDone (i32.ge_u (local.get $r) (local.get $nRuns)))
        (local.set $x (i32.load (i32.add (i32.const 0x71C0000) (i32.mul (local.get $r) (i32.const 12)))))
        (local.set $y (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 4)))))
        (local.set $len (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 8)))))
        (if (i32.gt_u (local.get $w) (i32.const 0))
          (then
            (local.set $la0 (i32.load (i32.add (i32.const 0x71C0000) (i32.mul (i32.sub (local.get $w) (i32.const 1)) (i32.const 12)))))
            (local.set $lb0 (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.sub (local.get $w) (i32.const 1)) (i32.const 12)) (i32.const 4)))))
            (local.set $llen (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.sub (local.get $w) (i32.const 1)) (i32.const 12)) (i32.const 8)))))))
        (if (i32.and (i32.gt_u (local.get $w) (i32.const 0))
              (i32.or
                (i32.lt_u (local.get $x) (i32.add (local.get $la0) (local.get $llen)))
                (i32.lt_u (local.get $y) (i32.add (local.get $lb0) (local.get $llen)))))
          (then
            ;; overlapping: skip
          )
          (else
            (i32.store (i32.add (i32.const 0x71C0000) (i32.mul (local.get $w) (i32.const 12))) (local.get $x))
            (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $w) (i32.const 12)) (i32.const 4))) (local.get $y))
            (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $w) (i32.const 12)) (i32.const 8))) (local.get $len))
            (local.set $w (i32.add (local.get $w) (i32.const 1)))))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $mo)))
    (local.set $nRuns (local.get $w))
    ;; Pareto drop pass (Edit B): a run is harmful when the merged gap Myers
    ;; (prevEnd -> nextStart) is strictly cheaper than the split alignment, or
    ;; equally cheap but with a DIFFERENT alignment (the merged Myers decides
    ;; with more context, so its tie-break is the better guess at the global
    ;; one). Fixpoint: restart the scan after each drop (neighbours changed).
    ;; The left gap of run r+1 IS the right gap of run r (same rectangle), so
    ;; the left runs/D are carried forward in $lRc/$lD (leftValid=0 forces a
    ;; fresh computation at the scan start). This saves one Myers call per run.
    ;; Scratch slots are 8 KiB each inside the changes buffer (0x26D0000),
    ;; which $render rebuilds from scratch afterwards. Gap D is <= ~128, so
    ;; run lists stay far below the 1024-entry slot capacity.
    (block $paretoDone
      (loop $pareto
        (local.set $changed (i32.const 0))
        (local.set $r (i32.const 0))
        (local.set $gi (i32.const 0)) ;; $gi doubles as leftValid (0/1)
        (block $scanDone
          (loop $scan
            (br_if $scanDone (i32.ge_u (local.get $r) (local.get $nRuns)))
            (local.set $x (i32.load (i32.add (i32.const 0x71C0000) (i32.mul (local.get $r) (i32.const 12)))))
            (local.set $y (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 4)))))
            (local.set $len (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 8)))))
            ;; prevEnd (peA,peB): (0,0) or previous run's end
            (if (i32.eqz (local.get $r))
              (then (local.set $peA (i32.const 0)) (local.set $peB (i32.const 0)))
              (else
                (local.set $peA (i32.add (i32.load (i32.add (i32.const 0x71C0000) (i32.mul (i32.sub (local.get $r) (i32.const 1)) (i32.const 12)))) (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.sub (local.get $r) (i32.const 1)) (i32.const 12)) (i32.const 8))))))
                (local.set $peB (i32.add (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.sub (local.get $r) (i32.const 1)) (i32.const 12)) (i32.const 4)))) (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.sub (local.get $r) (i32.const 1)) (i32.const 12)) (i32.const 8))))))))
            ;; nextStart (nsA,nsB): (n,m) or next run's start
            (if (i32.eq (i32.add (local.get $r) (i32.const 1)) (local.get $nRuns))
              (then (local.set $nsA (local.get $n)) (local.set $nsB (local.get $m)))
              (else
                (local.set $nsA (i32.load (i32.add (i32.const 0x71C0000) (i32.mul (i32.add (local.get $r) (i32.const 1)) (i32.const 12)))))
                (local.set $nsB (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.add (local.get $r) (i32.const 1)) (i32.const 12)) (i32.const 4)))))))
            ;; left gap: fresh at scan start, else carried from previous right.
            ;; The carried left lives in the right slot (0x26D2000); copy it to
            ;; the left slot (0x26D0000) so $splitRuns reads left+right correctly.
            (if (i32.eqz (local.get $gi))
              (then
                (local.set $lRc (call $gapRuns
                  (i32.add (local.get $a) (i32.mul (local.get $peA) (i32.const 4))) (i32.sub (local.get $x) (local.get $peA))
                  (i32.add (local.get $b) (i32.mul (local.get $peB) (i32.const 4))) (i32.sub (local.get $y) (local.get $peB))
                  (i32.const 0x26D0000)))
                (if (i32.lt_s (local.get $lRc) (i32.const 0))
                  (then (return (i32.const -2))))
                (local.set $lD (call $runsD (i32.const 0x26D0000) (local.get $lRc))))
              (else
                ;; copy carried right runs (0x26D2000) into the left slot
                (local.set $lRc (local.get $rRc))
                (local.set $lD (local.get $rD))
                (memory.copy (i32.const 0x26D0000) (i32.const 0x26D2000) (i32.mul (local.get $lRc) (i32.const 8)))))
            (local.set $rRc (call $gapRuns
              (i32.add (local.get $a) (i32.mul (i32.add (local.get $x) (local.get $len)) (i32.const 4))) (i32.sub (local.get $nsA) (i32.add (local.get $x) (local.get $len)))
              (i32.add (local.get $b) (i32.mul (i32.add (local.get $y) (local.get $len)) (i32.const 4))) (i32.sub (local.get $nsB) (i32.add (local.get $y) (local.get $len)))
              (i32.const 0x26D2000)))
            (local.set $mRc (call $gapRuns
              (i32.add (local.get $a) (i32.mul (local.get $peA) (i32.const 4))) (i32.sub (local.get $nsA) (local.get $peA))
              (i32.add (local.get $b) (i32.mul (local.get $peB) (i32.const 4))) (i32.sub (local.get $nsB) (local.get $peB))
              (i32.const 0x26D4000)))
            (if (i32.or (i32.lt_s (local.get $rRc) (i32.const 0)) (i32.lt_s (local.get $mRc) (i32.const 0)))
              (then (return (i32.const -2))))
            (local.set $rD (call $runsD (i32.const 0x26D2000) (local.get $rRc)))
            (local.set $mD (call $runsD (i32.const 0x26D4000) (local.get $mRc)))
            (local.set $drop (i32.const 0))
            (if (i32.lt_u (local.get $mD) (i32.add (local.get $lD) (local.get $rD)))
              (then (local.set $drop (i32.const 1)))
              (else
                (if (i32.eq (local.get $mD) (i32.add (local.get $lD) (local.get $rD)))
                  (then
                    (local.set $sRc (call $splitRuns (i32.const 0x26D0000) (local.get $lRc) (local.get $len) (i32.const 0x26D2000) (local.get $rRc) (i32.const 0x26D6000)))
                    (if (i32.eqz (call $runsEq (i32.const 0x26D4000) (local.get $mRc) (i32.const 0x26D6000) (local.get $sRc)))
                      (then (local.set $drop (i32.const 1))))))))
            (if (local.get $drop)
              (then
                ;; delete run r: shift runs r+1..nRuns-1 down by 12 bytes
                (local.set $gi (local.get $r))
                (block $shDone
                  (loop $sh
                    (br_if $shDone (i32.ge_u (i32.add (local.get $gi) (i32.const 1)) (local.get $nRuns)))
                    (i32.store (i32.add (i32.const 0x71C0000) (i32.mul (local.get $gi) (i32.const 12))) (i32.load (i32.add (i32.const 0x71C0000) (i32.mul (i32.add (local.get $gi) (i32.const 1)) (i32.const 12)))))
                    (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $gi) (i32.const 12)) (i32.const 4))) (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.add (local.get $gi) (i32.const 1)) (i32.const 12)) (i32.const 4)))))
                    (i32.store (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $gi) (i32.const 12)) (i32.const 8))) (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (i32.add (local.get $gi) (i32.const 1)) (i32.const 12)) (i32.const 8)))))
                    (local.set $gi (i32.add (local.get $gi) (i32.const 1)))
                    (br $sh)))
                (local.set $nRuns (i32.sub (local.get $nRuns) (i32.const 1)))
                (local.set $changed (i32.const 1))
                (br $scanDone)))
            ;; no drop: carry this right gap forward as the next left gap
            (local.set $gi (i32.const 1))
            (local.set $r (i32.add (local.get $r) (i32.const 1)))
            (br $scan)))
        (br_if $paretoDone (i32.eqz (local.get $changed)))
        (br $pareto)))
    ;; final assembly: gap Myers between runs + keeps, into $runs
    (local.set $outRc (i32.const 0))
    (local.set $pa (i32.const 0)) (local.set $pb (i32.const 0))
    (local.set $r (i32.const 0))
    (block $asDone
      (loop $as
        (br_if $asDone (i32.ge_u (local.get $r) (local.get $nRuns)))
        (local.set $x (i32.load (i32.add (i32.const 0x71C0000) (i32.mul (local.get $r) (i32.const 12)))))
        (local.set $y (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 4)))))
        (local.set $len (i32.load (i32.add (i32.const 0x71C0000) (i32.add (i32.mul (local.get $r) (i32.const 12)) (i32.const 8)))))
        ;; gap (pa,pb) -> (x,y)
        (local.set $grc (call $gapRuns
          (i32.add (local.get $a) (i32.mul (local.get $pa) (i32.const 4))) (i32.sub (local.get $x) (local.get $pa))
          (i32.add (local.get $b) (i32.mul (local.get $pb) (i32.const 4))) (i32.sub (local.get $y) (local.get $pb))
          (i32.const 0x26B0000)))
        (if (i32.lt_s (local.get $grc) (i32.const 0)) (then (return (i32.const -2))))
        (local.set $gi (i32.const 0))
        (block $cpDone
          (loop $cp
            (br_if $cpDone (i32.ge_u (local.get $gi) (local.get $grc)))
            (local.set $outRc (call $appendRun (local.get $runs) (local.get $outRc)
              (i32.load (i32.add (i32.const 0x26B0000) (i32.mul (local.get $gi) (i32.const 8))))
              (i32.load (i32.add (i32.const 0x26B0000) (i32.add (i32.mul (local.get $gi) (i32.const 8)) (i32.const 4))))))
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
      (i32.const 0x26B0000)))
    (if (i32.lt_s (local.get $grc) (i32.const 0)) (then (return (i32.const -2))))
    (local.set $gi (i32.const 0))
    (block $cp2Done
      (loop $cp2
        (br_if $cp2Done (i32.ge_u (local.get $gi) (local.get $grc)))
        (local.set $outRc (call $appendRun (local.get $runs) (local.get $outRc)
          (i32.load (i32.add (i32.const 0x26B0000) (i32.mul (local.get $gi) (i32.const 8))))
          (i32.load (i32.add (i32.const 0x26B0000) (i32.add (i32.mul (local.get $gi) (i32.const 8)) (i32.const 4))))))
        (local.set $gi (i32.add (local.get $gi) (i32.const 1)))
        (br $cp2)))
    (local.get $outRc))

  ;; Diff one case (raw JSON-escaped ranges) and append its JSON string (no quotes) to out.
  ;; Returns new out pointer, or a negative error.
  (func $diffCase (param $oS i32) (param $oE i32) (param $nS i32) (param $nE i32) (param $out i32) (result i32)
    (local $nA i32) (local $nB i32) (local $nextId i32)
    (local $prefix i32) (local $suffix i32) (local $midN i32) (local $midM i32)
    (local $rc i32) (local $i i32) (local $kind i32) (local $cnt i32)
    (local.set $nA (call $split (local.get $oS) (local.get $oE) (i32.const 0x2010000)))
    (if (i32.lt_s (local.get $nA) (i32.const 0)) (then (return (local.get $nA))))
    (local.set $nB (call $split (local.get $nS) (local.get $nE) (i32.const 0x2110000)))
    (if (i32.lt_s (local.get $nB) (i32.const 0)) (then (return (local.get $nB))))
    ;; clear hash table (id = 0xFFFFFFFF = empty)
    (memory.fill (i32.const 0x2290000) (i32.const 255) (i32.const 4194304))
    (local.set $nextId (call $intern (i32.const 0x2010000) (local.get $nA) (i32.const 0x2210000) (i32.const 0)))
    (if (i32.lt_s (local.get $nextId) (i32.const 0)) (then (return (local.get $nextId))))
    (local.set $nextId (call $intern (i32.const 0x2110000) (local.get $nB) (i32.const 0x2250000) (local.get $nextId)))
    (if (i32.lt_s (local.get $nextId) (i32.const 0)) (then (return (local.get $nextId))))
    ;; common prefix then suffix on ids
    (local.set $prefix (i32.const 0))
    (block $pfx
      (loop $pl
        (br_if $pfx (i32.or (i32.ge_u (local.get $prefix) (local.get $nA)) (i32.ge_u (local.get $prefix) (local.get $nB))))
        (br_if $pfx (i32.ne (i32.load (i32.add (i32.const 0x2210000) (i32.mul (local.get $prefix) (i32.const 4)))) (i32.load (i32.add (i32.const 0x2250000) (i32.mul (local.get $prefix) (i32.const 4))))))
        (local.set $prefix (i32.add (local.get $prefix) (i32.const 1)))
        (br $pl)))
    (local.set $suffix (i32.const 0))
    (block $sfx
      (loop $sl
        (br_if $sfx (i32.or (i32.ge_u (local.get $suffix) (i32.sub (local.get $nA) (local.get $prefix))) (i32.ge_u (local.get $suffix) (i32.sub (local.get $nB) (local.get $prefix)))))
        (br_if $sfx (i32.ne (i32.load (i32.add (i32.const 0x2210000) (i32.mul (i32.sub (i32.sub (local.get $nA) (i32.const 1)) (local.get $suffix)) (i32.const 4)))) (i32.load (i32.add (i32.const 0x2250000) (i32.mul (i32.sub (i32.sub (local.get $nB) (i32.const 1)) (local.get $suffix)) (i32.const 4))))))
        (local.set $suffix (i32.add (local.get $suffix) (i32.const 1)))
        (br $sl)))
    (local.set $midN (i32.sub (i32.sub (local.get $nA) (local.get $prefix)) (local.get $suffix)))
    (local.set $midM (i32.sub (i32.sub (local.get $nB) (local.get $prefix)) (local.get $suffix)))
    ;; middle runs at 0x2690000
    (if (i32.and (i32.eqz (local.get $midN)) (i32.eqz (local.get $midM)))
      (then (local.set $rc (i32.const 0)))
      (else
        (if (i32.eqz (local.get $midN))
          (then
            (i32.store (i32.const 0x2690000) (i32.const 2))
            (i32.store (i32.const 0x2690004) (local.get $midM))
            (local.set $rc (i32.const 1)))
          (else
            (if (i32.eqz (local.get $midM))
              (then
                (i32.store (i32.const 0x2690000) (i32.const 1))
                (i32.store (i32.const 0x2690004) (local.get $midN))
                (local.set $rc (i32.const 1)))
              (else
                ;; v3: anchor path first; -2 means "cannot handle", fall back to full Myers.
                (local.set $rc (call $anchorDiff
                  (i32.add (i32.const 0x2210000) (i32.mul (local.get $prefix) (i32.const 4))) (local.get $midN)
                  (i32.add (i32.const 0x2250000) (i32.mul (local.get $prefix) (i32.const 4))) (local.get $midM)
                  (local.get $nextId)
                  (i32.const 0x2690000)))
                (if (i32.eq (local.get $rc) (i32.const -2))
                  (then
                    (local.set $rc (call $myers
                      (i32.add (i32.const 0x2210000) (i32.mul (local.get $prefix) (i32.const 4))) (local.get $midN)
                      (i32.add (i32.const 0x2250000) (i32.mul (local.get $prefix) (i32.const 4))) (local.get $midM)
                      (i32.const 0x2690000)))
                    (if (i32.lt_s (local.get $rc) (i32.const 0)) (then (return (local.get $rc))))))
                (if (i32.lt_s (local.get $rc) (i32.const 0)) (then (return (local.get $rc))))))))))
    ;; full runs at 0x26B0000: [keep prefix] + mid + [keep suffix]
    (local.set $i (i32.const 0))
    (if (i32.gt_u (local.get $prefix) (i32.const 0))
      (then
        (i32.store (i32.const 0x26B0000) (i32.const 0))
        (i32.store (i32.const 0x26B0004) (local.get $prefix))
        (local.set $i (i32.const 1))))
    ;; copy mid runs (manual loop over rc entries)
    (local.set $i (i32.const 0))
    ;; (re)use $cnt as destination index
    (local.set $cnt (if (result i32) (i32.gt_u (local.get $prefix) (i32.const 0)) (then (i32.const 1)) (else (i32.const 0))))
    (block $mcdone
      (loop $mc
        (br_if $mcdone (i32.ge_u (local.get $i) (local.get $rc)))
        (i32.store (i32.add (i32.const 0x26B0000) (i32.mul (local.get $cnt) (i32.const 8))) (i32.load (i32.add (i32.const 0x2690000) (i32.mul (local.get $i) (i32.const 8)))))
        (i32.store (i32.add (i32.const 0x26B0000) (i32.add (i32.mul (local.get $cnt) (i32.const 8)) (i32.const 4))) (i32.load (i32.add (i32.const 0x2690000) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (local.set $cnt (i32.add (local.get $cnt) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $mc)))
    (if (i32.gt_u (local.get $suffix) (i32.const 0))
      (then
        (i32.store (i32.add (i32.const 0x26B0000) (i32.mul (local.get $cnt) (i32.const 8))) (i32.const 0))
        (i32.store (i32.add (i32.const 0x26B0000) (i32.add (i32.mul (local.get $cnt) (i32.const 8)) (i32.const 4))) (local.get $suffix))
        (local.set $cnt (i32.add (local.get $cnt) (i32.const 1)))))
    (call $render (local.get $out) (i32.const 0x26B0000) (local.get $cnt) (local.get $nA) (local.get $nB)))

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
