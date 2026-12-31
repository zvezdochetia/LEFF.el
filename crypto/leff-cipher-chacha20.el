;;; leff-cipher-chacha20.el --- Pure ELisp ChaCha20 (RFC 8439) for LEFF -*- lexical-binding: t; -*-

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

;; Reference pure Emacs Lisp implementation of the IETF ChaCha20 stream
;; cipher (RFC 8439) for LEFF, targeting GNU Emacs 27.2+ with zero
;; external dependencies.
;;
;; Parameters (RFC 8439, Sections 2.1-2.4):
;; - Constant sigma:  "expand 32-byte k"
;;                    (#x61707865, #x3320646e, #x79622d32, #x6b206574)
;; - Key size:        256 bits (32 bytes, 8 little-endian u32 words)
;; - Block counter:   32-bit unsigned integer (defaults to 1, matching
;;                    RFC 8439 Section 2.4 / GnuTLS CHACHA20-POLY1305)
;; - Nonce size:      96 bits (12 bytes, 3 little-endian u32 words)
;; - Alternate IV:    16 bytes formatted as 4-byte little-endian initial
;;                    counter followed by 12-byte RFC 8439 nonce (matching
;;                    OpenSSL `chacha20' and `leff-crypto')
;; - Rounds:          20 (10 double rounds: 4 column + 4 diagonal
;;                    quarter-rounds per double round)
;; - Keystream block: 64 bytes (16 little-endian u32 words)
;;
;; All operations work strictly on unibyte strings.  Initial and working
;; cipher state vectors are zeroed in `unwind-protect'.
;;
;; Registers algorithm ID `0x02' (`chacha20') with `leff-crypto'.

;;; Code:

(require 'leff-i18n)
(require 'leff-crypto)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((cipher-chacha20-invalid-state
    . "LEFF ChaCha20: state must be a 16-element vector: %S")
   (cipher-chacha20-invalid-index
    . "LEFF ChaCha20: state word index must be an integer in 0..15: %S")
   (cipher-chacha20-invalid-counter
    . "LEFF ChaCha20: block counter must be an integer in 0..4294967295: %S")
   (cipher-chacha20-invalid-nonce-size
    . "LEFF ChaCha20: nonce must be a 12-byte unibyte string, got %d bytes")
   (cipher-chacha20-counter-with-iv16
    . "LEFF ChaCha20: explicit counter cannot be combined with a 16-byte IV")))

(leff-i18n-register-dict
 'ru
 '((cipher-chacha20-invalid-state
    . "LEFF ChaCha20: состояние должно быть вектором из 16 элементов: %S")
   (cipher-chacha20-invalid-index
    . "LEFF ChaCha20: индекс слова состояния должен быть целым числом от 0 до 15: %S")
   (cipher-chacha20-invalid-counter
    . "LEFF ChaCha20: счётчик блоков должен быть целым числом от 0 до 4294967295: %S")
   (cipher-chacha20-invalid-nonce-size
    . "LEFF ChaCha20: nonce должен быть unibyte-строкой длиной 12 байт, получено %d байт")
   (cipher-chacha20-counter-with-iv16
    . "LEFF ChaCha20: нельзя передавать явный счётчик одновременно с 16-байтным IV")))

;; ============================================================================
;; Public Constants
;; ============================================================================

(defconst leff-cipher-chacha20-key-size 32
  "Key length of ChaCha20 in bytes (256 bits).")

(defconst leff-cipher-chacha20-nonce-size 12
  "Canonical RFC 8439 nonce length of ChaCha20 in bytes (96 bits).")

(defconst leff-cipher-chacha20-iv-size 16
  "Alternate IV length in bytes (4-byte LE counter followed by 12-byte nonce).")

(defconst leff-cipher-chacha20-block-size 64
  "Keystream block size of ChaCha20 in bytes (512 bits).")

(defconst leff-cipher-chacha20-rounds 20
  "Total number of ChaCha20 rounds (10 double rounds).")

(defconst leff-cipher-chacha20-default-counter 1
  "Default initial 32-bit block counter for RFC 8439 ChaCha20.")

(defconst leff-cipher-chacha20-sigma "expand 32-byte k"
  "16-byte ASCII constant string for 256-bit ChaCha20 state initialization.")

;; ============================================================================
;; Internal Constants & Validation Helpers
;; ============================================================================

(defconst leff-cipher-chacha20--mask32 #xffffffff
  "Unsigned 32-bit word bitmask.")

(defconst leff-cipher-chacha20--const-0 #x61707865
  "First little-endian u32 constant word (\"expa\").")

(defconst leff-cipher-chacha20--const-1 #x3320646e
  "Second little-endian u32 constant word (\"nd 3\").")

(defconst leff-cipher-chacha20--const-2 #x79622d32
  "Third little-endian u32 constant word (\"2-by\").")

(defconst leff-cipher-chacha20--const-3 #x6b206574
  "Fourth little-endian u32 constant word (\"te k\").")

(defun leff-cipher-chacha20--assert-unibyte (val arg-name)
  "Signal `leff-crypto-invalid-argument-error' unless VAL is a unibyte string.
ARG-NAME is reported in the localized error message."
  (unless (and (stringp val) (not (multibyte-string-p val)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte arg-name)))))

