;;; leff-cipher-camellia.el --- Pure ELisp Camellia-256-CTR (RFC 3713) for LEFF -*- lexical-binding: t; -*-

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

;; Reference pure Emacs Lisp implementation of the Camellia-256 block
;; cipher (RFC 3713) in Counter (CTR) mode for LEFF, targeting
;; GNU Emacs 27.2+ with zero external dependencies.
;;
;; Parameters (RFC 3713):
;; - Key size:        256 bits (32 bytes: KL || KR)
;; - Block size:      128 bits (16 bytes)
;; - Rounds:          24 Feistel rounds with 3 FL/FLINV layers
;;                    (after rounds 6, 12, and 18) plus pre- and
;;                    post-whitening
;; - Subkeys:         34 x 64-bit subkeys (kw1..kw4, k1..k24, and
;;                    FL/FLINV keys ke1..ke6, also denoted kl1..kl6),
;;                    derived from KL, KR, KA, and KB using 64-bit
;;                    constants Sigma1..Sigma6
;; - S-boxes:         Full SBOX1 (256 bytes) with SBOX2..SBOX4 derived
;;                    per RFC 3713 Section 2.4.4, folded into four
;;                    32-bit SP lookup tables (sp1110, sp0222, sp3033,
;;                    sp4404) for fast, exact pure-ELisp execution
;; - Mode:            CTR with 16-byte initial counter block (IV),
;;                    incremented as an unsigned 128-bit big-endian
;;                    integer modulo 2^128, byte-for-byte compatible
;;                    with OpenSSL `camellia-256-ctr' and GnuTLS
;;
;; All operations work strictly on unibyte strings.  Expanded subkey
;; schedules, intermediate key-schedule halves, cipher states, and
;; counter blocks are zeroed in `unwind-protect'.
;;
;; Registers algorithm ID `0x04' (`camellia-256-ctr') with `leff-crypto'.

;;; Code:

(require 'leff-i18n)
(require 'leff-crypto)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((cipher-camellia-invalid-block-size
    . "LEFF Camellia-256: block must be a 16-byte unibyte string, got %d bytes")
   (cipher-camellia-invalid-round-keys
    . "LEFF Camellia-256: round-key schedule must be a 68-element vector: %S")))

(leff-i18n-register-dict
 'ru
 '((cipher-camellia-invalid-block-size
    . "LEFF Camellia-256: блок должен быть unibyte-строкой длиной 16 байт, получено %d байт")
   (cipher-camellia-invalid-round-keys
    . "LEFF Camellia-256: расписание раундовых ключей должно быть вектором из 68 элементов: %S")))

