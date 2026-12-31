;;; leff-hash-streebog.el --- Pure ELisp GOST R 34.11-2012 Streebog-512 for LEFF -*- lexical-binding: t; -*-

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

;; Reference pure Emacs Lisp implementation of GOST R 34.11-2012
;; ("Streebog-512", RFC 6986) for LEFF, targeting GNU Emacs 27.2+ with
;; native bignum support.
;;
;; Parameters (RFC 6986, Sections 6-9):
;; - Block size:    512 bits (64 bytes)
;; - Output length: 512 bits (64 bytes)
;; - IV (512-bit):  0^512 (64 zero bytes)
;; - Rounds in E:   12 LPSX rounds plus final X[K[13]]
;; - Arithmetic:    512-bit modular addition for bit counter N and
;;                  block checksum Sigma (EPSILON in RFC 6986)
;;
;; Byte-order convention (RFC 6986 Section 4.2 & GnuTLS/Nettle/OpenSSL):
;; RFC 6986 prints every binary vector V_n in big-endian integer order
;; (most significant byte on the left, least significant byte v_0 on the
;; right), so both the input messages M1/M2 and their digests H(M1)/H(M2)
;; appear byte-reversed in Section 10.  Internally and on the wire (matching
;; GnuTLS `STREEBOG-512', Nettle, OpenSSL gost-engine, and Linux kernel
;; streebog512), byte index 0 corresponds to v_0 (LSB) and byte index 63
;; corresponds to v_63 (MSB).  Reversing the 64 returned bytes yields the
;; exact MSB-first hex strings printed in RFC 6986 Section 10.
;;
;; All intermediate state vectors are zeroed in `unwind-protect'.
;; Registers algorithm ID `0x03' (`streebog-512') with `leff-crypto'.

;;; Code:

(require 'leff-i18n)
(require 'leff-crypto)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((crypto-hash-streebog-512 . "Streebog-512 (GOST R 34.11-2012)")
   (hash-streebog-invalid-block
    . "LEFF Streebog-512: expected a 64-byte vector for %s: %S")))

(leff-i18n-register-dict
 'ru
 '((crypto-hash-streebog-512 . "Стрибог-512 (ГОСТ Р 34.11-2012)")
   (hash-streebog-invalid-block
    . "LEFF Стрибог-512: ожидался вектор из 64 байт для %s: %S")))

;; ============================================================================
;; Public Constants
;; ============================================================================

(defconst leff-hash-streebog-512-block-size 64
  "Internal block size of Streebog-512 in bytes (512 bits).")

(defconst leff-hash-streebog-512-digest-size 64
  "Digest output length of Streebog-512 in bytes (512 bits).")

;; ============================================================================
;; Official GOST R 34.11-2012 / RFC 6986 Constants
;; ============================================================================

(defconst leff-hash-streebog--pi
  [252 238 221  17 207 110  49  22 251 196 250
   218  35 197   4  77 233 119 240 219 147  46
   153 186  23  54 241 187  20 205  95 193 249
    24 101  90 226  92 239  33 129  28  60  66
   139   1 142  79   5 132   2 174 227 106 143
   160   6  11 237 152 127 212 211  31 235  52
    44  81 234 200  72 171 242  42 104 162 253
    58 206 204 181 112  14  86   8  12 118  18
   191 114  19  71 156 183  93 135  21 161 150
    41  16 123 154 199 243 145 120 111 157 158
   178 177  50 117  25  61 255  53 138 126 109
    84 198 128 195 189  13  87 223 245  36 169
    62 168  67 201 215 121 214 246 124  34 185
     3 224  15 236 222 122 148 176 188 220 232
    40  80  78  51  10  74 167 151  96 115  30
     0  98  68  26 184  56 130 100 159  38  65
   173  69  70 146  39  94  85  47 140 163 165
   125 105 213 149  59   7  88 179  64 134 172
    29 247  48  55 107 228 136 217 231 137 225
    27 131  73  76  63 248 254 141  83 170 144
   202 216 133  97  32 113 103 164  45  43   9
    91 203 155  37 208 190 229 108  82  89 166
   116 210 230 244 180 192 209 102 175 194  57
    75  99 182]
  "RFC 6986 Section 6.2 nonlinear byte substitution S-box Pi[0..255].")

