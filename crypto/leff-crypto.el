;;; leff-crypto.el --- Unified symmetric cryptography dispatcher for LEFF -*- lexical-binding: t; -*-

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

;; Unified post-quantum symmetric cryptography dispatcher for LEFF.
;;
;; Targets GNU Emacs 27.2+ with zero external ELisp dependencies.
;; All cryptographic primitives operate strictly on unibyte strings.
;;
;; Architecture:
;; - Hybrid execution backend: uses Emacs's built-in GnuTLS (and
;;   `secure-hash' for SHA-512) when available and permitted, falling
;;   back seamlessly to pure ELisp implementations.
;; - `leff-crypto-ignore-gnutls': when non-nil, completely disables
;;   GnuTLS (and C `secure-hash') so pure ELisp implementations always
;;   execute, guaranteeing full auditability and deterministic testing.
;; - `leff-crypto-cli-backend': optional external binary (`openssl')
;;   invoked strictly at the raw stream/CTR encryption layer, producing
;;   bit-identical output to GnuTLS and pure ELisp.
;; - Extensible registries with 1-byte container header IDs:
;;   * Hashes (512-bit):
;;     0x01 `sha3-512'     (default, HMAC block 72 B)
;;     0x02 `sha512'       (HMAC block 128 B; pure ELisp built in)
;;     0x03 `streebog-512' (HMAC block 64 B)
;;     0x04 `blake3-512'   (HMAC block 64 B)
;;   * Ciphers (keys >= 256-bit):
;;     0x01 `aes-256-ctr'        (default, 32 B key, 16 B IV)
;;     0x02 `chacha20'           (32 B key, 12 B RFC 8439 nonce or 16 B IV)
;;     0x03 `kuznyechik-ctr'     (32 B key, 16 B IV)
;;     0x04 `camellia-256-ctr'   (32 B key, 16 B IV)
;;     0x05 `threefish-1024-ctr' (128 B key, 16 B or 128 B IV)
;; - Unified operations:
;;   * `leff-crypto-random-bytes'
;;   * `leff-crypto-hash'
;;   * `leff-crypto-hmac' (RFC 2104 over `leff-crypto-hash')
;;   * `leff-crypto-pbkdf2' (RFC 2898 / RFC 8018)
;;   * `leff-crypto-mix-keyfile'
;;   * `leff-crypto-stream-xcrypt'
;;   * `leff-crypto-constant-time-equal-p'

;;; Code:

(require 'leff-i18n)
(require 'leff-sec)
(require 'gnutls nil t)

;; Forward declarations for optional C primitives in `gnutls.c' so
;; byte-compilation succeeds cleanly even on Emacs built without GnuTLS.
(declare-function gnutls-available-p "gnutls.c" ())
(declare-function gnutls-digests "gnutls.c" ())
(declare-function gnutls-ciphers "gnutls.c" ())
(declare-function gnutls-hash-digest "gnutls.c" (digest-method input))
(declare-function gnutls-symmetric-encrypt "gnutls.c"
                  (cipher key iv input &optional aead-auth))

;; ============================================================================
;; Errors
;; ============================================================================

(define-error 'leff-crypto-error
              "LEFF cryptography error")

(define-error 'leff-crypto-unsupported-error
              "Unsupported cryptographic algorithm"
              'leff-crypto-error)

(define-error 'leff-crypto-invalid-argument-error
              "Invalid cryptographic argument"
              'leff-crypto-error)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((crypto-invalid-id
    . "LEFF crypto: algorithm ID must be an integer in 1..255: %S")
   (crypto-invalid-symbol
    . "LEFF crypto: algorithm name must be a non-nil symbol: %S")
   (crypto-id-conflict
    . "LEFF crypto: algorithm ID 0x%02x conflicts between %S and %S")
   (crypto-sym-id-conflict
    . "LEFF crypto: algorithm %S is already registered with ID 0x%02x (cannot change to 0x%02x)")
   (crypto-invalid-spec
    . "LEFF crypto: algorithm spec must be a property list: %S")
   (crypto-weak-key-size
    . "LEFF crypto: cipher %S key size (%S bytes) is below the 32-byte (256-bit) minimum")
   (crypto-invalid-block-size
    . "LEFF crypto: invalid block size for %S: %S")
   (crypto-invalid-digest-size
    . "LEFF crypto: invalid digest size for %S: %S")
   (crypto-invalid-iv-spec
    . "LEFF crypto: invalid IV size for %S: %S")
   (crypto-unknown-hash
    . "LEFF crypto: unknown hash algorithm: %S")
   (crypto-unknown-cipher
    . "LEFF crypto: unknown cipher algorithm: %S")
   (crypto-hash-unavailable
    . "LEFF crypto: no available backend for hash algorithm %S")
   (crypto-cipher-unavailable
    . "LEFF crypto: no available backend for cipher algorithm %S")
   (crypto-not-unibyte
    . "LEFF crypto: argument %S must be a unibyte string")
   (crypto-invalid-length
    . "LEFF crypto: requested byte count must be a non-negative integer: %S")
   (crypto-invalid-key-size
    . "LEFF crypto: cipher %S expects a %d-byte key, got %d bytes")
   (crypto-invalid-iv-size
    . "LEFF crypto: cipher %S expects IV length in %S bytes, got %d bytes")
   (crypto-invalid-iterations
    . "LEFF crypto: PBKDF2 iterations must be a positive integer: %S")
   (crypto-invalid-dk-len
    . "LEFF crypto: PBKDF2 derived key length must be a positive integer within RFC 2898 bounds: %S")
   (crypto-invalid-hkdf-len
    . "LEFF crypto: HKDF output length must be an integer in 0..%d: %S")
   (crypto-invalid-cli-backend
    . "LEFF crypto: unsupported CLI backend: %S")
   (crypto-no-entropy-source
    . "LEFF crypto: no cryptographic random byte source is available on this system")
   (crypto-backend-output-invalid
    . "LEFF crypto: backend for %S returned invalid output")
   (crypto-hash-sha3-512       . "SHA3-512")
   (crypto-hash-sha512         . "SHA-512")
   (crypto-hash-streebog-512   . "Streebog-512 (GOST R 34.11-2012)")
   (crypto-hash-blake3-512     . "BLAKE3-512")
   (crypto-cipher-aes-256-ctr  . "AES-256-CTR")
   (crypto-cipher-chacha20     . "ChaCha20 (256-bit)")
   (crypto-cipher-kuznyechik-ctr . "Kuznyechik-CTR (GOST R 34.12-2015)")
   (crypto-cipher-camellia-256-ctr . "Camellia-256-CTR")
   (crypto-cipher-threefish-1024-ctr . "Threefish-1024-CTR")))

(leff-i18n-register-dict
 'ru
 '((crypto-invalid-id
    . "LEFF crypto: идентификатор алгоритма должен быть целым числом от 1 до 255: %S")
   (crypto-invalid-symbol
    . "LEFF crypto: имя алгоритма должно быть непустым символом: %S")
   (crypto-id-conflict
    . "LEFF crypto: конфликт идентификатора алгоритма 0x%02x между %S и %S")
   (crypto-sym-id-conflict
    . "LEFF crypto: алгоритм %S уже зарегистрирован с ID 0x%02x (нельзя сменить на 0x%02x)")
   (crypto-invalid-spec
    . "LEFF crypto: спецификация алгоритма должна быть списком свойств (plist): %S")
   (crypto-weak-key-size
    . "LEFF crypto: размер ключа шифра %S (%S байт) меньше минимума в 32 байта (256 бит)")
   (crypto-invalid-block-size
    . "LEFF crypto: недопустимый размер блока для %S: %S")
   (crypto-invalid-digest-size
    . "LEFF crypto: недопустимый размер дайджеста для %S: %S")
   (crypto-invalid-iv-spec
    . "LEFF crypto: недопустимый размер IV для %S: %S")
   (crypto-unknown-hash
    . "LEFF crypto: неизвестный алгоритм хеширования: %S")
   (crypto-unknown-cipher
    . "LEFF crypto: неизвестный алгоритм шифрования: %S")
   (crypto-hash-unavailable
    . "LEFF crypto: нет доступной реализации для хеш-функции %S")
   (crypto-cipher-unavailable
    . "LEFF crypto: нет доступной реализации для шифра %S")
   (crypto-not-unibyte
    . "LEFF crypto: аргумент %S должен быть unibyte-строкой")
   (crypto-invalid-length
    . "LEFF crypto: число байт должно быть неотрицательным целым числом: %S")
   (crypto-invalid-key-size
    . "LEFF crypto: шифр %S требует ключ длиной %d байт, получено %d байт")
   (crypto-invalid-iv-size
    . "LEFF crypto: шифр %S требует IV длиной из %S байт, получено %d байт")
   (crypto-invalid-iterations
    . "LEFF crypto: число итераций PBKDF2 должно быть положительным целым числом: %S")
   (crypto-invalid-dk-len
    . "LEFF crypto: длина производного ключа PBKDF2 должна быть положительным целым числом в пределах RFC 2898: %S")
   (crypto-invalid-hkdf-len
    . "LEFF crypto: длина выхода HKDF должна быть целым числом от 0 до %d: %S")
   (crypto-invalid-cli-backend
    . "LEFF crypto: неподдерживаемый CLI-бэкенд: %S")
   (crypto-no-entropy-source
    . "LEFF crypto: в системе отсутствует криптостойкий источник случайных байтов")
   (crypto-backend-output-invalid
    . "LEFF crypto: бэкенд для %S вернул некорректный результат")
   (crypto-hash-sha3-512       . "SHA3-512")
   (crypto-hash-sha512         . "SHA-512")
   (crypto-hash-streebog-512   . "Стрибог-512 (ГОСТ Р 34.11-2012)")
   (crypto-hash-blake3-512     . "BLAKE3-512")
   (crypto-cipher-aes-256-ctr  . "AES-256-CTR")
   (crypto-cipher-chacha20     . "ChaCha20 (256 бит)")
   (crypto-cipher-kuznyechik-ctr . "Кузнечик-CTR (ГОСТ Р 34.12-2015)")
   (crypto-cipher-camellia-256-ctr . "Camellia-256-CTR")
   (crypto-cipher-threefish-1024-ctr . "Threefish-1024-CTR")))

;; ============================================================================
;; Customization & Defaults
;; ============================================================================

(defgroup leff-crypto nil
  "Post-quantum symmetric cryptography settings for LEFF."
  :group 'leff
  :prefix "leff-crypto-")

(defcustom leff-crypto-ignore-gnutls nil
  "When non-nil, completely ignore GnuTLS and always use pure ELisp.
Even if Emacs was built with GnuTLS support, setting this option to t
forces all hash and cipher operations to run through pure Emacs Lisp
implementations."
  :type 'boolean
  :group 'leff-crypto)

(defcustom leff-crypto-cli-backend nil
  "Optional external CLI backend for raw stream/CTR encryption.
Supported values:
- nil: disabled (use GnuTLS if available and enabled, else pure ELisp).
- `openssl': invoke the external `openssl' binary strictly for raw
  symmetric stream/CTR encryption, producing output bit-identical to
  pure ELisp.

Security note: `openssl enc' accepts raw keys via `-K' command-line
arguments, which may be visible to other local users in process
listings on multi-user systems.  Keep this nil unless you accept that
tradeoff on a single-user machine."
  :type '(choice (const :tag "Disabled (GnuTLS / pure ELisp)" nil)
                 (const :tag "OpenSSL CLI" openssl))
  :set (lambda (sym val)
         (unless (memq val '(nil openssl))
           (user-error "%s" (leff-t 'crypto-invalid-cli-backend val)))
         (set-default sym val))
  :group 'leff-crypto)

(defcustom leff-crypto-openssl-program "openssl"
  "Executable name or absolute path of the OpenSSL CLI binary.
Used only when `leff-crypto-cli-backend' is `openssl' (or as a fallback
entropy source on platforms lacking `/dev/urandom')."
  :type 'string
  :group 'leff-crypto)

(defconst leff-crypto-default-hash 'sha3-512
  "Default 512-bit cryptographic hash algorithm symbol for LEFF.")

(defconst leff-crypto-default-cipher 'aes-256-ctr
  "Default post-quantum symmetric cipher algorithm symbol for LEFF.")

(defconst leff-crypto--keyfile-domain "LEFF-KEYFILE-V1"
  "ASCII domain separation tag used by `leff-crypto-mix-keyfile'.")

(defconst leff-crypto--hex-digits "0123456789abcdef"
  "Lowercase ASCII hexadecimal digit lookup table.")

;; ============================================================================
;; Registries
;; ============================================================================

(defvar leff-crypto--hashes (make-hash-table :test 'eq)
  "Hash table mapping hash algorithm symbols to specification plists.")

(defvar leff-crypto--hash-ids (make-hash-table :test 'eql)
  "Hash table mapping 1-byte container header hash IDs to hash symbols.")

(defvar leff-crypto--ciphers (make-hash-table :test 'eq)
  "Hash table mapping cipher algorithm symbols to specification plists.")

(defvar leff-crypto--cipher-ids (make-hash-table :test 'eql)
  "Hash table mapping 1-byte container header cipher IDs to cipher symbols.")

;; ============================================================================
;; Validation & Low-Level Byte Helpers
;; ============================================================================

(defun leff-crypto--assert-unibyte (val arg-name)
  "Signal `leff-crypto-invalid-argument-error' unless VAL is a unibyte string.
ARG-NAME is included in the localized error message."
  (unless (and (stringp val) (not (multibyte-string-p val)))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-not-unibyte arg-name)))))

(defun leff-crypto--plist-p (obj)
  "Return non-nil if OBJ is a proper property list with symbol keys."
  (let ((cur obj)
        (ok t))
    (while (and ok (consp cur))
      (if (and (symbolp (car cur)) (consp (cdr cur)))
          (setq cur (cddr cur))
        (setq ok nil)))
    (and ok (null cur))))

(defun leff-crypto--merge-plist (base override)
  "Return a new plist merging OVERRIDE properties onto BASE."
  (let ((result (copy-sequence base))
        (cur override))
    (while cur
      (setq result (plist-put result (car cur) (cadr cur))
            cur (cddr cur)))
    result))

(defun leff-crypto--u32-be (n)
  "Encode unsigned 32-bit integer N as a 4-byte big-endian unibyte string."
  (unibyte-string
   (logand (ash n -24) #xff)
   (logand (ash n -16) #xff)
   (logand (ash n -8) #xff)
   (logand n #xff)))

(defun leff-crypto--u64-be (n)
  "Encode unsigned 64-bit integer N as an 8-byte big-endian unibyte string."
  (unibyte-string
   (logand (ash n -56) #xff)
   (logand (ash n -48) #xff)
   (logand (ash n -40) #xff)
   (logand (ash n -32) #xff)
   (logand (ash n -24) #xff)
   (logand (ash n -16) #xff)
   (logand (ash n -8) #xff)
   (logand n #xff)))

(defun leff-crypto--bytes-to-hex (bytes)
  "Convert unibyte string BYTES to a lowercase ASCII hexadecimal string."
  (let* ((len (length bytes))
         (out (make-string (* 2 len) 0))
         (i 0)
         (j 0))
    (while (< i len)
      (let ((b (aref bytes i)))
        (aset out j (aref leff-crypto--hex-digits (ash b -4)))
        (aset out (1+ j) (aref leff-crypto--hex-digits (logand b #x0f))))
      (setq i (1+ i)
            j (+ j 2)))
    out))

(defun leff-crypto--hex-nibble (ch)
  "Return integer value 0..15 for ASCII hex character CH, or nil if invalid."
  (cond
   ((and (>= ch ?0) (<= ch ?9)) (- ch ?0))
   ((and (>= ch ?a) (<= ch ?f)) (+ 10 (- ch ?a)))
   ((and (>= ch ?A) (<= ch ?F)) (+ 10 (- ch ?A)))
   (t nil)))

(defun leff-crypto--hex-to-bytes (hex)
  "Convert even-length ASCII hex string HEX to a unibyte string, or nil."
  (when (stringp hex)
    (let ((len (length hex)))
      (when (= (logand len 1) 0)
        (let* ((out-len (/ len 2))
               (out (make-string out-len 0))
               (i 0)
               (ok t))
          (while (and ok (< i out-len))
            (let ((hi (leff-crypto--hex-nibble (aref hex (* 2 i))))
                  (lo (leff-crypto--hex-nibble (aref hex (1+ (* 2 i))))))
              (if (and hi lo)
                  (aset out i (logior (ash hi 4) lo))
                (setq ok nil)))
            (setq i (1+ i)))
          (when ok out))))))

(defun leff-crypto--xor-into (dst src)
  "XOR bytes of unibyte string SRC into mutable unibyte string DST in place.
DST and SRC must have the same length.  Returns DST."
  (let ((len (length dst))
        (i 0))
    (while (< i len)
      (aset dst i (logxor (aref dst i) (aref src i)))
      (setq i (1+ i))))
  dst)

(defun leff-crypto--increment-be-counter (ctr)
  "Increment big-endian counter unibyte string CTR in place by 1 (mod 2^(8*L)).
Returns CTR."
  (let ((pos (1- (length ctr)))
        (carry 1))
    (while (and (>= pos 0) (> carry 0))
      (let ((sum (+ (aref ctr pos) carry)))
        (aset ctr pos (logand sum #xff))
        (setq carry (ash sum -8)
              pos (1- pos)))))
  ctr)

;; ============================================================================
;; Pure ELisp SHA-512 (FIPS 180-4)
;; ============================================================================

(defconst leff-crypto--sha512-mask64 #xffffffffffffffff
  "Bitmask for unsigned 64-bit arithmetic.")

(defvar leff-crypto--sha512-iv nil
  "Lazily computed FIPS 180-4 SHA-512 initial hash values (vector of 8 u64).")

(defvar leff-crypto--sha512-k nil
  "Lazily computed FIPS 180-4 SHA-512 round constants (vector of 80 u64).")

(defun leff-crypto--isqrt (n)
  "Return exact integer floor of square root of non-negative integer N."
  (if (<= n 1)
      n
    (let ((bits 0)
          (tmp n))
      (while (> tmp 0)
        (setq tmp (ash tmp -1)
              bits (1+ bits)))
      (let* ((x (ash 1 (1+ (/ bits 2))))
             (next (ash (+ x (/ n x)) -1)))
        (while (< next x)
          (setq x next
                next (ash (+ x (/ n x)) -1)))
        (while (> (* x x) n)
          (setq x (1- x)))
        (while (<= (* (1+ x) (1+ x)) n)
          (setq x (1+ x)))
        x))))

(defun leff-crypto--icbrt (n)
  "Return exact integer floor of cube root of non-negative integer N."
  (if (<= n 1)
      n
    (let ((bits 0)
          (tmp n))
      (while (> tmp 0)
        (setq tmp (ash tmp -1)
              bits (1+ bits)))
      (let* ((x (ash 1 (1+ (/ bits 3))))
             (next (/ (+ (* 2 x) (/ n (* x x))) 3)))
        (while (< next x)
          (setq x next
                next (/ (+ (* 2 x) (/ n (* x x))) 3)))
        (while (> (* x x x) n)
          (setq x (1- x)))
        (while (<= (* (1+ x) (1+ x) (1+ x)) n)
          (setq x (1+ x)))
        x))))

(defun leff-crypto--first-primes (count)
  "Return a list of the first COUNT prime numbers in ascending order."
  (let ((primes nil)
        (found 0)
        (n 2))
    (while (< found count)
      (let ((d 2)
            (is-prime t))
        (while (and is-prime (<= (* d d) n))
          (when (= (% n d) 0)
            (setq is-prime nil))
          (setq d (1+ d)))
        (when is-prime
          (push n primes)
          (setq found (1+ found))))
      (setq n (1+ n)))
    (nreverse primes)))

(defun leff-crypto--sha512-ensure-tables ()
  "Lazily initialize exact FIPS 180-4 SHA-512 IV and round constant vectors."
  (unless (and leff-crypto--sha512-iv leff-crypto--sha512-k)
    (let ((primes (leff-crypto--first-primes 80))
          (iv (make-vector 8 0))
          (k (make-vector 80 0))
          (i 0))
      (dolist (p primes)
        (when (< i 8)
          (aset iv i (logand (leff-crypto--isqrt (ash p 128))
                             leff-crypto--sha512-mask64)))
        (aset k i (logand (leff-crypto--icbrt (ash p 192))
                          leff-crypto--sha512-mask64))
        (setq i (1+ i)))
      (setq leff-crypto--sha512-iv iv
            leff-crypto--sha512-k k))))

(defun leff-crypto--rotr64 (x n)
  "Rotate 64-bit unsigned integer X right by N bits."
  (logand (logior (ash x (- n)) (ash x (- 64 n)))
          leff-crypto--sha512-mask64))

(defun leff-crypto--sha512-elisp (data)
  "Compute FIPS 180-4 SHA-512 digest of unibyte string DATA in pure ELisp.
Returns a 64-byte unibyte string."
  (leff-crypto--sha512-ensure-tables)
  (let* ((m64 leff-crypto--sha512-mask64)
         (kvec leff-crypto--sha512-k)
         (len (length data))
         (bit-len (* len 8))
         (rem (% (1+ len) 128))
         (pad-zeros (if (<= rem 112) (- 112 rem) (+ (- 128 rem) 112)))
         (total-len (+ len 1 pad-zeros 16))
         (padded (make-string total-len 0))
         (h0 (aref leff-crypto--sha512-iv 0))
         (h1 (aref leff-crypto--sha512-iv 1))
         (h2 (aref leff-crypto--sha512-iv 2))
         (h3 (aref leff-crypto--sha512-iv 3))
         (h4 (aref leff-crypto--sha512-iv 4))
         (h5 (aref leff-crypto--sha512-iv 5))
         (h6 (aref leff-crypto--sha512-iv 6))
         (h7 (aref leff-crypto--sha512-iv 7))
         (w (make-vector 80 0))
         (out (make-string 64 0)))
    (unwind-protect
        (progn
          ;; Copy message bytes into padded buffer.
          (let ((i 0))
            (while (< i len)
              (aset padded i (aref data i))
              (setq i (1+ i))))
          ;; Append 0x80 marker and 128-bit big-endian bit length.
          (aset padded len #x80)
          (let ((j 0)
                (len-pos (- total-len 16)))
            (while (< j 16)
              (aset padded (+ len-pos j)
                    (logand (ash bit-len (* -8 (- 15 j))) #xff))
              (setq j (1+ j))))
          ;; Process 128-byte (1024-bit) blocks.
          (let ((offset 0))
            (while (< offset total-len)
              ;; Load 16 big-endian 64-bit words.
              (let ((t-idx 0))
                (while (< t-idx 16)
                  (let ((p (+ offset (* t-idx 8))))
                    (aset w t-idx
                          (logior (ash (aref padded p) 56)
                                  (ash (aref padded (+ p 1)) 48)
                                  (ash (aref padded (+ p 2)) 40)
                                  (ash (aref padded (+ p 3)) 32)
                                  (ash (aref padded (+ p 4)) 24)
                                  (ash (aref padded (+ p 5)) 16)
                                  (ash (aref padded (+ p 6)) 8)
                                  (aref padded (+ p 7)))))
                  (setq t-idx (1+ t-idx)))
                ;; Extend message schedule W[16..79].
                (while (< t-idx 80)
                  (let* ((w15 (aref w (- t-idx 15)))
                         (w2 (aref w (- t-idx 2)))
                         (s0 (logxor (leff-crypto--rotr64 w15 1)
                                     (leff-crypto--rotr64 w15 8)
                                     (ash w15 -7)))
                         (s1 (logxor (leff-crypto--rotr64 w2 19)
                                     (leff-crypto--rotr64 w2 61)
                                     (ash w2 -6))))
                    (aset w t-idx
                          (logand (+ (aref w (- t-idx 16))
                                     s0
                                     (aref w (- t-idx 7))
                                     s1)
                                  m64)))
                  (setq t-idx (1+ t-idx))))
              ;; Compression rounds.
              (let ((a h0) (b h1) (c h2) (d h3)
                    (e h4) (f h5) (g h6) (h h7)
                    (t-idx 0))
                (while (< t-idx 80)
                  (let* ((big-s1 (logxor (leff-crypto--rotr64 e 14)
                                         (leff-crypto--rotr64 e 18)
                                         (leff-crypto--rotr64 e 41)))
                         (ch (logxor g (logand e (logxor f g))))
                         (temp1 (logand (+ h big-s1 ch
                                           (aref kvec t-idx)
                                           (aref w t-idx))
                                        m64))
                         (big-s0 (logxor (leff-crypto--rotr64 a 28)
                                         (leff-crypto--rotr64 a 34)
                                         (leff-crypto--rotr64 a 39)))
                         (maj (logior (logand a b)
                                      (logand c (logior a b))))
                         (temp2 (logand (+ big-s0 maj) m64)))
                    (setq h g
                          g f
                          f e
                          e (logand (+ d temp1) m64)
                          d c
                          c b
                          b a
                          a (logand (+ temp1 temp2) m64)))
                  (setq t-idx (1+ t-idx)))
                (setq h0 (logand (+ h0 a) m64)
                      h1 (logand (+ h1 b) m64)
                      h2 (logand (+ h2 c) m64)
                      h3 (logand (+ h3 d) m64)
                      h4 (logand (+ h4 e) m64)
                      h5 (logand (+ h5 f) m64)
                      h6 (logand (+ h6 g) m64)
                      h7 (logand (+ h7 h) m64)))
              (setq offset (+ offset 128))))
          ;; Serialize final state H0..H7 big-endian.
          (let ((words (vector h0 h1 h2 h3 h4 h5 h6 h7))
                (wi 0))
            (while (< wi 8)
              (let ((val (aref words wi))
                    (pos (* wi 8)))
                (aset out pos       (logand (ash val -56) #xff))
                (aset out (+ pos 1) (logand (ash val -48) #xff))
                (aset out (+ pos 2) (logand (ash val -40) #xff))
                (aset out (+ pos 3) (logand (ash val -32) #xff))
                (aset out (+ pos 4) (logand (ash val -24) #xff))
                (aset out (+ pos 5) (logand (ash val -16) #xff))
                (aset out (+ pos 6) (logand (ash val -8)  #xff))
                (aset out (+ pos 7) (logand val #xff)))
              (setq wi (1+ wi))))
          out)
      (leff-sec-wipe-string padded)
      (fillarray w 0))))

;; ============================================================================
;; Registry API
;; ============================================================================

(defun leff-crypto-register-hash (id sym spec)
  "Register or update hash algorithm SYM with 1-byte header ID and plist SPEC.
ID must be an integer in 1..255.  SYM must be a non-nil symbol.
SPEC is a property list supporting keys such as:
- `:digest-size'     - output length in bytes (e.g., 64 for 512-bit hashes)
- `:block-size'      - internal HMAC block size in bytes
                       (72 SHA3-512, 128 SHA-512, 64 Streebog/BLAKE3)
- `:elisp-fn'        - pure ELisp function `(lambda (data) ...)' returning
                       a unibyte digest (aliases `:fn', `:hash-fn' accepted)
- `:gnutls-alg'      - GnuTLS digest symbol (e.g., `SHA3-512', `SHA512')
- `:secure-hash-alg' - Emacs `secure-hash' symbol (e.g., `sha512')
- `:feature'         - optional feature symbol lazy-loaded on demand
- `:name-key'        - optional i18n key for human-readable display name

If SYM with the same ID is already registered, SPEC is merged into the
existing specification.  Returns the merged specification plist."
  (unless (and (integerp id) (>= id 1) (<= id 255))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-id id))))
  (unless (and (symbolp sym) (not (memq sym '(nil t))))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-symbol sym))))
  (unless (leff-crypto--plist-p spec)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-spec spec))))
  (let ((existing-by-id (gethash id leff-crypto--hash-ids))
        (existing-spec (gethash sym leff-crypto--hashes)))
    (when (and existing-by-id (not (eq existing-by-id sym)))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-id-conflict id existing-by-id sym))))
    (when (and existing-spec (not (= (plist-get existing-spec :id) id)))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-sym-id-conflict
                            sym (plist-get existing-spec :id) id))))
    (let* ((merged (leff-crypto--merge-plist (or existing-spec nil) spec))
           (digest-size (plist-get merged :digest-size))
           (block-size (plist-get merged :block-size)))
      (when (and (plist-member merged :digest-size)
                 (not (and (integerp digest-size) (> digest-size 0))))
        (signal 'leff-crypto-invalid-argument-error
                (list (leff-t 'crypto-invalid-digest-size sym digest-size))))
      (when (and (plist-member merged :block-size)
                 (not (and (integerp block-size) (> block-size 0))))
        (signal 'leff-crypto-invalid-argument-error
                (list (leff-t 'crypto-invalid-block-size sym block-size))))
      (setq merged (plist-put merged :id id))
      (setq merged (plist-put merged :sym sym))
      (puthash sym merged leff-crypto--hashes)
      (puthash id sym leff-crypto--hash-ids)
      merged)))

(defun leff-crypto-register-cipher (id sym spec)
  "Register or update cipher algorithm SYM with 1-byte header ID and plist SPEC.
ID must be an integer in 1..255.  SYM must be a non-nil symbol.
SPEC is a property list supporting keys such as:
- `:key-size'        - key length in bytes (must be >= 32, i.e., >= 256 bits)
- `:iv-size'         - canonical IV/nonce length in bytes
- `:alt-iv-sizes'    - optional list of additional accepted IV lengths
- `:block-size'      - cipher block size in bytes
- `:elisp-fn'        - pure ELisp function `(lambda (key iv data) ...)'
                       (aliases `:fn', `:xcrypt-fn', `:stream-fn' accepted)
- `:block-encrypt-fn'- optional single-block encryption function
                       `(lambda (key block) ...)' used for generic CTR mode
                       if `:elisp-fn' is not supplied
- `:gnutls-ctr-alg'  - GnuTLS native CTR cipher symbol, if available
- `:gnutls-cbc-alg'  - GnuTLS CBC cipher symbol used for CTR-over-CBC
- `:gnutls-aead-alg' - GnuTLS AEAD cipher symbol (e.g., `CHACHA20-POLY1305')
- `:openssl-name'    - OpenSSL `enc' cipher name string (e.g., \"aes-256-ctr\")
- `:feature'         - optional feature symbol lazy-loaded on demand
- `:name-key'        - optional i18n key for human-readable display name

If SYM with the same ID is already registered, SPEC is merged into the
existing specification.  Returns the merged specification plist."
  (unless (and (integerp id) (>= id 1) (<= id 255))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-id id))))
  (unless (and (symbolp sym) (not (memq sym '(nil t))))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-symbol sym))))
  (unless (leff-crypto--plist-p spec)
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-spec spec))))
  (let ((existing-by-id (gethash id leff-crypto--cipher-ids))
        (existing-spec (gethash sym leff-crypto--ciphers)))
    (when (and existing-by-id (not (eq existing-by-id sym)))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-id-conflict id existing-by-id sym))))
    (when (and existing-spec (not (= (plist-get existing-spec :id) id)))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-sym-id-conflict
                            sym (plist-get existing-spec :id) id))))
    (let* ((merged (leff-crypto--merge-plist (or existing-spec nil) spec))
           (key-size (plist-get merged :key-size))
           (iv-size (plist-get merged :iv-size))
           (block-size (plist-get merged :block-size)))
      (when (and (plist-member merged :key-size)
                 (not (and (integerp key-size) (>= key-size 32))))
        (signal 'leff-crypto-invalid-argument-error
                (list (leff-t 'crypto-weak-key-size sym key-size))))
      (when (and (plist-member merged :iv-size)
                 (not (and (integerp iv-size) (> iv-size 0))))
        (signal 'leff-crypto-invalid-argument-error
                (list (leff-t 'crypto-invalid-iv-spec sym iv-size))))
      (when (and (plist-member merged :block-size)
                 (not (and (integerp block-size) (> block-size 0))))
        (signal 'leff-crypto-invalid-argument-error
                (list (leff-t 'crypto-invalid-block-size sym block-size))))
      (setq merged (plist-put merged :id id))
      (setq merged (plist-put merged :sym sym))
      (puthash sym merged leff-crypto--ciphers)
      (puthash id sym leff-crypto--cipher-ids)
      merged)))

(defun leff-crypto-hash-spec (hash-or-id)
  "Return the specification plist for HASH-OR-ID (symbol or 1-byte integer).
Returns nil if not registered."
  (let ((sym (if (integerp hash-or-id)
                 (gethash hash-or-id leff-crypto--hash-ids)
               hash-or-id)))
    (when (symbolp sym)
      (copy-sequence (gethash sym leff-crypto--hashes)))))

(defun leff-crypto-hash-id (sym)
  "Return the 1-byte integer header ID for registered hash symbol SYM, or nil."
  (let ((spec (gethash sym leff-crypto--hashes)))
    (when spec (plist-get spec :id))))

(defun leff-crypto-hash-by-id (id)
  "Return the registered hash symbol for 1-byte header ID, or nil."
  (gethash id leff-crypto--hash-ids))

(defun leff-crypto-list-hashes ()
  "Return a list of all registered hash algorithm symbols sorted by header ID."
  (let ((pairs nil))
    (maphash (lambda (id sym) (push (cons id sym) pairs))
             leff-crypto--hash-ids)
    (mapcar #'cdr (sort pairs (lambda (a b) (< (car a) (car b)))))))

(defun leff-crypto-cipher-spec (cipher-or-id)
  "Return the specification plist for CIPHER-OR-ID (symbol or 1-byte integer).
Returns nil if not registered."
  (let ((sym (if (integerp cipher-or-id)
                 (gethash cipher-or-id leff-crypto--cipher-ids)
               cipher-or-id)))
    (when (symbolp sym)
      (copy-sequence (gethash sym leff-crypto--ciphers)))))

(defun leff-crypto-cipher-id (sym)
  "Return the 1-byte integer header ID for registered cipher symbol SYM, or nil."
  (let ((spec (gethash sym leff-crypto--ciphers)))
    (when spec (plist-get spec :id))))

(defun leff-crypto-cipher-by-id (id)
  "Return the registered cipher symbol for 1-byte header ID, or nil."
  (gethash id leff-crypto--cipher-ids))

(defun leff-crypto-list-ciphers ()
  "Return a list of all registered cipher symbols sorted by header ID."
  (let ((pairs nil))
    (maphash (lambda (id sym) (push (cons id sym) pairs))
             leff-crypto--cipher-ids)
    (mapcar #'cdr (sort pairs (lambda (a b) (< (car a) (car b)))))))

;; ============================================================================
;; Default Post-Quantum Algorithm Registrations
;; ============================================================================

;; 512-bit hashes (digest size = 64 bytes).
(leff-crypto-register-hash
 #x01 'sha3-512
 '(:digest-size 64
   :block-size 72
   :gnutls-alg SHA3-512
   :feature leff-hash-sha3
   :name-key crypto-hash-sha3-512))

(leff-crypto-register-hash
 #x02 'sha512
 (list :digest-size 64
       :block-size 128
       :gnutls-alg 'SHA512
       :secure-hash-alg 'sha512
       :elisp-fn #'leff-crypto--sha512-elisp
       :name-key 'crypto-hash-sha512))

(leff-crypto-register-hash
 #x03 'streebog-512
 '(:digest-size 64
   :block-size 64
   :gnutls-alg STREEBOG-512
   :feature leff-hash-streebog
   :name-key crypto-hash-streebog-512))

(leff-crypto-register-hash
 #x04 'blake3-512
 '(:digest-size 64
   :block-size 64
   :feature leff-hash-blake3
   :name-key crypto-hash-blake3-512))

;; Post-quantum symmetric ciphers (keys >= 256 bits).
(leff-crypto-register-cipher
 #x01 'aes-256-ctr
 '(:key-size 32
   :iv-size 16
   :block-size 16
   :gnutls-ctr-alg AES-256-CTR
   :gnutls-cbc-alg AES-256-CBC
   :openssl-name "aes-256-ctr"
   :feature leff-cipher-aes
   :name-key crypto-cipher-aes-256-ctr))

(leff-crypto-register-cipher
 #x02 'chacha20
 '(:key-size 32
   :iv-size 12
   :alt-iv-sizes (16)
   :block-size 64
   :gnutls-aead-alg CHACHA20-POLY1305
   :openssl-name "chacha20"
   :feature leff-cipher-chacha20
   :name-key crypto-cipher-chacha20))

(leff-crypto-register-cipher
 #x03 'kuznyechik-ctr
 '(:key-size 32
   :iv-size 16
   :block-size 16
   :feature leff-cipher-kuznyechik
   :name-key crypto-cipher-kuznyechik-ctr))

(leff-crypto-register-cipher
 #x04 'camellia-256-ctr
 '(:key-size 32
   :iv-size 16
   :block-size 16
   :gnutls-ctr-alg CAMELLIA-256-CTR
   :gnutls-cbc-alg CAMELLIA-256-CBC
   :openssl-name "camellia-256-ctr"
   :feature leff-cipher-camellia
   :name-key crypto-cipher-camellia-256-ctr))

(leff-crypto-register-cipher
 #x05 'threefish-1024-ctr
 '(:key-size 128
   :iv-size 16
   :alt-iv-sizes (128)
   :block-size 128
   :feature leff-cipher-threefish
   :name-key crypto-cipher-threefish-1024-ctr))

;; ============================================================================
;; Backend Capability Detection
;; ============================================================================

(defun leff-crypto-gnutls-available-p ()
  "Return non-nil if Emacs GnuTLS crypto primitives are available and enabled.
Always returns nil when `leff-crypto-ignore-gnutls' is non-nil."
  (and (not leff-crypto-ignore-gnutls)
       (fboundp 'gnutls-available-p)
       (gnutls-available-p)
       (fboundp 'gnutls-digests)
       (fboundp 'gnutls-ciphers)
       (fboundp 'gnutls-hash-digest)
       (fboundp 'gnutls-symmetric-encrypt)
       t))

(defvar leff-crypto--gnutls-digests-cache :uninitialized
  "Session cache for `(gnutls-digests)' to avoid repeated C alist builds.")

(defvar leff-crypto--gnutls-ciphers-cache :uninitialized
  "Session cache for `(gnutls-ciphers)' to avoid repeated C alist builds.")

(defun leff-crypto--gnutls-digests ()
  "Return cached `(gnutls-digests)' alist when GnuTLS is enabled."
  (when (leff-crypto-gnutls-available-p)
    (when (eq leff-crypto--gnutls-digests-cache :uninitialized)
      (setq leff-crypto--gnutls-digests-cache (gnutls-digests)))
    leff-crypto--gnutls-digests-cache))

(defun leff-crypto--gnutls-ciphers ()
  "Return cached `(gnutls-ciphers)' alist when GnuTLS is enabled."
  (when (leff-crypto-gnutls-available-p)
    (when (eq leff-crypto--gnutls-ciphers-cache :uninitialized)
      (setq leff-crypto--gnutls-ciphers-cache (gnutls-ciphers)))
    leff-crypto--gnutls-ciphers-cache))

(defun leff-crypto--gnutls-has-digest-p (alg)
  "Return non-nil if GnuTLS is enabled and supports digest symbol ALG."
  (and alg
       (consp (assq alg (leff-crypto--gnutls-digests)))))

(defun leff-crypto--gnutls-cipher-entry (alg)
  "Return GnuTLS cipher info entry for symbol ALG if available, or nil."
  (when alg
    (assq alg (leff-crypto--gnutls-ciphers))))

(defun leff-crypto-hash-fast-p (hash-sym)
  "Return non-nil if HASH-SYM currently executes via a C backend.
Returns nil when `leff-crypto-ignore-gnutls' is non-nil or when HASH-SYM
falls back to a pure ELisp implementation."
  (let ((spec (gethash hash-sym leff-crypto--hashes)))
    (and spec
         (not leff-crypto-ignore-gnutls)
         (or (leff-crypto--gnutls-has-digest-p (plist-get spec :gnutls-alg))
             (and (plist-get spec :secure-hash-alg)
                  (fboundp 'secure-hash)
                  t)))))

(defun leff-crypto--resolve-hash-spec (hash-sym)
  "Return internal spec plist for HASH-SYM, or signal an error if unknown."
  (let ((spec (gethash hash-sym leff-crypto--hashes)))
    (unless spec
      (signal 'leff-crypto-unsupported-error
              (list (leff-t 'crypto-unknown-hash hash-sym))))
    spec))

(defun leff-crypto--resolve-cipher-spec (cipher-sym)
  "Return internal spec plist for CIPHER-SYM, or signal an error if unknown."
  (let ((spec (gethash cipher-sym leff-crypto--ciphers)))
    (unless spec
      (signal 'leff-crypto-unsupported-error
              (list (leff-t 'crypto-unknown-cipher cipher-sym))))
    spec))

(defun leff-crypto--extract-hash-elisp-fn (spec)
  "Extract pure ELisp hash function from SPEC, lazy-loading `:feature' if set."
  (let ((fn (or (plist-get spec :elisp-fn)
                (plist-get spec :fn)
                (plist-get spec :hash-fn))))
    (when (and (null fn) (plist-get spec :feature))
      (when (require (plist-get spec :feature) nil t)
        (let ((updated (gethash (plist-get spec :sym) leff-crypto--hashes)))
          (when updated
            (setq fn (or (plist-get updated :elisp-fn)
                         (plist-get updated :fn)
                         (plist-get updated :hash-fn)))))))
    (when (functionp fn) fn)))

(defun leff-crypto--extract-cipher-elisp-fn (spec)
  "Extract pure ELisp stream/CTR function from SPEC, lazy-loading `:feature'."
  (let ((fn (or (plist-get spec :elisp-fn)
                (plist-get spec :fn)
                (plist-get spec :xcrypt-fn)
                (plist-get spec :stream-fn)
                (plist-get spec :ctr-fn))))
    (when (and (null fn) (plist-get spec :feature))
      (when (require (plist-get spec :feature) nil t)
        (let ((updated (gethash (plist-get spec :sym) leff-crypto--ciphers)))
          (when updated
            (setq fn (or (plist-get updated :elisp-fn)
                         (plist-get updated :fn)
                         (plist-get updated :xcrypt-fn)
                         (plist-get updated :stream-fn)
                         (plist-get updated :ctr-fn)))))))
    (when (functionp fn) fn)))

(defun leff-crypto-backend-info ()
  "Return a diagnostic plist summarizing active cryptography backends."
  (list :gnutls-enabled (leff-crypto-gnutls-available-p)
        :ignore-gnutls (and leff-crypto-ignore-gnutls t)
        :cli-backend leff-crypto-cli-backend
        :openssl-executable (and (stringp leff-crypto-openssl-program)
                                 (executable-find leff-crypto-openssl-program))
        :hashes (leff-crypto-list-hashes)
        :ciphers (leff-crypto-list-ciphers)))

;; ============================================================================
;; Cryptographically Secure Random Bytes
;; ============================================================================

(defun leff-crypto--random-bytes-urandom (n)
  "Read N cryptographic random bytes from `/dev/urandom', or return nil."
  (when (file-readable-p "/dev/urandom")
    (condition-case nil
        (leff-sec-with-temp-secret-buffer :unibyte t
          (let ((coding-system-for-read 'no-conversion)
                (format-alist nil)
                (jka-compr-inhibit t)
                (file-name-handler-alist nil)
                (got 0)
                (attempts 0))
            (while (and (< got n) (< attempts 16))
              (goto-char (point-max))
              (insert-file-contents-literally "/dev/urandom" nil 0 (- n got))
              (setq got (buffer-size)
                    attempts (1+ attempts)))
            (when (>= got n)
              (buffer-substring-no-properties
               (point-min) (+ (point-min) n)))))
      (error nil))))

(defun leff-crypto--random-bytes-openssl (n)
  "Read N cryptographic random bytes via `openssl rand', or return nil."
  (let ((exe (and (stringp leff-crypto-openssl-program)
                  (executable-find leff-crypto-openssl-program))))
    (when exe
      (condition-case nil
          (leff-sec-with-temp-secret-buffer :unibyte t
            (let ((coding-system-for-read 'no-conversion)
                  (coding-system-for-write 'no-conversion)
                  (process-connection-type nil))
              (when (= 0 (call-process exe nil t nil
                                       "rand" (number-to-string n)))
                (when (= (buffer-size) n)
                  (buffer-substring-no-properties
                   (point-min) (point-max))))))
        (error nil)))))

(defun leff-crypto--random-bytes-windows (n)
  "Read N cryptographic random bytes via .NET RNG on MS-Windows, or return nil."
  (when (eq system-type 'windows-nt)
    (let ((ps (or (executable-find "powershell.exe")
                  (executable-find "powershell")
                  (executable-find "pwsh"))))
      (when ps
        (condition-case nil
            (let* ((script
                    (format
                     "$b=New-Object byte[] %d;[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b);[System.BitConverter]::ToString($b).Replace('-','')"
                     n))
                   (hex
                    (leff-sec-with-temp-secret-buffer :unibyte t
                      (let ((coding-system-for-read 'ascii)
                            (process-connection-type nil))
                        (when (= 0 (call-process ps nil t nil
                                                 "-NoProfile"
                                                 "-NonInteractive"
                                                 "-Command" script))
                          (replace-regexp-in-string
                           "[^0-9a-fA-F]" ""
                           (buffer-substring-no-properties
                            (point-min) (point-max))))))))
              (when (and (stringp hex) (= (length hex) (* 2 n)))
                (unwind-protect
                    (leff-crypto--hex-to-bytes hex)
                  (leff-sec-wipe-string hex))))
          (error nil))))))

(defun leff-crypto--random-bytes-python (n)
  "Read N cryptographic random bytes via Python `os.urandom', or return nil."
  (let ((py (or (executable-find "python3")
                (executable-find "python"))))
    (when py
      (condition-case nil
          (leff-sec-with-temp-secret-buffer :unibyte t
            (let ((coding-system-for-read 'no-conversion)
                  (process-connection-type nil)
                  (code (format "import os,sys;sys.stdout.buffer.write(os.urandom(%d))" n)))
              (when (= 0 (call-process py nil t nil "-c" code))
                (when (= (buffer-size) n)
                  (buffer-substring-no-properties
                   (point-min) (point-max))))))
        (error nil)))))

(defun leff-crypto-random-bytes (n)
  "Return a unibyte string of N cryptographically secure random bytes.
Reads from `/dev/urandom' on POSIX/Android systems, falling back on
other operating systems to `openssl rand', Windows .NET RNG, or Python
`os.urandom'.  Never falls back to Emacs's non-cryptographic `random';
signals `leff-crypto-error' if no secure OS entropy source is available."
  (unless (and (integerp n) (>= n 0))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-length n))))
  (if (= n 0)
      (unibyte-string)
    (let ((bytes (or (leff-crypto--random-bytes-urandom n)
                     (leff-crypto--random-bytes-openssl n)
                     (leff-crypto--random-bytes-windows n)
                     (leff-crypto--random-bytes-python n))))
      (unless (and (stringp bytes)
                   (not (multibyte-string-p bytes))
                   (= (length bytes) n))
        (signal 'leff-crypto-error
                (list (leff-t 'crypto-no-entropy-source))))
      bytes)))

;; ============================================================================
;; Hashing
;; ============================================================================

(defun leff-crypto--resolve-hash-fn (hash-sym)
  "Resolve HASH-SYM once to `(FN . EXPECTED-LEN)' for fast repeated calls.
FN accepts a unibyte string and returns a raw binary unibyte digest."
  (let* ((spec (leff-crypto--resolve-hash-spec hash-sym))
         (expected-len (plist-get spec :digest-size))
         (gnutls-alg (plist-get spec :gnutls-alg))
         (secure-alg (plist-get spec :secure-hash-alg))
         (fn
          (cond
           ;; 1. GnuTLS C implementation (when enabled and supported).
           ((leff-crypto--gnutls-has-digest-p gnutls-alg)
            (lambda (d) (gnutls-hash-digest gnutls-alg d)))
           ;; 2. Built-in C `secure-hash' (e.g. SHA-512) when not ignored.
           ((and (not leff-crypto-ignore-gnutls)
                 secure-alg
                 (fboundp 'secure-hash))
            (lambda (d) (secure-hash secure-alg d nil nil t)))
           ;; 3. Pure ELisp implementation.
           (t
            (let ((elisp-fn (leff-crypto--extract-hash-elisp-fn spec)))
              (unless elisp-fn
                (signal 'leff-crypto-unsupported-error
                        (list (leff-t 'crypto-hash-unavailable hash-sym))))
              elisp-fn)))))
    (cons fn expected-len)))

(defun leff-crypto-hash (hash-sym data)
  "Compute cryptographic digest of unibyte string DATA using HASH-SYM.
Returns a raw binary unibyte string of the digest length (64 bytes for
all standard 512-bit hashes).

When `leff-crypto-ignore-gnutls' is nil, prefers Emacs GnuTLS
\(`gnutls-hash-digest') or built-in `secure-hash' (for `sha512'),
falling back to the registered pure ELisp implementation.  When
`leff-crypto-ignore-gnutls' is non-nil, always executes the pure ELisp
implementation."
  (leff-crypto--assert-unibyte data 'data)
  (let* ((resolved (leff-crypto--resolve-hash-fn hash-sym))
         (fn (car resolved))
         (expected-len (cdr resolved))
         (result (funcall fn data)))
    (unless (and (stringp result)
                 (not (multibyte-string-p result))
                 (or (null expected-len) (= (length result) expected-len)))
      (signal 'leff-crypto-error
              (list (leff-t 'crypto-backend-output-invalid hash-sym))))
    result))

;; ============================================================================
;; HMAC (RFC 2104)
;; ============================================================================

(defun leff-crypto--hmac-prepare (hash-sym key)
  "Precompute RFC 2104 `(IPAD . OPAD)' unibyte strings for HASH-SYM and KEY.
Callers must wipe both returned strings with `leff-sec-wipe-string'."
  (let* ((spec (leff-crypto--resolve-hash-spec hash-sym))
         (block-size (plist-get spec :block-size)))
    (unless (and (integerp block-size) (> block-size 0))
      (signal 'leff-crypto-error
              (list (leff-t 'crypto-invalid-block-size hash-sym block-size))))
    (let* ((hashed-key nil)
           (k-effective
            (if (> (length key) block-size)
                (setq hashed-key (leff-crypto-hash hash-sym key))
              key))
           (klen (min (length k-effective) block-size))
           (ipad (make-string block-size #x36))
           (opad (make-string block-size #x5c))
           (i 0))
      (unwind-protect
          (progn
            (while (< i klen)
              (let ((b (aref k-effective i)))
                (aset ipad i (logxor b #x36))
                (aset opad i (logxor b #x5c)))
              (setq i (1+ i)))
            (cons ipad opad))
        (when hashed-key
          (leff-sec-wipe-string hashed-key))))))

(defun leff-crypto--hmac-with-pads-fast (hash-fn ipad opad data)
  "Compute RFC 2104 HMAC of unibyte DATA using pre-resolved HASH-FN."
  (let ((inner-in nil)
        (inner-hash nil)
        (outer-in nil))
    (unwind-protect
        (progn
          (setq inner-in (concat ipad data)
                inner-hash (funcall hash-fn inner-in)
                outer-in (concat opad inner-hash))
          (funcall hash-fn outer-in))
      (leff-sec-wipe-string inner-in)
      (leff-sec-wipe-string inner-hash)
      (leff-sec-wipe-string outer-in))))

(defun leff-crypto--hmac-with-pads (hash-sym ipad opad data)
  "Compute RFC 2104 HMAC of unibyte DATA using precomputed IPAD and OPAD."
  (let ((hash-fn (car (leff-crypto--resolve-hash-fn hash-sym))))
    (leff-crypto--hmac-with-pads-fast hash-fn ipad opad data)))

(defun leff-crypto-hmac (hash-sym key data)
  "Compute RFC 2104 HMAC of unibyte DATA with unibyte KEY using HASH-SYM.
Uses each hash's standard block size (72 bytes for `sha3-512', 128 bytes
for `sha512', 64 bytes for `streebog-512' and `blake3-512').
Returns a raw binary unibyte MAC string."
  (leff-crypto--assert-unibyte key 'key)
  (leff-crypto--assert-unibyte data 'data)
  (let* ((resolved (leff-crypto--resolve-hash-fn hash-sym))
         (hash-fn (car resolved))
         (expected-len (cdr resolved))
         (pads (leff-crypto--hmac-prepare hash-sym key))
         (mac nil))
    (unwind-protect
        (progn
          (setq mac (leff-crypto--hmac-with-pads-fast
                     hash-fn (car pads) (cdr pads) data))
          (unless (and (stringp mac)
                       (not (multibyte-string-p mac))
                       (or (null expected-len) (= (length mac) expected-len)))
            (signal 'leff-crypto-error
                    (list (leff-t 'crypto-backend-output-invalid hash-sym))))
          mac)
      (leff-sec-wipe-string (car pads))
      (leff-sec-wipe-string (cdr pads)))))

;; ============================================================================
;; PBKDF2 (RFC 2898 / RFC 8018), HKDF (RFC 5869) & Keyfile Mixing
;; ============================================================================

(defun leff-crypto-pbkdf2 (hash-sym password salt iterations dk-len)
  "Derive a DK-LEN byte unibyte key via RFC 2898 PBKDF2-HMAC-HASH-SYM.
PASSWORD and SALT must be unibyte strings.  ITERATIONS and DK-LEN must
be positive integers."
  (leff-crypto--assert-unibyte password 'password)
  (leff-crypto--assert-unibyte salt 'salt)
  (unless (and (integerp iterations) (>= iterations 1))
    (signal 'leff-crypto-invalid-argument-error
            (list (leff-t 'crypto-invalid-iterations iterations))))
  (let* ((spec (leff-crypto--resolve-hash-spec hash-sym))
         (hlen (or (plist-get spec :digest-size) 64))
         (max-dk-len (* #xffffffff hlen)))
    (unless (and (integerp dk-len) (>= dk-len 1) (<= dk-len max-dk-len))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-invalid-dk-len dk-len))))
    (let* ((hash-fn (car (leff-crypto--resolve-hash-fn hash-sym)))
           (num-blocks (/ (+ dk-len hlen -1) hlen))
           (pads (leff-crypto--hmac-prepare hash-sym password))
           (ipad (car pads))
           (opad (cdr pads))
           (blocks nil)
           (block-idx 1)
           (full nil)
           (result nil))
      (unwind-protect
          (progn
            (while (<= block-idx num-blocks)
              (let ((salt-i nil)
                    (u nil)
                    (t-acc nil))
                (unwind-protect
                    (progn
                      (setq salt-i (concat salt (leff-crypto--u32-be block-idx))
                            u (leff-crypto--hmac-with-pads-fast
                               hash-fn ipad opad salt-i))
                      (unless (and (stringp u)
                                   (not (multibyte-string-p u))
                                   (= (length u) hlen))
                        (signal 'leff-crypto-error
                                (list (leff-t 'crypto-backend-output-invalid
                                              hash-sym))))
                      (setq t-acc (copy-sequence u))
                      (let ((iter 1))
                        (while (< iter iterations)
                          (let ((next-u (leff-crypto--hmac-with-pads-fast
                                         hash-fn ipad opad u)))
                            (leff-sec-wipe-string u)
                            (setq u next-u)
                            (leff-crypto--xor-into t-acc u))
                          (setq iter (1+ iter))))
                      (push t-acc blocks)
                      (setq t-acc nil))
                  (leff-sec-wipe-string salt-i)
                  (leff-sec-wipe-string u)
                  (leff-sec-wipe-string t-acc)))
              (setq block-idx (1+ block-idx)))
            (setq blocks (nreverse blocks))
            (setq full (apply #'concat blocks))
            (if (= (length full) dk-len)
                (progn
                  (setq result full
                        full nil)
                  result)
              (setq result (substring full 0 dk-len))
              result))
        (leff-sec-wipe-string ipad)
        (leff-sec-wipe-string opad)
        (dolist (blk blocks)
          (leff-sec-wipe-string blk))
        (leff-sec-wipe-string full)))))

(defun leff-crypto-hkdf (hash-sym salt ikm info out-len)
  "Derive OUT-LEN unibyte bytes via RFC 5869 HKDF over HASH-SYM.
SALT (may be empty), IKM, and INFO must be unibyte strings.
OUT-LEN must be an integer in 0..255*HashLen."
  (leff-crypto--assert-unibyte salt 'salt)
  (leff-crypto--assert-unibyte ikm 'ikm)
  (leff-crypto--assert-unibyte info 'info)
  (let* ((spec (leff-crypto--resolve-hash-spec hash-sym))
         (hlen (or (plist-get spec :digest-size) 64))
         (max-len (* 255 hlen)))
    (unless (and (integerp out-len) (>= out-len 0) (<= out-len max-len))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-invalid-hkdf-len max-len out-len))))
    (if (= out-len 0)
        (unibyte-string)
      (let* ((eff-salt (if (> (length salt) 0) salt (make-string hlen 0)))
             (hash-fn (car (leff-crypto--resolve-hash-fn hash-sym)))
             (n (/ (+ out-len hlen -1) hlen))
             (prk nil)
             (pads nil)
             (blocks nil)
             (prev (unibyte-string))
             (counter 1)
             (full nil)
             (out nil))
        (unwind-protect
            (progn
              (setq prk (leff-crypto-hmac hash-sym eff-salt ikm)
                    pads (leff-crypto--hmac-prepare hash-sym prk))
              (while (<= counter n)
                (let ((msg nil)
                      (blk nil))
                  (unwind-protect
                      (progn
                        (setq msg (concat prev info (unibyte-string counter))
                              blk (leff-crypto--hmac-with-pads-fast
                                   hash-fn (car pads) (cdr pads) msg))
                        (push blk blocks)
                        (setq prev blk
                              blk nil))
                    (leff-sec-wipe-string msg)
                    (leff-sec-wipe-string blk)))
                (setq counter (1+ counter)))
              (setq blocks (nreverse blocks)
                    full (apply #'concat blocks))
              (if (= (length full) out-len)
                  (setq out full
                        full nil)
                (setq out (substring full 0 out-len)))
              out)
          (leff-sec-wipe-string prk)
          (when pads
            (leff-sec-wipe-string (car pads))
            (leff-sec-wipe-string (cdr pads)))
          (dolist (blk blocks)
            (leff-sec-wipe-string blk))
          (leff-sec-wipe-string full))))))

(defun leff-crypto-mix-keyfile (password keyfile-bytes &optional hash-sym)
  "Combine unibyte PASSWORD with optional unibyte KEYFILE-BYTES using HASH-SYM.
HASH-SYM defaults to `leff-crypto-default-hash' (`sha3-512').

When KEYFILE-BYTES is nil, returns a fresh unibyte copy of PASSWORD
unchanged.  When KEYFILE-BYTES is a unibyte string, computes a
domain-separated HMAC-HASH-SYM keyed by HASH(KEYFILE-BYTES) over the
length-prefixed PASSWORD, returning a 64-byte unibyte secret suitable
for passing to `leff-crypto-pbkdf2'."
  (leff-crypto--assert-unibyte password 'password)
  (let ((effective-hash (or hash-sym leff-crypto-default-hash)))
    ;; Validate hash symbol even when keyfile is nil for early error detection.
    (leff-crypto--resolve-hash-spec effective-hash)
    (if (null keyfile-bytes)
        (copy-sequence password)
      (leff-crypto--assert-unibyte keyfile-bytes 'keyfile-bytes)
      (let ((kf-hash nil)
            (msg nil))
        (unwind-protect
            (progn
              (setq kf-hash (leff-crypto-hash effective-hash keyfile-bytes)
                    msg (concat leff-crypto--keyfile-domain
                                (leff-crypto--u64-be (length password))
                                password))
              (leff-crypto-hmac effective-hash kf-hash msg))
          (leff-sec-wipe-string kf-hash)
          (leff-sec-wipe-string msg))))))

;; ============================================================================
;; Symmetric Stream / CTR Encryption Backends
;; ============================================================================

(defun leff-crypto--validate-cipher-inputs (cipher-sym spec key iv data)
  "Validate KEY, IV, and DATA unibyte types and lengths for CIPHER-SYM/SPEC."
  (leff-crypto--assert-unibyte key 'key)
  (leff-crypto--assert-unibyte iv 'iv)
  (leff-crypto--assert-unibyte data 'data)
  (let* ((expected-key (plist-get spec :key-size))
         (iv-size (plist-get spec :iv-size))
         (alt-ivs (plist-get spec :alt-iv-sizes))
         (allowed-ivs (if iv-size (cons iv-size alt-ivs) alt-ivs)))
    (when (and expected-key (not (= (length key) expected-key)))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-invalid-key-size
                            cipher-sym expected-key (length key)))))
    (when (and allowed-ivs (not (memq (length iv) allowed-ivs)))
      (signal 'leff-crypto-invalid-argument-error
              (list (leff-t 'crypto-invalid-iv-size
                            cipher-sym allowed-ivs (length iv)))))))

(defun leff-crypto--openssl-xcrypt (cipher-sym spec key iv data)
  "Encrypt/decrypt DATA via external `openssl enc' for CIPHER-SYM, or nil.
Returns nil if `leff-crypto-cli-backend' is not `openssl', the cipher
has no `:openssl-name', OpenSSL is unavailable, or invocation fails."
  (when (eq leff-crypto-cli-backend 'openssl)
    (let ((openssl-cipher (plist-get spec :openssl-name))
          (exe (and (stringp leff-crypto-openssl-program)
                    (executable-find leff-crypto-openssl-program))))
      (when (and openssl-cipher exe)
        ;; OpenSSL `-chacha20' expects a 16-byte IV:
        ;; 4-byte little-endian block counter || 12-byte RFC 8439 nonce.
        (let* ((eff-iv (if (and (eq cipher-sym 'chacha20) (= (length iv) 12))
                           (concat (unibyte-string 1 0 0 0) iv)
                         iv))
               (key-hex nil)
               (iv-hex nil))
          (unwind-protect
              (condition-case nil
                  (progn
                    (setq key-hex (leff-crypto--bytes-to-hex key)
                          iv-hex (leff-crypto--bytes-to-hex eff-iv))
                    (leff-sec-with-temp-secret-buffer :unibyte t
                      (let ((coding-system-for-read 'no-conversion)
                            (coding-system-for-write 'no-conversion)
                            (process-connection-type nil))
                        (insert data)
                        (let ((exit-code
                               (call-process-region
                                (point-min) (point-max)
                                exe t (list (current-buffer) nil) nil
                                "enc"
                                (concat "-" openssl-cipher)
                                "-K" key-hex
                                "-iv" iv-hex
                                "-nopad")))
                          (when (and (= exit-code 0)
                                     (= (buffer-size) (length data)))
                            (buffer-substring-no-properties
                             (point-min) (point-max)))))))
                (error nil))
            (leff-sec-wipe-string key-hex)
            (leff-sec-wipe-string iv-hex)
            (unless (eq eff-iv iv)
              (leff-sec-wipe-string eff-iv))))))))

(defun leff-crypto--gnutls-ctr-over-cbc (cbc-alg key iv data)
  "Implement exact big-endian 128-bit CTR mode via GnuTLS CBC-ALG.
Encrypts each 16-byte counter block using CBC-ALG with an all-zero IV,
producing bit-identical output to standard CTR mode."
  (let* ((data-len (length data))
         (zero-iv (make-string 16 0))
         (ctr (copy-sequence iv))
         (out (make-string data-len 0))
         (offset 0))
    (unwind-protect
        (progn
          (while (< offset data-len)
            (let ((key-copy (copy-sequence key))
                  (iv-copy (copy-sequence zero-iv))
                  (ks nil))
              (unwind-protect
                  (let ((res (gnutls-symmetric-encrypt
                              cbc-alg key-copy iv-copy ctr)))
                    (setq ks (and (consp res) (car res)))
                    (unless (and (stringp ks) (= (length ks) 16))
                      (signal 'leff-crypto-error
                              (list (leff-t 'crypto-backend-output-invalid
                                            cbc-alg))))
                    (let ((chunk (min 16 (- data-len offset)))
                          (j 0))
                      (while (< j chunk)
                        (aset out (+ offset j)
                              (logxor (aref data (+ offset j)) (aref ks j)))
                        (setq j (1+ j)))))
                (leff-sec-wipe-string key-copy)
                (leff-sec-wipe-string iv-copy)
                (leff-sec-wipe-string ks)))
            (leff-crypto--increment-be-counter ctr)
            (setq offset (+ offset 16)))
          out)
      (leff-sec-wipe-string ctr))))

(defun leff-crypto--gnutls-chacha20 (aead-alg key iv data)
  "Run RFC 8439 ChaCha20 (initial counter = 1) via GnuTLS AEAD-ALG, or nil.
Supports 12-byte RFC 8439 nonces directly, and 16-byte IVs whose leading
4-byte little-endian counter equals 1.  Returns nil for other counters
so the dispatcher falls back to pure ELisp."
  (let ((nonce
         (cond
          ((= (length iv) 12) (copy-sequence iv))
          ((and (= (length iv) 16)
                (= (aref iv 0) 1)
                (= (aref iv 1) 0)
                (= (aref iv 2) 0)
                (= (aref iv 3) 0))
           (substring iv 4 16))
          (t nil))))
    (when nonce
      (let ((key-copy (copy-sequence key))
            (ct-with-tag nil)
            (data-len (length data)))
        (unwind-protect
            (let ((res (gnutls-symmetric-encrypt aead-alg key-copy nonce data)))
              (setq ct-with-tag (and (consp res) (car res)))
              (when (and (stringp ct-with-tag)
                         (not (multibyte-string-p ct-with-tag))
                         (>= (length ct-with-tag) data-len))
                (substring ct-with-tag 0 data-len)))
          (leff-sec-wipe-string key-copy)
          (leff-sec-wipe-string nonce)
          (leff-sec-wipe-string ct-with-tag))))))

(defun leff-crypto--gnutls-xcrypt (cipher-sym spec key iv data)
  "Attempt symmetric stream/CTR encryption via GnuTLS for CIPHER-SYM, or nil."
  (when (leff-crypto-gnutls-available-p)
    (let ((ctr-alg (plist-get spec :gnutls-ctr-alg))
          (cbc-alg (plist-get spec :gnutls-cbc-alg))
          (aead-alg (plist-get spec :gnutls-aead-alg)))
      (cond
       ;; 1. Native GnuTLS CTR cipher (if present in this GnuTLS build).
       ((let ((entry (leff-crypto--gnutls-cipher-entry ctr-alg)))
          (and entry
               (= (or (plist-get (cdr entry) :cipher-ivsize) -1)
                  (length iv))))
        (let ((key-copy (copy-sequence key))
              (iv-copy (copy-sequence iv)))
          (unwind-protect
              (let ((res (gnutls-symmetric-encrypt
                          ctr-alg key-copy iv-copy data)))
                (when (and (consp res)
                           (stringp (car res))
                           (= (length (car res)) (length data)))
                  (car res)))
            (leff-sec-wipe-string key-copy)
            (leff-sec-wipe-string iv-copy))))
       ;; 2. Exact CTR-over-CBC for 128-bit block ciphers (AES-256, Camellia-256).
       ((let ((entry (leff-crypto--gnutls-cipher-entry cbc-alg)))
          (and entry
               (= (length iv) 16)
               (= (or (plist-get (cdr entry) :cipher-blocksize) -1) 16)
               (= (or (plist-get (cdr entry) :cipher-keysize) -1) (length key))))
        (leff-crypto--gnutls-ctr-over-cbc cbc-alg key iv data))
       ;; 3. RFC 8439 ChaCha20 (counter = 1) via CHACHA20-POLY1305.
       ((and (eq cipher-sym 'chacha20)
             (leff-crypto--gnutls-cipher-entry aead-alg))
        (leff-crypto--gnutls-chacha20 aead-alg key iv data))
       (t nil)))))

(defun leff-crypto--generic-block-ctr (block-fn block-size key iv data)
  "Run generic big-endian CTR mode over single-block cipher BLOCK-FN.
BLOCK-FN takes `(KEY BLOCK)' and returns a BLOCK-SIZE unibyte string."
  (let* ((data-len (length data))
         (ctr (make-string block-size 0))
         (out (make-string data-len 0))
         (iv-len (min (length iv) block-size))
         (offset 0))
    (unwind-protect
        (progn
          (let ((i 0))
            (while (< i iv-len)
              (aset ctr i (aref iv i))
              (setq i (1+ i))))
          (while (< offset data-len)
            (let ((ks (funcall block-fn key ctr))
                  (chunk (min block-size (- data-len offset)))
                  (j 0))
              (unwind-protect
                  (while (< j chunk)
                    (aset out (+ offset j)
                          (logxor (aref data (+ offset j)) (aref ks j)))
                    (setq j (1+ j)))
                (leff-sec-wipe-string ks)))
            (leff-crypto--increment-be-counter ctr)
            (setq offset (+ offset block-size)))
          out)
      (leff-sec-wipe-string ctr))))

(defun leff-crypto-stream-xcrypt (cipher-sym key iv data)
  "Encrypt or decrypt unibyte DATA using stream/CTR CIPHER-SYM, KEY, and IV.
All arguments must be unibyte strings; returns a unibyte string of the
same length as DATA.

Backend selection order:
1. External OpenSSL CLI when `leff-crypto-cli-backend' is `openssl' and
   the cipher defines `:openssl-name'.
2. Emacs GnuTLS when available and `leff-crypto-ignore-gnutls' is nil.
3. Registered pure ELisp implementation (lazy-loading `:feature' if set)."
  (let ((spec (leff-crypto--resolve-cipher-spec cipher-sym)))
    (leff-crypto--validate-cipher-inputs cipher-sym spec key iv data)
    (if (= (length data) 0)
        ;; Even for empty input, ensure at least one backend exists.
        (let ((has-backend
               (or (and (eq leff-crypto-cli-backend 'openssl)
                        (plist-get spec :openssl-name)
                        (stringp leff-crypto-openssl-program)
                        (executable-find leff-crypto-openssl-program))
                   (and (leff-crypto-gnutls-available-p)
                        (or (leff-crypto--gnutls-cipher-entry
                             (plist-get spec :gnutls-ctr-alg))
                            (leff-crypto--gnutls-cipher-entry
                             (plist-get spec :gnutls-cbc-alg))
                            (leff-crypto--gnutls-cipher-entry
                             (plist-get spec :gnutls-aead-alg))))
                   (leff-crypto--extract-cipher-elisp-fn spec)
                   (functionp (plist-get spec :block-encrypt-fn)))))
          (unless has-backend
            (signal 'leff-crypto-unsupported-error
                    (list (leff-t 'crypto-cipher-unavailable cipher-sym))))
          (unibyte-string))
      (let ((result (or (leff-crypto--openssl-xcrypt cipher-sym spec key iv data)
                        (leff-crypto--gnutls-xcrypt cipher-sym spec key iv data))))
        (unless result
          (let ((elisp-fn (leff-crypto--extract-cipher-elisp-fn spec)))
            (cond
             (elisp-fn
              (setq result (funcall elisp-fn key iv data)))
             ((functionp (plist-get spec :block-encrypt-fn))
              (setq result
                    (leff-crypto--generic-block-ctr
                     (plist-get spec :block-encrypt-fn)
                     (or (plist-get spec :block-size) 16)
                     key iv data)))
             (t
              (signal 'leff-crypto-unsupported-error
                      (list (leff-t 'crypto-cipher-unavailable cipher-sym)))))))
        (unless (and (stringp result)
                     (not (multibyte-string-p result))
                     (= (length result) (length data)))
          (signal 'leff-crypto-error
                  (list (leff-t 'crypto-backend-output-invalid cipher-sym))))
        result))))

;; ============================================================================
;; Constant-Time Comparison
;; ============================================================================

(defun leff-crypto-constant-time-equal-p (a b)
  "Compare unibyte strings A and B in constant time without early exit.
Intended for verifying HMAC authentication tags without timing leaks.
Returns t if A and B have identical lengths and bytes, nil otherwise."
  (leff-crypto--assert-unibyte a 'a)
  (leff-crypto--assert-unibyte b 'b)
  (let* ((len-a (length a))
         (len-b (length b))
         (diff (logxor len-a len-b))
         (n (max len-a len-b))
         (i 0))
    (while (< i n)
      (let ((ba (if (< i len-a) (aref a i) 0))
            (bb (if (< i len-b) (aref b i) 0)))
        (setq diff (logior diff (logxor ba bb))))
      (setq i (1+ i)))
    (= diff 0)))

(provide 'leff-crypto)

;;; leff-crypto.el ends here
