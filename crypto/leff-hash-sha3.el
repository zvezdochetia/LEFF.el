;;; leff-hash-sha3.el --- Pure ELisp SHA3-512 (FIPS 202) for LEFF -*- lexical-binding: t; -*-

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

;; Reference pure Emacs Lisp implementation of SHA3-512 (NIST FIPS 202)
;; for LEFF, targeting GNU Emacs 27.2+ with native bignum support.
;;
;; Parameters (FIPS 202, Section 6.1):
;; - Permutation:      Keccak-f[1600] (b = 1600 bits, w = 64 bits, 24 rounds)
;; - Rate (r):         576 bits (72 bytes, 9 lanes)
;; - Capacity (c):     1024 bits (128 bytes, 16 lanes)
;; - Output length:    512 bits (64 bytes, 8 lanes)
;; - Domain separator: 0x06 (SHA-3 `01` suffix + pad10*1 start bit)
;; - Final pad bit:    0x80 at byte index 71 (ORed with 0x06 if len mod 72 = 71)
;;
;; All operations work strictly on unibyte strings and unsigned 64-bit
;; lanes masked with `#xffffffffffffffff'.  Intermediate sponge state
;; and the final padded block buffer are zeroed in `unwind-protect'.
;;
;; Registers algorithm ID `0x01' (`sha3-512') with `leff-crypto'.

;;; Code:

(require 'leff-i18n)
(require 'leff-sec)
(require 'leff-crypto)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((hash-sha3-invalid-state
    . "LEFF SHA3-512: Keccak-f[1600] state must be a 25-element vector: %S")))

(leff-i18n-register-dict
 'ru
 '((hash-sha3-invalid-state
    . "LEFF SHA3-512: состояние Keccak-f[1600] должно быть вектором из 25 элементов: %S")))

;; ============================================================================
;; Public Constants
;; ============================================================================

(defconst leff-hash-sha3-512-block-size 72
  "Rate (internal block size) of SHA3-512 in bytes (576 bits).")

(defconst leff-hash-sha3-512-digest-size 64
  "Digest output length of SHA3-512 in bytes (512 bits).")

;; ============================================================================
;; FIPS 202 Keccak-f[1600] Constants
;; ============================================================================

(defconst leff-hash-sha3--mask64 #xffffffffffffffff
  "Unsigned 64-bit lane bitmask.")

(defconst leff-hash-sha3--domain-sep #x06
  "SHA-3 domain separation byte (`01` suffix plus leading pad10*1 bit).")

(defconst leff-hash-sha3--pad-final #x80
  "Final bit of pad10*1 applied to the last byte of the rate block.")

