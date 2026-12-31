;;; leff-hash-blake3.el --- Pure ELisp BLAKE3-512 (XOF) for LEFF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 LEFF Contributors
;;
;; This file is part of LEFF.
;;
;; LEFF is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; LEFF is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with LEFF.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Reference pure Emacs Lisp implementation of BLAKE3 in 512-bit
;; (64-byte) XOF mode for LEFF, targeting GNU Emacs 27.2+.
;;
;; Implements the official BLAKE3 specification in full:
;; - 7-round compression function with 32-bit unsigned quarter-round
;;   mixing `G' (rotations 16, 12, 8, 7) and message schedule
;;   permutation `MSG_PERMUTATION', masked strictly with `#xffffffff'.
;; - 64-byte blocks and 1024-byte chunks with 64-bit chunk counters.
;; - Binary Merkle tree construction over parent chaining values.
;; - Domain separation flags (`CHUNK_START', `CHUNK_END', `PARENT',
;;   `ROOT', plus `KEYED_HASH', `DERIVE_KEY_CONTEXT', and
;;   `DERIVE_KEY_MATERIAL' constants).
;; - Arbitrary-length XOF output (`leff-hash-blake3-xof', defaulting
;;   to 64 bytes) and fixed 64-byte entry point `leff-hash-blake3-512'.
;;
;; All operations work strictly on unibyte strings.  Intermediate
;; chaining values, message schedules, and padded block buffers are
;; zeroed in `unwind-protect'.
;;
;; Registers algorithm ID `0x04' (`blake3-512') with `leff-crypto'.

;;; Code:

(require 'leff-i18n)
(require 'leff-sec)
(require 'leff-crypto)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((hash-blake3-invalid-cv
    . "LEFF BLAKE3: chaining value must be an 8-element vector of u32 integers: %S")
   (hash-blake3-invalid-block-words
    . "LEFF BLAKE3: block words must be a 16-element vector of u32 integers: %S")
   (hash-blake3-invalid-counter
    . "LEFF BLAKE3: counter must be a non-negative integer: %S")
   (hash-blake3-invalid-block-len
    . "LEFF BLAKE3: block length must be an integer in 0..64: %S")
   (hash-blake3-invalid-flags
    . "LEFF BLAKE3: domain flags must be a non-negative integer: %S")))

(leff-i18n-register-dict
 'ru
 '((hash-blake3-invalid-cv
    . "LEFF BLAKE3: значение цепочки должно быть вектором из 8 32-битных целых: %S")
   (hash-blake3-invalid-block-words
    . "LEFF BLAKE3: слова блока должны быть вектором из 16 32-битных целых: %S")
   (hash-blake3-invalid-counter
    . "LEFF BLAKE3: счётчик должен быть неотрицательным целым числом: %S")
   (hash-blake3-invalid-block-len
    . "LEFF BLAKE3: длина блока должна быть целым числом от 0 до 64: %S")
   (hash-blake3-invalid-flags
    . "LEFF BLAKE3: флаги доменов должны быть неотрицательным целым числом: %S")))

;; ============================================================================
;; Public Constants
;; ============================================================================

(defconst leff-hash-blake3-512-block-size 64
  "Internal block size of BLAKE3 in bytes (512 bits).")

(defconst leff-hash-blake3-512-digest-size 64
  "Default 512-bit XOF digest output length of BLAKE3-512 in bytes.")

(defconst leff-hash-blake3-chunk-size 1024
  "Chunk size of the BLAKE3 Merkle tree in bytes (16 blocks).")

(defconst leff-hash-blake3-flag-chunk-start #x01
  "BLAKE3 domain flag marking the first block of a chunk (`CHUNK_START').")

(defconst leff-hash-blake3-flag-chunk-end #x02
  "BLAKE3 domain flag marking the final block of a chunk (`CHUNK_END').")

(defconst leff-hash-blake3-flag-parent #x04
  "BLAKE3 domain flag marking a parent node compression (`PARENT').")

(defconst leff-hash-blake3-flag-root #x08
  "BLAKE3 domain flag marking root XOF output generation (`ROOT').")

(defconst leff-hash-blake3-flag-keyed-hash #x10
  "BLAKE3 domain flag for keyed hashing mode (`KEYED_HASH').")

(defconst leff-hash-blake3-flag-derive-key-context #x20
  "BLAKE3 domain flag for key derivation context (`DERIVE_KEY_CONTEXT').")