(defun leff-cipher-chacha20--assert-key (key)
  "Validate that KEY is a 32-byte unibyte string for ChaCha20."
  (leff-cipher-chacha20--assert-unibyte key 'key)
  (unless (= (length key) leff-cipher-chacha20-key-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-key-size
                          'chacha20
                          leff-cipher-chacha20-key-size
                          (length key))))))

(defun leff-cipher-chacha20--assert-counter (counter)
  "Validate that COUNTER is an unsigned 32-bit integer."
  (unless (and (integerp counter)
               (>= counter 0)
               (<= counter leff-cipher-chacha20--mask32))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-chacha20-invalid-counter counter)))))

(defun leff-cipher-chacha20--read-u32-le (bytes offset)
  "Read an unsigned 32-bit little-endian integer from BYTES at OFFSET."
  (logior (aref bytes offset)
          (ash (aref bytes (+ offset 1)) 8)
          (ash (aref bytes (+ offset 2)) 16)
          (ash (aref bytes (+ offset 3)) 24)))

;; ============================================================================
;; Quarter Round & Block Core (RFC 8439, Sections 2.1-2.3)
;; ============================================================================

(defun leff-cipher-chacha20--qround (state a b c d)
  "Apply one ChaCha20 quarter-round in place to STATE at word indices A B C D.
Operates strictly modulo 2^32 with left rotations 16, 12, 8, and 7."
  (let ((m32 leff-cipher-chacha20--mask32)
        (va (aref state a))
        (vb (aref state b))
        (vc (aref state c))
        (vd (aref state d)))
    (setq va (logand (+ va vb) m32)
          vd (logxor vd va)
          vd (logand (logior (ash vd 16) (ash vd -16)) m32)
          vc (logand (+ vc vd) m32)
          vb (logxor vb vc)
          vb (logand (logior (ash vb 12) (ash vb -20)) m32)
          va (logand (+ va vb) m32)
          vd (logxor vd va)
          vd (logand (logior (ash vd 8) (ash vd -24)) m32)
          vc (logand (+ vc vd) m32)
          vb (logxor vb vc)
          vb (logand (logior (ash vb 7) (ash vb -25)) m32))
    (aset state a va)
    (aset state b vb)
    (aset state c vc)
    (aset state d vd)))

