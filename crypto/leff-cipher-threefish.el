;;; leff-cipher-threefish.el --- Pure ELisp Threefish-1024-CTR (Skein 1.3) for LEFF -*- lexical-binding: t; -*-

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

;; Reference pure Emacs Lisp implementation of the post-quantum
;; tweakable block cipher Threefish-1024 (Skein 1.3 specification,
;; Section 3.3) in Counter (CTR) mode for LEFF, targeting GNU Emacs
;; 27.2+ (using native GMP bignums for exact unsigned 64-bit ARX
;; arithmetic) with zero external dependencies.
;;
;; Parameters (Skein 1.3, Nw = 16):
;; - Key size:        1024 bits (128 bytes, 16 little-endian u64 words)
;; - Block size:      1024 bits (128 bytes, 16 little-endian u64 words)
;; - Tweak size:      128 bits (16 bytes, 2 little-endian u64 words)
;; - Rounds:          80 (d = 0..79), each performing 8 64-bit MIX
;;                    operations with Skein 1.3 Table 4 rotation
;;                    constants R[d mod 8, j] followed by the 16-word
;;                    permutation pi (Table 3)
;; - Subkeys:         21 x 1024-bit subkeys (s = 0..20, 336 u64 words),
;;                    injected modulo 2^64 before every 4th round
;;                    (d = 0, 4, ..., 76) and after round 79 (s = 20),
;;                    using parity constant C240 = 0x1BD11BDAA9FC1A22
;;
;; CTR Mode Format (`threefish-1024-ctr'):
;; - Key:             128-byte unibyte key
;; - IV:              16-byte unibyte nonce passed directly as the
;;                    128-bit Threefish-1024 tweak `(t0, t1)' in
;;                    little-endian byte order
;; - Counter block:   For 128-byte keystream block index n = 0, 1, 2, ...
;;                    (unsigned 128-bit counter modulo 2^128), the
;;                    128-byte plaintext input block B_n is encoded as:
;;                      word[0]     = n mod 2^64          (bytes 0..7, LE)
;;                      word[1]     = floor(n / 2^64)     (bytes 8..15, LE)
;;                      word[2..15] = 0                   (bytes 16..127)
;; - Keystream:       KS_n = Threefish-1024(key, tweak=iv, B_n)
;; - Output:          out[128*n + i] = data[128*n + i] XOR KS_n[i]
;;
;; Placing the 16-byte IV into Threefish's native 128-bit tweak binds
;; each message to an independent tweakable permutation with no
;; counter-space overlap across distinct IVs and allows the 21 subkeys
;; to be expanded once per `leff-cipher-threefish-1024-ctr' call.
;;
;; All operations work strictly on unibyte strings.  Expanded subkey
;; schedules, key/tweak parity temporaries, and cipher states are
;; zeroed in `unwind-protect'.
;;
;; Registers algorithm ID `0x05' (`threefish-1024-ctr') with `leff-crypto'.

;;; Code:

(require 'leff-i18n)
(require 'leff-crypto)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((cipher-threefish-invalid-block-size
    . "LEFF Threefish-1024: block must be a 128-byte unibyte string, got %d bytes")
   (cipher-threefish-invalid-tweak-size
    . "LEFF Threefish-1024: tweak must be a 16-byte unibyte string, got %d bytes")
   (cipher-threefish-invalid-subkeys
    . "LEFF Threefish-1024: subkey schedule must be a 336-element vector: %S")))

(leff-i18n-register-dict
 'ru
 '((cipher-threefish-invalid-block-size
    . "LEFF Threefish-1024: блок должен быть unibyte-строкой длиной 128 байт, получено %d байт")
   (cipher-threefish-invalid-tweak-size
    . "LEFF Threefish-1024: tweak должен быть unibyte-строкой длиной 16 байт, получено %d байт")
   (cipher-threefish-invalid-subkeys
    . "LEFF Threefish-1024: расписание подключей должно быть вектором из 336 элементов: %S")))

