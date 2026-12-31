;;; leff-cipher-aes.el --- Pure ELisp AES-256-CTR (FIPS 197 / SP 800-38A) for LEFF -*- lexical-binding: t; -*-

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

;; Reference pure Emacs Lisp implementation of AES-256 in Counter (CTR)
;; mode for LEFF, conforming to NIST FIPS 197 and NIST SP 800-38A,
;; targeting GNU Emacs 27.2+ with zero external dependencies.
;;
;; Parameters:
;; - Key size:        256 bits (32 bytes, Nk = 8 words)
;; - Block size:      128 bits (16 bytes, Nb = 4 words)
;; - Rounds:          14 (Nr = 14; 15 round keys = 240 bytes)
;; - Mode:            CTR with 16-byte initial counter block (IV),
;;                    incremented as an unsigned 128-bit big-endian
;;                    integer modulo 2^128, byte-for-byte compatible
;;                    with OpenSSL `aes-256-ctr' and GnuTLS.
;;
;; All operations work strictly on unibyte strings.  Expanded round-key
;; schedules, cipher state vectors, and counter blocks are zeroed in
;; `unwind-protect'.
;;
;; Registers algorithm ID `0x01' (`aes-256-ctr') with `leff-crypto'.

;;; Code:

(require 'leff-i18n)
(require 'leff-crypto)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((cipher-aes-invalid-block-size
    . "LEFF AES-256: block must be a 16-byte unibyte string, got %d bytes")
   (cipher-aes-invalid-round-keys
    . "LEFF AES-256: round-key schedule must be a 240-element vector: %S")))

(leff-i18n-register-dict
 'ru
 '((cipher-aes-invalid-block-size
    . "LEFF AES-256: блок должен быть unibyte-строкой длиной 16 байт, получено %d байт")
   (cipher-aes-invalid-round-keys
    . "LEFF AES-256: расписание раундовых ключей должно быть вектором из 240 элементов: %S")))

;; ============================================================================
;; Public Constants
;; ============================================================================

(defconst leff-cipher-aes-256-key-size 32
  "Key length of AES-256 in bytes (256 bits).")

(defconst leff-cipher-aes-256-block-size 16
  "Block size of AES in bytes (128 bits).")

(defconst leff-cipher-aes-256-iv-size 16
  "Initial counter block (IV) size of AES-256-CTR in bytes (128 bits).")

(defconst leff-cipher-aes-256-rounds 14
  "Number of encryption rounds in AES-256 (Nr = 14, 15 round keys).")

;; ============================================================================
;; FIPS 197 Tables (S-box, Rcon, GF(2^8) xtime)
;; ============================================================================