(defun leff-cipher-chacha20-quarter-round (state a b c d)
  "Apply RFC 8439 ChaCha20 quarter-round to 16-word STATE at indices A B C D.
STATE must be a 16-element vector of unsigned 32-bit integers and
A, B, C, D must be integers in 0..15.  Mutates and returns STATE."
  (unless (and (vectorp state) (= (length state) 16))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-chacha20-invalid-state state))))
  (dolist (idx (list a b c d))
    (unless (and (integerp idx) (>= idx 0) (< idx 16))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'cipher-chacha20-invalid-index idx)))))
  (let ((m32 leff-cipher-chacha20--mask32))
    (aset state a (logand (aref state a) m32))
    (aset state b (logand (aref state b) m32))
    (aset state c (logand (aref state c) m32))
    (aset state d (logand (aref state d) m32)))
  (leff-cipher-chacha20--qround state a b c d)
  state)

(defun leff-cipher-chacha20--init-state (state key counter nonce nonce-offset)
  "Populate 16-word initial ChaCha20 STATE matrix per RFC 8439 Section 2.3.
KEY is a 32-byte unibyte string, COUNTER is an unsigned 32-bit integer,
and NONCE contains 12 nonce bytes starting at NONCE-OFFSET."
  (aset state 0 leff-cipher-chacha20--const-0)
  (aset state 1 leff-cipher-chacha20--const-1)
  (aset state 2 leff-cipher-chacha20--const-2)
  (aset state 3 leff-cipher-chacha20--const-3)
  (let ((i 0))
    (while (< i 8)
      (aset state (+ 4 i) (leff-cipher-chacha20--read-u32-le key (* i 4)))
      (setq i (1+ i))))
  (aset state 12 (logand counter leff-cipher-chacha20--mask32))
  (aset state 13 (leff-cipher-chacha20--read-u32-le nonce nonce-offset))
  (aset state 14 (leff-cipher-chacha20--read-u32-le nonce (+ nonce-offset 4)))
  (aset state 15 (leff-cipher-chacha20--read-u32-le nonce (+ nonce-offset 8)))
  state)

(defun leff-cipher-chacha20--compute-block (init work)
  "Compute one 20-round ChaCha20 block from 16-word INIT into 16-word WORK.
Performs 10 double rounds (column then diagonal quarter-rounds) on a copy
of INIT and adds INIT back modulo 2^32.  Returns WORK."
  (let ((m32 leff-cipher-chacha20--mask32)
        (i 0))
    (while (< i 16)
      (aset work i (aref init i))
      (setq i (1+ i)))
    (let ((double-round 0))
      (while (< double-round 10)
        ;; Column rounds.
        (leff-cipher-chacha20--qround work 0 4  8 12)
        (leff-cipher-chacha20--qround work 1 5  9 13)
        (leff-cipher-chacha20--qround work 2 6 10 14)
        (leff-cipher-chacha20--qround work 3 7 11 15)
        ;; Diagonal rounds.
        (leff-cipher-chacha20--qround work 0 5 10 15)
        (leff-cipher-chacha20--qround work 1 6 11 12)
        (leff-cipher-chacha20--qround work 2 7  8 13)
        (leff-cipher-chacha20--qround work 3 4  9 14)
        (setq double-round (1+ double-round))))
    (setq i 0)
    (while (< i 16)
      (aset work i (logand (+ (aref work i) (aref init i)) m32))
      (setq i (1+ i))))
  work)

;; ============================================================================
;; Public Block & Stream Encryption API (RFC 8439, Sections 2.3 & 2.4)
;; ============================================================================

(defun leff-cipher-chacha20-block (key counter nonce)
  "Generate a 64-byte RFC 8439 ChaCha20 keystream block in pure Emacs Lisp.
KEY must be a 32-byte unibyte string.  COUNTER must be an unsigned
32-bit integer (0..4294967295).  NONCE must be a 12-byte unibyte string.

Returns a 64-byte unibyte string serialized in little-endian word order."
  (leff-cipher-chacha20--assert-key key)
  (leff-cipher-chacha20--assert-counter counter)
  (leff-cipher-chacha20--assert-unibyte nonce 'nonce)
  (unless (= (length nonce) leff-cipher-chacha20-nonce-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-chacha20-invalid-nonce-size (length nonce)))))
  (let ((init (make-vector 16 0))
        (work (make-vector 16 0))
        (out (make-string leff-cipher-chacha20-block-size 0)))
    (unwind-protect
        (progn
          (leff-cipher-chacha20--init-state init key counter nonce 0)
          (leff-cipher-chacha20--compute-block init work)
          (let ((wi 0)
                (pos 0))
            (while (< wi 16)
              (let ((w (aref work wi)))
                (aset out pos       (logand w #xff))
                (aset out (+ pos 1) (logand (ash w -8) #xff))
                (aset out (+ pos 2) (logand (ash w -16) #xff))
                (aset out (+ pos 3) (logand (ash w -24) #xff)))
              (setq wi (1+ wi)
                    pos (+ pos 4))))
          out)
      (fillarray init 0)
      (fillarray work 0))))

(defun leff-cipher-chacha20-xcrypt (key iv data &optional counter)
  "Encrypt or decrypt unibyte DATA with RFC 8439 ChaCha20 in pure Emacs Lisp.
KEY must be a 32-byte unibyte string.

IV may be either:
- A 12-byte unibyte RFC 8439 nonce; the initial 32-bit block counter is
  taken from COUNTER if non-nil, or `leff-cipher-chacha20-default-counter'
  (1) by default (matching RFC 8439 Section 2.4 and GnuTLS).
- A 16-byte unibyte IV formatted as a 4-byte little-endian initial block
  counter followed by a 12-byte RFC 8439 nonce (matching OpenSSL
  `chacha20' and `leff-crypto'); COUNTER must be nil in this form.

DATA must be a unibyte string of any length.  Returns a unibyte string
of the same length as DATA."
  (leff-cipher-chacha20--assert-key key)
  (leff-cipher-chacha20--assert-unibyte iv 'iv)
  (leff-cipher-chacha20--assert-unibyte data 'data)
  (let* ((iv-len (length iv))
         (nonce-offset 0)
         (ctr nil))
    (cond
     ((= iv-len leff-cipher-chacha20-nonce-size)
      (setq ctr (if (null counter)
                    leff-cipher-chacha20-default-counter
                  counter))
      (leff-cipher-chacha20--assert-counter ctr))
     ((= iv-len leff-cipher-chacha20-iv-size)
      (when (not (null counter))
        (signal 'leff-crypto-invalid-argument-error
                (list (leff-t 'cipher-chacha20-counter-with-iv16))))
      (setq ctr (leff-cipher-chacha20--read-u32-le iv 0)
            nonce-offset 4))
     (t
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-invalid-iv-size
                            'chacha20
                            (list leff-cipher-chacha20-nonce-size
                                  leff-cipher-chacha20-iv-size)
                            iv-len)))))
    (let ((data-len (length data)))
      (if (= data-len 0)
          (unibyte-string)
        (let ((m32 leff-cipher-chacha20--mask32)
              (init (make-vector 16 0))
              (work (make-vector 16 0))
              (out (make-string data-len 0))
              (offset 0))
          (unwind-protect
              (progn
                (leff-cipher-chacha20--init-state init key ctr iv nonce-offset)
                (while (< offset data-len)
                  (aset init 12 ctr)
                  (leff-cipher-chacha20--compute-block init work)
                  (let ((end (min (+ offset leff-cipher-chacha20-block-size)
                                  data-len))
                        (pos offset)
                        (wi 0))
                    (while (and (< wi 16) (< pos end))
                      (let ((w (aref work wi)))
                        (if (<= (+ pos 4) end)
                            (progn
                              (aset out pos
                                    (logxor (aref data pos)
                                            (logand w #xff)))
                              (aset out (+ pos 1)
                                    (logxor (aref data (+ pos 1))
                                            (logand (ash w -8) #xff)))
                              (aset out (+ pos 2)
                                    (logxor (aref data (+ pos 2))
                                            (logand (ash w -16) #xff)))
                              (aset out (+ pos 3)
                                    (logxor (aref data (+ pos 3))
                                            (logand (ash w -24) #xff)))
                              (setq pos (+ pos 4)))
                          (let ((shift 0))
                            (while (< pos end)
                              (aset out pos
                                    (logxor (aref data pos)
                                            (logand (ash w (- shift)) #xff)))
                              (setq pos (1+ pos)
                                    shift (+ shift 8))))))
                      (setq wi (1+ wi))))
                  (setq ctr (logand (1+ ctr) m32)
                        offset (+ offset leff-cipher-chacha20-block-size)))
                out)
            (fillarray init 0)
            (fillarray work 0)))))))

;; ============================================================================
;; Registration in leff-crypto
;; ============================================================================

(leff-crypto-register-cipher
 #x02 'chacha20
 (list :key-size leff-cipher-chacha20-key-size
       :iv-size leff-cipher-chacha20-nonce-size
       :alt-iv-sizes (list leff-cipher-chacha20-iv-size)
       :block-size leff-cipher-chacha20-block-size
       :elisp-fn #'leff-cipher-chacha20-xcrypt
       :gnutls-aead-alg 'CHACHA20-POLY1305
       :openssl-name "chacha20"
       :feature 'leff-cipher-chacha20
       :name-key 'crypto-cipher-chacha20))

(provide 'leff-cipher-chacha20)

;;; leff-cipher-chacha20.el ends here
