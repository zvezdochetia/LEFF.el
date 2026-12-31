;;; leff-test-crypto.el --- ERT tests for LEFF crypto layer and vault -*- lexical-binding: t; -*-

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

;; Comprehensive ERT test suite for the LEFF cryptographic primitives
;; and encrypted vault storage (`leff-vault'), targeting GNU Emacs 27.2+
;; with zero external dependencies.
;;
;; Coverage:
;; 1. Pure Emacs Lisp reference test vectors (`leff-crypto-ignore-gnutls' = t):
;;    - SHA3-512 (FIPS 202: "" and "abc")
;;    - Streebog-512 (GOST R 34.11-2012 / RFC 6986: M1 and M2)
;;    - BLAKE3-512 (empty input, XOF prefix, >1024-byte Merkle tree inputs)
;;    - AES-256-CTR (FIPS 197 Appendix C.3 + NIST SP 800-38A F.5.5)
;;    - ChaCha20 (RFC 8439 Sections 2.1.1, 2.3.2, and 2.4.2)
;;    - Kuznyechik (GOST R 34.12-2015 / RFC 7801 S, L, key schedule, block, CTR)
;;    - Camellia-256 (RFC 3713 Appendix A block + multi-block CTR)
;;    - Threefish-1024 (Skein 1.3 Appendix C.3 CFG/G_0, all-zero, KAT, CTR)
;; 2. Cross-backend compatibility between GnuTLS and pure Emacs Lisp for
;;    `aes-256-ctr', `chacha20', `sha512', and `sha3-512' (when available).
;; 3. Vault storage and security (`leff-vault') in isolated temp directories:
;;    - UTF-8 Cyrillic round-trips, single cipher and 2/3-cipher cascades
;;      (`aes-256-ctr' + `kuznyechik-ctr' + `chacha20'), keyfile mixing
;;    - 1-bit tamper detection in header, ciphertext, and MAC
;;      (`leff-vault-tamper-error')
;;    - All 4 independent storage modes (plaintext/encrypted x plain/UUID names)
;;    - Atomic `leff-vault-migrate' across all modes with integrity checks

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'subr-x)

(require 'leff-crypto)
(require 'leff-hash-sha3)
(require 'leff-hash-streebog)
(require 'leff-hash-blake3)
(require 'leff-cipher-aes)
(require 'leff-cipher-chacha20)
(require 'leff-cipher-kuznyechik)
(require 'leff-cipher-camellia)
(require 'leff-cipher-threefish)
(require 'leff-vault)

(declare-function gnutls-digests "gnutls.c" ())

;; ============================================================================
;; Hex, Binary & Fixture Helpers
;; ============================================================================

(defconst leff-test-crypto--kdf-iterations 1000
  "Reduced PBKDF2 iteration count used inside fast isolated vault tests.")

(defun leff-test-crypto-hex-to-bytes (hex)
  "Convert hexadecimal string HEX into a raw unibyte string.
Whitespace characters in HEX are ignored.  Signals an error if the
cleaned string has odd length or contains non-hexadecimal characters."
  (let* ((clean (replace-regexp-in-string "[ \t\n\r]+" "" hex))
         (len (length clean)))
    (unless (= (logand len 1) 0)
      (error "Hex string must have even length, got %d" len))
    (unless (string-match-p "\\`[0-9a-fA-F]*\\'" clean)
      (error "Invalid hexadecimal character in %S" hex))
    (let* ((n (/ len 2))
           (out (make-string n 0))
           (i 0))
      (while (< i n)
        (aset out i
              (string-to-number (substring clean (* 2 i) (+ (* 2 i) 2)) 16))
        (setq i (1+ i)))
      out)))

(defun leff-test-crypto-bytes-to-hex (bytes)
  "Convert unibyte string BYTES into a lowercase hexadecimal string.
Signals an error if BYTES is not a unibyte string."
  (unless (and (stringp bytes) (not (multibyte-string-p bytes)))
    (error "Expected unibyte string, got %S" bytes))
  (let* ((len (length bytes))
         (digits "0123456789abcdef")
         (out (make-string (* len 2) 0))
         (i 0))
    (while (< i len)
      (let ((b (aref bytes i)))
        (aset out (* 2 i) (aref digits (ash b -4)))
        (aset out (1+ (* 2 i)) (aref digits (logand b #x0f))))
      (setq i (1+ i)))
    out))

(defun leff-test-crypto--xor-bytes (a b)
  "Return a new unibyte string equal to the bitwise XOR of A and B."
  (unless (= (length a) (length b))
    (error "Cannot XOR byte strings of different lengths: %d vs %d"
           (length a) (length b)))
  (let* ((len (length a))
         (out (make-string len 0))
         (i 0))
    (while (< i len)
      (aset out i (logxor (aref a i) (aref b i)))
      (setq i (1+ i)))
    out))

(defun leff-test-crypto--flip-bit (bytes byte-index &optional bit-index)
  "Return a copy of unibyte BYTES with one bit flipped at BYTE-INDEX.
BIT-INDEX defaults to 0 (the least significant bit)."
  (let* ((copy (copy-sequence bytes))
         (mask (ash 1 (or bit-index 0))))
    (aset copy byte-index (logxor (aref copy byte-index) mask))
    copy))

(defun leff-test-crypto--find-subseq (needle haystack)
  "Return the first byte index of unibyte NEEDLE in HAYSTACK, or nil.
Compatible with GNU Emacs 27.2 without relying on `string-search'."
  (let ((nlen (length needle))
        (hlen (length haystack)))
    (cond
     ((= nlen 0) 0)
     ((> nlen hlen) nil)
     (t
      (let ((limit (- hlen nlen))
            (pos 0)
            (found nil))
        (while (and (<= pos limit) (null found))
          (let ((j 0)
                (match t))
            (while (and (< j nlen) match)
              (unless (= (aref haystack (+ pos j)) (aref needle j))
                (setq match nil))
              (setq j (1+ j)))
            (if match
                (setq found pos)
              (setq pos (1+ pos)))))
        found)))))

(defun leff-test-crypto--read-raw-file (path)
  "Read raw unibyte bytes from fixture file PATH inside a test directory."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path)
    (buffer-string)))

(defun leff-test-crypto--write-raw-file (path bytes)
  "Write raw unibyte BYTES to fixture file PATH inside a test directory."
  (let ((coding-system-for-write 'no-conversion))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert bytes)
      (write-region (point-min) (point-max) path nil 'silent))))

(defun leff-test-crypto--list-disk-files (dir)
  "Return sorted relative paths of all regular files beneath DIR."
  (let ((files (directory-files-recursively dir ".*" nil)))
    (sort (mapcar (lambda (f) (file-relative-name f dir))
                  (cl-remove-if #'file-directory-p files))
          #'string<)))

(defun leff-test-crypto--find-vault-container-file (dir &optional name-hint)
  "Locate an encrypted LEFF container file inside temp vault directory DIR.
If NAME-HINT is non-nil, prefer a file whose relative path contains it."
  (let* ((rel-files (leff-test-crypto--list-disk-files dir))
         (candidates
          (if name-hint
              (or (cl-remove-if-not
                   (lambda (rel) (string-match-p (regexp-quote name-hint) rel))
                   rel-files)
                  rel-files)
            rel-files))
         (found nil))
    (dolist (rel candidates)
      (unless found
        (let* ((full (expand-file-name rel dir))
               (raw (leff-test-crypto--read-raw-file full)))
          (when (ignore-errors (leff-vault-inspect-container raw))
            (setq found full)))))
    (unless found
      (error "No valid LEFF container found under %s (files: %S)" dir rel-files))
    found))

(defun leff-test-crypto--container-header-size (container-bytes info)
  "Determine header length in bytes for CONTAINER-BYTES using parsed INFO."
  (or (plist-get info :header-size)
      (plist-get info :header-length)
      (plist-get info :payload-offset)
      (let* ((mac-size (or (plist-get info :mac-size)
                           (plist-get info :hmac-size)
                           (let ((hspec (ignore-errors
                                          (leff-crypto-hash-spec
                                           (plist-get info :hash)))))
                             (and hspec (plist-get hspec :digest-size)))
                           64))
             (payload-len (or (plist-get info :payload-size)
                              (plist-get info :ciphertext-size)
                              (plist-get info :plaintext-size))))
        (when (integerp payload-len)
          (- (length container-bytes) mac-size payload-len)))))

(defun leff-test-crypto--find-header-tamper-offset (container-bytes)
  "Find a byte offset inside the header of CONTAINER-BYTES safe to flip.
Avoids magic, version, algorithm IDs, and KDF iteration count fields so
that tampering strictly tests MAC authentication (`leff-vault-tamper-error')
rather than container format rejection."
  (let* ((info (leff-vault-inspect-container container-bytes))
         (salt (plist-get info :salt))
         (ivs (plist-get info :ivs))
         (first-iv (and (consp ivs) (car ivs)))
         (header-size (leff-test-crypto--container-header-size
                       container-bytes info)))
    (or (and (stringp salt) (> (length salt) 0)
             (leff-test-crypto--find-subseq salt container-bytes))
        (and (stringp first-iv) (> (length first-iv) 0)
             (leff-test-crypto--find-subseq first-iv container-bytes))
        (and (integerp header-size) (> header-size 0)
             (1- header-size))
        ;; Fallback: scan backwards from a safe upper bound for an offset that
        ;; preserves container header parsing and KDF iterations.
        (let ((orig-iters (plist-get info :kdf-iterations))
              (orig-ciphers (plist-get info :ciphers))
              (pos (min 64 (1- (length container-bytes))))
              (chosen nil))
          (while (and (>= pos 8) (null chosen))
            (let* ((mut (leff-test-crypto--flip-bit container-bytes pos 0))
                   (mut-info (ignore-errors (leff-vault-inspect-container mut))))
              (when (and mut-info
                         (equal (plist-get mut-info :kdf-iterations) orig-iters)
                         (equal (plist-get mut-info :ciphers) orig-ciphers))
                (setq chosen pos)))
            (setq pos (1- pos)))
          (or chosen
              (error "Unable to locate a header tamper offset in container"))))))

(defun leff-test-crypto--find-ciphertext-tamper-offset (container-bytes)
  "Find a byte offset inside the ciphertext payload of CONTAINER-BYTES."
  (let* ((info (leff-vault-inspect-container container-bytes))
         (header-size (leff-test-crypto--container-header-size
                       container-bytes info))
         (hspec (ignore-errors
                  (leff-crypto-hash-spec (plist-get info :hash))))
         (mac-size (or (plist-get info :mac-size)
                       (plist-get info :hmac-size)
                       (and hspec (plist-get hspec :digest-size))
                       64))
         (total (length container-bytes)))
    (cond
     ((and (integerp header-size) (< header-size (- total mac-size)))
      header-size)
     ((> total (+ mac-size 16))
      (- total mac-size 8))
     (t
      (error "Container too short (%d bytes) for ciphertext tamper test" total)))))

(defmacro leff-test-crypto--with-temp-vault (dir-var &rest body)
  "Execute BODY with DIR-VAR bound to an isolated temporary vault directory.
All `leff-vault-*' settings are dynamically bound to clean defaults and
the vault is locked and deleted in `unwind-protect'."
  (declare (indent 1))
  `(let* ((,dir-var (make-temp-file "leff-test-vault-" t))
          (leff-vault-directory ,dir-var)
          (leff-vault-encrypt-p t)
          (leff-vault-obfuscate-names-p nil)
          (leff-vault-hash 'sha3-512)
          (leff-vault-ciphers (list 'aes-256-ctr))
          (leff-vault-kdf-iterations leff-test-crypto--kdf-iterations)
          (leff-vault-keyfile-path nil))
     (leff-vault-lock 'test-init)
     (unwind-protect
         (progn ,@body)
       (ignore-errors (leff-vault-lock 'test-cleanup))
       (when (file-directory-p ,dir-var)
         (delete-directory ,dir-var t)))))

;; ============================================================================
;; Hex Helper Self-Tests
;; ============================================================================

(ert-deftest leff-test-crypto-hex-helpers ()
  "Verify hex-to-bytes and bytes-to-hex round-trips and validation."
  (let ((bytes (leff-test-crypto-hex-to-bytes "00 01 7f 80 fe ff\nDE ad BE ef")))
    (should-not (multibyte-string-p bytes))
    (should (= (length bytes) 10))
    (should (= (aref bytes 0) #x00))
    (should (= (aref bytes 2) #x7f))
    (should (= (aref bytes 3) #x80))
    (should (= (aref bytes 5) #xff))
    (should (string= (leff-test-crypto-bytes-to-hex bytes)
                     "00017f80feffdeadbeef")))
  (should (string= (leff-test-crypto-hex-to-bytes "") (unibyte-string)))
  (should (string= (leff-test-crypto-bytes-to-hex (unibyte-string)) ""))
  (should-error (leff-test-crypto-hex-to-bytes "abc"))
  (should-error (leff-test-crypto-hex-to-bytes "zz")))

;; ============================================================================
;; 1. SHA3-512 (FIPS 202) — Pure Emacs Lisp
;; ============================================================================

(ert-deftest leff-test-crypto-sha3-512-fips202 ()
  "Verify pure-ELisp SHA3-512 against official FIPS 202 vectors (\"\" and \"abc\")."
  (let ((leff-crypto-ignore-gnutls t)
        (leff-crypto-cli-backend nil)
        (exp-empty
         (concat "a69f73cca23a9ac5c8b567dc185a756e"
                 "97c982164fe25859e0d1dcc1475c80a6"
                 "15b2123af1f5f94c11e3e9402c3ac558"
                 "f500199d95b6d3e301758586281dcd26"))
        (exp-abc
         (concat "b751850b1a57168a5693cd924b6b096e"
                 "08f621827444f70d884f5d0240d2712e"
                 "10e116e9192af3c91a7ec57647e39340"
                 "57340b4cf408d5a56592f8274eec53f0")))
    (let ((d-empty (leff-crypto-hash 'sha3-512 (unibyte-string)))
          (d-abc (leff-crypto-hash 'sha3-512 (encode-coding-string "abc" 'ascii))))
      (should-not (multibyte-string-p d-empty))
      (should (= (length d-empty) 64))
      (should (string= (leff-test-crypto-bytes-to-hex d-empty) exp-empty))
      (should (string= (leff-test-crypto-bytes-to-hex (leff-hash-sha3-512 (unibyte-string)))
                       exp-empty))
      (should-not (multibyte-string-p d-abc))
      (should (= (length d-abc) 64))
      (should (string= (leff-test-crypto-bytes-to-hex d-abc) exp-abc))
      (should (string= (leff-test-crypto-bytes-to-hex
                        (leff-hash-sha3-512 (encode-coding-string "abc" 'ascii)))
                       exp-abc)))))

;; ============================================================================
;; 2. Streebog-512 (GOST R 34.11-2012 / RFC 6986) — Pure Emacs Lisp
;; ============================================================================

(ert-deftest leff-test-crypto-streebog-512-gost ()
  "Verify pure-ELisp Streebog-512 against GOST R 34.11-2012 vectors M1 and M2."
  (let* ((leff-crypto-ignore-gnutls t)
         (leff-crypto-cli-backend nil)
         ;; M1: 63 ASCII octets "0123456789...012" (RFC 6986 Section 10.1).
         (m1 (encode-coding-string
              "012345678901234567890123456789012345678901234567890123456789012"
              'ascii))
         (exp-m1
          (concat "1b54d01a4af5b9d5cc3d86d68d285462"
                  "b19abc2475222f35c085122be4ba1ffa"
                  "00ad30f8767b3a82384c6574f024c311"
                  "e2a481332b08ef7f41797891c1646f48"))
         ;; M2: 72 octets (CP1251 bytes of RFC 6986 Section 10.2 test message).
         (m2 (leff-test-crypto-hex-to-bytes
              (concat "d1e520e2e5f2f0e82c20d1f2f0e8e1eee6e820e2edf3f6e8"
                      "2c20e2e5fef2fa20f120eceef0ff20f1f2f0e5ebe0ece820"
                      "ede020f5f0e0e1f0fbff20efebfaeafb20c8e3eef0e5e2fb")))
         (exp-m2
          (concat "1e88e62226bfca6f9994f1f2d51569e0"
                  "daf8475a3b0fe61a5300eee46d961376"
                  "035fe83549ada2b8620fcd7c496ce5b3"
                  "3f0cb9dddc2b6460143b03dabac9fb28")))
    (should (= (length m1) 63))
    (should (= (length m2) 72))
    (let ((d1 (leff-crypto-hash 'streebog-512 m1))
          (d2 (leff-crypto-hash 'streebog-512 m2)))
      (should-not (multibyte-string-p d1))
      (should (= (length d1) 64))
      (should (string= (leff-test-crypto-bytes-to-hex d1) exp-m1))
      (should (string= (leff-test-crypto-bytes-to-hex (leff-hash-streebog-512 m1))
                       exp-m1))
      (should-not (multibyte-string-p d2))
      (should (= (length d2) 64))
      (should (string= (leff-test-crypto-bytes-to-hex d2) exp-m2))
      (should (string= (leff-test-crypto-bytes-to-hex (leff-hash-streebog-512 m2))
                       exp-m2)))))

;; ============================================================================
;; 3. BLAKE3-512 (Official Spec & Merkle Tree) — Pure Emacs Lisp
;; ============================================================================

(ert-deftest leff-test-crypto-blake3-512-vectors ()
  "Verify pure-ELisp BLAKE3-512 on empty input and >1024-byte Merkle trees."
  (let* ((leff-crypto-ignore-gnutls t)
         (leff-crypto-cli-backend nil)
         ;; Official BLAKE3 test vectors use input bytes[i] = i mod 251.
         (make-seq (lambda (n)
                     (let ((s (make-string n 0))
                           (i 0))
                       (while (< i n)
                         (aset s i (% i 251))
                         (setq i (1+ i)))
                       s)))
         (exp-empty
          (concat "af1349b9f5f9a1a6a0404dea36dcc949"
                  "9bcb25c9adc112b7cc9a93cae41f3262"
                  "e00f03e7b69af26b7faaf09fcd333050"
                  "338ddfe085b8cc869ca98b206c08243a"))
         ;; 1025 bytes: 2 chunks (1024 + 1), single parent merge in Merkle tree.
         (in-1025 (funcall make-seq 1025))
         (exp-1025
          (concat "d00278ae47eb27b34faecf67b4fe263f"
                  "82d5412916c1ffd97c8cb7fb814b8444"
                  "f4c4a22b4b399155358a994e52bf255d"
                  "e60035742ec71bd08ac275a1b51cc6bf"))
         ;; 2049 bytes: 3 chunks (1024 + 1024 + 1), asymmetric Merkle tree fold.
         (in-2049 (funcall make-seq 2049))
         (exp-2049
          (concat "5f4d72f40d7a5f82b15ca2b2e44b1de3"
                  "c2ef86c426c95c1af0b6879522563030"
                  "96de31d71d74103403822a2e0bc1eb19"
                  "3e7aecc9643a76b7bbc0c9f9c52e8783")))
    (let ((d-empty (leff-crypto-hash 'blake3-512 (unibyte-string)))
          (d-empty-32 (leff-hash-blake3-xof (unibyte-string) 32))
          (d-1025 (leff-crypto-hash 'blake3-512 in-1025))
          (d-2049 (leff-crypto-hash 'blake3-512 in-2049)))
      (should-not (multibyte-string-p d-empty))
      (should (= (length d-empty) 64))
      (should (string= (leff-test-crypto-bytes-to-hex d-empty) exp-empty))
      (should (string= (substring d-empty 0 32) d-empty-32))
      (should (string= (leff-test-crypto-bytes-to-hex d-1025) exp-1025))
      (should (string= (leff-test-crypto-bytes-to-hex d-2049) exp-2049))
      (should (string= (leff-hash-blake3-512 in-2049) d-2049)))))

;; ============================================================================
;; 4. AES-256-CTR (FIPS 197 + NIST SP 800-38A F.5.5) — Pure Emacs Lisp
;; ============================================================================

(ert-deftest leff-test-crypto-aes-256-ctr-nist ()
  "Verify pure-ELisp AES-256 against FIPS 197 C.3 and NIST SP 800-38A F.5.5."
  (let* ((leff-crypto-ignore-gnutls t)
         (leff-crypto-cli-backend nil)
         ;; FIPS 197 Appendix C.3 single-block vector.
         (k-ecb (leff-test-crypto-hex-to-bytes
                 "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"))
         (pt-ecb (leff-test-crypto-hex-to-bytes
                  "00112233445566778899aabbccddeeff"))
         (exp-ecb "8ea2b7ca516745bfeafc49904b496089")
         ;; NIST SP 800-38A Section F.5.5 (AES-256-CTR, 4 blocks).
         (k-ctr (leff-test-crypto-hex-to-bytes
                 "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4"))
         (iv-ctr (leff-test-crypto-hex-to-bytes
                  "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"))
         (pt-ctr (leff-test-crypto-hex-to-bytes
                  (concat "6bc1bee22e409f96e93d7e117393172a"
                          "ae2d8a571e03ac9c9eb76fac45af8e51"
                          "30c81c46a35ce411e5fbc1191a0a52ef"
                          "f69f2445df4f9b17ad2b417be66c3710")))
         (exp-ctr (concat "601ec313775789a5b7a7f504bbf3d228"
                          "f443e3ca4d62b59aca84e990cacaf5c5"
                          "2b0930daa23de94ce87017ba2d84988d"
                          "dfc9c58db67aada613c2dd08457941a6"))
         (ct-ecb (leff-cipher-aes-256-encrypt-block k-ecb pt-ecb))
         (ct-ctr (leff-crypto-stream-xcrypt 'aes-256-ctr k-ctr iv-ctr pt-ctr))
         (pt-dec (leff-crypto-stream-xcrypt 'aes-256-ctr k-ctr iv-ctr ct-ctr)))
    (should (string= (leff-test-crypto-bytes-to-hex ct-ecb) exp-ecb))
    (should-not (multibyte-string-p ct-ctr))
    (should (string= (leff-test-crypto-bytes-to-hex ct-ctr) exp-ctr))
    (should (string= (leff-cipher-aes-256-ctr k-ctr iv-ctr pt-ctr) ct-ctr))
    (should (string= pt-dec pt-ctr))
    ;; Partial block truncation must match prefix of full CTR stream.
    (let ((ct-part (leff-crypto-stream-xcrypt 'aes-256-ctr k-ctr iv-ctr
                                              (substring pt-ctr 0 37))))
      (should (string= ct-part (substring ct-ctr 0 37))))))

;; ============================================================================
;; 5. ChaCha20 (RFC 8439) — Pure Emacs Lisp
;; ============================================================================

(ert-deftest leff-test-crypto-chacha20-rfc8439 ()
  "Verify pure-ELisp ChaCha20 against RFC 8439 Sections 2.1.1, 2.3.2, and 2.4.2."
  (let* ((leff-crypto-ignore-gnutls t)
         (leff-crypto-cli-backend nil)
         ;; Section 2.1.1: quarter-round vector.
         (qstate (make-vector 16 0))
         ;; Section 2.3.2: block function vector.
         (key (leff-test-crypto-hex-to-bytes
               "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"))
         (nonce-blk (leff-test-crypto-hex-to-bytes "000000090000004a00000000"))
         (exp-blk (concat "10f1e7e4d13b5915500fdd1fa32071c4"
                          "c7d1f4c733c068030422aa9ac3d46c4e"
                          "d2826446079faa0914c2d705d98b02a2"
                          "b5129cd1de164eb9cbd083e8a2503c4e"))
         ;; Section 2.4.2: encryption vector (counter = 1, 12-byte nonce).
         (nonce (leff-test-crypto-hex-to-bytes "000000000000004a00000000"))
         (iv16 (concat (unibyte-string 1 0 0 0) nonce))
         (pt (encode-coding-string
              (concat "Ladies and Gentlemen of the class of '99: "
                      "If I could offer you only one tip for the future, "
                      "sunscreen would be it.")
              'ascii))
         (exp-ct (concat "6e2e359a2568f98041ba0728dd0d6981"
                         "e97e7aec1d4360c20a27afccfd9fae0b"
                         "f91b65c5524733ab8f593dabcd62b357"
                         "1639d624e65152ab8f530c359f0861d8"
                         "07ca0dbf500d6a6156a38e088a22b65e"
                         "52bc514d16ccf806818ce91ab7793736"
                         "5af90bbf74a35be6b40b8eedf2785e42"
                         "874d")))
    ;; Quarter-round check.
    (aset qstate 0 #x11111111)
    (aset qstate 1 #x01020304)
    (aset qstate 2 #x9b8d6f43)
    (aset qstate 3 #x01234567)
    (leff-cipher-chacha20-quarter-round qstate 0 1 2 3)
    (should (= (aref qstate 0) #xea2a92f4))
    (should (= (aref qstate 1) #xcb1cf8ce))
    (should (= (aref qstate 2) #x4581472e))
    (should (= (aref qstate 3) #x5881c4bb))
    ;; Block function check.
    (should (string= (leff-test-crypto-bytes-to-hex
                      (leff-cipher-chacha20-block key 1 nonce-blk))
                     exp-blk))
    ;; Stream encryption and decryption check (12-byte nonce and 16-byte IV).
    (let ((ct (leff-crypto-stream-xcrypt 'chacha20 key nonce pt))
          (ct-iv16 (leff-crypto-stream-xcrypt 'chacha20 key iv16 pt)))
      (should-not (multibyte-string-p ct))
      (should (string= (leff-test-crypto-bytes-to-hex ct) exp-ct))
      (should (string= ct-iv16 ct))
      (should (string= (leff-cipher-chacha20-xcrypt key nonce pt) ct))
      (should (string= (leff-crypto-stream-xcrypt 'chacha20 key nonce ct) pt)))))

;; ============================================================================
;; 6. Kuznyechik (GOST R 34.12-2015 / RFC 7801 + CTR) — Pure Emacs Lisp
;; ============================================================================

(ert-deftest leff-test-crypto-kuznyechik-gost ()
  "Verify pure-ELisp Kuznyechik against GOST R 34.12-2015 / RFC 7801 and CTR."
  (let* ((leff-crypto-ignore-gnutls t)
         (leff-crypto-cli-backend nil)
         (key (leff-test-crypto-hex-to-bytes
               "8899aabbccddeeff0011223344556677fedcba98765432100123456789abcdef"))
         (exp-rks ["8899aabbccddeeff0011223344556677"
                   "fedcba98765432100123456789abcdef"
                   "db31485315694343228d6aef8cc78c44"
                   "3d4553d8e9cfec6815ebadc40a9ffd04"
                   "57646468c44a5e28d3e59246f429f1ac"
                   "bd079435165c6432b532e82834da581b"
                   "51e640757e8745de705727265a0098b1"
                   "5a7925017b9fdd3ed72a91a22286f984"
                   "bb44e25378c73123a5f32f73cdb6e517"
                   "72e9dd7416bcf45b755dbaa88e4a4043"])
         (pt (leff-test-crypto-hex-to-bytes "1122334455667700ffeeddccbbaa9988"))
         (exp-ct "7f679d90bebc24305a468d42b9d4edcd")
         (rk (leff-cipher-kuznyechik-expand-key key)))
    (unwind-protect
        (progn
          ;; RFC 7801 Sections 5.1 (S) & 5.2 (L).
          (should (string= (leff-test-crypto-bytes-to-hex
                            (leff-cipher-kuznyechik-s
                             (leff-test-crypto-hex-to-bytes
                              "ffeeddccbbaa99881122334455667700")))
                           "b66cd8887d38e8d77765aeea0c9a7efc"))
          (should (string= (leff-test-crypto-bytes-to-hex
                            (leff-cipher-kuznyechik-l
                             (leff-test-crypto-hex-to-bytes
                              "64a59400000000000000000000000000")))
                           "d456584dd0e3e84cc3166e4b7fa2890d"))
          ;; RFC 7801 Section 5.3 (round keys K_1..K_10).
          (dotimes (i 10)
            (let ((slice (make-string 16 0)))
              (dotimes (j 16)
                (aset slice j (aref rk (+ (* i 16) j))))
              (should (string= (leff-test-crypto-bytes-to-hex slice)
                               (aref exp-rks i)))))
          ;; RFC 7801 Section 5.4 (block encryption).
          (should (string= (leff-test-crypto-bytes-to-hex
                            (leff-cipher-kuznyechik-encrypt-block key pt))
                           exp-ct))
          ;; CTR block 1 with IV = pt on all-zero plaintext reproduces E(K, pt).
          (should (string= (leff-test-crypto-bytes-to-hex
                            (leff-crypto-stream-xcrypt
                             'kuznyechik-ctr key pt (make-string 16 0)))
                           exp-ct))
          ;; Multi-block CTR with carry across 32-bit boundary and partial block.
          (let* ((iv (leff-test-crypto-hex-to-bytes
                      "1234567890abcef000000000ffffffff"))
                 (ctr2 (leff-test-crypto-hex-to-bytes
                        "1234567890abcef00000000100000000"))
                 (ctr3 (leff-test-crypto-hex-to-bytes
                        "1234567890abcef00000000100000001"))
                 (zeros37 (make-string 37 0))
                 (ks-ctr (leff-crypto-stream-xcrypt 'kuznyechik-ctr key iv zeros37))
                 (ks-ref (concat (leff-cipher-kuznyechik-encrypt-block key iv)
                                 (leff-cipher-kuznyechik-encrypt-block key ctr2)
                                 (substring
                                  (leff-cipher-kuznyechik-encrypt-block key ctr3)
                                  0 5)))
                 (msg (encode-coding-string
                       "LEFF Kuznyechik-CTR verification payload 1234567890"
                       'utf-8))
                 (enc (leff-crypto-stream-xcrypt 'kuznyechik-ctr key iv msg))
                 (dec (leff-crypto-stream-xcrypt 'kuznyechik-ctr key iv enc)))
            (should (string= ks-ctr ks-ref))
            (should (string= (leff-cipher-kuznyechik-ctr key iv zeros37) ks-ref))
            (should-not (string= enc msg))
            (should (string= dec msg))))
      (fillarray rk 0))))

;; ============================================================================
;; 7. Camellia-256 (RFC 3713, Appendix A + CTR) — Pure Emacs Lisp
;; ============================================================================

(ert-deftest leff-test-crypto-camellia-256-rfc3713 ()
  "Verify pure-ELisp Camellia-256 against RFC 3713 Appendix A and CTR mode."
  (let* ((leff-crypto-ignore-gnutls t)
         (leff-crypto-cli-backend nil)
         ;; RFC 3713 Appendix A (256-bit key).
         (key (leff-test-crypto-hex-to-bytes
               "0123456789abcdeffedcba987654321000112233445566778899aabbccddeeff"))
         (pt-ecb (leff-test-crypto-hex-to-bytes
                  "0123456789abcdeffedcba9876543210"))
         (exp-ecb "9acc237dff16d76c20ef7c919e3a7509")
         ;; Multi-block CTR (40 bytes = 2 full blocks + 8-byte tail).
         (iv-ctr (leff-test-crypto-hex-to-bytes
                  "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"))
         (pt-ctr (leff-test-crypto-hex-to-bytes
                  (concat "0123456789abcdeffedcba9876543210"
                          "00112233445566778899aabbccddeeff"
                          "deadbeefcafebabe")))
         (exp-ctr (concat "e91f918a9baf7900bc37d8fe3ebbaf93"
                          "e2d501d820e8c86a5b088b0ec7065318"
                          "fb22469e161255ff"))
         (ct-ecb (leff-cipher-camellia-256-encrypt-block key pt-ecb))
         (ct-ctr (leff-cipher-camellia-256-ctr key iv-ctr pt-ctr)))
    (should (string= (leff-test-crypto-bytes-to-hex ct-ecb) exp-ecb))
    ;; CTR block 0 on zero plaintext with IV = pt-ecb equals E(K, pt-ecb).
    (should (string= (leff-test-crypto-bytes-to-hex
                      (leff-cipher-camellia-256-ctr key pt-ecb (make-string 16 0)))
                     exp-ecb))
    ;; Multi-block CTR matches reference (verified against OpenSSL camellia-256-ctr).
    (should-not (multibyte-string-p ct-ctr))
    (should (string= (leff-test-crypto-bytes-to-hex ct-ctr) exp-ctr))
    (should (string= (leff-cipher-camellia-256-ctr key iv-ctr ct-ctr) pt-ctr))
    ;; Verify dispatcher integration via `leff-crypto-stream-xcrypt'.
    (when (leff-crypto-cipher-spec 'camellia-256-ctr)
      (should (string= (leff-crypto-stream-xcrypt 'camellia-256-ctr key iv-ctr pt-ctr)
                       ct-ctr)))))

;; ============================================================================
;; 8. Threefish-1024 (Skein 1.3) — Pure Emacs Lisp
;; ============================================================================

(ert-deftest leff-test-crypto-threefish-1024-skein ()
  "Verify pure-ELisp Threefish-1024 against Skein 1.3 test vectors and CTR."
  (let* ((leff-crypto-ignore-gnutls t)
         (leff-crypto-cli-backend nil)
         (zeros-128 (make-string 128 0))
         (zeros-16 (make-string 16 0))
         ;; Skein 1.3 Appendix C.3: UBI configuration block for Skein-1024-1024.
         ;; Plaintext = "SHA3" || version(1) || 0x0000 || out_bits(1024) || 0^112.
         (cfg-block (concat (leff-test-crypto-hex-to-bytes
                             "53484133010000000004000000000000")
                            (make-string 112 0)))
         ;; Tweak = position 32, First=1, Final=1, Type=4 (CFG).
         (cfg-tweak (leff-test-crypto-hex-to-bytes
                     "200000000000000000000000000000c4"))
         (exp-cfg-ct
          (concat "066ba67206da93d50ce473ac11e5b515"
                  "f0c4f2baaee58051afafbcfcd341bd03"
                  "98a88319fdc6ae1c9f58d0cd8b0b516e"
                  "da4a39c6fdbde277a3b0dc24b51d1ec1"
                  "b59a32c6f94ad1d60d7eb66efc0b9b6a"
                  "3213ffcc0dc64392d4023f74de1d1f1a"
                  "b80bed103c7596099a96b4f222dd7265"
                  "9a570ad06230fd6139e582866e53e01d"))
         ;; Official Skein-1024-1024 initial chaining value G_0 = E(0, T, P) XOR P.
         (exp-skein-iv
          (concat "5523e74107da93d50ce073ac11e5b515"
                  "f0c4f2baaee58051afafbcfcd341bd03"
                  "98a88319fdc6ae1c9f58d0cd8b0b516e"
                  "da4a39c6fdbde277a3b0dc24b51d1ec1"
                  "b59a32c6f94ad1d60d7eb66efc0b9b6a"
                  "3213ffcc0dc64392d4023f74de1d1f1a"
                  "b80bed103c7596099a96b4f222dd7265"
                  "9a570ad06230fd6139e582866e53e01d"))
         ;; All-zero key, tweak, and plaintext vector.
         (exp-zero-ct
          (concat "f05c3d0a3d05b304f785ddc7d1e03601"
                  "5c8aa76e2f217b06c6e1544c0bc1a90d"
                  "f0accb9473c24e0fd54fea68057f4332"
                  "9cb454761d6df5cf7b2e9b3614fbd5a2"
                  "0b2e4760b40603540d82eabc5482c171"
                  "c832afbe68406bc39500367a592943fa"
                  "9a5b4a43286ca3c4cf46104b443143d5"
                  "60a4b230488311df4feef7e1dfe8391e"))
         ;; Non-zero KAT: key = 0x10..0x8f, tweak = 0x00..0x0f, pt = 0xff..0x80.
         (kat-key (let ((s (make-string 128 0)))
                    (dotimes (i 128) (aset s i (+ #x10 i))) s))
         (kat-tweak (let ((s (make-string 16 0)))
                      (dotimes (i 16) (aset s i i)) s))
         (kat-pt (let ((s (make-string 128 0)))
                   (dotimes (i 128) (aset s i (- #xff i))) s))
         (exp-kat-ct
          (concat "a6654ddbd73cc3b05dd777105aa849bc"
                  "e49372eaaffc5568d254771bab85531c"
                  "94f780e7ffaae430d5d8af8c70eebbe1"
                  "760f3b42b737a89cb363490d670314bd"
                  "8aa41ee63c2e1f45fbd477922f8360b3"
                  "88d6125ea6c7af0ad7056d01796e90c8"
                  "3313f4150a5716b30ed5f569288ae974"
                  "ce2b4347926fce57de44512177dd7cde")))
    ;; Skein 1.3 Appendix C.3 configuration block and G_0 IV.
    (let* ((ct-cfg (leff-cipher-threefish-1024-encrypt-block
                    zeros-128 cfg-block cfg-tweak))
           (g0 (leff-test-crypto--xor-bytes ct-cfg cfg-block))
           (dec-cfg (leff-cipher-threefish-1024-decrypt-block
                     zeros-128 ct-cfg cfg-tweak)))
      (should (string= (leff-test-crypto-bytes-to-hex ct-cfg) exp-cfg-ct))
      (should (string= (leff-test-crypto-bytes-to-hex g0) exp-skein-iv))
      (should (string= dec-cfg cfg-block)))
    ;; All-zero key/tweak/block vector and inverse decryption.
    (let* ((ct-zero (leff-cipher-threefish-1024-encrypt-block
                     zeros-128 zeros-128 zeros-16))
           (dec-zero (leff-cipher-threefish-1024-decrypt-block
                      zeros-128 ct-zero zeros-16)))
      (should (string= (leff-test-crypto-bytes-to-hex ct-zero) exp-zero-ct))
      (should (string= dec-zero zeros-128)))
    ;; Non-zero KAT vector and inverse decryption.
    (let* ((ct-kat (leff-cipher-threefish-1024-encrypt-block
                    kat-key kat-pt kat-tweak))
           (dec-kat (leff-cipher-threefish-1024-decrypt-block
                     kat-key ct-kat kat-tweak)))
      (should (string= (leff-test-crypto-bytes-to-hex ct-kat) exp-kat-ct))
      (should (string= dec-kat kat-pt)))
    ;; Multi-block (> 128 bytes) CTR round-trip and dispatcher check.
    (let* ((msg (let ((s (make-string 275 0)))
                  (dotimes (i 275) (aset s i (% (+ (* i 17) 31) 256))) s))
           (enc (leff-cipher-threefish-1024-ctr kat-key kat-tweak msg))
           (dec (leff-cipher-threefish-1024-ctr kat-key kat-tweak enc)))
      (should (= (length enc) (length msg)))
      (should-not (string= enc msg))
      (should (string= dec msg))
      (when (leff-crypto-cipher-spec 'threefish-1024-ctr)
        (should (string= (leff-crypto-stream-xcrypt
                          'threefish-1024-ctr kat-key kat-tweak msg)
                         enc))))))

;; ============================================================================
;; Cross-Backend Compatibility (GnuTLS vs Pure Emacs Lisp)
;; ============================================================================

(ert-deftest leff-test-crypto-gnutls-compat-ciphers ()
  "Verify byte-for-byte parity between GnuTLS and pure ELisp for stream ciphers."
  (unless (let ((leff-crypto-ignore-gnutls nil))
            (leff-crypto-gnutls-available-p))
    (ert-skip "GnuTLS crypto backend is not available in this Emacs build"))
  (let* ((leff-crypto-cli-backend nil)
         (key-hex "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4")
         (key (leff-test-crypto-hex-to-bytes key-hex))
         (iv16-hex "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
         (iv16 (leff-test-crypto-hex-to-bytes iv16-hex))
         (nonce12-hex "000000000000004a00000000")
         (nonce12 (leff-test-crypto-hex-to-bytes nonce12-hex))
         ;; 173 bytes: non-block-aligned payload spanning multiple blocks.
         (payload (let ((s (make-string 173 0)))
                    (dotimes (i 173) (aset s i (% (+ (* i 37) 13) 256))) s)))
    ;; AES-256-CTR parity + non-mutation of key and IV.
    (let ((ct-elisp (let ((leff-crypto-ignore-gnutls t))
                      (leff-crypto-stream-xcrypt 'aes-256-ctr key iv16 payload)))
          (ct-gnutls (let ((leff-crypto-ignore-gnutls nil))
                       (leff-crypto-stream-xcrypt 'aes-256-ctr key iv16 payload))))
      (should (string= ct-gnutls ct-elisp))
      (should (string= (leff-test-crypto-bytes-to-hex key) key-hex))
      (should (string= (leff-test-crypto-bytes-to-hex iv16) iv16-hex))
      ;; Cross-decrypt: encrypt with GnuTLS, decrypt with pure ELisp.
      (should (string= (let ((leff-crypto-ignore-gnutls t))
                         (leff-crypto-stream-xcrypt 'aes-256-ctr key iv16 ct-gnutls))
                       payload)))
    ;; ChaCha20 parity + non-mutation of key and nonce.
    (let ((ct-elisp (let ((leff-crypto-ignore-gnutls t))
                      (leff-crypto-stream-xcrypt 'chacha20 key nonce12 payload)))
          (ct-gnutls (let ((leff-crypto-ignore-gnutls nil))
                       (leff-crypto-stream-xcrypt 'chacha20 key nonce12 payload))))
      (should (string= ct-gnutls ct-elisp))
      (should (string= (leff-test-crypto-bytes-to-hex key) key-hex))
      (should (string= (leff-test-crypto-bytes-to-hex nonce12) nonce12-hex))
      ;; Cross-decrypt: encrypt with GnuTLS, decrypt with pure ELisp.
      (should (string= (let ((leff-crypto-ignore-gnutls t))
                         (leff-crypto-stream-xcrypt 'chacha20 key nonce12 ct-gnutls))
                       payload)))))

(ert-deftest leff-test-crypto-gnutls-compat-hashes ()
  "Verify byte-for-byte parity between GnuTLS and pure ELisp for hashes."
  (unless (let ((leff-crypto-ignore-gnutls nil))
            (leff-crypto-gnutls-available-p))
    (ert-skip "GnuTLS crypto backend is not available in this Emacs build"))
  (let* ((leff-crypto-cli-backend nil)
         (samples (list (unibyte-string)
                        (encode-coding-string "abc" 'ascii)
                        (encode-coding-string
                         "LEFF cross-backend hash test / проверка UTF-8 0123456789"
                         'utf-8)
                        (let ((s (make-string 300 0)))
                          (dotimes (i 300) (aset s i (% (* i 29) 256))) s)))
         (exp-sha512-abc
          (concat "ddaf35a193617abacc417349ae204131"
                  "12e6fa4e89a97ea20a9eeee64b55d39a"
                  "2192992a274fc1a836ba3c23a3feebbd"
                  "454d4423643ce80e2a9ac94fa54ca49f")))
    ;; SHA-512 parity (plus reference FIPS 180-4 check on "abc").
    (dolist (msg samples)
      (let ((h-elisp (let ((leff-crypto-ignore-gnutls t))
                       (leff-crypto-hash 'sha512 msg)))
            (h-gnutls (let ((leff-crypto-ignore-gnutls nil))
                        (leff-crypto-hash 'sha512 msg))))
        (should (= (length h-gnutls) 64))
        (should (string= h-gnutls h-elisp))))
    (should (string= (leff-test-crypto-bytes-to-hex
                      (let ((leff-crypto-ignore-gnutls nil))
                        (leff-crypto-hash 'sha512
                                          (encode-coding-string "abc" 'ascii))))
                     exp-sha512-abc))
    ;; SHA3-512 parity (when supported by GnuTLS, or via backend fallback).
    (let ((digests (and (fboundp 'gnutls-digests) (gnutls-digests))))
      (when (or (null digests) (memq 'SHA3-512 digests))
        (dolist (msg samples)
          (let ((h-elisp (let ((leff-crypto-ignore-gnutls t))
                           (leff-crypto-hash 'sha3-512 msg)))
                (h-gnutls (let ((leff-crypto-ignore-gnutls nil))
                            (leff-crypto-hash 'sha3-512 msg))))
            (should (= (length h-gnutls) 64))
            (should (string= h-gnutls h-elisp))))))))

;; ============================================================================
;; Vault Tests: UTF-8, Single & Cascade Ciphers, Keyfile Mixing
;; ============================================================================

(ert-deftest leff-test-vault-utf8-single-and-cascade ()
  "Verify UTF-8 Cyrillic encryption with single cipher and 2/3-cipher cascades."
  (let ((pass "S3cure-Пароль-2026!")
        (wrong-pass "Wrong-Пароль-2026!")
        (sample-utf8
         (concat "2026-03-15 * Зарплата и переводы\n"
                 "    Assets:Bank:Main        125000.50 EUR\n"
                 "    Income:Salary          -125000.50 EUR\n"
                 "; Заметка: «Проверка кириллицы, ё/Ё, — и спецсимволов №%»\n")))
    (dolist (cipher-chain (list (list 'aes-256-ctr)
                                (list 'aes-256-ctr 'chacha20)
                                (list 'aes-256-ctr 'kuznyechik-ctr 'chacha20)))
      (leff-test-crypto--with-temp-vault dir
        (let ((leff-vault-encrypt-p t)
              (leff-vault-obfuscate-names-p nil)
              (leff-vault-ciphers cipher-chain)
              (leff-vault-hash 'sha3-512))
          (leff-vault-with-passphrase pass
            (leff-vault-write-string "ledger/2026-03.journal" sample-utf8)
            (should (leff-vault-exists-p "ledger/2026-03.journal"))
            (should (string= (leff-vault-read-string "ledger/2026-03.journal")
                             sample-utf8)))
          ;; Verify on-disk container does not leak plaintext and records cascade.
          (let* ((container-file
                  (leff-test-crypto--find-vault-container-file dir "2026-03"))
                 (raw (leff-test-crypto--read-raw-file container-file))
                 (info (leff-vault-inspect-container raw))
                 (needle (encode-coding-string "Зарплата" 'utf-8)))
            (should (null (leff-test-crypto--find-subseq needle raw)))
            (when (plist-get info :ciphers)
              (should (equal (plist-get info :ciphers) cipher-chain)))
            ;; Decrypting with wrong passphrase must fail with tamper error.
            (should-error (leff-vault-decrypt-bytes raw wrong-pass)
                          :type 'leff-vault-tamper-error)))))))

(ert-deftest leff-test-vault-keyfile-mixing ()
  "Verify `leff-crypto-mix-keyfile' and vault encryption with a binary keyfile."
  (let* ((pass "MasterPassphrase-Ключ-42")
         (pass-bytes (encode-coding-string pass 'utf-8))
         (kf-bytes-1 (leff-test-crypto-hex-to-bytes
                      "00ff102030405060708090a0b0c0d0e0deadbeef00112233445566778899aabb"))
         (kf-bytes-2 (leff-test-crypto-hex-to-bytes
                      "01ff102030405060708090a0b0c0d0e0deadbeef00112233445566778899aabb"))
         (mixed-1 (leff-crypto-mix-keyfile pass-bytes kf-bytes-1 'sha3-512))
         (mixed-1-again (leff-crypto-mix-keyfile pass-bytes kf-bytes-1 'sha3-512))
         (mixed-2 (leff-crypto-mix-keyfile pass-bytes kf-bytes-2 'sha3-512))
         (content "Секретный документ с ключевым файлом / Secret payload #77"))
    ;; Direct keyfile mixing properties (low-level API requires unibyte input).
    (should-not (multibyte-string-p mixed-1))
    (should (string= mixed-1 mixed-1-again))
    (should-not (string= mixed-1 mixed-2))
    (should-not (string= mixed-1 pass-bytes))
    (should-error (leff-crypto-mix-keyfile pass kf-bytes-1 'sha3-512)
                  :type 'leff-crypto-invalid-argument-error)
    ;; Full vault round-trip with temporary binary keyfile on disk.
    (leff-test-crypto--with-temp-vault dir
      (let* ((kf-dir (make-temp-file "leff-test-kf-" t))
             (kf-path-1 (expand-file-name "key1.bin" kf-dir))
             (kf-path-2 (expand-file-name "key2.bin" kf-dir)))
        (unwind-protect
            (progn
              (leff-test-crypto--write-raw-file kf-path-1 kf-bytes-1)
              (leff-test-crypto--write-raw-file kf-path-2 kf-bytes-2)
              (let ((leff-vault-encrypt-p t)
                    (leff-vault-obfuscate-names-p nil)
                    (leff-vault-ciphers (list 'aes-256-ctr 'chacha20))
                    (leff-vault-keyfile-path kf-path-1))
                (leff-vault-with-passphrase pass
                  (leff-vault-write-string "notes/keyfile.org" content)
                  (should (string= (leff-vault-read-string "notes/keyfile.org")
                                   content))))
              ;; Inspect raw container and verify `leff-vault-decrypt-bytes'.
              (let* ((cfile (leff-test-crypto--find-vault-container-file
                             dir "keyfile"))
                     (raw (leff-test-crypto--read-raw-file cfile)))
                (should (string= (decode-coding-string
                                  (leff-vault-decrypt-bytes raw pass kf-bytes-1)
                                  'utf-8)
                                 content))
                ;; Missing keyfile bytes -> tamper error.
                (should-error (leff-vault-decrypt-bytes raw pass nil)
                              :type 'leff-vault-tamper-error)
                ;; Wrong keyfile bytes -> tamper error.
                (should-error (leff-vault-decrypt-bytes raw pass kf-bytes-2)
                              :type 'leff-vault-tamper-error))
              ;; Vault read without keyfile configured -> tamper error.
              (let ((leff-vault-encrypt-p t)
                    (leff-vault-keyfile-path nil))
                (leff-vault-with-passphrase pass
                  (should-error (leff-vault-read-string "notes/keyfile.org")
                                :type 'leff-vault-tamper-error)))
              ;; Vault read with wrong keyfile configured -> tamper error.
              (let ((leff-vault-encrypt-p t)
                    (leff-vault-keyfile-path kf-path-2))
                (leff-vault-with-passphrase pass
                  (should-error (leff-vault-read-string "notes/keyfile.org")
                                :type 'leff-vault-tamper-error))))
          (when (file-directory-p kf-dir)
            (delete-directory kf-dir t)))))))

;; ============================================================================
;; Vault Tests: 1-Bit Tamper Detection (Header, Ciphertext, MAC)
;; ============================================================================

(ert-deftest leff-test-vault-tamper-detection ()
  "Verify flipping 1 bit in header, ciphertext, or MAC triggers tamper error."
  (leff-test-crypto--with-temp-vault dir
    (let* ((pass "Tamper-Check-Passphrase-2026")
           (logical-path "ledger/integrity.journal")
           (payload (concat "2026-04-01 * Проверка целостности хранилища LEFF\n"
                            "    Assets:Cash          500.00 USD\n"
                            "    Income:Consulting   -500.00 USD\n"
                            "; Padding payload to span multiple cipher blocks "
                            "0123456789abcdef0123456789abcdef\n"))
           (leff-vault-encrypt-p t)
           (leff-vault-obfuscate-names-p nil)
           (leff-vault-ciphers (list 'aes-256-ctr 'kuznyechik-ctr))
           (leff-vault-hash 'sha3-512))
      (leff-vault-with-passphrase pass
        (leff-vault-write-string logical-path payload))
      (let* ((cfile (leff-test-crypto--find-vault-container-file dir "integrity"))
             (raw (leff-test-crypto--read-raw-file cfile))
             (hdr-off (leff-test-crypto--find-header-tamper-offset raw))
             (ct-off (leff-test-crypto--find-ciphertext-tamper-offset raw))
             (mac-off (1- (length raw)))
             (bad-header (leff-test-crypto--flip-bit raw hdr-off 0))
             (bad-ct (leff-test-crypto--flip-bit raw ct-off 3))
             (bad-mac (leff-test-crypto--flip-bit raw mac-off 7)))
        ;; Sanity check: unmodified container decrypts cleanly.
        (should (string= (decode-coding-string
                          (leff-vault-decrypt-bytes raw pass) 'utf-8)
                         payload))
        ;; Header and ciphertext tamper offsets must be distinct.
        (should (< hdr-off ct-off))
        (should (< ct-off mac-off))
        ;; Direct container-level tamper verification.
        (should-error (leff-vault-decrypt-bytes bad-header pass)
                      :type 'leff-vault-tamper-error)
        (should-error (leff-vault-decrypt-bytes bad-ct pass)
                      :type 'leff-vault-tamper-error)
        (should-error (leff-vault-decrypt-bytes bad-mac pass)
                      :type 'leff-vault-tamper-error)
        ;; End-to-end vault read verification on tampered on-disk container.
        (leff-vault-with-passphrase pass
          (leff-test-crypto--write-raw-file cfile bad-header)
          (should-error (leff-vault-read-string logical-path)
                        :type 'leff-vault-tamper-error)
          (leff-test-crypto--write-raw-file cfile bad-ct)
          (should-error (leff-vault-read-string logical-path)
                        :type 'leff-vault-tamper-error)
          (leff-test-crypto--write-raw-file cfile bad-mac)
          (should-error (leff-vault-read-string logical-path)
                        :type 'leff-vault-tamper-error)
          ;; Restoring original bytes makes the file readable again.
          (leff-test-crypto--write-raw-file cfile raw)
          (should (string= (leff-vault-read-string logical-path) payload)))))))

;; ============================================================================
;; Vault Tests: 4 Independent Storage Modes
;; ============================================================================

(ert-deftest leff-test-vault-four-modes ()
  "Verify all 4 combinations of encryption and filename obfuscation modes."
  (let ((pass "Modes-Test-Passphrase-2026")
        (files '(("ledger/2026-05.journal" . "2026-05-01 * Покупка\n    Expenses:Food  15.00 EUR\n    Assets:Cash\n")
                 ("org/secret-tasks.org" . "* TODO Подготовить отчёт за квартал\n")))
        (modes '((nil nil)
                 (nil t)
                 (t   nil)
                 (t   t))))
    (dolist (mode modes)
      (let ((enc-p (nth 0 mode))
            (obf-p (nth 1 mode)))
        (leff-test-crypto--with-temp-vault dir
          (let ((leff-vault-encrypt-p enc-p)
                (leff-vault-obfuscate-names-p obf-p)
                (leff-vault-ciphers (list 'aes-256-ctr))
                (leff-vault-hash 'sha3-512))
            (cl-flet ((run-ops ()
                        (dolist (entry files)
                          (leff-vault-write-string (car entry) (cdr entry)))
                        (dolist (entry files)
                          (should (leff-vault-exists-p (car entry)))
                          (should (string= (leff-vault-read-string (car entry))
                                           (cdr entry))))
                        (let ((listed (sort (copy-sequence (leff-vault-list-files))
                                            #'string<))
                              (expected (sort (mapcar #'car files) #'string<)))
                          (should (equal listed expected)))))
              (if enc-p
                  (leff-vault-with-passphrase pass (run-ops))
                (run-ops)))
            ;; Verify physical storage invariants on disk.
            (let ((disk-files (leff-test-crypto--list-disk-files dir))
                  (plain-needle (encode-coding-string "Подготовить отчёт" 'utf-8)))
              (should (> (length disk-files) 0))
              (if obf-p
                  ;; Obfuscated mode: logical filenames must not appear on disk.
                  (dolist (rel disk-files)
                    (should-not (string-match-p "secret-tasks" rel))
                    (should-not (string-match-p "2026-05" rel)))
                ;; Plain-names mode: logical names appear in physical paths.
                (should (cl-some (lambda (rel) (string-match-p "secret-tasks" rel))
                                 disk-files))
                (should (cl-some (lambda (rel) (string-match-p "2026-05" rel))
                                 disk-files)))
              (if enc-p
                  ;; Encrypted mode: plaintext must not appear in any disk file.
                  (dolist (rel disk-files)
                    (let ((raw (leff-test-crypto--read-raw-file
                                (expand-file-name rel dir))))
                      (should (null (leff-test-crypto--find-subseq plain-needle raw)))))
                ;; Plaintext mode: plaintext content is stored directly.
                (should (cl-some
                         (lambda (rel)
                           (let ((raw (leff-test-crypto--read-raw-file
                                       (expand-file-name rel dir))))
                             (integerp (leff-test-crypto--find-subseq
                                        plain-needle raw))))
                         disk-files))))
            ;; Verify deletion works in every mode.
            (if enc-p
                (leff-vault-with-passphrase pass
                  (leff-vault-delete "org/secret-tasks.org")
                  (should-not (leff-vault-exists-p "org/secret-tasks.org"))
                  (should (leff-vault-exists-p "ledger/2026-05.journal")))
              (leff-vault-delete "org/secret-tasks.org")
              (should-not (leff-vault-exists-p "org/secret-tasks.org"))
              (should (leff-vault-exists-p "ledger/2026-05.journal")))))))))

;; ============================================================================
;; Vault Tests: Atomic Migration Across All Modes
;; ============================================================================

(ert-deftest leff-test-vault-atomic-migration ()
  "Verify atomic `leff-vault-migrate' across all 4 modes and cipher cascades."
  (leff-test-crypto--with-temp-vault dir
    (let* ((pass "Migration-Passphrase-2026!")
           (dataset
            '(("ledger/2026-01.journal"
               . "2026-01-10 * Аренда офиса\n    Expenses:Rent   1200.00 EUR\n    Assets:Bank    -1200.00 EUR\n")
              ("org/deadlines.org"
               . "* TODO Сдать годовую декларацию\n  DEADLINE: <2026-04-30 Thu>\n")
              ("warehouse/items.rec"
               . "Name: Ноутбук ThinkPad\nCost: 1450.00\nCurrency: EUR\n")
              ("notes/empty.txt" . "")))
           (expected-paths (sort (mapcar #'car dataset) #'string<))
           (plain-needle (encode-coding-string "годовую декларацию" 'utf-8))
           ;; Start in Mode 1: plaintext + plain names.
           (leff-vault-encrypt-p nil)
           (leff-vault-obfuscate-names-p nil)
           (leff-vault-ciphers (list 'aes-256-ctr))
           (leff-vault-hash 'sha3-512))
      (cl-flet ((verify-state (enc-p obf-p)
                  (when (and enc-p (not (leff-vault-unlocked-p)))
                    (leff-vault-unlock pass))
                  (let ((listed (sort (copy-sequence (leff-vault-list-files))
                                      #'string<)))
                    (should (equal listed expected-paths)))
                  (dolist (entry dataset)
                    (should (leff-vault-exists-p (car entry)))
                    (should (string= (leff-vault-read-string (car entry))
                                     (cdr entry))))
                  (let ((disk-files (leff-test-crypto--list-disk-files dir)))
                    (if obf-p
                        (dolist (rel disk-files)
                          (should-not (string-match-p "deadlines" rel))
                          (should-not (string-match-p "items\\.rec" rel)))
                      (should (cl-some (lambda (rel) (string-match-p "deadlines" rel))
                                       disk-files)))
                    (if enc-p
                        (dolist (rel disk-files)
                          (let ((raw (leff-test-crypto--read-raw-file
                                      (expand-file-name rel dir))))
                            (should (null (leff-test-crypto--find-subseq
                                           plain-needle raw)))))
                      (should (cl-some
                               (lambda (rel)
                                 (let ((raw (leff-test-crypto--read-raw-file
                                             (expand-file-name rel dir))))
                                   (integerp (leff-test-crypto--find-subseq
                                              plain-needle raw))))
                               disk-files))))))
        ;; Seed initial vault in plaintext + plain names mode.
        (dolist (entry dataset)
          (leff-vault-write-string (car entry) (cdr entry)))
        (verify-state nil nil)
        ;; Execute full transition graph across all 4 modes + cipher cascade.
        (leff-vault-with-passphrase pass
          (let ((transitions
                 (list
                  ;; 1. Plain + plain names -> Plain + UUID
                  (list :encrypt-p nil
                        :obfuscate-names-p t
                        :hash 'sha3-512
                        :ciphers (list 'aes-256-ctr)
                        :kdf-iterations leff-test-crypto--kdf-iterations)
                  ;; 2. Plain + UUID -> Encrypted + UUID (single cipher)
                  (list :encrypt-p t
                        :obfuscate-names-p t
                        :hash 'sha3-512
                        :ciphers (list 'aes-256-ctr)
                        :kdf-iterations leff-test-crypto--kdf-iterations
                        :passphrase pass)
                  ;; 3. Encrypted + UUID -> Encrypted + plain names (3-cipher cascade + BLAKE3)
                  (list :encrypt-p t
                        :obfuscate-names-p nil
                        :hash 'blake3-512
                        :ciphers (list 'aes-256-ctr 'kuznyechik-ctr 'chacha20)
                        :kdf-iterations leff-test-crypto--kdf-iterations
                        :passphrase pass)
                  ;; 4. Encrypted + plain names -> Plain + plain names
                  (list :encrypt-p nil
                        :obfuscate-names-p nil
                        :hash 'sha3-512
                        :ciphers (list 'aes-256-ctr)
                        :kdf-iterations leff-test-crypto--kdf-iterations)
                  ;; 5. Plain + plain names -> Encrypted + plain names (direct)
                  (list :encrypt-p t
                        :obfuscate-names-p nil
                        :hash 'streebog-512
                        :ciphers (list 'kuznyechik-ctr 'chacha20)
                        :kdf-iterations leff-test-crypto--kdf-iterations
                        :passphrase pass)
                  ;; 6. Encrypted + plain names -> Encrypted + UUID (direct)
                  (list :encrypt-p t
                        :obfuscate-names-p t
                        :hash 'sha3-512
                        :ciphers (list 'aes-256-ctr 'chacha20)
                        :kdf-iterations leff-test-crypto--kdf-iterations
                        :passphrase pass)
                  ;; 7. Encrypted + UUID -> Plain + UUID (direct)
                  (list :encrypt-p nil
                        :obfuscate-names-p t
                        :hash 'sha3-512
                        :ciphers (list 'aes-256-ctr)
                        :kdf-iterations leff-test-crypto--kdf-iterations))))
            (dolist (cfg transitions)
              (when (and (or leff-vault-encrypt-p (plist-get cfg :encrypt-p))
                         (not (leff-vault-unlocked-p)))
                (leff-vault-unlock pass))
              (leff-vault-migrate cfg)
              (setq leff-vault-encrypt-p (plist-get cfg :encrypt-p)
                    leff-vault-obfuscate-names-p (plist-get cfg :obfuscate-names-p)
                    leff-vault-hash (plist-get cfg :hash)
                    leff-vault-ciphers (plist-get cfg :ciphers))
              (verify-state (plist-get cfg :encrypt-p)
                            (plist-get cfg :obfuscate-names-p)))))))))

(provide 'leff-test-crypto)

;;; leff-test-crypto.el ends here