(defconst leff-hash-streebog--tau
  [0  8 16 24 32 40 48 56
   1  9 17 25 33 41 49 57
   2 10 18 26 34 42 50 58
   3 11 19 27 35 43 51 59
   4 12 20 28 36 44 52 60
   5 13 21 29 37 45 53 61
   6 14 22 30 38 46 54 62
   7 15 23 31 39 47 55 63]
  "RFC 6986 Section 6.3 byte permutation Tau[0..63] (8x8 transpose).")

(defconst leff-hash-streebog--a
  [#x8e20faa72ba0b470 #x47107ddd9b505a38 #xad08b0e0c3282d1c #xd8045870ef14980e
   #x6c022c38f90a4c07 #x3601161cf205268d #x1b8e0b0e798c13c8 #x83478b07b2468764
   #xa011d380818e8f40 #x5086e740ce47c920 #x2843fd2067adea10 #x14aff010bdd87508
   #x0ad97808d06cb404 #x05e23c0468365a02 #x8c711e02341b2d01 #x46b60f011a83988e
   #x90dab52a387ae76f #x486dd4151c3dfdb9 #x24b86a840e90f0d2 #x125c354207487869
   #x092e94218d243cba #x8a174a9ec8121e5d #x4585254f64090fa0 #xaccc9ca9328a8950
   #x9d4df05d5f661451 #xc0a878a0a1330aa6 #x60543c50de970553 #x302a1e286fc58ca7
   #x18150f14b9ec46dd #x0c84890ad27623e0 #x0642ca05693b9f70 #x0321658cba93c138
   #x86275df09ce8aaa8 #x439da0784e745554 #xafc0503c273aa42a #xd960281e9d1d5215
   #xe230140fc0802984 #x71180a8960409a42 #xb60c05ca30204d21 #x5b068c651810a89e
   #x456c34887a3805b9 #xac361a443d1c8cd2 #x561b0d22900e4669 #x2b838811480723ba
   #x9bcf4486248d9f5d #xc3e9224312c8c1a0 #xeffa11af0964ee50 #xf97d86d98a327728
   #xe4fa2054a80b329c #x727d102a548b194e #x39b008152acb8227 #x9258048415eb419d
   #x492c024284fbaec0 #xaa16012142f35760 #x550b8e9e21f7a530 #xa48b474f9ef5dc18
   #x70a6a56e2440598e #x3853dc371220a247 #x1ca76e95091051ad #x0edd37c48a08a6d8
   #x07e095624504536c #x8d70c431ac02a736 #xc83862965601dd1b #x641c314b2b8ee083]
  "RFC 6986 Section 6.4 64x64 GF(2) linear transformation matrix A[0..63].")

(defun leff-hash-streebog--parse-be-hex-64 (hex)
  "Convert 128-character MSB-first HEX string into a 64-byte LSB-first vector.
Byte 0 of the returned vector holds the rightmost byte of HEX (v_0),
and byte 63 holds the leftmost byte of HEX (v_63)."
  (let ((vec (make-vector 64 0))
        (i 0))
    (while (< i 64)
      (let ((pos (* 2 (- 63 i))))
        (aset vec i (string-to-number (substring hex pos (+ pos 2)) 16)))
      (setq i (1+ i)))
    vec))

(defconst leff-hash-streebog--c
  (vector
   ;; C[1]
   (leff-hash-streebog--parse-be-hex-64
    (concat "b1085bda1ecadae9ebcb2f81c0657c1f"
            "2f6a76432e45d016714eb88d7585c4fc"
            "4b7ce09192676901a2422a08a460d315"
            "05767436cc744d23dd806559f2a64507"))
   ;; C[2]
   (leff-hash-streebog--parse-be-hex-64
    (concat "6fa3b58aa99d2f1a4fe39d460f70b5d7"
            "f3feea720a232b9861d55e0f16b50131"
            "9ab5176b12d699585cb561c2db0aa7ca"
            "55dda21bd7cbcd56e679047021b19bb7"))
   ;; C[3]
   (leff-hash-streebog--parse-be-hex-64
    (concat "f574dcac2bce2fc70a39fc286a3d8435"
            "06f15e5f529c1f8bf2ea7514b1297b7b"
            "d3e20fe490359eb1c1c93a376062db09"
            "c2b6f443867adb31991e96f50aba0ab2"))
   ;; C[4]
   (leff-hash-streebog--parse-be-hex-64
    (concat "ef1fdfb3e81566d2f948e1a05d71e4dd"
            "488e857e335c3c7d9d721cad685e353f"
            "a9d72c82ed03d675d8b71333935203be"
            "3453eaa193e837f1220cbebc84e3d12e"))
   ;; C[5]
   (leff-hash-streebog--parse-be-hex-64
    (concat "4bea6bacad4747999a3f410c6ca92363"
            "7f151c1f1686104a359e35d7800fffbd"
            "bfcd1747253af5a3dfff00b723271a16"
            "7a56a27ea9ea63f5601758fd7c6cfe57"))
   ;; C[6]
   (leff-hash-streebog--parse-be-hex-64
    (concat "ae4faeae1d3ad3d96fa4c33b7a3039c0"
            "2d66c4f95142a46c187f9ab49af08ec6"
            "cffaa6b71c9ab7b40af21f66c2bec6b6"
            "bf71c57236904f35fa68407a46647d6e"))
   ;; C[7]
   (leff-hash-streebog--parse-be-hex-64
    (concat "f4c70e16eeaac5ec51ac86febf240954"
            "399ec6c7e6bf87c9d3473e33197a93c9"
            "0992abc52d822c3706476983284a0504"
            "3517454ca23c4af38886564d3a14d493"))
   ;; C[8]
   (leff-hash-streebog--parse-be-hex-64
    (concat "9b1f5b424d93c9a703e7aa020c6e4141"
            "4eb7f8719c36de1e89b4443b4ddbc49a"
            "f4892bcb929b069069d18d2bd1a5c42f"
            "36acc2355951a8d9a47f0dd4bf02e71e"))
   ;; C[9]
   (leff-hash-streebog--parse-be-hex-64
    (concat "378f5a541631229b944c9ad8ec165fde"
            "3a7d3a1b258942243cd955b7e00d0984"
            "800a440bdbb2ceb17b2b8a9aa6079c54"
            "0e38dc92cb1f2a607261445183235adb"))
   ;; C[10]
   (leff-hash-streebog--parse-be-hex-64
    (concat "abbedea680056f52382ae548b2e4f3f3"
            "8941e71cff8a78db1fffe18a1b336103"
            "9fe76702af69334b7a1e6c303b7652f4"
            "3698fad1153bb6c374b4c7fb98459ced"))
   ;; C[11]
   (leff-hash-streebog--parse-be-hex-64
    (concat "7bcd9ed0efc889fb3002c6cd635afe94"
            "d8fa6bbbebab07612001802114846679"
            "8a1d71efea48b9caefbacd1d7d476e98"
            "dea2594ac06fd85d6bcaa4cd81f32d1b"))
   ;; C[12]
   (leff-hash-streebog--parse-be-hex-64
    (concat "378ee767f11631bad21380b00449b17a"
            "cda43c32bcdf1d77f82012d430219f9b"
            "5d80ef9d1891cc86e71da4aa88e12852"
            "faf417d5d9b21b9948bc924af11bd720")))
  "RFC 6986 Section 6.5 round constants C[0..11] (C[1..12] in RFC notation).
Each entry is a 64-byte LSB-first vector.")

(defconst leff-hash-streebog--l-table
  (let ((tables (make-vector 8 nil))
        (a leff-hash-streebog--a)
        (p 0))
    (while (< p 8)
      (let ((tbl (make-vector 256 0))
            ;; Byte position p in a little-endian 64-bit word (p=0 LSB, p=7 MSB)
            ;; corresponds to rows 8*(7-p) .. 8*(7-p)+7 of matrix A.
            (row-base (* (- 7 p) 8))
            (b 0))
        (while (< b 256)
          (let ((acc 0)
                (bit 0))
            (while (< bit 8)
              (when (/= 0 (logand b (ash 1 (- 7 bit))))
                (setq acc (logxor acc (aref a (+ row-base bit)))))
              (setq bit (1+ bit)))
            (aset tbl b acc))
          (setq b (1+ b)))
        (aset tables p tbl))
      (setq p (1+ p)))
    tables)
  "Byte-wise lookup tables for linear transformation L.
Derived directly from `leff-hash-streebog--a' at load time.")

(defconst leff-hash-streebog--zero-block (make-vector 64 0)
  "Constant 64-byte zero vector used for final g_0 invocations.")

;; ============================================================================
;; 512-Bit Modular Addition & Core Transformations (X, S, P, L, E, g_N)
;; ============================================================================

(defun leff-hash-streebog--assert-block (vec name)
  "Verify that VEC is a 64-element vector, signaling an error for NAME."
  (unless (and (vectorp vec) (= (length vec) 64))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'hash-streebog-invalid-block name vec)))))

(defun leff-hash-streebog-add-mod512 (acc addend)
  "Add 64-byte little-endian vector ADDEND into ACC modulo 2^512 in place.
Both ACC and ADDEND must be 64-element vectors of byte values (0..255).
Returns ACC."
  (leff-hash-streebog--assert-block acc 'acc)
  (leff-hash-streebog--assert-block addend 'addend)
  (let ((carry 0)
        (i 0))
    (while (< i 64)
      (let ((sum (+ (aref acc i) (aref addend i) carry)))
        (aset acc i (logand sum #xff))
        (setq carry (ash sum -8)
              i (1+ i)))))
  acc)

(defun leff-hash-streebog--add-int-mod512 (acc value)
  "Add non-negative integer VALUE into 64-byte little-endian ACC mod 2^512."
  (let ((carry value)
        (i 0))
    (while (and (< i 64) (> carry 0))
      (let ((sum (+ (aref acc i) (logand carry #xff))))
        (aset acc i (logand sum #xff))
        (setq carry (+ (ash carry -8) (ash sum -8))
              i (1+ i)))))
  acc)

(defun leff-hash-streebog--lps (vec tmp)
  "Apply composite transformation L(P(S(VEC))) in place using scratch TMP.
Both VEC and TMP are 64-byte LSB-first vectors."
  (let ((pi leff-hash-streebog--pi)
        (tau leff-hash-streebog--tau)
        (lt leff-hash-streebog--l-table))
    ;; Combined S (Pi) and P (Tau): tmp[i] = Pi[vec[Tau[i]]].
    (let ((i 0))
      (while (< i 64)
        (aset tmp i (aref pi (aref vec (aref tau i))))
        (setq i (1+ i))))
    ;; Linear transformation L over eight 64-bit little-endian words.
    (let ((t0 (aref lt 0))
          (t1 (aref lt 1))
          (t2 (aref lt 2))
          (t3 (aref lt 3))
          (t4 (aref lt 4))
          (t5 (aref lt 5))
          (t6 (aref lt 6))
          (t7 (aref lt 7))
          (base 0))
      (while (< base 64)
        (let ((w (logxor (aref t0 (aref tmp base))
                         (aref t1 (aref tmp (+ base 1)))
                         (aref t2 (aref tmp (+ base 2)))
                         (aref t3 (aref tmp (+ base 3)))
                         (aref t4 (aref tmp (+ base 4)))
                         (aref t5 (aref tmp (+ base 5)))
                         (aref t6 (aref tmp (+ base 6)))
                         (aref t7 (aref tmp (+ base 7))))))
          (aset vec base       (logand w #xff))
          (aset vec (+ base 1) (logand (ash w -8)  #xff))
          (aset vec (+ base 2) (logand (ash w -16) #xff))
          (aset vec (+ base 3) (logand (ash w -24) #xff))
          (aset vec (+ base 4) (logand (ash w -32) #xff))
          (aset vec (+ base 5) (logand (ash w -40) #xff))
          (aset vec (+ base 6) (logand (ash w -48) #xff))
          (aset vec (+ base 7) (logand (ash w -56) #xff)))
        (setq base (+ base 8))))))

(defun leff-hash-streebog--g-inplace (h m n key state tmp)
  "Compute Streebog compression g_N(H, M) in place into H.
H, M, N are 64-byte LSB-first vectors (M and N are not modified).
KEY, STATE, and TMP are caller-supplied 64-byte scratch vectors."
  (let ((cs leff-hash-streebog--c))
    ;; K[1] = LPS(h XOR N), state = m.
    (let ((i 0))
      (while (< i 64)
        (aset key i (logxor (aref h i) (aref n i)))
        (aset state i (aref m i))
        (setq i (1+ i))))
    (leff-hash-streebog--lps key tmp)
    ;; 12 rounds of E(K, m): state = LPS(state XOR K[r]), K[r+1] = LPS(K[r] XOR C[r]).
    (let ((round 0))
      (while (< round 12)
        (let ((i 0))
          (while (< i 64)
            (aset state i (logxor (aref state i) (aref key i)))
            (setq i (1+ i))))
        (leff-hash-streebog--lps state tmp)
        (let ((c (aref cs round))
              (i 0))
          (while (< i 64)
            (aset key i (logxor (aref key i) (aref c i)))
            (setq i (1+ i))))
        (leff-hash-streebog--lps key tmp)
        (setq round (1+ round))))
    ;; Final X[K[13]] and Miyaguchi-Preneel feedforward:
    ;; h := (state XOR K[13]) XOR h XOR m.
    (let ((i 0))
      (while (< i 64)
        (aset h i (logxor (aref state i) (aref key i)
                          (aref h i) (aref m i)))
        (setq i (1+ i)))))
  h)

(defun leff-hash-streebog-g (h m n)
  "Apply GOST R 34.11-2012 compression function g_N(H, M) to H in place.
H, M, and N must be 64-element byte vectors in LSB-first order.
Returns H."
  (leff-hash-streebog--assert-block h 'h)
  (leff-hash-streebog--assert-block m 'm)
  (leff-hash-streebog--assert-block n 'n)
  (let ((key (make-vector 64 0))
        (state (make-vector 64 0))
        (tmp (make-vector 64 0)))
    (unwind-protect
        (leff-hash-streebog--g-inplace h m n key state tmp)
      (fillarray key 0)
      (fillarray state 0)
      (fillarray tmp 0))))

;; ============================================================================
;; Streebog-512 Entry Point
;; ============================================================================

(defun leff-hash-streebog-512 (data)
  "Compute GOST R 34.11-2012 Streebog-512 digest of unibyte string DATA.
Signals `leff-crypto-invalid-argument-error' if DATA is not a unibyte
string.  Returns a 64-byte raw binary unibyte string in standard
byte-stream order (v_0..v_63, matching GnuTLS/Nettle/OpenSSL; reverse
the bytes to obtain RFC 6986 Section 10 MSB-first hex display)."
  (unless (and (stringp data) (not (multibyte-string-p data)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte 'data))))
  (let* ((len (length data))
         ;; Step 1: IV = 0^512 for 512-bit hash, N = 0^512, Sigma = 0^512.
         (h (make-vector 64 0))
         (n (make-vector 64 0))
         (sigma (make-vector 64 0))
         (block (make-vector 64 0))
         (key (make-vector 64 0))
         (state (make-vector 64 0))
         (tmp (make-vector 64 0))
         (out (make-string leff-hash-streebog-512-digest-size 0))
         (offset 0))
    (unwind-protect
        (progn
          ;; Step 2: Process all complete 512-bit (64-byte) blocks.
          (while (<= (+ offset 64) len)
            (let ((i 0))
              (while (< i 64)
                (aset block i (aref data (+ offset i)))
                (setq i (1+ i))))
            (leff-hash-streebog--g-inplace h block n key state tmp)
            (leff-hash-streebog--add-int-mod512 n 512)
            (leff-hash-streebog-add-mod512 sigma block)
            (setq offset (+ offset 64)))
          ;; Step 3: Pad final partial (or empty) block: 0^(511-|M|) || 1 || M.
          (let ((rem (- len offset))
                (i 0))
            (fillarray block 0)
            (while (< i rem)
              (aset block i (aref data (+ offset i)))
              (setq i (1+ i)))
            (aset block rem 1)
            (leff-hash-streebog--g-inplace h block n key state tmp)
            (leff-hash-streebog--add-int-mod512 n (* rem 8))
            (leff-hash-streebog-add-mod512 sigma block))
          ;; Finalization: h := g_0(h, N), then h := g_0(h, Sigma).
          (leff-hash-streebog--g-inplace
           h n leff-hash-streebog--zero-block key state tmp)
          (leff-hash-streebog--g-inplace
           h sigma leff-hash-streebog--zero-block key state tmp)
          ;; Serialize 64-byte digest to unibyte string.
          (let ((i 0))
            (while (< i 64)
              (aset out i (aref h i))
              (setq i (1+ i))))
          out)
      ;; Zero all sensitive intermediate state.
      (fillarray h 0)
      (fillarray n 0)
      (fillarray sigma 0)
      (fillarray block 0)
      (fillarray key 0)
      (fillarray state 0)
      (fillarray tmp 0))))

;; ============================================================================
;; Registration in leff-crypto
;; ============================================================================

(leff-crypto-register-hash
 #x03 'streebog-512
 (list :digest-size leff-hash-streebog-512-digest-size
       :block-size leff-hash-streebog-512-block-size
       :elisp-fn #'leff-hash-streebog-512
       :gnutls-alg 'STREEBOG-512
       :feature 'leff-hash-streebog
       :name-key 'crypto-hash-streebog-512))

(provide 'leff-hash-streebog)

;;; leff-hash-streebog.el ends here