(unless (leff-i18n-has-key-p 'crypto-cipher-camellia-256-ctr 'en)
  (leff-i18n-register-dict
   'en
   '((crypto-cipher-camellia-256-ctr . "Camellia-256-CTR"))))

(unless (leff-i18n-has-key-p 'crypto-cipher-camellia-256-ctr 'ru)
  (leff-i18n-register-dict
   'ru
   '((crypto-cipher-camellia-256-ctr . "Camellia-256-CTR"))))

;; ============================================================================
;; Public Constants
;; ============================================================================

(defconst leff-cipher-camellia-256-key-size 32
  "Key length of Camellia-256 in bytes (256 bits).")

(defconst leff-cipher-camellia-256-block-size 16
  "Block size of Camellia in bytes (128 bits).")

(defconst leff-cipher-camellia-256-iv-size 16
  "Initial counter block (IV) size of Camellia-256-CTR in bytes (128 bits).")

(defconst leff-cipher-camellia-256-rounds 24
  "Number of Feistel encryption rounds in Camellia-256.")

;; ============================================================================
;; RFC 3713 Tables: SBOX1..SBOX4, Combined SP Tables & Sigma[1..6]
;; ============================================================================

(defconst leff-cipher-camellia--mask32 #xffffffff
  "Unsigned 32-bit word bitmask.")

(defconst leff-cipher-camellia--sbox1
  [112 130  44 236 179  39 192 229 228 133  87  53 234  12 174  65
    35 239 107 147  69  25 165  33 237  14  79  78  29 101 146 189
   134 184 175 143 124 235  31 206  62  48 220  95  94 197  11  26
   166 225  57 202 213  71  93  61 217   1  90 214  81  86 108  77
   139  13 154 102 251 204 176  45 116  18  43  32 240 177 132 153
   223  76 203 194  52 126 118   5 109 183 169  49 209  23   4 215
    20  88  58  97 222  27  17  28  50  15 156  22  83  24 242  34
   254  68 207 178 195 181 122 145  36   8 232 168  96 252 105  80
   170 208 160 125 161 137  98 151  84  91  30 149 224 255 100 210
    16 196   0  72 163 247 117 219 138   3 230 218   9  63 221 148
   135  92 131   2 205  74 144  51 115 103 246 243 157 127 191 226
    82 155 216  38 200  55 198  59 129 150 111  75  19 190  99  46
   233 121 167 140 159 110 188 142  41 245 249 182  47 253 180  89
   120 152   6 106 231  70 113 186 212  37 171  66 136 162 141 250
   114   7 185  85 248 238 172  10  54  73  42 104  60  56 241 164
    64  40 211 123 187 201  67 193  21 227 173 244 119 199 128 158]
  "RFC 3713 Section 2.4.4 Camellia S-box table SBOX1 (256 bytes).")

(defconst leff-cipher-camellia--sbox2
  (let ((s1 leff-cipher-camellia--sbox1)
        (tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (let ((v (aref s1 i)))
        (aset tbl i (logand (logior (ash v 1) (ash v -7)) #xff)))
      (setq i (1+ i)))
    tbl)
  "RFC 3713 Camellia SBOX2: `SBOX2[x] = SBOX1[x] <<< 1'.")

(defconst leff-cipher-camellia--sbox3
  (let ((s1 leff-cipher-camellia--sbox1)
        (tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (let ((v (aref s1 i)))
        (aset tbl i (logand (logior (ash v -1) (ash v 7)) #xff)))
      (setq i (1+ i)))
    tbl)
  "RFC 3713 Camellia SBOX3: `SBOX3[x] = SBOX1[x] <<< 7'.")

(defconst leff-cipher-camellia--sbox4
  (let ((s1 leff-cipher-camellia--sbox1)
        (tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (aset tbl i (aref s1 (logand (logior (ash i 1) (ash i -7)) #xff)))
      (setq i (1+ i)))
    tbl)
  "RFC 3713 Camellia SBOX4: `SBOX4[x] = SBOX1[x <<< 1]'.")

(defconst leff-cipher-camellia--sp1110
  (let ((s1 leff-cipher-camellia--sbox1)
        (tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (let ((v (aref s1 i)))
        (aset tbl i (logior (ash v 24) (ash v 16) (ash v 8))))
      (setq i (1+ i)))
    tbl)
  "Precomputed 32-bit SP table `(s1, s1, s1, 0)' derived from SBOX1.")

(defconst leff-cipher-camellia--sp0222
  (let ((s2 leff-cipher-camellia--sbox2)
        (tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (let ((v (aref s2 i)))
        (aset tbl i (logior (ash v 16) (ash v 8) v)))
      (setq i (1+ i)))
    tbl)
  "Precomputed 32-bit SP table `(0, s2, s2, s2)' derived from SBOX2.")

(defconst leff-cipher-camellia--sp3033
  (let ((s3 leff-cipher-camellia--sbox3)
        (tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (let ((v (aref s3 i)))
        (aset tbl i (logior (ash v 24) (ash v 8) v)))
      (setq i (1+ i)))
    tbl)
  "Precomputed 32-bit SP table `(s3, 0, s3, s3)' derived from SBOX3.")

(defconst leff-cipher-camellia--sp4404
  (let ((s4 leff-cipher-camellia--sbox4)
        (tbl (make-vector 256 0))
        (i 0))
    (while (< i 256)
      (let ((v (aref s4 i)))
        (aset tbl i (logior (ash v 24) (ash v 16) v)))
      (setq i (1+ i)))
    tbl)
  "Precomputed 32-bit SP table `(s4, s4, 0, s4)' derived from SBOX4.")

(defconst leff-cipher-camellia--sigma
  [#xa09e667f #x3bcc908b
   #xb67ae858 #x4caa73b2
   #xc6ef372f #xe94f82be
   #x54ff53a5 #xf1d36f1c
   #x10e527fa #xde682d1d
   #xb05688c2 #xb3e6c1fd]
  "RFC 3713 Section 2.2 64-bit key-schedule constants Sigma1..Sigma6.
Stored as 12 big-endian unsigned 32-bit words (high word, low word):
- Sigma1 = 0xA09E667F3BCC908B
- Sigma2 = 0xB67AE8584CAA73B2
- Sigma3 = 0xC6EF372FE94F82BE
- Sigma4 = 0x54FF53A5F1D36F1C
- Sigma5 = 0x10E527FADE682D1D
- Sigma6 = 0xB05688C2B3E6C1FD.")

;; ============================================================================
;; Low-Level Helpers & Validation
;; ============================================================================

(defun leff-cipher-camellia--assert-unibyte (val arg-name)
  "Signal `leff-crypto-invalid-argument-error' unless VAL is a unibyte string.
ARG-NAME is reported in the localized error message."
  (unless (and (stringp val) (not (multibyte-string-p val)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte arg-name)))))

(defun leff-cipher-camellia--assert-key (key)
  "Validate that KEY is a 32-byte unibyte string for Camellia-256."
  (leff-cipher-camellia--assert-unibyte key 'key)
  (unless (= (length key) leff-cipher-camellia-256-key-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-key-size
                          'camellia-256-ctr
                          leff-cipher-camellia-256-key-size
                          (length key))))))

(defun leff-cipher-camellia--assert-block (block)
  "Validate that BLOCK is a 16-byte unibyte string for Camellia-256."
  (leff-cipher-camellia--assert-unibyte block 'block)
  (unless (= (length block) leff-cipher-camellia-256-block-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-camellia-invalid-block-size
                          (length block))))))

(defun leff-cipher-camellia--read-u32-be (seq offset)
  "Read an unsigned 32-bit big-endian integer from byte sequence SEQ at OFFSET."
  (logior (ash (aref seq offset) 24)
          (ash (aref seq (+ offset 1)) 16)
          (ash (aref seq (+ offset 2)) 8)
          (aref seq (+ offset 3))))

(defun leff-cipher-camellia--write-u32-be (seq offset val)
  "Write unsigned 32-bit big-endian integer VAL into byte sequence SEQ at OFFSET."
  (aset seq offset       (logand (ash val -24) #xff))
  (aset seq (+ offset 1) (logand (ash val -16) #xff))
  (aset seq (+ offset 2) (logand (ash val -8)  #xff))
  (aset seq (+ offset 3) (logand val #xff)))

(defun leff-cipher-camellia--rotl128-into (src shift dst dst-off)
  "Rotate 4-word big-endian 128-bit vector SRC left by SHIFT bits into DST.
Writes 4 big-endian unsigned 32-bit words starting at DST-OFF."
  (let* ((ws (logand (ash shift -5) 3))
         (bs (logand shift 31))
         (a0 (aref src ws))
         (a1 (aref src (logand (+ ws 1) 3)))
         (a2 (aref src (logand (+ ws 2) 3)))
         (a3 (aref src (logand (+ ws 3) 3))))
    (if (= bs 0)
        (progn
          (aset dst dst-off       a0)
          (aset dst (+ dst-off 1) a1)
          (aset dst (+ dst-off 2) a2)
          (aset dst (+ dst-off 3) a3))
      (let ((rs (- bs 32))
            (m32 leff-cipher-camellia--mask32))
        (aset dst dst-off       (logand (logior (ash a0 bs) (ash a1 rs)) m32))
        (aset dst (+ dst-off 1) (logand (logior (ash a1 bs) (ash a2 rs)) m32))
        (aset dst (+ dst-off 2) (logand (logior (ash a2 bs) (ash a3 rs)) m32))
        (aset dst (+ dst-off 3) (logand (logior (ash a3 bs) (ash a0 rs)) m32))))))

;; ============================================================================
;; Camellia Primitives: F, FL, FLINV (RFC 3713, Section 2.4)
;; ============================================================================

(defun leff-cipher-camellia--f-xor-into (state src-off dst-off rk rk-off)
  "Compute `F(STATE[src], RK[rk-off])' and XOR into `STATE[dst]' in place.
STATE holds two 64-bit halves `(D1, D2)' as four big-endian u32 words:
offset 0 is D1 (hi, lo) and offset 2 is D2 (hi, lo).  RK-OFF indexes a
64-bit subkey `(hi, lo)' in vector RK."
  (let* ((xh (logxor (aref state src-off) (aref rk rk-off)))
         (xl (logxor (aref state (1+ src-off)) (aref rk (1+ rk-off))))
         (sp1110 leff-cipher-camellia--sp1110)
         (sp0222 leff-cipher-camellia--sp0222)
         (sp3033 leff-cipher-camellia--sp3033)
         (sp4404 leff-cipher-camellia--sp4404)
         (il (logxor (aref sp1110 (logand (ash xh -24) #xff))
                     (aref sp0222 (logand (ash xh -16) #xff))
                     (aref sp3033 (logand (ash xh -8)  #xff))
                     (aref sp4404 (logand xh #xff))))
         (ir (logxor (aref sp0222 (logand (ash xl -24) #xff))
                     (aref sp3033 (logand (ash xl -16) #xff))
                     (aref sp4404 (logand (ash xl -8)  #xff))
                     (aref sp1110 (logand xl #xff))))
         (yh (logxor il ir))
         (il-r8 (logand (logior (ash il -8) (ash il 24))
                        leff-cipher-camellia--mask32))
         (yl (logxor yh il-r8)))
    (aset state dst-off (logxor (aref state dst-off) yh))
    (aset state (1+ dst-off) (logxor (aref state (1+ dst-off)) yl))))

(defun leff-cipher-camellia--fl-inplace (state off rk rk-off)
  "Apply RFC 3713 FL-function in place to 64-bit half at STATE[OFF].
Uses 64-bit subkey `(k1, k2)' starting at RK[RK-OFF]:
  x2 = x2 ^ ((x1 & k1) <<< 1)
  x1 = x1 ^ (x2 | k2)."
  (let* ((x1 (aref state off))
         (x2 (aref state (1+ off)))
         (k1 (aref rk rk-off))
         (k2 (aref rk (1+ rk-off)))
         (a1 (logand x1 k1))
         (r1 (logand (logior (ash a1 1) (ash a1 -31))
                     leff-cipher-camellia--mask32)))
    (setq x2 (logxor x2 r1)
          x1 (logxor x1 (logior x2 k2)))
    (aset state off x1)
    (aset state (1+ off) x2)))

(defun leff-cipher-camellia--flinv-inplace (state off rk rk-off)
  "Apply RFC 3713 FLINV-function in place to 64-bit half at STATE[OFF].
Uses 64-bit subkey `(k1, k2)' starting at RK[RK-OFF]:
  y1 = y1 ^ (y2 | k2)
  y2 = y2 ^ ((y1 & k1) <<< 1)."
  (let* ((y1 (aref state off))
         (y2 (aref state (1+ off)))
         (k1 (aref rk rk-off))
         (k2 (aref rk (1+ rk-off))))
    (setq y1 (logxor y1 (logior y2 k2)))
    (let* ((a1 (logand y1 k1))
           (r1 (logand (logior (ash a1 1) (ash a1 -31))
                       leff-cipher-camellia--mask32)))
      (setq y2 (logxor y2 r1)))
    (aset state off y1)
    (aset state (1+ off) y2)))

;; ============================================================================
;; Key Schedule (RFC 3713, Section 2.2 — 256-Bit Key)
;; ============================================================================

(defun leff-cipher-camellia-expand-key (key)
  "Expand 32-byte unibyte KEY into a 68-word Camellia-256 subkey vector.
Produces all 34 64-bit subkeys (as 68 big-endian unsigned 32-bit words)
in exact RFC 3713 encryption order:
- words  0..3:  kw1, kw2 (prewhitening)
- words  4..15: k1..k6   (rounds 1..6)
- words 16..19: ke1, ke2 (FL / FLINV layer 1; also denoted kl1, kl2)
- words 20..31: k7..k12  (rounds 7..12)
- words 32..35: ke3, ke4 (FL / FLINV layer 2; also denoted kl3, kl4)
- words 36..47: k13..k18 (rounds 13..18)
- words 48..51: ke5, ke6 (FL / FLINV layer 3; also denoted kl5, kl6)
- words 52..63: k19..k24 (rounds 19..24)
- words 64..67: kw3, kw4 (postwhitening)

Callers should zero the returned vector with `(fillarray rk 0)' once
it is no longer needed."
  (leff-cipher-camellia--assert-key key)
  (let ((rk (make-vector 68 0))
        (kl (make-vector 4 0))
        (kr (make-vector 4 0))
        (ka (make-vector 4 0))
        (kb (make-vector 4 0))
        (sigma leff-cipher-camellia--sigma))
    (unwind-protect
        (progn
          ;; KL = key[0..15], KR = key[16..31].
          (aset kl 0 (leff-cipher-camellia--read-u32-be key 0))
          (aset kl 1 (leff-cipher-camellia--read-u32-be key 4))
          (aset kl 2 (leff-cipher-camellia--read-u32-be key 8))
          (aset kl 3 (leff-cipher-camellia--read-u32-be key 12))
          (aset kr 0 (leff-cipher-camellia--read-u32-be key 16))
          (aset kr 1 (leff-cipher-camellia--read-u32-be key 20))
          (aset kr 2 (leff-cipher-camellia--read-u32-be key 24))
          (aset kr 3 (leff-cipher-camellia--read-u32-be key 28))
          ;; Compute 128-bit KA from KL, KR, and Sigma1..Sigma4.
          (aset ka 0 (logxor (aref kl 0) (aref kr 0)))
          (aset ka 1 (logxor (aref kl 1) (aref kr 1)))
          (aset ka 2 (logxor (aref kl 2) (aref kr 2)))
          (aset ka 3 (logxor (aref kl 3) (aref kr 3)))
          (leff-cipher-camellia--f-xor-into ka 0 2 sigma 0)
          (leff-cipher-camellia--f-xor-into ka 2 0 sigma 2)
          (aset ka 0 (logxor (aref ka 0) (aref kl 0)))
          (aset ka 1 (logxor (aref ka 1) (aref kl 1)))
          (aset ka 2 (logxor (aref ka 2) (aref kl 2)))
          (aset ka 3 (logxor (aref ka 3) (aref kl 3)))
          (leff-cipher-camellia--f-xor-into ka 0 2 sigma 4)
          (leff-cipher-camellia--f-xor-into ka 2 0 sigma 6)
          ;; Compute 128-bit KB from KA, KR, and Sigma5..Sigma6.
          (aset kb 0 (logxor (aref ka 0) (aref kr 0)))
          (aset kb 1 (logxor (aref ka 1) (aref kr 1)))
          (aset kb 2 (logxor (aref ka 2) (aref kr 2)))
          (aset kb 3 (logxor (aref ka 3) (aref kr 3)))
          (leff-cipher-camellia--f-xor-into kb 0 2 sigma 8)
          (leff-cipher-camellia--f-xor-into kb 2 0 sigma 10)
          ;; Generate 34 64-bit subkeys (kw1..4, k1..24, ke1..6 / kl1..6).
          (leff-cipher-camellia--rotl128-into kl   0 rk  0) ; kw1, kw2
          (leff-cipher-camellia--rotl128-into kb   0 rk  4) ; k1,  k2
          (leff-cipher-camellia--rotl128-into kr  15 rk  8) ; k3,  k4
          (leff-cipher-camellia--rotl128-into ka  15 rk 12) ; k5,  k6
          (leff-cipher-camellia--rotl128-into kr  30 rk 16) ; ke1, ke2
          (leff-cipher-camellia--rotl128-into kb  30 rk 20) ; k7,  k8
          (leff-cipher-camellia--rotl128-into kl  45 rk 24) ; k9,  k10
          (leff-cipher-camellia--rotl128-into ka  45 rk 28) ; k11, k12
          (leff-cipher-camellia--rotl128-into kl  60 rk 32) ; ke3, ke4
          (leff-cipher-camellia--rotl128-into kr  60 rk 36) ; k13, k14
          (leff-cipher-camellia--rotl128-into kb  60 rk 40) ; k15, k16
          (leff-cipher-camellia--rotl128-into kl  77 rk 44) ; k17, k18
          (leff-cipher-camellia--rotl128-into ka  77 rk 48) ; ke5, ke6
          (leff-cipher-camellia--rotl128-into kr  94 rk 52) ; k19, k20
          (leff-cipher-camellia--rotl128-into ka  94 rk 56) ; k21, k22
          (leff-cipher-camellia--rotl128-into kl 111 rk 60) ; k23, k24
          (leff-cipher-camellia--rotl128-into kb 111 rk 64) ; kw3, kw4
          rk)
      (fillarray kl 0)
      (fillarray kr 0)
      (fillarray ka 0)
      (fillarray kb 0))))

;; ============================================================================
;; 24-Round Encryption Core (RFC 3713, Section 2.3)
;; ============================================================================

(defun leff-cipher-camellia--encrypt-words (state rk)
  "Encrypt 4-word big-endian STATE vector in place with 68-word schedule RK.
Performs prewhitening, 24 Feistel rounds with 3 FL/FLINV layers after
rounds 6, 12, and 18, postwhitening, and final 64-bit half swap."
  ;; Prewhitening: D1 ^= kw1, D2 ^= kw2.
  (aset state 0 (logxor (aref state 0) (aref rk 0)))
  (aset state 1 (logxor (aref state 1) (aref rk 1)))
  (aset state 2 (logxor (aref state 2) (aref rk 2)))
  (aset state 3 (logxor (aref state 3) (aref rk 3)))
  ;; Rounds 1..6.
  (leff-cipher-camellia--f-xor-into state 0 2 rk 4)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 6)
  (leff-cipher-camellia--f-xor-into state 0 2 rk 8)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 10)
  (leff-cipher-camellia--f-xor-into state 0 2 rk 12)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 14)
  ;; FL / FLINV layer 1 (ke1, ke2).
  (leff-cipher-camellia--fl-inplace    state 0 rk 16)
  (leff-cipher-camellia--flinv-inplace state 2 rk 18)
  ;; Rounds 7..12.
  (leff-cipher-camellia--f-xor-into state 0 2 rk 20)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 22)
  (leff-cipher-camellia--f-xor-into state 0 2 rk 24)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 26)
  (leff-cipher-camellia--f-xor-into state 0 2 rk 28)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 30)
  ;; FL / FLINV layer 2 (ke3, ke4).
  (leff-cipher-camellia--fl-inplace    state 0 rk 32)
  (leff-cipher-camellia--flinv-inplace state 2 rk 34)
  ;; Rounds 13..18.
  (leff-cipher-camellia--f-xor-into state 0 2 rk 36)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 38)
  (leff-cipher-camellia--f-xor-into state 0 2 rk 40)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 42)
  (leff-cipher-camellia--f-xor-into state 0 2 rk 44)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 46)
  ;; FL / FLINV layer 3 (ke5, ke6).
  (leff-cipher-camellia--fl-inplace    state 0 rk 48)
  (leff-cipher-camellia--flinv-inplace state 2 rk 50)
  ;; Rounds 19..24.
  (leff-cipher-camellia--f-xor-into state 0 2 rk 52)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 54)
  (leff-cipher-camellia--f-xor-into state 0 2 rk 56)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 58)
  (leff-cipher-camellia--f-xor-into state 0 2 rk 60)
  (leff-cipher-camellia--f-xor-into state 2 0 rk 62)
  ;; Postwhitening and final swap: C = ((D2 ^ kw3) << 64) | (D1 ^ kw4).
  (let ((c0 (logxor (aref state 2) (aref rk 64)))
        (c1 (logxor (aref state 3) (aref rk 65)))
        (c2 (logxor (aref state 0) (aref rk 66)))
        (c3 (logxor (aref state 1) (aref rk 67))))
    (aset state 0 c0)
    (aset state 1 c1)
    (aset state 2 c2)
    (aset state 3 c3))
  state)

;; ============================================================================
;; Single-Block Encryption & CTR Stream Mode
;; ============================================================================

(defun leff-cipher-camellia--increment-ctr-words (ctr)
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

(defun leff-cipher-camellia-encrypt-block-with-schedule (round-keys block)
  "Encrypt 16-byte unibyte BLOCK using pre-expanded 68-word ROUND-KEYS.
Returns a 16-byte unibyte ciphertext string."
  (unless (and (vectorp round-keys) (= (length round-keys) 68))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'cipher-camellia-invalid-round-keys round-keys))))
  (leff-cipher-camellia--assert-block block)
  (let ((state (make-vector 4 0))
        (out (make-string 16 0)))
    (unwind-protect
        (progn
          (aset state 0 (leff-cipher-camellia--read-u32-be block 0))
          (aset state 1 (leff-cipher-camellia--read-u32-be block 4))
          (aset state 2 (leff-cipher-camellia--read-u32-be block 8))
          (aset state 3 (leff-cipher-camellia--read-u32-be block 12))
          (leff-cipher-camellia--encrypt-words state round-keys)
          (leff-cipher-camellia--write-u32-be out 0  (aref state 0))
          (leff-cipher-camellia--write-u32-be out 4  (aref state 1))
          (leff-cipher-camellia--write-u32-be out 8  (aref state 2))
          (leff-cipher-camellia--write-u32-be out 12 (aref state 3))
          out)
      (fillarray state 0))))

(defun leff-cipher-camellia-256-encrypt-block (key block)
  "Encrypt a single 16-byte unibyte BLOCK with 32-byte unibyte KEY (Camellia-256).
Returns a 16-byte unibyte ciphertext string."
  (let ((rk (leff-cipher-camellia-expand-key key)))
    (unwind-protect
        (leff-cipher-camellia-encrypt-block-with-schedule rk block)
      (fillarray rk 0))))

(defun leff-cipher-camellia-256-ctr (key iv data)
  "Encrypt or decrypt unibyte DATA with Camellia-256-CTR in pure Emacs Lisp.
KEY must be a 32-byte unibyte string.  IV must be a 16-byte unibyte
initial counter block incremented as a 128-bit big-endian unsigned
integer modulo 2^128 (byte-for-byte compatible with OpenSSL
`camellia-256-ctr' and GnuTLS).  DATA must be a unibyte string of any
length.

Returns a unibyte string of the same length as DATA."
  (leff-cipher-camellia--assert-key key)
  (leff-cipher-camellia--assert-unibyte iv 'iv)
  (unless (= (length iv) leff-cipher-camellia-256-iv-size)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-iv-size
                          'camellia-256-ctr
                          (list leff-cipher-camellia-256-iv-size)
                          (length iv)))))
  (leff-cipher-camellia--assert-unibyte data 'data)
  (let ((data-len (length data)))
    (if (= data-len 0)
        (unibyte-string)
      (let ((rk (leff-cipher-camellia-expand-key key))
            (ctr (make-vector 4 0))
            (state (make-vector 4 0))
            (out (make-string data-len 0))
            (offset 0))
        (unwind-protect
            (progn
              ;; Load initial 128-bit big-endian counter block from IV.
              (aset ctr 0 (leff-cipher-camellia--read-u32-be iv 0))
              (aset ctr 1 (leff-cipher-camellia--read-u32-be iv 4))
              (aset ctr 2 (leff-cipher-camellia--read-u32-be iv 8))
              (aset ctr 3 (leff-cipher-camellia--read-u32-be iv 12))
              ;; Generate 128-bit keystream blocks and XOR with DATA.
              (while (< offset data-len)
                (aset state 0 (aref ctr 0))
                (aset state 1 (aref ctr 1))
                (aset state 2 (aref ctr 2))
                (aset state 3 (aref ctr 3))
                (leff-cipher-camellia--encrypt-words state rk)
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
                (leff-cipher-camellia--increment-ctr-words ctr)
                (setq offset (+ offset 16)))
              out)
          (fillarray rk 0)
          (fillarray ctr 0)
          (fillarray state 0))))))

;; ============================================================================
;; Registration in leff-crypto
;; ============================================================================

(leff-crypto-register-cipher
 #x04 'camellia-256-ctr
 (list :key-size leff-cipher-camellia-256-key-size
       :iv-size leff-cipher-camellia-256-iv-size
       :block-size leff-cipher-camellia-256-block-size
       :elisp-fn #'leff-cipher-camellia-256-ctr
       :block-encrypt-fn #'leff-cipher-camellia-256-encrypt-block
       :gnutls-ctr-alg 'CAMELLIA-256-CTR
       :gnutls-cbc-alg 'CAMELLIA-256-CBC
       :openssl-name "camellia-256-ctr"
       :feature 'leff-cipher-camellia
       :name-key 'crypto-cipher-camellia-256-ctr))

(provide 'leff-cipher-camellia)

;;; leff-cipher-camellia.el ends here
