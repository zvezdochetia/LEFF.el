;;; leff-cipher-kuznyechik.el --- Pure ELisp Kuznyechik-CTR (GOST R 34.12-2015 / RFC 7801) for LEFF -*- lexical-binding: t; -*-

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

;; Reference pure Emacs Lisp implementation of the Kuznyechik
;; (GOST R 34.12-2015 / RFC 7801) 128-bit block cipher in Counter (CTR)
;; gamming mode (GOST R 34.13-2015, Section 5.2) for LEFF, targeting
;; GNU Emacs 27.2+ with zero external dependencies.
;;
;; Parameters (GOST R 34.12-2015 / RFC 7801):
;; - Key size:        256 bits (32 bytes)
;; - Block size:      128 bits (16 bytes)
;; - Round keys:      10 x 128-bit keys (160 bytes), derived via a
;;                    32-step Feistel network with round constants
;;                    C[i] = L(Vec_128(i)) for i = 1..32
;; - Rounds:          9 full LSX rounds plus final X[K_10]
;; - Non-linear S:    256-byte substitution table Pi
;; - Linear L:        16 iterations of R over GF(2^8) modulo
;;                    x^8 + x^7 + x^6 + x + 1 (0x1c3)
;; - Mode:            CTR with 16-byte initial counter block (IV),
;;                    incremented as an unsigned 128-bit big-endian
;;                    integer modulo 2^128 per GOST R 34.13-2015
;;                    (for 8-byte GOST IVs, pass `IV_8 || 0x00*8')
;;
;; Combined LS lookup tables (4 x 4096 unsigned 32-bit words) are
;; precomputed directly from Pi and L at load time for fast, exact
;; pure-ELisp execution without bignum allocations on 64-bit Emacs.
;;
;; All operations work strictly on unibyte strings.  Expanded round-key
;; schedules, cipher states, Feistel temporaries, and counter blocks
;; are zeroed in `unwind-protect'.
;;
;; Registers algorithm ID `0x03' (`kuznyechik-ctr') with `leff-crypto'.

;;; Code:

(require 'leff-i18n)
(require 'leff-crypto)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((cipher-kuznyechik-invalid-block-size
    . "LEFF Kuznyechik: block must be a 16-byte unibyte string, got %d bytes")
   (cipher-kuznyechik-invalid-round-keys
    . "LEFF Kuznyechik: round-key schedule must be a 160-element vector: %S")))

(leff-i18n-register-dict
 'ru
 '((cipher-kuznyechik-invalid-block-size
    . "LEFF Кузнечик: блок должен быть unibyte-строкой длиной 16 байт, получено %d байт")
   (cipher-kuznyechik-invalid-round-keys
    . "LEFF Кузнечик: расписание раундовых ключей должно быть вектором из 160 элементов: %S")))