(defconst leff-hash-sha3--rc
  [#x0000000000000001
   #x0000000000008082
   #x800000000000808a
   #x8000000080008000
   #x000000000000808b
   #x0000000080000001
   #x8000000080008081
   #x8000000000008009
   #x000000000000008a
   #x0000000000000088
   #x0000000080008009
   #x000000008000000a
   #x000000008000808b
   #x800000000000008b
   #x8000000000008089
   #x8000000000008003
   #x8000000000008002
   #x8000000000000080
   #x000000000000800a
   #x800000008000000a
   #x8000000080008081
   #x8000000000008080
   #x0000000080000001
   #x8000000080008008]
  "FIPS 202 iota round constants RC[0..23] for Keccak-f[1600].")

(defconst leff-hash-sha3--rot-offsets
  [1 3 6 10 15 21 28 36 45 55 2 14 27 41 56 8 25 43 62 18 39 61 20 44]
  "FIPS 202 rho left-rotation offsets along the 24-lane pi cycle.")

(defconst leff-hash-sha3--pi-lanes
  [10 7 11 17 18 3 5 16 8 21 24 4 15 23 19 13 12 2 20 14 22 9 6 1]
  "Destination lane indices (`x + 5*y') along the 24-lane pi cycle.")

;; ============================================================================
;; Keccak-f[1600] Permutation
;; ============================================================================

(defun leff-hash-sha3-keccak-f1600 (state)
  "Apply the 24-round Keccak-f[1600] permutation to STATE in place.
STATE must be a 25-element vector of unsigned 64-bit integers ordered
by lane index `x + 5*y' (x, y in 0..4).  Each round performs theta,
rho, pi, chi, and iota strictly over 64-bit unsigned lanes.
Returns STATE."
  (unless (and (vectorp state) (= (length state) 25))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'hash-sha3-invalid-state state))))
  (let ((m64 leff-hash-sha3--mask64)
        (rc leff-hash-sha3--rc)
        (rot-offsets leff-hash-sha3--rot-offsets)
        (pi-lanes leff-hash-sha3--pi-lanes)
        (round 0))
    (while (< round 24)
      ;; 1. Theta: column parity and diffusion.
      (let* ((c0 (logxor (aref state 0) (aref state 5) (aref state 10)
                         (aref state 15) (aref state 20)))
             (c1 (logxor (aref state 1) (aref state 6) (aref state 11)
                         (aref state 16) (aref state 21)))
             (c2 (logxor (aref state 2) (aref state 7) (aref state 12)
                         (aref state 17) (aref state 22)))
             (c3 (logxor (aref state 3) (aref state 8) (aref state 13)
                         (aref state 18) (aref state 23)))
             (c4 (logxor (aref state 4) (aref state 9) (aref state 14)
                         (aref state 19) (aref state 24)))
             (d0 (logxor c4 (logand (logior (ash c1 1) (ash c1 -63)) m64)))
             (d1 (logxor c0 (logand (logior (ash c2 1) (ash c2 -63)) m64)))
             (d2 (logxor c1 (logand (logior (ash c3 1) (ash c3 -63)) m64)))
             (d3 (logxor c2 (logand (logior (ash c4 1) (ash c4 -63)) m64)))
             (d4 (logxor c3 (logand (logior (ash c0 1) (ash c0 -63)) m64)))
             (j 0))
        (while (< j 25)
          (aset state j       (logxor (aref state j)       d0))
          (aset state (+ j 1) (logxor (aref state (+ j 1)) d1))
          (aset state (+ j 2) (logxor (aref state (+ j 2)) d2))
          (aset state (+ j 3) (logxor (aref state (+ j 3)) d3))
          (aset state (+ j 4) (logxor (aref state (+ j 4)) d4))
          (setq j (+ j 5))))
      ;; 2 & 3. Rho (lane rotation) followed by Pi (lane permutation).
      ;; Lane (0,0) has rotation offset 0 and maps to itself.
      (let ((current (aref state 1))
            (idx 0))
        (while (< idx 24)
          (let* ((dest (aref pi-lanes idx))
                 (next (aref state dest))
                 (r (aref rot-offsets idx)))
            (aset state dest
                  (logand (logior (ash current r)
                                  (ash current (- r 64)))
                          m64))
            (setq current next
                  idx (1+ idx)))))
      ;; 4. Chi: row-wise nonlinear mixing.
      (let ((j 0))
        (while (< j 25)
          (let ((t0 (aref state j))
                (t1 (aref state (+ j 1)))
                (t2 (aref state (+ j 2)))
                (t3 (aref state (+ j 3)))
                (t4 (aref state (+ j 4))))
            (aset state j       (logxor t0 (logand (logxor t1 m64) t2)))
            (aset state (+ j 1) (logxor t1 (logand (logxor t2 m64) t3)))
            (aset state (+ j 2) (logxor t2 (logand (logxor t3 m64) t4)))
            (aset state (+ j 3) (logxor t3 (logand (logxor t4 m64) t0)))
            (aset state (+ j 4) (logxor t4 (logand (logxor t0 m64) t1))))
          (setq j (+ j 5))))
      ;; 5. Iota: round constant injection into lane (0,0).
      (aset state 0 (logxor (aref state 0) (aref rc round)))
      (setq round (1+ round))))
  state)

;; ============================================================================
;; Sponge Absorption & SHA3-512 Entry Point
;; ============================================================================

(defun leff-hash-sha3--absorb-block (state block offset)
  "XOR a 72-byte (9-lane) little-endian rate block into STATE and permute.
Reads bytes `OFFSET .. OFFSET + 71' from unibyte string BLOCK."
  (let ((lane 0)
        (p offset))
    (while (< lane 9)
      (aset state lane
            (logxor (aref state lane)
                    (logior (aref block p)
                            (ash (aref block (+ p 1)) 8)
                            (ash (aref block (+ p 2)) 16)
                            (ash (aref block (+ p 3)) 24)
                            (ash (aref block (+ p 4)) 32)
                            (ash (aref block (+ p 5)) 40)
                            (ash (aref block (+ p 6)) 48)
                            (ash (aref block (+ p 7)) 56))))
      (setq lane (1+ lane)
            p (+ p 8))))
  (leff-hash-sha3-keccak-f1600 state))

(defun leff-hash-sha3-512 (data)
  "Compute FIPS 202 SHA3-512 digest of unibyte string DATA in pure ELisp.
Signals `leff-crypto-invalid-argument-error' if DATA is not a unibyte
string.  Returns a 64-byte raw binary unibyte string."
  (unless (and (stringp data) (not (multibyte-string-p data)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte 'data))))
  (let* ((rate leff-hash-sha3-512-block-size)
         (len (length data))
         (state (make-vector 25 0))
         (final-block (make-string rate 0))
         (out (make-string leff-hash-sha3-512-digest-size 0))
         (offset 0))
    (unwind-protect
        (progn
          ;; Absorb all complete 72-byte blocks directly from DATA.
          (while (<= (+ offset rate) len)
            (leff-hash-sha3--absorb-block state data offset)
            (setq offset (+ offset rate)))
          ;; Build and absorb the final padded block:
          ;; remaining bytes || 0x06 || 0x00* || (|= 0x80 at byte 71).
          (let ((rem (- len offset))
                (i 0))
            (while (< i rem)
              (aset final-block i (aref data (+ offset i)))
              (setq i (1+ i)))
            (aset final-block rem leff-hash-sha3--domain-sep)
            (aset final-block (1- rate)
                  (logior (aref final-block (1- rate))
                          leff-hash-sha3--pad-final))
            (leff-hash-sha3--absorb-block state final-block 0))
          ;; Squeeze 64 bytes (8 little-endian 64-bit lanes; d < r so 1 block).
          (let ((lane 0)
                (pos 0))
            (while (< lane 8)
              (let ((val (aref state lane)))
                (aset out pos       (logand val #xff))
                (aset out (+ pos 1) (logand (ash val -8)  #xff))
                (aset out (+ pos 2) (logand (ash val -16) #xff))
                (aset out (+ pos 3) (logand (ash val -24) #xff))
                (aset out (+ pos 4) (logand (ash val -32) #xff))
                (aset out (+ pos 5) (logand (ash val -40) #xff))
                (aset out (+ pos 6) (logand (ash val -48) #xff))
                (aset out (+ pos 7) (logand (ash val -56) #xff)))
              (setq lane (1+ lane)
                    pos (+ pos 8))))
          out)
      ;; Zero sensitive sponge state and final block buffer.
      (fillarray state 0)
      (leff-sec-wipe-string final-block))))

;; ============================================================================
;; Registration in leff-crypto
;; ============================================================================

(leff-crypto-register-hash
 #x01 'sha3-512
 (list :digest-size leff-hash-sha3-512-digest-size
       :block-size leff-hash-sha3-512-block-size
       :elisp-fn #'leff-hash-sha3-512
       :gnutls-alg 'SHA3-512
       :feature 'leff-hash-sha3
       :name-key 'crypto-hash-sha3-512))

(provide 'leff-hash-sha3)

;;; leff-hash-sha3.el ends here