(defconst leff-hash-blake3-flag-derive-key-material #x40
  "BLAKE3 domain flag for key derivation material (`DERIVE_KEY_MATERIAL').")

;; ============================================================================
;; Specification Constants
;; ============================================================================

(defconst leff-hash-blake3--mask32 #xffffffff
  "Unsigned 32-bit word bitmask.")

(defconst leff-hash-blake3--iv
  [#x6a09e667
   #xbb67ae85
   #x3c6ef372
   #xa54ff53a
   #x510e527f
   #x9b05688c
   #x1f83d9ab
   #x5be0cd19]
  "BLAKE3 initialization vector (8 unsigned 32-bit words).")

(defconst leff-hash-blake3--msg-permutation
  [2 6 3 10 7 0 4 13 1 11 12 5 9 14 15 8]
  "BLAKE3 per-round message word permutation table `MSG_PERMUTATION'.")

;; ============================================================================
;; Compression Function (7 Rounds, Quarter-Round G)
;; ============================================================================

(defun leff-hash-blake3--g (state a b c d mx my)
  "Apply the BLAKE3 quarter-round mixing function G to STATE in place.
A, B, C, and D are word indices in STATE (0..15).  MX and MY are
unsigned 32-bit message words."
  (let* ((m32 leff-hash-blake3--mask32)
         (va (logand (+ (aref state a) (aref state b) mx) m32))
         (vd (logxor (aref state d) va))
         (vd (logand (logior (ash vd -16) (ash vd 16)) m32))
         (vc (logand (+ (aref state c) vd) m32))
         (vb (logxor (aref state b) vc))
         (vb (logand (logior (ash vb -12) (ash vb 20)) m32))
         (va (logand (+ va vb my) m32))
         (vd (logxor vd va))
         (vd (logand (logior (ash vd -8) (ash vd 24)) m32))
         (vc (logand (+ vc vd) m32))
         (vb (logxor vb vc))
         (vb (logand (logior (ash vb -7) (ash vb 25)) m32)))
    (aset state a va)
    (aset state b vb)
    (aset state c vc)
    (aset state d vd)))

(defun leff-hash-blake3--round (state msg)
  "Apply one full BLAKE3 round (4 column and 4 diagonal G steps) to STATE.
MSG is a 16-element vector of unsigned 32-bit message words."
  ;; Column step.
  (leff-hash-blake3--g state 0 4  8 12 (aref msg 0)  (aref msg 1))
  (leff-hash-blake3--g state 1 5  9 13 (aref msg 2)  (aref msg 3))
  (leff-hash-blake3--g state 2 6 10 14 (aref msg 4)  (aref msg 5))
  (leff-hash-blake3--g state 3 7 11 15 (aref msg 6)  (aref msg 7))
  ;; Diagonal step.
  (leff-hash-blake3--g state 0 5 10 15 (aref msg 8)  (aref msg 9))
  (leff-hash-blake3--g state 1 6 11 12 (aref msg 10) (aref msg 11))
  (leff-hash-blake3--g state 2 7  8 13 (aref msg 12) (aref msg 13))
  (leff-hash-blake3--g state 3 4  9 14 (aref msg 14) (aref msg 15)))

(defun leff-hash-blake3--permute (msg scratch)
  "Permute 16-word message vector MSG in place using SCRATCH.
Applies `leff-hash-blake3--msg-permutation' once."
  (let ((perm leff-hash-blake3--msg-permutation)
        (i 0))
    (while (< i 16)
      (aset scratch i (aref msg (aref perm i)))
      (setq i (1+ i)))
    (setq i 0)
    (while (< i 16)
      (aset msg i (aref scratch i))
      (setq i (1+ i)))))

(defun leff-hash-blake3-compress (chaining-value block-words counter block-len flags)
  "Run the 7-round BLAKE3 compression function and return a 16-word vector.
CHAINING-VALUE is an 8-element vector of unsigned 32-bit integers.
BLOCK-WORDS is a 16-element vector of unsigned 32-bit message words
\(never mutated by this function).  COUNTER is a non-negative 64-bit
integer block or chunk counter.  BLOCK-LEN is the number of input bytes
in the block (0..64).  FLAGS is the bitwise OR of BLAKE3 domain flags.

Returns a freshly allocated 16-element vector of unsigned 32-bit words."
  (unless (and (vectorp chaining-value) (= (length chaining-value) 8))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'hash-blake3-invalid-cv chaining-value))))
  (unless (and (vectorp block-words) (= (length block-words) 16))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'hash-blake3-invalid-block-words block-words))))
  (unless (and (integerp counter) (>= counter 0))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'hash-blake3-invalid-counter counter))))
  (unless (and (integerp block-len) (>= block-len 0) (<= block-len 64))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'hash-blake3-invalid-block-len block-len))))
  (unless (and (integerp flags) (>= flags 0))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'hash-blake3-invalid-flags flags))))
  (let* ((m32 leff-hash-blake3--mask32)
         (iv leff-hash-blake3--iv)
         (state (make-vector 16 0))
         (msg (make-vector 16 0))
         (scratch (make-vector 16 0)))
    (unwind-protect
        (progn
          ;; Initialize state[0..7] from chaining-value, state[8..11] from IV,
          ;; and state[12..15] from counter-low, counter-high, block-len, flags.
          (let ((i 0))
            (while (< i 8)
              (aset state i (logand (aref chaining-value i) m32))
              (setq i (1+ i))))
          (aset state 8  (aref iv 0))
          (aset state 9  (aref iv 1))
          (aset state 10 (aref iv 2))
          (aset state 11 (aref iv 3))
          (aset state 12 (logand counter m32))
          (aset state 13 (logand (ash counter -32) m32))
          (aset state 14 (logand block-len m32))
          (aset state 15 (logand flags m32))
          ;; Copy block-words locally so caller's vector remains immutable.
          (let ((i 0))
            (while (< i 16)
              (aset msg i (logand (aref block-words i) m32))
              (setq i (1+ i))))
          ;; Perform 7 rounds with 6 inter-round message permutations.
          (let ((r 0))
            (while (< r 7)
              (leff-hash-blake3--round state msg)
              (when (< r 6)
                (leff-hash-blake3--permute msg scratch))
              (setq r (1+ r))))
          ;; Finalize: XOR upper half into lower half, then chaining-value into upper.
          (let ((i 0))
            (while (< i 8)
              (let ((hi (aref state (+ i 8))))
                (aset state i (logxor (aref state i) hi))
                (aset state (+ i 8)
                      (logxor hi (logand (aref chaining-value i) m32))))
              (setq i (1+ i))))
          state)
      (fillarray msg 0)
      (fillarray scratch 0))))

;; ============================================================================
;; Byte Packing, Merkle Tree Nodes, and XOF Extraction
;; ============================================================================

(defun leff-hash-blake3--load-block-words (data offset dest)
  "Load 16 little-endian 32-bit words from unibyte DATA at OFFSET into DEST.
DATA must have at least `OFFSET + 64' bytes.  Returns DEST."
  (let ((w 0)
        (p offset))
    (while (< w 16)
      (aset dest w
            (logior (aref data p)
                    (ash (aref data (+ p 1)) 8)
                    (ash (aref data (+ p 2)) 16)
                    (ash (aref data (+ p 3)) 24)))
      (setq w (1+ w)
            p (+ p 4))))
  dest)

(defun leff-hash-blake3--wipe-output (output)
  "Securely zero an internal BLAKE3 output node vector OUTPUT."
  (when (vectorp output)
    (when (vectorp (aref output 0))
      (fillarray (aref output 0) 0))
    (when (vectorp (aref output 1))
      (fillarray (aref output 1) 0))
    (fillarray output 0))
  nil)

(defun leff-hash-blake3--output-chaining-value (output)
  "Compute the 8-word chaining value for non-root BLAKE3 node OUTPUT.
OUTPUT is a 5-element vector `[CV BLOCK-WORDS COUNTER BLOCK-LEN FLAGS]'."
  (let ((full (leff-hash-blake3-compress (aref output 0)
                                         (aref output 1)
                                         (aref output 2)
                                         (aref output 3)
                                         (aref output 4)))
        (cv (make-vector 8 0)))
    (unwind-protect
        (progn
          (let ((i 0))
            (while (< i 8)
              (aset cv i (aref full i))
              (setq i (1+ i))))
          cv)
      (fillarray full 0))))

(defun leff-hash-blake3--parent-output (left-cv right-cv key-words flags)
  "Construct a BLAKE3 parent output node merging LEFT-CV and RIGHT-CV.
KEY-WORDS is the 8-word root key or IV, and FLAGS are base domain flags."
  (let ((cv (copy-sequence key-words))
        (block-words (make-vector 16 0))
        (i 0))
    (while (< i 8)
      (aset block-words i (aref left-cv i))
      (aset block-words (+ i 8) (aref right-cv i))
      (setq i (1+ i)))
    (vector cv
            block-words
            0
            leff-hash-blake3-512-block-size
            (logior leff-hash-blake3-flag-parent flags))))

(defun leff-hash-blake3--chunk-output (data offset clen chunk-counter key-words flags)
  "Process one BLAKE3 chunk from unibyte DATA and return its output node.
Reads CLEN bytes (0..1024) starting at OFFSET with 64-bit CHUNK-COUNTER,
8-word KEY-WORDS, and base domain FLAGS.  Compresses all preceding
64-byte blocks and returns the final block as a 5-element output node."
  (let ((cv (copy-sequence key-words))
        (block-words (make-vector 16 0))
        (padded (make-string leff-hash-blake3-512-block-size 0))
        (blocks-compressed 0)
        (pos offset)
        (remaining clen)
        (success nil))
    (unwind-protect
        (progn
          ;; Compress all blocks strictly preceding the final block of the chunk.
          (while (> remaining leff-hash-blake3-512-block-size)
            (leff-hash-blake3--load-block-words data pos block-words)
            (let* ((start-flag (if (= blocks-compressed 0)
                                   leff-hash-blake3-flag-chunk-start
                                 0))
                   (state (leff-hash-blake3-compress
                           cv
                           block-words
                           chunk-counter
                           leff-hash-blake3-512-block-size
                           (logior flags start-flag))))
              (unwind-protect
                  (let ((i 0))
                    (while (< i 8)
                      (aset cv i (aref state i))
                      (setq i (1+ i))))
                (fillarray state 0)))
            (setq blocks-compressed (1+ blocks-compressed)
                  pos (+ pos leff-hash-blake3-512-block-size)
                  remaining (- remaining leff-hash-blake3-512-block-size)))
          ;; Load the final block of this chunk (0..64 bytes, zero-padded to 64).
          (let ((i 0))
            (while (< i remaining)
              (aset padded i (aref data (+ pos i)))
              (setq i (1+ i))))
          (leff-hash-blake3--load-block-words padded 0 block-words)
          (let* ((start-flag (if (= blocks-compressed 0)
                                 leff-hash-blake3-flag-chunk-start
                               0))
                 (final-flags (logior flags
                                      start-flag
                                      leff-hash-blake3-flag-chunk-end))
                 (node (vector cv block-words chunk-counter remaining final-flags)))
            (setq success t)
            node))
      (leff-sec-wipe-string padded)
      (unless success
        (fillarray cv 0)
        (fillarray block-words 0)))))

(defun leff-hash-blake3--root-output-bytes (output out-len)
  "Squeeze OUT-LEN bytes in BLAKE3 XOF mode from root node OUTPUT.
Applies `leff-hash-blake3-flag-root' with incrementing 64-bit output
block counters (0, 1, 2, ...).  Returns a unibyte string of OUT-LEN bytes."
  (if (= out-len 0)
      (unibyte-string)
    (let* ((cv (aref output 0))
           (block-words (aref output 1))
           (block-len (aref output 3))
           (root-flags (logior (aref output 4) leff-hash-blake3-flag-root))
           (out (make-string out-len 0))
           (out-pos 0)
           (output-block-counter 0))
      (while (< out-pos out-len)
        (let ((words (leff-hash-blake3-compress cv
                                                block-words
                                                output-block-counter
                                                block-len
                                                root-flags)))
          (unwind-protect
              (let ((wi 0))
                (while (and (< wi 16) (< out-pos out-len))
                  (let ((w (aref words wi))
                        (shift 0))
                    (while (and (< shift 32) (< out-pos out-len))
                      (aset out out-pos (logand (ash w (- shift)) #xff))
                      (setq out-pos (1+ out-pos)
                            shift (+ shift 8))))
                  (setq wi (1+ wi))))
            (fillarray words 0)))
        (setq output-block-counter (1+ output-block-counter)))
      out)))

;; ============================================================================
;; Public Hashing & XOF Entry Points
;; ============================================================================

(defun leff-hash-blake3-xof (data &optional out-len)
  "Compute BLAKE3 XOF output of unibyte string DATA in pure Emacs Lisp.
OUT-LEN specifies the desired output length in bytes and defaults to
`leff-hash-blake3-512-digest-size' (64 bytes, 512 bits).

Signals `leff-crypto-invalid-argument-error' if DATA is not a unibyte
string or OUT-LEN is not a non-negative integer.  Returns a raw binary
unibyte string of length OUT-LEN."
  (unless (and (stringp data) (not (multibyte-string-p data)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte 'data))))
  (let ((target-len (if (null out-len)
                        leff-hash-blake3-512-digest-size
                      out-len)))
    (unless (and (integerp target-len) (>= target-len 0))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-invalid-length target-len))))
    (let* ((len (length data))
           (chunk-size leff-hash-blake3-chunk-size)
           (key-words leff-hash-blake3--iv)
           (base-flags 0)
           (cv-stack nil)
           (offset 0)
           (chunk-counter 0)
           (output nil))
      (unwind-protect
          (progn
            ;; Process every complete 1024-byte chunk that is followed by more input.
            (while (< (+ offset chunk-size) len)
              (let ((chunk-out (leff-hash-blake3--chunk-output
                                data offset chunk-size chunk-counter
                                key-words base-flags))
                    (new-cv nil))
                (unwind-protect
                    (setq new-cv (leff-hash-blake3--output-chaining-value chunk-out))
                  (leff-hash-blake3--wipe-output chunk-out))
                (setq chunk-counter (1+ chunk-counter)
                      offset (+ offset chunk-size))
                ;; Merge completed power-of-two subtrees along the Merkle tree.
                (let ((total-chunks chunk-counter))
                  (while (= (logand total-chunks 1) 0)
                    (let ((left-cv (pop cv-stack))
                          (parent-out nil)
                          (merged-cv nil))
                      (unwind-protect
                          (progn
                            (setq parent-out (leff-hash-blake3--parent-output
                                              left-cv new-cv key-words base-flags)
                                  merged-cv (leff-hash-blake3--output-chaining-value
                                             parent-out))
                            (fillarray new-cv 0)
                            (setq new-cv merged-cv
                                  merged-cv nil))
                        (leff-hash-blake3--wipe-output parent-out)
                        (when (vectorp left-cv)
                          (fillarray left-cv 0))
                        (when (vectorp merged-cv)
                          (fillarray merged-cv 0))))
                    (setq total-chunks (ash total-chunks -1)))
                  (push new-cv cv-stack))))
            ;; Process the final chunk (0..1024 bytes).
            (setq output (leff-hash-blake3--chunk-output
                          data offset (- len offset) chunk-counter
                          key-words base-flags))
            ;; Fold remaining left-sibling chaining values up to the root node.
            (while cv-stack
              (let ((left-cv (pop cv-stack))
                    (right-cv nil)
                    (next-output nil))
                (unwind-protect
                    (progn
                      (setq right-cv (leff-hash-blake3--output-chaining-value output)
                            next-output (leff-hash-blake3--parent-output
                                         left-cv right-cv key-words base-flags))
                      (leff-hash-blake3--wipe-output output)
                      (setq output next-output
                            next-output nil))
                  (when (vectorp left-cv)
                    (fillarray left-cv 0))
                  (when (vectorp right-cv)
                    (fillarray right-cv 0))
                  (when next-output
                    (leff-hash-blake3--wipe-output next-output)))))
            ;; Extract XOF digest bytes from the root node.
            (leff-hash-blake3--root-output-bytes output target-len))
        (leff-hash-blake3--wipe-output output)
        (dolist (cv cv-stack)
          (when (vectorp cv)
            (fillarray cv 0)))))))

(defun leff-hash-blake3-512 (data)
  "Compute 512-bit (64-byte) BLAKE3 XOF digest of unibyte string DATA.
Signals `leff-crypto-invalid-argument-error' if DATA is not a unibyte
string.  Returns a 64-byte raw binary unibyte string."
  (leff-hash-blake3-xof data leff-hash-blake3-512-digest-size))

;; ============================================================================
;; Registration in leff-crypto
;; ============================================================================

(leff-crypto-register-hash
 #x04 'blake3-512
 (list :digest-size leff-hash-blake3-512-digest-size
       :block-size leff-hash-blake3-512-block-size
       :elisp-fn #'leff-hash-blake3-512
       :feature 'leff-hash-blake3
       :name-key 'crypto-hash-blake3-512))

(provide 'leff-hash-blake3)

;;; leff-hash-blake3.el ends here