(defconst leff-cipher-aes--sbox
  [#x63 #x7c #x77 #x7b #xf2 #x6b #x6f #xc5 #x30 #x01 #x67 #x2b #xfe #xd7 #xab #x76
   #xca #x82 #xc9 #x7d #xfa #x59 #x47 #xf0 #xad #xd4 #xa2 #xaf #x9c #xa4 #x72 #xc0
   #xb7 #xfd #x93 #x26 #x36 #x3f #xf7 #xcc #x34 #xa5 #xe5 #xf1 #x71 #xd8 #x31 #x15
   #x04 #xc7 #x23 #xc3 #x18 #x96 #x05 #x9a #x07 #x12 #x80 #xe2 #xeb #x27 #xb2 #x75
   #x09 #x83 #x2c #x1a #x1b #x6e #x5a #xa0 #x52 #x3b #xd6 #xb3 #x29 #xe3 #x2f #x84
   #x53 #xd1 #x00 #xed #x20 #xfc #xb1 #x5b #x6a #xcb #xbe #x39 #x4a #x4c #x58 #xcf
   #xd0 #xef #xaa #xfb #x43 #x4d #x33 #x85 #x45 #xf9 #x02 #x7f #x50 #x3c #x9f #xa8
   #x51 #xa3 #x40 #x8f #x92 #x9d #x38 #xf5 #xbc #xb6 #xda #x21 #x10 #xff #xf3 #xd2
   #xcd #x0c #x13 #xec #x5f #x97 #x44 #x17 #xc4 #xa7 #x7e #x3d #x64 #x5d #x19 #x73
   #x60 #x81 #x4f #xdc #x22 #x2a #x90 #x88 #x46 #xee #xb8 #x14 #xde #x5e #x0b #xdb
   #xe0 #x32 #x3a #x0a #x49 #x06 #x24 #x5c #xc2 #xd3 #xac #x62 #x91 #x95 #xe4 #x79
   #xe7 #xc8 #x37 #x6d #x8d #xd5 #x4e #xa9 #x6c #x56 #xf4 #xea #x65 #x7a #xae #x08
   #xba #x78 #x25 #x2e #x1c #xa6 #xb4 #xc6 #xe8 #xdd #x74 #x1f #x4b #xbd #x8b #x8a
   #x70 #x3e #xb5 #x66 #x48 #x03 #xf6 #x0e #x61 #x35 #x57 #xb9 #x86 #xc1 #x1d #x9e
   #xe1 #xf8 #x98 #x11 #x69 #xd9 #x8e #x94 #x9b #x1e #x87 #xe9 #xce #x55 #x28 #xdf
   #x8c #xa1 #x89 #x0d #xbf #xe6 #x42 #x68 #x41 #x99 #x2d #x0f #xb0 #x54 #xbb #x16]
  "FIPS 197 forward Rijndael S-box substitution table (256 bytes).")

(defconst leff-cipher-aes--rcon
  [#x00 #x01 #x02 #x04 #x08 #x10 #x20 #x40 #x80 #x1b #x36]
  "FIPS 197 round constant byte values Rcon[1..10] in GF(2^8).
AES-256 key expansion uses indices 1 through 7.")

(defun leff-cipher-aes--gf-xtime (b)
  "Multiply byte B by 0x02 in GF(2^8) modulo x^8 + x^4 + x^3 + x + 1 (0x11b)."
  (let ((shifted (ash b 1)))
    (if (= (logand shifted #x100) 0)
        shifted
      (logxor (logand shifted #xff) #x1b))))

(defconst leff-cipher-aes--xtime-table
  (let ((tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (aset tbl i (leff-cipher-aes--gf-xtime i))
      (setq i (1+ i)))
    tbl)
  "Precomputed 256-byte lookup table for multiplication by 0x02 in GF(2^8).")

;; ============================================================================
;; GF(2^8) Arithmetic & Key Expansion (FIPS 197, Section 5.2)
;; ============================================================================

(defun leff-cipher-aes-gf-mul (a b)
  "Multiply bytes A and B in GF(2^8) modulo x^8 + x^4 + x^3 + x + 1.
A and B are reduced modulo 256; returns an integer in 0..255."
  (let ((x (logand a #xff))
        (y (logand b #xff))
        (acc 0)
        (bit 0))
    (while (< bit 8)
      (unless (= (logand y 1) 0)
        (setq acc (logxor acc x)))
      (setq x (aref leff-cipher-aes--xtime-table x)
            y (ash y -1)
            bit (1+ bit)))
    acc))

(defun leff-cipher-aes--assert-unibyte (val arg-name)
  "Signal `leff-crypto-invalid-argument-error' unless VAL is a unibyte string.
ARG-NAME is reported in the localized error message."
  (unless (and (stringp val) (not (multibyte-string-p val)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte arg-name)))))

(defun leff-cipher-aes--assert-key (key)
  "Validate that KEY is a 32-byte unibyte string for AES-256."
  (leff-cipher-aes--assert-unibyte key 'key)
  (unless (= (length key) leff-cipher-aes-256-key-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-key-size
                          'aes-256-ctr
                          leff-cipher-aes-256-key-size
                          (length key))))))

(defun leff-cipher-aes-expand-key (key)
  "Expand 32-byte unibyte KEY into a 240-byte AES-256 round-key vector.
Produces 15 round keys (60 32-bit words, 240 bytes) per FIPS 197
Section 5.2 (Nk = 8, Nr = 14).

Callers should zero the returned vector with `(fillarray rk 0)' once
it is no longer needed."
  (leff-cipher-aes--assert-key key)
  (let ((rk (make-vector 240 0))
        (sbox leff-cipher-aes--sbox)
        (rcon leff-cipher-aes--rcon)
        (i 0))
    ;; Copy the initial 8 words (32 bytes) directly from KEY.
    (while (< i 32)
      (aset rk i (aref key i))
      (setq i (1+ i)))
    ;; Expand words W[8..59] (byte offsets 32..239).
    (let ((word 8)
          (pos 32))
      (while (< word 60)
        (let ((t0 (aref rk (- pos 4)))
              (t1 (aref rk (- pos 3)))
              (t2 (aref rk (- pos 2)))
              (t3 (aref rk (- pos 1)))
              (rem (logand word 7)))
          (cond
           ;; word mod 8 == 0: SubWord(RotWord(temp)) XOR Rcon[word / 8].
           ((= rem 0)
            (let ((nt0 (logxor (aref sbox t1) (aref rcon (ash word -3))))
                  (nt1 (aref sbox t2))
                  (nt2 (aref sbox t3))
                  (nt3 (aref sbox t0)))
              (setq t0 nt0
                    t1 nt1
                    t2 nt2
                    t3 nt3)))
           ;; word mod 8 == 4: SubWord(temp) (AES-256 Nk > 6 rule).
           ((= rem 4)
            (setq t0 (aref sbox t0)
                  t1 (aref sbox t1)
                  t2 (aref sbox t2)
                  t3 (aref sbox t3))))
          (aset rk pos       (logxor (aref rk (- pos 32)) t0))
          (aset rk (+ pos 1) (logxor (aref rk (- pos 31)) t1))
          (aset rk (+ pos 2) (logxor (aref rk (- pos 30)) t2))
          (aset rk (+ pos 3) (logxor (aref rk (- pos 29)) t3)))
        (setq word (1+ word)
              pos (+ pos 4))))
    rk))

;; ============================================================================
;; FIPS 197 Round Transformations (Column-Major 4x4 State Vector)
;; ============================================================================

(defun leff-cipher-aes--add-round-key (state round-keys round)
  "XOR the 16-byte ROUND-th round key from ROUND-KEYS into STATE in place."
  (let ((base (ash round 4))
        (i 0))
    (while (< i 16)
      (aset state i (logxor (aref state i) (aref round-keys (+ base i))))
      (setq i (1+ i)))))

(defun leff-cipher-aes--sub-bytes (state)
  "Apply FIPS 197 SubBytes transformation to 16-byte STATE in place."
  (let ((sbox leff-cipher-aes--sbox)
        (i 0))
    (while (< i 16)
      (aset state i (aref sbox (aref state i)))
      (setq i (1+ i)))))

(defun leff-cipher-aes--shift-rows (state)
  "Apply FIPS 197 ShiftRows transformation to column-major STATE in place.
Row 0 (0,4,8,12) is unchanged; row 1 (1,5,9,13) shifts left by 1;
row 2 (2,6,10,14) shifts left by 2; row 3 (3,7,11,15) shifts left by 3."
  ;; Row 1: left by 1.
  (let ((tmp (aref state 1)))
    (aset state 1  (aref state 5))
    (aset state 5  (aref state 9))
    (aset state 9  (aref state 13))
    (aset state 13 tmp))
  ;; Row 2: left by 2.
  (let ((tmp2 (aref state 2))
        (tmp6 (aref state 6)))
    (aset state 2  (aref state 10))
    (aset state 10 tmp2)
    (aset state 6  (aref state 14))
    (aset state 14 tmp6))
  ;; Row 3: left by 3 (equivalently, right by 1).
  (let ((tmp (aref state 15)))
    (aset state 15 (aref state 11))
    (aset state 11 (aref state 7))
    (aset state 7  (aref state 3))
    (aset state 3  tmp)))

(defun leff-cipher-aes--mix-columns (state)
  "Apply FIPS 197 MixColumns transformation in GF(2^8) to STATE in place.
Each 4-byte column is multiplied by the fixed polynomial
a(x) = {03}x^3 + {01}x^2 + {01}x + {02} modulo x^4 + 1."
  (let ((xtime leff-cipher-aes--xtime-table)
        (col 0))
    (while (< col 16)
      (let* ((a0 (aref state col))
             (a1 (aref state (+ col 1)))
             (a2 (aref state (+ col 2)))
             (a3 (aref state (+ col 3)))
             (tval (logxor a0 a1 a2 a3)))
        (aset state col       (logxor a0 tval (aref xtime (logxor a0 a1))))
        (aset state (+ col 1) (logxor a1 tval (aref xtime (logxor a1 a2))))
        (aset state (+ col 2) (logxor a2 tval (aref xtime (logxor a2 a3))))
        (aset state (+ col 3) (logxor a3 tval (aref xtime (logxor a3 a0)))))
      (setq col (+ col 4)))))

(defun leff-cipher-aes--encrypt-state (state round-keys)
  "Encrypt 16-byte STATE vector in place using 240-byte AES-256 ROUND-KEYS.
Performs initial AddRoundKey, 13 full rounds (SubBytes, ShiftRows,
MixColumns, AddRoundKey), and final round 14 without MixColumns."
  (leff-cipher-aes--add-round-key state round-keys 0)
  (let ((round 1))
    (while (< round leff-cipher-aes-256-rounds)
      (leff-cipher-aes--sub-bytes state)
      (leff-cipher-aes--shift-rows state)
      (leff-cipher-aes--mix-columns state)
      (leff-cipher-aes--add-round-key state round-keys round)
      (setq round (1+ round))))
  (leff-cipher-aes--sub-bytes state)
  (leff-cipher-aes--shift-rows state)
  (leff-cipher-aes--add-round-key state round-keys leff-cipher-aes-256-rounds)
  state)

;; ============================================================================
;; Single-Block Encryption & CTR Stream Mode (NIST SP 800-38A)
;; ============================================================================

(defun leff-cipher-aes--increment-ctr (ctr)
  "Increment 16-byte big-endian counter vector CTR in place by 1 (mod 2^128)."
  (let ((pos 15)
        (carry 1))
    (while (and (>= pos 0) (> carry 0))
      (let ((sum (+ (aref ctr pos) carry)))
        (aset ctr pos (logand sum #xff))
        (setq carry (ash sum -8)
              pos (1- pos)))))
  ctr)

(defun leff-cipher-aes-encrypt-block-with-schedule (round-keys block)
  "Encrypt 16-byte unibyte BLOCK using pre-expanded 240-byte ROUND-KEYS.
Returns a 16-byte unibyte ciphertext string."
  (unless (and (vectorp round-keys) (= (length round-keys) 240))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-aes-invalid-round-keys round-keys))))
  (leff-cipher-aes--assert-unibyte block 'block)
  (unless (= (length block) leff-cipher-aes-256-block-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-aes-invalid-block-size (length block)))))
  (let ((state (make-vector 16 0))
        (out (make-string 16 0)))
    (unwind-protect
        (progn
          (let ((i 0))
            (while (< i 16)
              (aset state i (aref block i))
              (setq i (1+ i))))
          (leff-cipher-aes--encrypt-state state round-keys)
          (let ((i 0))
            (while (< i 16)
              (aset out i (aref state i))
              (setq i (1+ i))))
          out)
      (fillarray state 0))))

(defun leff-cipher-aes-256-encrypt-block (key block)
  "Encrypt a single 16-byte unibyte BLOCK with 32-byte unibyte KEY (AES-256).
Returns a 16-byte unibyte ciphertext string."
  (let ((rk (leff-cipher-aes-expand-key key)))
    (unwind-protect
        (leff-cipher-aes-encrypt-block-with-schedule rk block)
      (fillarray rk 0))))

(defun leff-cipher-aes-256-ctr (key iv data)
  "Encrypt or decrypt unibyte DATA with AES-256-CTR in pure Emacs Lisp.
KEY must be a 32-byte unibyte string.  IV must be a 16-byte unibyte
initial counter block incremented as a 128-bit big-endian unsigned
integer per NIST SP 800-38A (byte-for-byte compatible with OpenSSL
`aes-256-ctr' and GnuTLS).  DATA must be a unibyte string of any length.

Returns a unibyte string of the same length as DATA."
  (leff-cipher-aes--assert-key key)
  (leff-cipher-aes--assert-unibyte iv 'iv)
  (unless (= (length iv) leff-cipher-aes-256-iv-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-iv-size
                          'aes-256-ctr
                          (list leff-cipher-aes-256-iv-size)
                          (length iv)))))
  (leff-cipher-aes--assert-unibyte data 'data)
  (let ((data-len (length data)))
    (if (= data-len 0)
        (unibyte-string)
      (let ((rk (leff-cipher-aes-expand-key key))
            (ctr (make-vector 16 0))
            (state (make-vector 16 0))
            (out (make-string data-len 0))
            (offset 0))
        (unwind-protect
            (progn
              ;; Load initial 128-bit counter block from IV.
              (let ((i 0))
                (while (< i 16)
                  (aset ctr i (aref iv i))
                  (setq i (1+ i))))
              ;; Generate keystream blocks and XOR with DATA.
              (while (< offset data-len)
                (let ((i 0))
                  (while (< i 16)
                    (aset state i (aref ctr i))
                    (setq i (1+ i))))
                (leff-cipher-aes--encrypt-state state rk)
                (let ((chunk (min 16 (- data-len offset)))
                      (j 0))
                  (while (< j chunk)
                    (aset out (+ offset j)
                          (logxor (aref data (+ offset j))
                                  (aref state j)))
                    (setq j (1+ j))))
                (leff-cipher-aes--increment-ctr ctr)
                (setq offset (+ offset 16)))
              out)
          (fillarray rk 0)
          (fillarray ctr 0)
          (fillarray state 0))))))

;; ============================================================================
;; Registration in leff-crypto
;; ============================================================================

(leff-crypto-register-cipher
 #x01 'aes-256-ctr
 (list :key-size leff-cipher-aes-256-key-size
       :iv-size leff-cipher-aes-256-iv-size
       :block-size leff-cipher-aes-256-block-size
       :elisp-fn #'leff-cipher-aes-256-ctr
       :block-encrypt-fn #'leff-cipher-aes-256-encrypt-block
       :gnutls-ctr-alg 'AES-256-CTR
       :gnutls-cbc-alg 'AES-256-CBC
       :openssl-name "aes-256-ctr"
       :feature 'leff-cipher-aes
       :name-key 'crypto-cipher-aes-256-ctr))

(provide 'leff-cipher-aes)

;;; leff-cipher-aes.el ends here