(unless (leff-i18n-has-key-p 'crypto-cipher-kuznyechik-ctr 'en)
  (leff-i18n-register-dict
   'en
   '((crypto-cipher-kuznyechik-ctr . "Kuznyechik-CTR (GOST R 34.12-2015)"))))

(unless (leff-i18n-has-key-p 'crypto-cipher-kuznyechik-ctr 'ru)
  (leff-i18n-register-dict
   'ru
   '((crypto-cipher-kuznyechik-ctr . "Кузнечик-CTR (ГОСТ Р 34.12-2015)"))))

;; ============================================================================
;; Public Constants
;; ============================================================================

(defconst leff-cipher-kuznyechik-key-size 32
  "Key length of Kuznyechik in bytes (256 bits).")

(defconst leff-cipher-kuznyechik-block-size 16
  "Block size of Kuznyechik in bytes (128 bits).")

(defconst leff-cipher-kuznyechik-iv-size 16
  "Initial counter block (IV) size of Kuznyechik-CTR in bytes (128 bits).")

(defconst leff-cipher-kuznyechik-rounds 10
  "Number of 128-bit round keys in Kuznyechik (9 LSX rounds + final X).")

;; ============================================================================
;; GOST R 34.12-2015 / RFC 7801 Standard Tables & GF(2^8) Arithmetic
;; ============================================================================

(defconst leff-cipher-kuznyechik--pi
  [#xfc #xee #xdd #x11 #xcf #x6e #x31 #x16 #xfb #xc4 #xfa #xda #x23 #xc5 #x04 #x4d
   #xe9 #x77 #xf0 #xdb #x93 #x2e #x99 #xba #x17 #x36 #xf1 #xbb #x14 #xcd #x5f #xc1
   #xf9 #x18 #x65 #x5a #xe2 #x5c #xef #x21 #x81 #x1c #x3c #x42 #x8b #x01 #x8e #x4f
   #x05 #x84 #x02 #xae #xe3 #x6a #x8f #xa0 #x06 #x0b #xed #x98 #x7f #xd4 #xd3 #x1f
   #xeb #x34 #x2c #x51 #xea #xc8 #x48 #xab #xf2 #x2a #x68 #xa2 #xfd #x3a #xce #xcc
   #xb5 #x70 #x0e #x56 #x08 #x0c #x76 #x12 #xbf #x72 #x13 #x47 #x9c #xb7 #x5d #x87
   #x15 #xa1 #x96 #x29 #x10 #x7b #x9a #xc7 #xf3 #x91 #x78 #x6f #x9d #x9e #xb2 #xb1
   #x32 #x75 #x19 #x3d #xff #x35 #x8a #x7e #x6d #x54 #xc6 #x80 #xc3 #xbd #x0d #x57
   #xdf #xf5 #x24 #xa9 #x3e #xa8 #x43 #xc9 #xd7 #x79 #xd6 #xf6 #x7c #x22 #xb9 #x03
   #xe0 #x0f #xec #xde #x7a #x94 #xb0 #xbc #xdc #xe8 #x28 #x50 #x4e #x33 #x0a #x4a
   #xa7 #x97 #x60 #x73 #x1e #x00 #x62 #x44 #x1a #xb8 #x38 #x82 #x64 #x9f #x26 #x41
   #xad #x45 #x46 #x92 #x27 #x5e #x55 #x2f #x8c #xa3 #xa5 #x7d #x69 #xd5 #x95 #x3b
   #x07 #x58 #xb3 #x40 #x86 #xac #x1d #xf7 #x30 #x37 #x6b #xe4 #x88 #xd9 #xe7 #x89
   #xe1 #x1b #x83 #x49 #x4c #x3f #xf8 #xfe #x8d #x53 #xaa #x90 #xca #xd8 #x85 #x61
   #x20 #x71 #x67 #xa4 #x2d #x2b #x09 #x5b #xcb #x9b #x25 #xd0 #xbe #xe5 #x6c #x52
   #x59 #xa6 #x74 #xd2 #xe6 #xf4 #xb4 #xc0 #xd1 #x66 #xaf #xc2 #x39 #x4b #x63 #xb6]
  "GOST R 34.12-2015 / RFC 7801 non-linear substitution table Pi (256 bytes).")

(defconst leff-cipher-kuznyechik--gf-poly #xc3
  "Low 8 bits of GF(2^8) irreducible polynomial x^8 + x^7 + x^6 + x + 1 (0x1c3).")

(defun leff-cipher-kuznyechik--gf-xtime (b)
  "Multiply byte B by 0x02 in GF(2^8) modulo x^8 + x^7 + x^6 + x + 1 (0x1c3)."
  (let ((shifted (ash b 1)))
    (if (= (logand shifted #x100) 0)
        shifted
      (logxor (logand shifted #xff) leff-cipher-kuznyechik--gf-poly))))

(defconst leff-cipher-kuznyechik--xtime-table
  (let ((tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (aset tbl i (leff-cipher-kuznyechik--gf-xtime i))
      (setq i (1+ i)))
    tbl)
  "Precomputed 256-byte lookup table for multiplication by 0x02 in GF(2^8) mod 0x1c3.")

(defun leff-cipher-kuznyechik-gf-mul (a b)
  "Multiply bytes A and B in GF(2^8) modulo x^8 + x^7 + x^6 + x + 1 (0x1c3).
A and B are reduced modulo 256; returns an integer in 0..255."
  (let ((x (logand a #xff))
        (y (logand b #xff))
        (xtime leff-cipher-kuznyechik--xtime-table)
        (acc 0)
        (bit 0))
    (while (< bit 8)
      (unless (= (logand y 1) 0)
        (setq acc (logxor acc x)))
      (setq x (aref xtime x)
            y (ash y -1)
            bit (1+ bit)))
    acc))

(defconst leff-cipher-kuznyechik--lvec
  [#x94 #x20 #x85 #x10 #xc2 #xc0 #x01 #xfb
   #x01 #xc0 #xc2 #x10 #x85 #x20 #x94 #x01]
  "GOST R 34.12-2015 / RFC 7801 linear functional coefficients for R.
Corresponds to (148, 32, 133, 16, 194, 192, 1, 251, 1, 192, 194, 16,
133, 32, 148, 1) over big-endian block bytes a_15 .. a_0.")

(defun leff-cipher-kuznyechik--r-inplace (state)
  "Apply one GOST R 34.12-2015 R transformation to 16-byte vector STATE in place."
  (let ((lvec leff-cipher-kuznyechik--lvec)
        (acc 0)
        (i 0))
    (while (< i 16)
      (setq acc (logxor acc (leff-cipher-kuznyechik-gf-mul
                             (aref lvec i)
                             (aref state i)))
            i (1+ i)))
    (setq i 15)
    (while (> i 0)
      (aset state i (aref state (1- i)))
      (setq i (1- i)))
    (aset state 0 acc))
  state)

(defun leff-cipher-kuznyechik--l-inplace (state)
  "Apply GOST R 34.12-2015 linear transformation L = R^16 to STATE in place."
  (let ((step 0))
    (while (< step 16)
      (leff-cipher-kuznyechik--r-inplace state)
      (setq step (1+ step))))
  state)

(defun leff-cipher-kuznyechik--read-u32-be (seq offset)
  "Read an unsigned 32-bit big-endian integer from byte sequence SEQ at OFFSET."
  (logior (ash (aref seq offset) 24)
          (ash (aref seq (+ offset 1)) 16)
          (ash (aref seq (+ offset 2)) 8)
          (aref seq (+ offset 3))))

(defun leff-cipher-kuznyechik--write-u32-be (seq offset val)
  "Write unsigned 32-bit big-endian integer VAL into byte sequence SEQ at OFFSET."
  (aset seq offset       (logand (ash val -24) #xff))
  (aset seq (+ offset 1) (logand (ash val -16) #xff))
  (aset seq (+ offset 2) (logand (ash val -8)  #xff))
  (aset seq (+ offset 3) (logand val #xff)))

;; ============================================================================
;; Precomputed Round Constants C[1..32] & Combined LS Tables
;; ============================================================================

(defconst leff-cipher-kuznyechik--round-constants
  (let ((consts (make-vector 32 nil))
        (i 1))
    (while (<= i 32)
      (let ((block (make-vector 16 0)))
        (aset block 15 i)
        (leff-cipher-kuznyechik--l-inplace block)
        (aset consts (1- i) block))
      (setq i (1+ i)))
    consts)
  "GOST R 34.12-2015 key-schedule round constants C[1..32].
Index `i - 1' holds the 16-byte vector `C[i] = L(Vec_128(i))' for i = 1..32.")

(defconst leff-cipher-kuznyechik--round-constants-w
  (let ((words (make-vector 128 0))
        (consts leff-cipher-kuznyechik--round-constants)
        (i 0))
    (while (< i 32)
      (let ((c (aref consts i))
            (base (ash i 2)))
        (aset words base       (leff-cipher-kuznyechik--read-u32-be c 0))
        (aset words (+ base 1) (leff-cipher-kuznyechik--read-u32-be c 4))
        (aset words (+ base 2) (leff-cipher-kuznyechik--read-u32-be c 8))
        (aset words (+ base 3) (leff-cipher-kuznyechik--read-u32-be c 12)))
      (setq i (1+ i)))
    words)
  "Flat 128-word big-endian u32 representation of round constants C[1..32].")

(defun leff-cipher-kuznyechik--build-ls-tables ()
  "Precompute combined LS lookup tables as 4 vectors of 4096 big-endian u32 words.
For byte position POS (0..15) and input byte V (0..255), index
`(+ (ash POS 8) V)' holds the 4 big-endian 32-bit words of
`L(0, ..., Pi[V] at POS, ..., 0)'."
  (let ((ls0 (make-vector 4096 0))
        (ls1 (make-vector 4096 0))
        (ls2 (make-vector 4096 0))
        (ls3 (make-vector 4096 0))
        (l0 (make-vector 256 0))
        (l1 (make-vector 256 0))
        (l2 (make-vector 256 0))
        (l3 (make-vector 256 0))
        (b0 (make-vector 8 0))
        (b1 (make-vector 8 0))
        (b2 (make-vector 8 0))
        (b3 (make-vector 8 0))
        (block (make-vector 16 0))
        (pi leff-cipher-kuznyechik--pi)
        (pos 0))
    (while (< pos 16)
      ;; Compute L on the 8 single-bit basis bytes at position POS.
      (let ((bit 0))
        (while (< bit 8)
          (fillarray block 0)
          (aset block pos (ash 1 bit))
          (leff-cipher-kuznyechik--l-inplace block)
          (aset b0 bit (leff-cipher-kuznyechik--read-u32-be block 0))
          (aset b1 bit (leff-cipher-kuznyechik--read-u32-be block 4))
          (aset b2 bit (leff-cipher-kuznyechik--read-u32-be block 8))
          (aset b3 bit (leff-cipher-kuznyechik--read-u32-be block 12))
          (setq bit (1+ bit))))
      ;; Expand all 256 byte values at POS using F_2-linearity of L.
      (aset l0 0 0)
      (aset l1 0 0)
      (aset l2 0 0)
      (aset l3 0 0)
      (let ((bit 0))
        (while (< bit 8)
          (let ((step (ash 1 bit))
                (w0 (aref b0 bit))
                (w1 (aref b1 bit))
                (w2 (aref b2 bit))
                (w3 (aref b3 bit))
                (k 0))
            (while (< k step)
              (let ((idx (+ step k)))
                (aset l0 idx (logxor (aref l0 k) w0))
                (aset l1 idx (logxor (aref l1 k) w1))
                (aset l2 idx (logxor (aref l2 k) w2))
                (aset l3 idx (logxor (aref l3 k) w3)))
              (setq k (1+ k))))
          (setq bit (1+ bit))))
      ;; Compose with non-linear substitution Pi: LS[pos, v] = L[pos, Pi[v]].
      (let ((base (ash pos 8))
            (v 0))
        (while (< v 256)
          (let ((s (aref pi v))
                (dest (+ base v)))
            (aset ls0 dest (aref l0 s))
            (aset ls1 dest (aref l1 s))
            (aset ls2 dest (aref l2 s))
            (aset ls3 dest (aref l3 s)))
          (setq v (1+ v))))
      (setq pos (1+ pos)))
    (vector ls0 ls1 ls2 ls3)))

(defconst leff-cipher-kuznyechik--ls-tables
  (leff-cipher-kuznyechik--build-ls-tables)
  "Vector of 4 precomputed 4096-word LS lookup tables.")

(defconst leff-cipher-kuznyechik--ls0 (aref leff-cipher-kuznyechik--ls-tables 0)
  "Precomputed LS table for big-endian output word 0 (bytes 0..3).")

(defconst leff-cipher-kuznyechik--ls1 (aref leff-cipher-kuznyechik--ls-tables 1)
  "Precomputed LS table for big-endian output word 1 (bytes 4..7).")

(defconst leff-cipher-kuznyechik--ls2 (aref leff-cipher-kuznyechik--ls-tables 2)
  "Precomputed LS table for big-endian output word 2 (bytes 8..11).")

(defconst leff-cipher-kuznyechik--ls3 (aref leff-cipher-kuznyechik--ls-tables 3)
  "Precomputed LS table for big-endian output word 3 (bytes 12..15).")

;; ============================================================================
;; Validation Helpers
;; ============================================================================

(defun leff-cipher-kuznyechik--assert-unibyte (val arg-name)
  "Signal `leff-crypto-invalid-argument-error' unless VAL is a unibyte string.
ARG-NAME is reported in the localized error message."
  (unless (and (stringp val) (not (multibyte-string-p val)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte arg-name)))))

(defun leff-cipher-kuznyechik--assert-key (key)
  "Validate that KEY is a 32-byte unibyte string for Kuznyechik."
  (leff-cipher-kuznyechik--assert-unibyte key 'key)
  (unless (= (length key) leff-cipher-kuznyechik-key-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-key-size
                          'kuznyechik-ctr
                          leff-cipher-kuznyechik-key-size
                          (length key))))))

(defun leff-cipher-kuznyechik--assert-block (block)
  "Validate that BLOCK is a 16-byte unibyte string for Kuznyechik."
  (leff-cipher-kuznyechik--assert-unibyte block 'block)
  (unless (= (length block) leff-cipher-kuznyechik-block-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-kuznyechik-invalid-block-size
                          (length block))))))

;; ============================================================================
;; Public S & L Primitives (RFC 7801, Sections 4.1 & 4.2)
;; ============================================================================

(defun leff-cipher-kuznyechik-s (block)
  "Apply GOST R 34.12-2015 non-linear substitution S to 16-byte unibyte BLOCK.
Returns a 16-byte unibyte string."
  (leff-cipher-kuznyechik--assert-block block)
  (let ((pi leff-cipher-kuznyechik--pi)
        (out (make-string 16 0))
        (i 0))
    (while (< i 16)
      (aset out i (aref pi (aref block i)))
      (setq i (1+ i)))
    out))

(defun leff-cipher-kuznyechik-l (block)
  "Apply GOST R 34.12-2015 linear transformation L to 16-byte unibyte BLOCK.
Returns a 16-byte unibyte string."
  (leff-cipher-kuznyechik--assert-block block)
  (let ((state (make-vector 16 0))
        (out (make-string 16 0)))
    (unwind-protect
        (progn
          (let ((i 0))
            (while (< i 16)
              (aset state i (aref block i))
              (setq i (1+ i))))
          (leff-cipher-kuznyechik--l-inplace state)
          (let ((i 0))
            (while (< i 16)
              (aset out i (aref state i))
              (setq i (1+ i))))
          out)
      (fillarray state 0))))

;; ============================================================================
;; Combined LS Core, Key Expansion & Block Encryption (RFC 7801, Sec. 4.3-4.4)
;; ============================================================================

(defun leff-cipher-kuznyechik--ls-words (words)
  "Apply combined LS transformation to 4-word big-endian vector WORDS in place."
  (let* ((w0 (aref words 0))
         (w1 (aref words 1))
         (w2 (aref words 2))
         (w3 (aref words 3))
         (i0  (logand (ash w0 -24) #xff))
         (i1  (+ #x100 (logand (ash w0 -16) #xff)))
         (i2  (+ #x200 (logand (ash w0 -8)  #xff)))
         (i3  (+ #x300 (logand w0 #xff)))
         (i4  (+ #x400 (logand (ash w1 -24) #xff)))
         (i5  (+ #x500 (logand (ash w1 -16) #xff)))
         (i6  (+ #x600 (logand (ash w1 -8)  #xff)))
         (i7  (+ #x700 (logand w1 #xff)))
         (i8  (+ #x800 (logand (ash w2 -24) #xff)))
         (i9  (+ #x900 (logand (ash w2 -16) #xff)))
         (i10 (+ #xa00 (logand (ash w2 -8)  #xff)))
         (i11 (+ #xb00 (logand w2 #xff)))
         (i12 (+ #xc00 (logand (ash w3 -24) #xff)))
         (i13 (+ #xd00 (logand (ash w3 -16) #xff)))
         (i14 (+ #xe00 (logand (ash w3 -8)  #xff)))
         (i15 (+ #xf00 (logand w3 #xff)))
         (ls0 leff-cipher-kuznyechik--ls0)
         (ls1 leff-cipher-kuznyechik--ls1)
         (ls2 leff-cipher-kuznyechik--ls2)
         (ls3 leff-cipher-kuznyechik--ls3))
    (aset words 0
          (logxor (aref ls0 i0)  (aref ls0 i1)  (aref ls0 i2)  (aref ls0 i3)
                  (aref ls0 i4)  (aref ls0 i5)  (aref ls0 i6)  (aref ls0 i7)
                  (aref ls0 i8)  (aref ls0 i9)  (aref ls0 i10) (aref ls0 i11)
                  (aref ls0 i12) (aref ls0 i13) (aref ls0 i14) (aref ls0 i15)))
    (aset words 1
          (logxor (aref ls1 i0)  (aref ls1 i1)  (aref ls1 i2)  (aref ls1 i3)
                  (aref ls1 i4)  (aref ls1 i5)  (aref ls1 i6)  (aref ls1 i7)
                  (aref ls1 i8)  (aref ls1 i9)  (aref ls1 i10) (aref ls1 i11)
                  (aref ls1 i12) (aref ls1 i13) (aref ls1 i14) (aref ls1 i15)))
    (aset words 2
          (logxor (aref ls2 i0)  (aref ls2 i1)  (aref ls2 i2)  (aref ls2 i3)
                  (aref ls2 i4)  (aref ls2 i5)  (aref ls2 i6)  (aref ls2 i7)
                  (aref ls2 i8)  (aref ls2 i9)  (aref ls2 i10) (aref ls2 i11)
                  (aref ls2 i12) (aref ls2 i13) (aref ls2 i14) (aref ls2 i15)))
    (aset words 3
          (logxor (aref ls3 i0)  (aref ls3 i1)  (aref ls3 i2)  (aref ls3 i3)
                  (aref ls3 i4)  (aref ls3 i5)  (aref ls3 i6)  (aref ls3 i7)
                  (aref ls3 i8)  (aref ls3 i9)  (aref ls3 i10) (aref ls3 i11)
                  (aref ls3 i12) (aref ls3 i13) (aref ls3 i14) (aref ls3 i15))))
  words)

(defun leff-cipher-kuznyechik--pack-round-keys (round-keys dest)
  "Pack 160-byte ROUND-KEYS vector into 40-word big-endian vector DEST."
  (let ((w 0)
        (pos 0))
    (while (< w 40)
      (aset dest w (leff-cipher-kuznyechik--read-u32-be round-keys pos))
      (setq w (1+ w)
            pos (+ pos 4))))
  dest)

(defun leff-cipher-kuznyechik-expand-key (key)
  "Expand 32-byte unibyte KEY into a 160-byte Kuznyechik round-key vector.
Produces 10 128-bit round keys K_1..K_10 (160 bytes) via the 32-step
Feistel network and constants C[1..32] per GOST R 34.12-2015 Section 4.2
and RFC 7801 Section 4.3.

Callers should zero the returned vector with `(fillarray rk 0)' once
it is no longer needed."
  (leff-cipher-kuznyechik--assert-key key)
  (let ((rk (make-vector 160 0))
        (cw leff-cipher-kuznyechik--round-constants-w)
        (a1 (make-vector 4 0))
        (a0 (make-vector 4 0))
        (tmp (make-vector 4 0)))
    (unwind-protect
        (progn
          ;; K_1 = key[0..15], K_2 = key[16..31].
          (let ((i 0))
            (while (< i 32)
              (aset rk i (aref key i))
              (setq i (1+ i))))
          (aset a1 0 (leff-cipher-kuznyechik--read-u32-be key 0))
          (aset a1 1 (leff-cipher-kuznyechik--read-u32-be key 4))
          (aset a1 2 (leff-cipher-kuznyechik--read-u32-be key 8))
          (aset a1 3 (leff-cipher-kuznyechik--read-u32-be key 12))
          (aset a0 0 (leff-cipher-kuznyechik--read-u32-be key 16))
          (aset a0 1 (leff-cipher-kuznyechik--read-u32-be key 20))
          (aset a0 2 (leff-cipher-kuznyechik--read-u32-be key 24))
          (aset a0 3 (leff-cipher-kuznyechik--read-u32-be key 28))
          ;; Derive pairs (K_3, K_4), (K_5, K_6), (K_7, K_8), (K_9, K_10).
          (let ((pair 0)
                (c-idx 0))
            (while (< pair 4)
              (let ((step 0))
                (while (< step 8)
                  (let ((c-base (ash c-idx 2)))
                    (aset tmp 0 (logxor (aref a1 0) (aref cw c-base)))
                    (aset tmp 1 (logxor (aref a1 1) (aref cw (+ c-base 1))))
                    (aset tmp 2 (logxor (aref a1 2) (aref cw (+ c-base 2))))
                    (aset tmp 3 (logxor (aref a1 3) (aref cw (+ c-base 3)))))
                  (leff-cipher-kuznyechik--ls-words tmp)
                  (aset tmp 0 (logxor (aref tmp 0) (aref a0 0)))
                  (aset tmp 1 (logxor (aref tmp 1) (aref a0 1)))
                  (aset tmp 2 (logxor (aref tmp 2) (aref a0 2)))
                  (aset tmp 3 (logxor (aref tmp 3) (aref a0 3)))
                  ;; Feistel shift: (a1, a0) <- (tmp, a1); recycle old a0 into tmp.
                  (let ((old-a0 a0))
                    (setq a0 a1
                          a1 tmp
                          tmp old-a0))
                  (setq step (1+ step)
                        c-idx (1+ c-idx))))
              (let ((k-off (* (+ (* pair 2) 2) 16)))
                (leff-cipher-kuznyechik--write-u32-be rk k-off        (aref a1 0))
                (leff-cipher-kuznyechik--write-u32-be rk (+ k-off 4)  (aref a1 1))
                (leff-cipher-kuznyechik--write-u32-be rk (+ k-off 8)  (aref a1 2))
                (leff-cipher-kuznyechik--write-u32-be rk (+ k-off 12) (aref a1 3))
                (leff-cipher-kuznyechik--write-u32-be rk (+ k-off 16) (aref a0 0))
                (leff-cipher-kuznyechik--write-u32-be rk (+ k-off 20) (aref a0 1))
                (leff-cipher-kuznyechik--write-u32-be rk (+ k-off 24) (aref a0 2))
                (leff-cipher-kuznyechik--write-u32-be rk (+ k-off 28) (aref a0 3)))
              (setq pair (1+ pair))))
          rk)
      (fillarray a1 0)
      (fillarray a0 0)
      (fillarray tmp 0))))

(defun leff-cipher-kuznyechik--encrypt-words (state rk-words)
  "Encrypt 4-word big-endian STATE vector in place using 40-word RK-WORDS.
Performs 9 full LSX rounds (K_1..K_9) followed by final X[K_10]."
  (let ((round 0)
        (base 0))
    (while (< round 9)
      (aset state 0 (logxor (aref state 0) (aref rk-words base)))
      (aset state 1 (logxor (aref state 1) (aref rk-words (+ base 1))))
      (aset state 2 (logxor (aref state 2) (aref rk-words (+ base 2))))
      (aset state 3 (logxor (aref state 3) (aref rk-words (+ base 3))))
      (leff-cipher-kuznyechik--ls-words state)
      (setq round (1+ round)
            base (+ base 4)))
    (aset state 0 (logxor (aref state 0) (aref rk-words 36)))
    (aset state 1 (logxor (aref state 1) (aref rk-words 37)))
    (aset state 2 (logxor (aref state 2) (aref rk-words 38)))
    (aset state 3 (logxor (aref state 3) (aref rk-words 39))))
  state)

;; ============================================================================
;; Single-Block Encryption & CTR Stream Mode (GOST R 34.13-2015, Section 5.2)
;; ============================================================================

(defun leff-cipher-kuznyechik--increment-ctr-words (ctr)
  "Increment 4-word big-endian 128-bit counter vector CTR in place (mod 2^128)."
  (let ((i 3)
        (carry 1))
    (while (and (>= i 0) (> carry 0))
      (let ((sum (+ (aref ctr i) carry)))
        (if (> sum #xffffffff)
            (progn
              (aset ctr i (logand sum #xffffffff))
              (setq carry 1))
          (aset ctr i sum)
          (setq carry 0)))
      (setq i (1- i))))
  ctr)

(defun leff-cipher-kuznyechik-encrypt-block-with-schedule (round-keys block)
  "Encrypt 16-byte unibyte BLOCK using pre-expanded 160-byte ROUND-KEYS.
Returns a 16-byte unibyte ciphertext string."
  (unless (and (vectorp round-keys) (= (length round-keys) 160))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-kuznyechik-invalid-round-keys round-keys))))
  (leff-cipher-kuznyechik--assert-block block)
  (let ((rk-words (make-vector 40 0))
        (state (make-vector 4 0))
        (out (make-string 16 0)))
    (unwind-protect
        (progn
          (leff-cipher-kuznyechik--pack-round-keys round-keys rk-words)
          (aset state 0 (leff-cipher-kuznyechik--read-u32-be block 0))
          (aset state 1 (leff-cipher-kuznyechik--read-u32-be block 4))
          (aset state 2 (leff-cipher-kuznyechik--read-u32-be block 8))
          (aset state 3 (leff-cipher-kuznyechik--read-u32-be block 12))
          (leff-cipher-kuznyechik--encrypt-words state rk-words)
          (leff-cipher-kuznyechik--write-u32-be out 0  (aref state 0))
          (leff-cipher-kuznyechik--write-u32-be out 4  (aref state 1))
          (leff-cipher-kuznyechik--write-u32-be out 8  (aref state 2))
          (leff-cipher-kuznyechik--write-u32-be out 12 (aref state 3))
          out)
      (fillarray rk-words 0)
      (fillarray state 0))))

(defun leff-cipher-kuznyechik-encrypt-block (key block)
  "Encrypt a single 16-byte unibyte BLOCK with 32-byte unibyte KEY (Kuznyechik).
Returns a 16-byte unibyte ciphertext string."
  (let ((rk (leff-cipher-kuznyechik-expand-key key)))
    (unwind-protect
        (leff-cipher-kuznyechik-encrypt-block-with-schedule rk block)
      (fillarray rk 0))))

(defun leff-cipher-kuznyechik-ctr (key iv data)
  "Encrypt or decrypt unibyte DATA with Kuznyechik-CTR in pure Emacs Lisp.
KEY must be a 32-byte unibyte string.  IV must be a 16-byte unibyte
initial 128-bit counter block incremented modulo 2^128 in big-endian
byte order per GOST R 34.13-2015 Section 5.2 (for an 8-byte GOST IV,
construct the 16-byte counter block as `IV_8 || 0x00*8').  DATA must be
a unibyte string of any length.

Returns a unibyte string of the same length as DATA."
  (leff-cipher-kuznyechik--assert-key key)
  (leff-cipher-kuznyechik--assert-unibyte iv 'iv)
  (unless (= (length iv) leff-cipher-kuznyechik-iv-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-iv-size
                          'kuznyechik-ctr
                          (list leff-cipher-kuznyechik-iv-size)
                          (length iv)))))
  (leff-cipher-kuznyechik--assert-unibyte data 'data)
  (let ((data-len (length data)))
    (if (= data-len 0)
        (unibyte-string)
      (let ((rk (leff-cipher-kuznyechik-expand-key key))
            (rk-words (make-vector 40 0))
            (ctr (make-vector 4 0))
            (state (make-vector 4 0))
            (out (make-string data-len 0))
            (offset 0))
        (unwind-protect
            (progn
              (leff-cipher-kuznyechik--pack-round-keys rk rk-words)
              ;; Load initial 128-bit big-endian counter block from IV.
              (aset ctr 0 (leff-cipher-kuznyechik--read-u32-be iv 0))
              (aset ctr 1 (leff-cipher-kuznyechik--read-u32-be iv 4))
              (aset ctr 2 (leff-cipher-kuznyechik--read-u32-be iv 8))
              (aset ctr 3 (leff-cipher-kuznyechik--read-u32-be iv 12))
              ;; Generate 128-bit keystream blocks and XOR with DATA.
              (while (< offset data-len)
                (aset state 0 (aref ctr 0))
                (aset state 1 (aref ctr 1))
                (aset state 2 (aref ctr 2))
                (aset state 3 (aref ctr 3))
                (leff-cipher-kuznyechik--encrypt-words state rk-words)
                (if (<= (+ offset 16) data-len)
                    (let ((w0 (aref state 0))
                          (w1 (aref state 1))
                          (w2 (aref state 2))
                          (w3 (aref state 3)))
                      (aset out offset        (logxor (aref data offset)        (logand (ash w0 -24) #xff)))
                      (aset out (+ offset 1)  (logxor (aref data (+ offset 1))  (logand (ash w0 -16) #xff)))
                      (aset out (+ offset 2)  (logxor (aref data (+ offset 2))  (logand (ash w0 -8)  #xff)))
                      (aset out (+ offset 3)  (logxor (aref data (+ offset 3))  (logand w0 #xff)))
                      (aset out (+ offset 4)  (logxor (aref data (+ offset 4))  (logand (ash w1 -24) #xff)))
                      (aset out (+ offset 5)  (logxor (aref data (+ offset 5))  (logand (ash w1 -16) #xff)))
                      (aset out (+ offset 6)  (logxor (aref data (+ offset 6))  (logand (ash w1 -8)  #xff)))
                      (aset out (+ offset 7)  (logxor (aref data (+ offset 7))  (logand w1 #xff)))
                      (aset out (+ offset 8)  (logxor (aref data (+ offset 8))  (logand (ash w2 -24) #xff)))
                      (aset out (+ offset 9)  (logxor (aref data (+ offset 9))  (logand (ash w2 -16) #xff)))
                      (aset out (+ offset 10) (logxor (aref data (+ offset 10)) (logand (ash w2 -8)  #xff)))
                      (aset out (+ offset 11) (logxor (aref data (+ offset 11)) (logand w2 #xff)))
                      (aset out (+ offset 12) (logxor (aref data (+ offset 12)) (logand (ash w3 -24) #xff)))
                      (aset out (+ offset 13) (logxor (aref data (+ offset 13)) (logand (ash w3 -16) #xff)))
                      (aset out (+ offset 14) (logxor (aref data (+ offset 14)) (logand (ash w3 -8)  #xff)))
                      (aset out (+ offset 15) (logxor (aref data (+ offset 15)) (logand w3 #xff))))
                  (let ((pos offset)
                        (wi 0))
                    (while (and (< wi 4) (< pos data-len))
                      (let ((w (aref state wi))
                            (shift 24))
                        (while (and (>= shift 0) (< pos data-len))
                          (aset out pos
                                (logxor (aref data pos)
                                        (logand (ash w (- shift)) #xff)))
                          (setq pos (1+ pos)
                                shift (- shift 8))))
                      (setq wi (1+ wi)))))
                (leff-cipher-kuznyechik--increment-ctr-words ctr)
                (setq offset (+ offset 16)))
              out)
          (fillarray rk 0)
          (fillarray rk-words 0)
          (fillarray ctr 0)
          (fillarray state 0))))))

;; ============================================================================
;; Registration in leff-crypto
;; ============================================================================

(leff-crypto-register-cipher
 #x03 'kuznyechik-ctr
 (list :key-size leff-cipher-kuznyechik-key-size
       :iv-size leff-cipher-kuznyechik-iv-size
       :block-size leff-cipher-kuznyechik-block-size
       :elisp-fn #'leff-cipher-kuznyechik-ctr
       :block-encrypt-fn #'leff-cipher-kuznyechik-encrypt-block
       :feature 'leff-cipher-kuznyechik
       :name-key 'crypto-cipher-kuznyechik-ctr))

(provide 'leff-cipher-kuznyechik)

;;; leff-cipher-kuznyechik.el ends here