(unless (leff-i18n-has-key-p 'crypto-cipher-threefish-1024-ctr 'en)
  (leff-i18n-register-dict
   'en
   '((crypto-cipher-threefish-1024-ctr . "Threefish-1024-CTR (Skein 1.3)"))))

(unless (leff-i18n-has-key-p 'crypto-cipher-threefish-1024-ctr 'ru)
  (leff-i18n-register-dict
   'ru
   '((crypto-cipher-threefish-1024-ctr . "Threefish-1024-CTR (Skein 1.3)"))))

;; ============================================================================
;; Public Constants
;; ============================================================================

(defconst leff-cipher-threefish-1024-key-size 128
  "Key length of Threefish-1024 in bytes (1024 bits, Nw = 16 u64 words).")

(defconst leff-cipher-threefish-1024-block-size 128
  "Block size of Threefish-1024 in bytes (1024 bits, Nw = 16 u64 words).")

(defconst leff-cipher-threefish-1024-tweak-size 16
  "Tweak size of Threefish-1024 in bytes (128 bits, 2 u64 words).")

(defconst leff-cipher-threefish-1024-iv-size 16
  "IV (nonce/tweak) size of Threefish-1024-CTR in bytes (128 bits).")

(defconst leff-cipher-threefish-1024-rounds 80
  "Number of encryption rounds in Threefish-1024 (Nr = 80).")

(defconst leff-cipher-threefish-1024-subkeys 21
  "Number of 1024-bit subkeys in Threefish-1024 (Nr / 4 + 1 = 21).")

(defconst leff-cipher-threefish-c240 #x1bd11bdaa9fc1a22
  "Skein 1.3 key-schedule parity constant C240 (0x1BD11BDAA9FC1A22).")

;; ============================================================================
;; Skein 1.3 Specification Tables (Nw = 16)
;; ============================================================================

(defconst leff-cipher-threefish--mask64 #xffffffffffffffff
  "Unsigned 64-bit word bitmask (2^64 - 1).")

(defconst leff-cipher-threefish--zero-tweak (make-string 16 0)
  "Default 16-byte all-zero tweak for tweakless block calls.")

(defconst leff-cipher-threefish--pi
  [0 9 2 13 6 11 4 15 10 7 12 3 14 5 8 1]
  "Skein 1.3 Table 3 word permutation pi(i) for Threefish-1024 (Nw = 16).
At the end of round d, state words are permuted via `v[i] = f[pi[i]]'.")

(defconst leff-cipher-threefish--rotations
  [;; d mod 8 = 0
   24 13  8 47  8 17 22 37
   ;; d mod 8 = 1
   38 19 10 55 49 18 23 52
   ;; d mod 8 = 2
   33  4 51 13 34 41 59 17
   ;; d mod 8 = 3
    5 20 48 41 47 28 16 25
   ;; d mod 8 = 4
   41  9 37 31 12 47 44 30
   ;; d mod 8 = 5
   16 34 56 51  4 53 42 41
   ;; d mod 8 = 6
   31 44 47 46 19 42 44 25
   ;; d mod 8 = 7
    9 48 35 52 23 31 37 20]
  "Skein 1.3 Table 4 rotation constants R[d mod 8, j] for Threefish-1024.
Flat 64-element vector indexed by `(+ (ash (logand d 7) 3) j)' for
round d (0..79) and word-pair index j (0..7).")

;; ============================================================================
;; Low-Level Helpers & Argument Validation
;; ============================================================================

(defun leff-cipher-threefish--assert-unibyte (val arg-name)
  "Signal `leff-crypto-invalid-argument-error' unless VAL is a unibyte string.
ARG-NAME is reported in the localized error message."
  (unless (and (stringp val) (not (multibyte-string-p val)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte arg-name)))))

(defun leff-cipher-threefish--assert-key (key)
  "Validate that KEY is a 128-byte unibyte string for Threefish-1024."
  (leff-cipher-threefish--assert-unibyte key 'key)
  (unless (= (length key) leff-cipher-threefish-1024-key-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-key-size
                          'threefish-1024-ctr
                          leff-cipher-threefish-1024-key-size
                          (length key))))))

(defun leff-cipher-threefish--assert-tweak (tweak)
  "Validate that TWEAK is a 16-byte unibyte string for Threefish-1024."
  (leff-cipher-threefish--assert-unibyte tweak 'tweak)
  (unless (= (length tweak) leff-cipher-threefish-1024-tweak-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-threefish-invalid-tweak-size
                          (length tweak))))))

(defun leff-cipher-threefish--assert-block (block)
  "Validate that BLOCK is a 128-byte unibyte string for Threefish-1024."
  (leff-cipher-threefish--assert-unibyte block 'block)
  (unless (= (length block) leff-cipher-threefish-1024-block-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-threefish-invalid-block-size
                          (length block))))))

(defun leff-cipher-threefish--read-u64-le (seq offset)
  "Read an unsigned 64-bit little-endian integer from byte sequence SEQ at OFFSET."
  (logior (aref seq offset)
          (ash (aref seq (+ offset 1)) 8)
          (ash (aref seq (+ offset 2)) 16)
          (ash (aref seq (+ offset 3)) 24)
          (ash (aref seq (+ offset 4)) 32)
          (ash (aref seq (+ offset 5)) 40)
          (ash (aref seq (+ offset 6)) 48)
          (ash (aref seq (+ offset 7)) 56)))

(defun leff-cipher-threefish--write-u64-le (seq offset val)
  "Write unsigned 64-bit little-endian integer VAL into byte sequence SEQ at OFFSET."
  (aset seq offset       (logand val #xff))
  (aset seq (+ offset 1) (logand (ash val -8)  #xff))
  (aset seq (+ offset 2) (logand (ash val -16) #xff))
  (aset seq (+ offset 3) (logand (ash val -24) #xff))
  (aset seq (+ offset 4) (logand (ash val -32) #xff))
  (aset seq (+ offset 5) (logand (ash val -40) #xff))
  (aset seq (+ offset 6) (logand (ash val -48) #xff))
  (aset seq (+ offset 7) (logand (ash val -56) #xff)))

;; ============================================================================
;; Key Schedule (Skein 1.3, Section 3.3.2 — 21 Subkeys)
;; ============================================================================

(defun leff-cipher-threefish-expand-key (key &optional tweak)
  "Expand 128-byte KEY and optional 16-byte TWEAK into 21 Threefish-1024 subkeys.
KEY must be a 128-byte unibyte string.  TWEAK, if non-nil, must be a
16-byte unibyte string (defaults to 16 zero bytes when omitted or nil).

Computes parity words `k[16] = C240 XOR k[0] XOR ... XOR k[15]' and
`t[2] = t[0] XOR t[1]', and returns a flat 336-element vector of
unsigned 64-bit integers representing subkeys `s = 0..20' (16 words
each, subkey s at indices `16*s .. 16*s + 15') per Skein 1.3 Section 3.3.2.

Callers should zero the returned vector with `(fillarray subkeys 0)'
once it is no longer needed."
  (leff-cipher-threefish--assert-key key)
  (let ((tw-bytes (if (null tweak)
                      leff-cipher-threefish--zero-tweak
                    (leff-cipher-threefish--assert-tweak tweak)
                    tweak)))
    (let ((kw (make-vector 17 0))
          (tw (make-vector 3 0))
          (subkeys (make-vector 336 0))
          (mask64 leff-cipher-threefish--mask64))
      (unwind-protect
          (progn
            ;; Load 16 little-endian 64-bit key words and compute parity k[16].
            (let ((parity leff-cipher-threefish-c240)
                  (i 0)
                  (pos 0))
              (while (< i 16)
                (let ((w (leff-cipher-threefish--read-u64-le key pos)))
                  (aset kw i w)
                  (setq parity (logxor parity w)))
                (setq i (1+ i)
                      pos (+ pos 8)))
              (aset kw 16 parity))
            ;; Load 2 little-endian 64-bit tweak words and compute parity t[2].
            (let ((t0 (leff-cipher-threefish--read-u64-le tw-bytes 0))
                  (t1 (leff-cipher-threefish--read-u64-le tw-bytes 8)))
              (aset tw 0 t0)
              (aset tw 1 t1)
              (aset tw 2 (logxor t0 t1)))
            ;; Derive all 21 subkeys (s = 0..20), 16 words per subkey.
            (let ((s 0)
                  (base 0))
              (while (< s leff-cipher-threefish-1024-subkeys)
                (let ((t-a (aref tw (% s 3)))
                      (t-b (aref tw (% (1+ s) 3)))
                      (i 0))
                  (while (< i 13)
                    (aset subkeys (+ base i) (aref kw (% (+ s i) 17)))
                    (setq i (1+ i)))
                  (aset subkeys (+ base 13)
                        (logand (+ (aref kw (% (+ s 13) 17)) t-a) mask64))
                  (aset subkeys (+ base 14)
                        (logand (+ (aref kw (% (+ s 14) 17)) t-b) mask64))
                  (aset subkeys (+ base 15)
                        (logand (+ (aref kw (% (+ s 15) 17)) s) mask64)))
                (setq s (1+ s)
                      base (+ base 16))))
            subkeys)
        (fillarray kw 0)
        (fillarray tw 0)))))

;; ============================================================================
;; 80-Round Core: Subkey Injection, MIX & Word Permutation (Skein 1.3, Sec. 3.3)
;; ============================================================================

(defun leff-cipher-threefish--add-subkey (state subkeys sbase)
  "Add 16-word subkey at SUBKEYS[SBASE..SBASE+15] into STATE mod 2^64 in place."
  (let ((mask64 leff-cipher-threefish--mask64)
        (i 0))
    (while (< i 16)
      (aset state i (logand (+ (aref state i) (aref subkeys (+ sbase i)))
                            mask64))
      (setq i (1+ i)))))

(defun leff-cipher-threefish--sub-subkey (state subkeys sbase)
  "Subtract 16-word subkey at SUBKEYS[SBASE..SBASE+15] from STATE mod 2^64."
  (let ((mask64 leff-cipher-threefish--mask64)
        (i 0))
    (while (< i 16)
      (aset state i (logand (- (aref state i) (aref subkeys (+ sbase i)))
                            mask64))
      (setq i (1+ i)))))

(defun leff-cipher-threefish--permute-inplace (state)
  "Apply Skein 1.3 Table 3 word permutation pi to 16-word STATE in place.
Implements `v[i] = f[pi[i]]' for `leff-cipher-threefish--pi' via its
disjoint cycle decomposition:
- fixed points: (0), (2)
- 2-cycle:      (4 <-> 6)
- 4-cycles:     (8 <- 10 <- 12 <- 14 <- 8),
                (1 <- 9 <- 7 <- 15 <- 1),
                (3 <- 13 <- 5 <- 11 <- 3)."
  (let ((tmp (aref state 4)))
    (aset state 4 (aref state 6))
    (aset state 6 tmp))
  (let ((tmp (aref state 8)))
    (aset state 8  (aref state 10))
    (aset state 10 (aref state 12))
    (aset state 12 (aref state 14))
    (aset state 14 tmp))
  (let ((tmp (aref state 1)))
    (aset state 1  (aref state 9))
    (aset state 9  (aref state 7))
    (aset state 7  (aref state 15))
    (aset state 15 tmp))
  (let ((tmp (aref state 3)))
    (aset state 3  (aref state 13))
    (aset state 13 (aref state 5))
    (aset state 5  (aref state 11))
    (aset state 11 tmp)))

(defun leff-cipher-threefish--unpermute-inplace (state)
  "Apply the inverse of Skein 1.3 Table 3 word permutation pi to STATE in place.
Implements `f[pi[i]] = v[i]' for `leff-cipher-threefish--pi'."
  (let ((tmp (aref state 4)))
    (aset state 4 (aref state 6))
    (aset state 6 tmp))
  (let ((tmp (aref state 14)))
    (aset state 14 (aref state 12))
    (aset state 12 (aref state 10))
    (aset state 10 (aref state 8))
    (aset state 8  tmp))
  (let ((tmp (aref state 15)))
    (aset state 15 (aref state 7))
    (aset state 7  (aref state 9))
    (aset state 9  (aref state 1))
    (aset state 1  tmp))
  (let ((tmp (aref state 11)))
    (aset state 11 (aref state 5))
    (aset state 5  (aref state 13))
    (aset state 13 (aref state 3))
    (aset state 3  tmp)))

(defun leff-cipher-threefish--encrypt-words (state subkeys)
  "Encrypt 16-word u64 STATE vector in place using 336-word SUBKEYS.
Performs 80 rounds of Threefish-1024 (subkey injection every 4 rounds,
8 parallel 64-bit MIX operations, and pi word permutation) followed by
the final 21st subkey addition."
  (let ((rots leff-cipher-threefish--rotations)
        (mask64 leff-cipher-threefish--mask64)
        (round 0))
    (while (< round leff-cipher-threefish-1024-rounds)
      (when (= (logand round 3) 0)
        (leff-cipher-threefish--add-subkey
         state subkeys (ash (ash round -2) 4)))
      ;; 8 MIX operations on word pairs (2j, 2j+1) for j = 0..7.
      (let ((rbase (ash (logand round 7) 3))
            (j 0)
            (idx 0))
        (while (< j 8)
          (let* ((x0 (aref state idx))
                 (x1 (aref state (1+ idx)))
                 (r (aref rots (+ rbase j)))
                 (y0 (logand (+ x0 x1) mask64))
                 (rot (logand (logior (ash x1 r) (ash x1 (- r 64))) mask64)))
            (aset state idx y0)
            (aset state (1+ idx) (logxor rot y0)))
          (setq j (1+ j)
                idx (+ idx 2))))
      (leff-cipher-threefish--permute-inplace state)
      (setq round (1+ round)))
    ;; Final subkey s = 20 (offset 320).
    (leff-cipher-threefish--add-subkey state subkeys 320))
  state)

(defun leff-cipher-threefish--decrypt-words (state subkeys)
  "Decrypt 16-word u64 STATE vector in place using 336-word SUBKEYS.
Exact inverse of `leff-cipher-threefish--encrypt-words'."
  (let ((rots leff-cipher-threefish--rotations)
        (mask64 leff-cipher-threefish--mask64)
        (round (1- leff-cipher-threefish-1024-rounds)))
    ;; Undo final subkey s = 20 (offset 320).
    (leff-cipher-threefish--sub-subkey state subkeys 320)
    (while (>= round 0)
      (leff-cipher-threefish--unpermute-inplace state)
      ;; Inverse MIX on word pairs (2j, 2j+1) for j = 0..7.
      (let ((rbase (ash (logand round 7) 3))
            (j 0)
            (idx 0))
        (while (< j 8)
          (let* ((y0 (aref state idx))
                 (y1 (aref state (1+ idx)))
                 (r (aref rots (+ rbase j)))
                 (t1 (logxor y1 y0))
                 (x1 (logand (logior (ash t1 (- r)) (ash t1 (- 64 r))) mask64))
                 (x0 (logand (- y0 x1) mask64)))
            (aset state idx x0)
            (aset state (1+ idx) x1))
          (setq j (1+ j)
                idx (+ idx 2))))
      (when (= (logand round 3) 0)
        (leff-cipher-threefish--sub-subkey
         state subkeys (ash (ash round -2) 4)))
      (setq round (1- round))))
  state)

;; ============================================================================
;; Single-Block Encryption / Decryption & CTR Stream Mode
;; ============================================================================

(defun leff-cipher-threefish-encrypt-block-with-schedule (subkeys block)
  "Encrypt 128-byte unibyte BLOCK using pre-expanded 336-word SUBKEYS.
Returns a 128-byte unibyte ciphertext string."
  (unless (and (vectorp subkeys) (= (length subkeys) 336))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-threefish-invalid-subkeys subkeys))))
  (leff-cipher-threefish--assert-block block)
  (let ((state (make-vector 16 0))
        (out (make-string leff-cipher-threefish-1024-block-size 0)))
    (unwind-protect
        (progn
          (let ((i 0)
                (pos 0))
            (while (< i 16)
              (aset state i (leff-cipher-threefish--read-u64-le block pos))
              (setq i (1+ i)
                    pos (+ pos 8))))
          (leff-cipher-threefish--encrypt-words state subkeys)
          (let ((i 0)
                (pos 0))
            (while (< i 16)
              (leff-cipher-threefish--write-u64-le out pos (aref state i))
              (setq i (1+ i)
                    pos (+ pos 8))))
          out)
      (fillarray state 0))))

(defun leff-cipher-threefish-decrypt-block-with-schedule (subkeys block)
  "Decrypt 128-byte unibyte BLOCK using pre-expanded 336-word SUBKEYS.
Returns a 128-byte unibyte plaintext string."
  (unless (and (vectorp subkeys) (= (length subkeys) 336))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-threefish-invalid-subkeys subkeys))))
  (leff-cipher-threefish--assert-block block)
  (let ((state (make-vector 16 0))
        (out (make-string leff-cipher-threefish-1024-block-size 0)))
    (unwind-protect
        (progn
          (let ((i 0)
                (pos 0))
            (while (< i 16)
              (aset state i (leff-cipher-threefish--read-u64-le block pos))
              (setq i (1+ i)
                    pos (+ pos 8))))
          (leff-cipher-threefish--decrypt-words state subkeys)
          (let ((i 0)
                (pos 0))
            (while (< i 16)
              (leff-cipher-threefish--write-u64-le out pos (aref state i))
              (setq i (1+ i)
                    pos (+ pos 8))))
          out)
      (fillarray state 0))))

(defun leff-cipher-threefish-1024-encrypt-block (key block &optional tweak)
  "Encrypt a single 128-byte unibyte BLOCK with 128-byte KEY (Threefish-1024).
Optional TWEAK is a 16-byte unibyte string (defaults to 16 zero bytes).
Returns a 128-byte unibyte ciphertext string."
  (let ((subkeys (leff-cipher-threefish-expand-key key tweak)))
    (unwind-protect
        (leff-cipher-threefish-encrypt-block-with-schedule subkeys block)
      (fillarray subkeys 0))))

(defun leff-cipher-threefish-1024-decrypt-block (key block &optional tweak)
  "Decrypt a single 128-byte unibyte BLOCK with 128-byte KEY (Threefish-1024).
Optional TWEAK is a 16-byte unibyte string (defaults to 16 zero bytes).
Returns a 128-byte unibyte plaintext string."
  (let ((subkeys (leff-cipher-threefish-expand-key key tweak)))
    (unwind-protect
        (leff-cipher-threefish-decrypt-block-with-schedule subkeys block)
      (fillarray subkeys 0))))

(defun leff-cipher-threefish-1024-ctr (key iv data)
  "Encrypt or decrypt unibyte DATA with Threefish-1024-CTR in pure Emacs Lisp.
KEY must be a 128-byte unibyte string (1024 bits).  IV must be a 16-byte
unibyte string (128 bits).  DATA must be a unibyte string of any length.

CTR Construction:
- The 16-byte IV is supplied directly as the 128-bit Threefish-1024
  tweak `(t0, t1)' in little-endian byte order.
- Each 128-byte keystream block n (starting from n = 0, incremented
  modulo 2^128) encrypts the 128-byte plaintext counter block whose
  first two little-endian 64-bit words encode n (`word[0] = n mod 2^64',
  `word[1] = floor(n / 2^64)') and remaining words `word[2..15]' are 0.
- Each keystream block is serialized in little-endian word order and
  XORed with the corresponding bytes of DATA.

Returns a unibyte string of the same length as DATA."
  (leff-cipher-threefish--assert-key key)
  (leff-cipher-threefish--assert-unibyte iv 'iv)
  (unless (= (length iv) leff-cipher-threefish-1024-iv-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-iv-size
                          'threefish-1024-ctr
                          (list leff-cipher-threefish-1024-iv-size)
                          (length iv)))))
  (leff-cipher-threefish--assert-unibyte data 'data)
  (let ((data-len (length data)))
    (if (= data-len 0)
        (unibyte-string)
      (let ((subkeys (leff-cipher-threefish-expand-key key iv))
            (state (make-vector 16 0))
            (out (make-string data-len 0))
            (mask64 leff-cipher-threefish--mask64)
            (ctr-lo 0)
            (ctr-hi 0)
            (offset 0))
        (unwind-protect
            (progn
              (while (< offset data-len)
                ;; Build 128-byte counter block B_n = (ctr-lo, ctr-hi, 0, ..., 0).
                (fillarray state 0)
                (aset state 0 ctr-lo)
                (aset state 1 ctr-hi)
                (leff-cipher-threefish--encrypt-words state subkeys)
                ;; XOR 128-byte keystream block (little-endian words) into OUT.
                (if (<= (+ offset 128) data-len)
                    (let ((wi 0)
                          (pos offset))
                      (while (< wi 16)
                        (let ((w (aref state wi)))
                          (aset out pos       (logxor (aref data pos)       (logand w #xff)))
                          (aset out (+ pos 1) (logxor (aref data (+ pos 1)) (logand (ash w -8)  #xff)))
                          (aset out (+ pos 2) (logxor (aref data (+ pos 2)) (logand (ash w -16) #xff)))
                          (aset out (+ pos 3) (logxor (aref data (+ pos 3)) (logand (ash w -24) #xff)))
                          (aset out (+ pos 4) (logxor (aref data (+ pos 4)) (logand (ash w -32) #xff)))
                          (aset out (+ pos 5) (logxor (aref data (+ pos 5)) (logand (ash w -40) #xff)))
                          (aset out (+ pos 6) (logxor (aref data (+ pos 6)) (logand (ash w -48) #xff)))
                          (aset out (+ pos 7) (logxor (aref data (+ pos 7)) (logand (ash w -56) #xff))))
                        (setq wi (1+ wi)
                              pos (+ pos 8))))
                  (let ((wi 0)
                        (pos offset))
                    (while (and (< wi 16) (< pos data-len))
                      (let ((w (aref state wi))
                            (shift 0))
                        (while (and (< shift 64) (< pos data-len))
                          (aset out pos
                                (logxor (aref data pos)
                                        (logand (ash w (- shift)) #xff)))
                          (setq pos (1+ pos)
                                shift (+ shift 8))))
                      (setq wi (1+ wi)))))
                ;; Increment 128-bit unsigned block counter modulo 2^128.
                (setq ctr-lo (logand (1+ ctr-lo) mask64))
                (when (= ctr-lo 0)
                  (setq ctr-hi (logand (1+ ctr-hi) mask64)))
                (setq offset (+ offset 128)))
              out)
          (fillarray subkeys 0)
          (fillarray state 0))))))

;; ============================================================================
;; Registration in leff-crypto
;; ============================================================================

(leff-crypto-register-cipher
 #x05 'threefish-1024-ctr
 (list :key-size leff-cipher-threefish-1024-key-size
       :iv-size leff-cipher-threefish-1024-iv-size
       :block-size leff-cipher-threefish-1024-block-size
       :elisp-fn #'leff-cipher-threefish-1024-ctr
       :block-encrypt-fn #'leff-cipher-threefish-1024-encrypt-block
       :feature 'leff-cipher-threefish
       :name-key 'crypto-cipher-threefish-1024-ctr))

(provide 'leff-cipher-threefish)

;;; leff-cipher-threefish.el ends here
