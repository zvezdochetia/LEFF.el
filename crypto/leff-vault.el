;;; leff-vault.el --- Encrypted storage gateway and atomic migration for LEFF -*- lexical-binding: t; -*-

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

;; Unified secure storage gateway for `~/leff/vault/' targeting GNU
;; Emacs 27.2+ (desktop GUI/TTY and Android) with zero external
;; dependencies.
;;
;; Architecture:
;; - Two completely independent, orthogonal settings:
;;   1. `leff-vault-encrypt-p': encrypt file contents using the LEFF
;;      binary container format (Encrypt-then-MAC with 1..3 cascaded
;;      symmetric ciphers).
;;   2. `leff-vault-obfuscate-names-p': store files under faceless
;;      RFC 4122 UUID v4 filenames with an index file `manifest.leff'
;;      mapping logical paths to UUIDs.  When `leff-vault-encrypt-p' is
;;      also enabled, `manifest.leff' itself is stored as an encrypted
;;      container.
;; - Binary container format (Version 0x01):
;;     [0..3]    Magic "LEFF" (4 bytes)
;;     [4]       Version 0x01 (1 byte)
;;     [5]       Hash ID (1 byte, registered in `leff-crypto')
;;     [6..9]    KDF iterations (4 bytes, unsigned 32-bit big-endian)
;;     [10]      Cipher count K in 1..3 (1 byte)
;;     [11..10+K] Cipher IDs C_0..C_{K-1} (K bytes)
;;     [+32]     Salt (32 random bytes per write)
;;     [+sum IV] Concatenation of independent random IVs/Nonces for
;;               each cipher in the cascade
;;     [+N]      Ciphertext (N bytes, encrypted in order C_0..C_{K-1})
;;     [+64]     Auth Tag MAC (64 bytes, Encrypt-then-MAC HMAC over
;;               entire header || ciphertext)
;; - Key schedule:
;;     1. Mix UTF-8 passphrase with optional `leff-vault-keyfile-path'
;;        via `leff-crypto-mix-keyfile'.
;;     2. Derive 64-byte master PRK via `leff-crypto-pbkdf2'.
;;     3. Expand independent cipher keys of exact `:key-size' (e.g.
;;        32 bytes for 256-bit ciphers, 128 bytes for Threefish-1024)
;;        and a separate 64-byte MAC key via domain-separated HMAC
;;        expansion (HKDF-Expand construction).
;; - Memory & session hygiene:
;;     Integrates with `leff-sec' (`per-action', `timeout', `session'),
;;     performs all I/O in `leff-sec-with-temp-secret-buffer', wipes
;;     passphrases, keyfiles, and derived keys via `leff-sec-wipe-string',
;;     and publishes `:vault-locked' on `leff-bus'.
;; - Public API:
;;     `leff-vault-read-string', `leff-vault-write-string',
;;     `leff-vault-exists-p', `leff-vault-delete',
;;     `leff-vault-list-files', `leff-vault-migrate',
;;     `leff-vault-lock', `leff-vault-unlock', `leff-vault-unlocked-p',
;;     `leff-vault-encrypt-bytes', `leff-vault-decrypt-bytes',
;;     `leff-vault-inspect-container', `leff-vault-with-passphrase'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'leff-i18n)
(require 'leff-sec)
(require 'leff-crypto)
(require 'leff-bus)

;; ============================================================================
;; Errors
;; ============================================================================

(define-error 'leff-vault-error
              "LEFF vault error")

(define-error 'leff-vault-tamper-error
              "LEFF vault authentication failed (tampered data or wrong key)"
              'leff-vault-error)

(define-error 'leff-vault-format-error
              "Invalid LEFF vault container format"
              'leff-vault-error)

(define-error 'leff-vault-path-error
              "Invalid LEFF vault logical path"
              'leff-vault-error)

(define-error 'leff-vault-not-found-error
              "LEFF vault entry not found"
              'leff-vault-error)

(define-error 'leff-vault-config-error
              "Invalid LEFF vault configuration"
              'leff-vault-error)

(define-error 'leff-vault-migration-error
              "LEFF vault migration failed"
              'leff-vault-error)

;; ============================================================================
;; Localization Keys
;; ============================================================================

(leff-i18n-register-dict
 'en
 '((vault-passphrase-prompt
    . "LEFF vault passphrase: ")
   (vault-new-passphrase-prompt
    . "New LEFF vault passphrase: ")
   (vault-invalid-path
    . "LEFF vault: invalid logical path: %S")
   (vault-not-found
    . "LEFF vault: file not found: %s")
   (vault-tamper-detected
    . "LEFF vault: MAC authentication failed (file tampered, corrupted, or wrong passphrase/keyfile)")
   (vault-invalid-format
    . "LEFF vault: invalid or truncated container format")
   (vault-unsupported-version
    . "LEFF vault: unsupported container version: 0x%02x")
   (vault-unknown-hash-id
    . "LEFF vault: unknown hash algorithm ID in container header: 0x%02x")
   (vault-unknown-cipher-id
    . "LEFF vault: unknown cipher algorithm ID in container header: 0x%02x")
   (vault-invalid-cipher-count
    . "LEFF vault: cascade cipher count must be between 1 and 3, got %S")
   (vault-invalid-iterations
    . "LEFF vault: KDF iterations must be an integer between 1 and 4294967295: %S")
   (vault-invalid-hash
    . "LEFF vault: hash algorithm must be a registered 512-bit hash: %S")
   (vault-invalid-ciphers
    . "LEFF vault: ciphers must be a list of 1 to 3 registered cipher symbols: %S")
   (vault-invalid-keyfile
    . "LEFF vault: keyfile is missing or unreadable: %s")
   (vault-invalid-manifest
    . "LEFF vault: manifest file is malformed or corrupted")
   (vault-invalid-config
    . "LEFF vault: configuration must be a property list: %S")
   (vault-invalid-key-expansion-length
    . "LEFF vault: invalid derived key expansion length: %S")
   (vault-not-string
    . "LEFF vault: content must be a string")
   (vault-migration-verify-failed
    . "LEFF vault: migration verification failed for %s; original vault kept intact")
   (vault-migration-failed
    . "LEFF vault: migration failed and was rolled back: %s")
   (vault-migration-complete
    . "LEFF vault: migration completed successfully (%d files)")
   (vault-locked
    . "LEFF vault locked.")
   (vault-unlocked
    . "LEFF vault unlocked.")
   (vault-cache-disabled-per-action
    . "LEFF vault: key caching is disabled under `per-action' policy")
   (vault-master-key-required
    . "LEFF vault: master key (vault-key.leff) is required to decrypt v2 container")
   (vault-invalid-master-key
    . "LEFF vault: invalid or corrupted master key in vault-key.leff")
   (vault-invalid-kdf-hash
    . "LEFF vault: KDF hash must be `auto', nil, or a registered 512-bit hash: %S")))

(leff-i18n-register-dict
 'ru
 '((vault-passphrase-prompt
    . "Пароль хранилища LEFF: ")
   (vault-new-passphrase-prompt
    . "Новый пароль хранилища LEFF: ")
   (vault-invalid-path
    . "Хранилище LEFF: недопустимый логический путь: %S")
   (vault-not-found
    . "Хранилище LEFF: файл не найден: %s")
   (vault-tamper-detected
    . "Хранилище LEFF: ошибка проверки MAC (файл подменён, повреждён или неверен пароль/ключевой файл)")
   (vault-invalid-format
    . "Хранилище LEFF: некорректный или обрезанный формат крипто-контейнера")
   (vault-unsupported-version
    . "Хранилище LEFF: неподдерживаемая версия контейнера: 0x%02x")
   (vault-unknown-hash-id
    . "Хранилище LEFF: неизвестный идентификатор хеш-функции в заголовке: 0x%02x")
   (vault-unknown-cipher-id
    . "Хранилище LEFF: неизвестный идентификатор шифра в заголовке: 0x%02x")
   (vault-invalid-cipher-count
    . "Хранилище LEFF: число шифров в каскаде должно быть от 1 до 3, получено %S")
   (vault-invalid-iterations
    . "Хранилище LEFF: число итераций KDF должно быть целым числом от 1 до 4294967295: %S")
   (vault-invalid-hash
    . "Хранилище LEFF: алгоритм хеширования должен быть зарегистрированной 512-битной функцией: %S")
   (vault-invalid-ciphers
    . "Хранилище LEFF: список шифров должен содержать от 1 до 3 зарегистрированных шифров: %S")
   (vault-invalid-keyfile
    . "Хранилище LEFF: ключевой файл отсутствует или недоступен для чтения: %s")
   (vault-invalid-manifest
    . "Хранилище LEFF: индекс-файл manifest.leff повреждён или имеет неверный формат")
   (vault-invalid-config
    . "Хранилище LEFF: конфигурация должна быть списком свойств (plist): %S")
   (vault-invalid-key-expansion-length
    . "Хранилище LEFF: недопустимая длина расширяемого ключа: %S")
   (vault-not-string
    . "Хранилище LEFF: содержимое должно быть строкой")
   (vault-migration-verify-failed
    . "Хранилище LEFF: ошибка верификации при миграции файла %s; исходное хранилище сохранено без изменений")
   (vault-migration-failed
    . "Хранилище LEFF: ошибка миграции, выполнен откат: %s")
   (vault-migration-complete
    . "Хранилище LEFF: миграция успешно завершена (файлов: %d)")
   (vault-locked
    . "Хранилище LEFF заблокировано.")
   (vault-unlocked
    . "Хранилище LEFF разблокировано.")
   (vault-cache-disabled-per-action
    . "Хранилище LEFF: кэширование ключа отключено при политике `per-action'")
   (vault-master-key-required
    . "Хранилище LEFF: для расшифровки контейнера v2 требуется мастер-ключ (vault-key.leff)")
   (vault-invalid-master-key
    . "Хранилище LEFF: некорректный или повреждённый мастер-ключ в vault-key.leff")
   (vault-invalid-kdf-hash
    . "Хранилище LEFF: хеш для KDF должен быть `auto', nil или зарегистрированной 512-битной функцией: %S")))

;; ============================================================================
;; Constants
;; ============================================================================

(defconst leff-vault--magic "LEFF"
  "4-byte ASCII magic header identifying a LEFF encrypted container.")

(defconst leff-vault--format-version 1
  "Legacy binary container format version byte (`0x01', PBKDF2 per file).")

(defconst leff-vault--format-version-v1 1
  "Binary container format v1 (`0x01', standalone PBKDF2 per container).")

(defconst leff-vault--format-version-v2 2
  "Binary container format v2 (`0x02', fast HKDF from vault master key).")

(defconst leff-vault--key-filename "vault-key.leff"
  "Name of the wrapped master-key container file inside the vault root.")

(defconst leff-vault--master-key-size 64
  "Length in bytes (512 bits) of the random vault master key.")

(defconst leff-vault--salt-size 32
  "Salt length in bytes stored in each LEFF container header.")

(defconst leff-vault--mac-size 64
  "Authentication tag (HMAC) length in bytes appended to each container.")

(defconst leff-vault--min-ciphers 1
  "Minimum number of ciphers allowed in a container cascade.")

(defconst leff-vault--max-ciphers 3
  "Maximum number of ciphers allowed in a container cascade.")

(defconst leff-vault--max-u32 #xffffffff
  "Maximum unsigned 32-bit integer representable in container header.")

(defconst leff-vault--manifest-filename "manifest.leff"
  "Name of the logical-path-to-UUID index file inside the vault root.")

(defconst leff-vault--manifest-version 1
  "Schema version of `manifest.leff'.")

(defconst leff-vault--temp-prefix ".leff-"
  "Filename prefix reserved for internal atomic temporary files and staging.")

(defconst leff-vault--domain-cipher-key "LEFF-VAULT-V1-CIPHER-KEY"
  "Domain separation tag for deriving per-layer cascade cipher keys.")

(defconst leff-vault--domain-mac-key "LEFF-VAULT-V1-MAC-KEY"
  "Domain separation tag for deriving the v1 container MAC key.")

(defconst leff-vault--domain-v2-cipher-key "LEFF-VAULT-V2-CIPHER-KEY"
  "Domain separation tag for deriving v2 per-layer cascade cipher keys.")

(defconst leff-vault--domain-v2-mac-key "LEFF-VAULT-V2-MAC-KEY"
  "Domain separation tag for deriving the v2 container MAC key.")

(defconst leff-vault--uuid-v4-regexp
  "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"
  "Regular expression matching canonical lowercase RFC 4122 UUID v4 strings.")

(defconst leff-vault--hex-digits "0123456789abcdef"
  "Lowercase hexadecimal lookup table.")

;; ============================================================================
;; Internal State
;; ============================================================================

(defvar leff-vault--cached-passphrase nil
  "Cached unibyte UTF-8 passphrase when permitted by `leff-sec-key-cache-policy'.")

(defvar leff-vault--action-passphrase nil
  "Dynamically bound unibyte UTF-8 passphrase scoped to a single vault action.")

(defvar leff-vault--action-passphrase-fresh nil
  "Non-nil if `leff-vault--action-passphrase' was freshly prompted in this action.")

(defvar leff-vault--manifest-cache nil
  "Cached parsed manifest plist for the active unlocked session.
Plist keys: `:dir', `:encrypt-p', `:keyfile-path', `:sig', `:entries'.")

(defvar leff-vault--master-key-cache nil
  "Cached 64-byte vault master key plist for the active unlocked session.
Plist keys: `:dir', `:keyfile-path', `:keyfile-sig', `:sig', `:master-key'.")

;; ============================================================================
;; Customization
;; ============================================================================

(defgroup leff-vault nil
  "Encrypted vault storage gateway settings for LEFF."
  :group 'leff
  :prefix "leff-vault-")

(defcustom leff-vault-directory (expand-file-name "~/leff/vault")
  "Root directory of the LEFF user data vault."
  :type 'directory
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'leff-vault--clear-master-key-cache)
           (leff-vault--clear-master-key-cache))
         (when (fboundp 'leff-vault--clear-manifest-cache)
           (leff-vault--clear-manifest-cache)))
  :group 'leff-vault)

(defcustom leff-vault-encrypt-p t
  "When non-nil, encrypt all vault file contents as LEFF binary containers.
Independent of `leff-vault-obfuscate-names-p'."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym (and val t))
         (when (fboundp 'leff-vault--clear-master-key-cache)
           (leff-vault--clear-master-key-cache))
         (when (fboundp 'leff-vault--clear-manifest-cache)
           (leff-vault--clear-manifest-cache)))
  :group 'leff-vault)

(defcustom leff-vault-obfuscate-names-p nil
  "When non-nil, store vault files under faceless UUID v4 names.
Logical paths are mapped to UUIDs in `manifest.leff' inside
`leff-vault-directory'.  Independent of `leff-vault-encrypt-p'."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym (and val t))
         (when (fboundp 'leff-vault--clear-manifest-cache)
           (leff-vault--clear-manifest-cache)))
  :group 'leff-vault)

(defcustom leff-vault-hash leff-crypto-default-hash
  "512-bit hash algorithm symbol used for PBKDF2, key expansion, and HMAC."
  :type 'symbol
  :set (lambda (sym val)
         (when (fboundp 'leff-vault--validate-hash)
           (leff-vault--validate-hash val))
         (set-default sym val))
  :group 'leff-vault)

(defcustom leff-vault-ciphers (list leff-crypto-default-cipher)
  "Ordered list of 1 to 3 registered cipher symbols for cascade encryption.
Data is encrypted sequentially with each cipher using an independent
derived key and independent random IV/Nonce."
  :type '(repeat symbol)
  :set (lambda (sym val)
         (when (fboundp 'leff-vault--validate-ciphers)
           (leff-vault--validate-ciphers val))
         (set-default sym (copy-sequence val)))
  :group 'leff-vault)

(defcustom leff-vault-kdf-iterations 100000
  "Number of PBKDF2 iterations used when writing new encrypted containers."
  :type 'integer
  :set (lambda (sym val)
         (when (fboundp 'leff-vault--validate-iterations)
           (leff-vault--validate-iterations val))
         (set-default sym val))
  :group 'leff-vault)

(defcustom leff-vault-keyfile-path nil
  "Optional path to a keyfile mixed with the master passphrase via KDF.
When nil, only the master passphrase is used."
  :type '(choice (const :tag "None" nil)
                 (file :tag "Keyfile path"))
  :set (lambda (sym val)
         (set-default sym (if (and (stringp val) (not (string-empty-p val)))
                              val
                            nil))
         (when (fboundp 'leff-vault--clear-master-key-cache)
           (leff-vault--clear-master-key-cache))
         (when (fboundp 'leff-vault--clear-manifest-cache)
           (leff-vault--clear-manifest-cache)))
  :group 'leff-vault)

(defcustom leff-vault-use-master-key-p t
  "When non-nil, wrap a 64-byte master key in `vault-key.leff' (v1).
Data files are encrypted as fast v2 containers derived via HKDF from
the cached master key, running PBKDF2 only once per unlock.  Existing
v1 containers remain transparently readable."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym (and val t))
         (when (fboundp 'leff-vault--clear-master-key-cache)
           (leff-vault--clear-master-key-cache))
         (when (fboundp 'leff-vault--clear-manifest-cache)
           (leff-vault--clear-manifest-cache)))
  :group 'leff-vault)

(defcustom leff-vault-kdf-hash 'auto
  "Hash algorithm used for PBKDF2 when wrapping `vault-key.leff'.
- `auto': use `leff-vault-hash' if C-accelerated, otherwise `sha512'
  when C `sha512' is available, else `leff-vault-hash'.
- nil: always use `leff-vault-hash' directly.
- symbol: explicitly use that registered 512-bit hash algorithm."
  :type '(choice (const :tag "Auto (C-accelerated SHA-512 fallback)" auto)
                 (const :tag "Same as leff-vault-hash" nil)
                 (symbol :tag "Explicit 512-bit hash symbol"))
  :set (lambda (sym val)
         (when (fboundp 'leff-vault--validate-kdf-hash)
           (leff-vault--validate-kdf-hash val))
         (set-default sym val))
  :group 'leff-vault)

(defcustom leff-vault-file-modes #o600
  "POSIX permission bits applied to newly written vault files."
  :type 'integer
  :group 'leff-vault)

(defcustom leff-vault-dir-modes #o700
  "POSIX permission bits applied to newly created vault directories."
  :type 'integer
  :group 'leff-vault)

;; ============================================================================
;; Low-Level Byte, Encoding & Validation Helpers
;; ============================================================================

(defun leff-vault--plist-p (obj)
  "Return non-nil if OBJ is a proper property list with symbol keys."
  (let ((cur obj)
        (ok t))
    (while (and ok (consp cur))
      (if (and (symbolp (car cur)) (consp (cdr cur)))
          (setq cur (cddr cur))
        (setq ok nil)))
    (and ok (null cur))))

(defun leff-vault--u32-be (n)
  "Encode unsigned 32-bit integer N as a 4-byte big-endian unibyte string."
  (unibyte-string
   (logand (ash n -24) #xff)
   (logand (ash n -16) #xff)
   (logand (ash n -8) #xff)
   (logand n #xff)))

(defun leff-vault--read-u32-be (bytes offset)
  "Decode an unsigned 32-bit big-endian integer from BYTES at OFFSET."
  (logior (ash (aref bytes offset) 24)
          (ash (aref bytes (+ offset 1)) 16)
          (ash (aref bytes (+ offset 2)) 8)
          (aref bytes (+ offset 3))))

(defun leff-vault--bytes-to-hex (bytes)
  "Convert unibyte string BYTES to a lowercase ASCII hexadecimal string."
  (let* ((len (length bytes))
         (out (make-string (* 2 len) 0))
         (i 0)
         (j 0))
    (while (< i len)
      (let ((b (aref bytes i)))
        (aset out j (aref leff-vault--hex-digits (ash b -4)))
        (aset out (1+ j) (aref leff-vault--hex-digits (logand b #x0f))))
      (setq i (1+ i)
            j (+ j 2)))
    out))

(defun leff-vault--random-hex (byte-count)
  "Return a lowercase hexadecimal string of BYTE-COUNT random bytes."
  (let ((raw (leff-crypto-random-bytes byte-count)))
    (unwind-protect
        (leff-vault--bytes-to-hex raw)
      (leff-sec-wipe-string raw))))

(defun leff-vault--generate-uuid-v4 ()
  "Generate a cryptographically random RFC 4122 UUID v4 string."
  (let ((bytes (leff-crypto-random-bytes 16)))
    (unwind-protect
        (progn
          ;; Set version 4 (0100xxxx) and RFC 4122 variant 1 (10xxxxxx).
          (aset bytes 6 (logior (logand (aref bytes 6) #x0f) #x40))
          (aset bytes 8 (logior (logand (aref bytes 8) #x3f) #x80))
          (let ((hex (leff-vault--bytes-to-hex bytes)))
            (concat (substring hex 0 8) "-"
                    (substring hex 8 12) "-"
                    (substring hex 12 16) "-"
                    (substring hex 16 20) "-"
                    (substring hex 20 32))))
      (leff-sec-wipe-string bytes))))

(defun leff-vault--valid-uuid-p (str)
  "Return non-nil if STR is a valid canonical lowercase RFC 4122 UUID v4."
  (and (stringp str)
       (= (length str) 36)
       (not (null (string-match-p leff-vault--uuid-v4-regexp str)))))

(defun leff-vault--utf8-to-unibyte (str)
  "Encode Emacs string STR to a fresh mutable UTF-8 unibyte string."
  (unless (stringp str)
    (signal 'leff-vault-error (list (leff-t 'vault-not-string))))
  (let ((raw (encode-coding-string str 'utf-8)))
    (if (eq raw str)
        (copy-sequence raw)
      raw)))

(defun leff-vault--unibyte-to-utf8 (bytes)
  "Decode unibyte UTF-8 string BYTES into a standard Emacs UTF-8 string."
  (decode-coding-string bytes 'utf-8))

(defun leff-vault--validate-hash (hash-sym)
  "Validate HASH-SYM as a registered 512-bit hash algorithm and return its spec."
  (let ((spec (and (symbolp hash-sym) (leff-crypto-hash-spec hash-sym))))
    (unless (and spec
                 (integerp (plist-get spec :id))
                 (= (or (plist-get spec :digest-size) 0) leff-vault--mac-size))
      (signal 'leff-vault-config-error
              (list (leff-t 'vault-invalid-hash hash-sym))))
    spec))

(defun leff-vault--validate-ciphers (ciphers)
  "Validate CIPHERS as a list of 1..3 registered ciphers and return their specs."
  (unless (and (listp ciphers)
               (>= (length ciphers) leff-vault--min-ciphers)
               (<= (length ciphers) leff-vault--max-ciphers))
    (signal 'leff-vault-config-error
            (list (leff-t 'vault-invalid-ciphers ciphers))))
  (let ((specs nil))
    (dolist (csym ciphers)
      (let ((spec (and (symbolp csym) (leff-crypto-cipher-spec csym))))
        (unless (and spec
                     (integerp (plist-get spec :id))
                     (integerp (plist-get spec :key-size))
                     (>= (plist-get spec :key-size) 32)
                     (integerp (plist-get spec :iv-size))
                     (> (plist-get spec :iv-size) 0))
          (signal 'leff-vault-config-error
                  (list (leff-t 'vault-invalid-ciphers ciphers))))
        (push spec specs)))
    (nreverse specs)))

(defun leff-vault--validate-iterations (iterations)
  "Validate PBKDF2 ITERATIONS as an integer in 1..4294967295."
  (unless (and (integerp iterations)
               (>= iterations 1)
               (<= iterations leff-vault--max-u32))
    (signal 'leff-vault-config-error
            (list (leff-t 'vault-invalid-iterations iterations))))
  iterations)

(defun leff-vault--validate-kdf-hash (val)
  "Validate `leff-vault-kdf-hash' setting VAL (`auto', nil, or 512-bit hash)."
  (cond
   ((or (eq val 'auto) (null val)) val)
   ((symbolp val)
    (leff-vault--validate-hash val)
    val)
   (t
    (signal 'leff-vault-config-error
            (list (leff-t 'vault-invalid-kdf-hash val))))))

(defun leff-vault--effective-kdf-hash (hash-sym kdf-hash-pref)
  "Resolve concrete 512-bit hash for PBKDF2 from HASH-SYM and KDF-HASH-PREF."
  (cond
   ((eq kdf-hash-pref 'auto)
    (cond
     ((leff-crypto-hash-fast-p hash-sym) hash-sym)
     ((leff-crypto-hash-fast-p 'sha512) 'sha512)
     (t hash-sym)))
   ((null kdf-hash-pref) hash-sym)
   (t
    (leff-vault--validate-hash kdf-hash-pref)
    kdf-hash-pref)))

(defun leff-vault--vault-root (&optional dir)
  "Return canonical absolute vault root path without trailing slash for DIR."
  (directory-file-name (expand-file-name (or dir leff-vault-directory))))

(defun leff-vault--validate-logical-path (logical-path)
  "Validate LOGICAL-PATH as a safe relative POSIX vault path and return it.
Signals `leff-vault-path-error' on absolute paths, backslashes, NUL bytes,
traversal segments (`.', `..'), empty segments, or reserved internal names."
  (unless (and (stringp logical-path)
               (> (length logical-path) 0)
               (not (string-match-p "\0" logical-path))
               (not (string-match-p "\\\\" logical-path))
               (not (string-prefix-p "/" logical-path))
               (not (string-suffix-p "/" logical-path))
               (not (string-prefix-p "~" logical-path))
               (not (string-match-p "\\`[A-Za-z]:" logical-path)))
    (signal 'leff-vault-path-error
            (list (leff-t 'vault-invalid-path logical-path))))
  (let ((parts (split-string logical-path "/")))
    (dolist (part parts)
      (when (or (string-empty-p part)
                (string= part ".")
                (string= part "..")
                (string-prefix-p leff-vault--temp-prefix part))
        (signal 'leff-vault-path-error
                (list (leff-t 'vault-invalid-path logical-path)))))
    (when (or (string= logical-path leff-vault--manifest-filename)
              (string= logical-path leff-vault--key-filename))
      (signal 'leff-vault-path-error
              (list (leff-t 'vault-invalid-path logical-path)))))
  logical-path)

(defun leff-vault--validate-prefix (prefix)
  "Validate optional logical path PREFIX for `leff-vault-list-files'.
Returns normalized prefix string (possibly empty)."
  (cond
   ((or (null prefix) (and (stringp prefix) (string-empty-p prefix)))
    "")
   ((and (stringp prefix)
         (not (string-match-p "\0" prefix))
         (not (string-match-p "\\\\" prefix))
         (not (string-prefix-p "/" prefix))
         (not (string-prefix-p "~" prefix))
         (not (string-match-p "\\`[A-Za-z]:" prefix)))
    (let ((parts (split-string prefix "/")))
      (dolist (part parts)
        (when (or (string= part ".")
                  (string= part ".."))
          (signal 'leff-vault-path-error
                  (list (leff-t 'vault-invalid-path prefix))))))
    prefix)
   (t
    (signal 'leff-vault-path-error
            (list (leff-t 'vault-invalid-path prefix))))))

;; ============================================================================
;; Safe Filesystem I/O Helpers
;; ============================================================================

(defun leff-vault--safe-file-handlers ()
  "Return `file-name-handler-alist' without compression or EPA crypto handlers."
  (cl-remove-if (lambda (entry)
                  (memq (cdr entry) '(jka-compr-handler epa-file-handler)))
                file-name-handler-alist))

(defun leff-vault--set-modes-safe (path modes)
  "Best-effort `set-file-modes' on PATH to MODES, ignoring OS/FS errors."
  (when (and (integerp modes) (file-exists-p path))
    (condition-case nil
        (set-file-modes path modes)
      (error nil))))

(defun leff-vault--ensure-directory (dir)
  "Ensure directory DIR exists, applying `leff-vault-dir-modes' if created."
  (let ((target (directory-file-name (expand-file-name dir))))
    (unless (file-directory-p target)
      (let ((old-modes (default-file-modes)))
        (unwind-protect
            (progn
              (set-default-file-modes leff-vault-dir-modes)
              (make-directory target t))
          (set-default-file-modes old-modes)))
      (leff-vault--set-modes-safe target leff-vault-dir-modes))
    target))

(defun leff-vault--read-raw-file (file-path)
  "Read raw unibyte contents of FILE-PATH inside a hardened temporary buffer."
  (leff-sec-with-temp-secret-buffer :unibyte t
    (let ((coding-system-for-read 'no-conversion)
          (format-alist nil)
          (jka-compr-inhibit t)
          (file-name-handler-alist (leff-vault--safe-file-handlers)))
      (insert-file-contents-literally file-path)
      (buffer-substring-no-properties (point-min) (point-max)))))

(defun leff-vault--atomic-write-bytes (file-path raw-bytes)
  "Atomically write unibyte RAW-BYTES to FILE-PATH via temp file + `rename-file'.
The temporary file is created in the same directory as FILE-PATH with
`leff-vault-file-modes' permissions and fsync enabled prior to rename."
  (let* ((abs-path (expand-file-name file-path))
         (parent (directory-file-name (file-name-directory abs-path)))
         (_ (leff-vault--ensure-directory parent))
         (temp-name (format "%stmp-%d-%s"
                            leff-vault--temp-prefix
                            (emacs-pid)
                            (leff-vault--random-hex 8)))
         (temp-path (expand-file-name temp-name parent))
         (old-modes (default-file-modes))
         (renamed nil))
    (unwind-protect
        (progn
          (set-default-file-modes leff-vault-file-modes)
          (leff-sec-with-temp-secret-buffer :unibyte t
            (let ((coding-system-for-write 'no-conversion)
                  (jka-compr-inhibit t)
                  (file-name-handler-alist (leff-vault--safe-file-handlers))
                  (write-region-inhibit-fsync nil)
                  (create-lockfiles nil)
                  (make-backup-files nil))
              (insert raw-bytes)
              (write-region (point-min) (point-max) temp-path nil 'silent)))
          (leff-vault--set-modes-safe temp-path leff-vault-file-modes)
          (rename-file temp-path abs-path t)
          (setq renamed t))
      (set-default-file-modes old-modes)
      (when (and (not renamed) (file-exists-p temp-path))
        (condition-case nil
            (delete-file temp-path)
          (error nil))))
    abs-path))

(defun leff-vault--directory-empty-p (dir)
  "Return non-nil if directory DIR exists and has no entries besides `.'/`..'."
  (and (file-directory-p dir)
       (null (directory-files dir nil directory-files-no-dot-files-regexp t))))

(defun leff-vault--prune-empty-parents (file-path stop-dir)
  "Remove empty parent directories of FILE-PATH up to (excluding) STOP-DIR."
  (let ((root (directory-file-name (expand-file-name stop-dir)))
        (cur (directory-file-name (file-name-directory (expand-file-name file-path)))))
    (while (and cur
                (not (string= cur root))
                (string-prefix-p (file-name-as-directory root)
                                 (file-name-as-directory cur))
                (leff-vault--directory-empty-p cur))
      (condition-case nil
          (delete-directory cur)
        (error nil))
      (let ((parent (directory-file-name (file-name-directory cur))))
        (setq cur (if (string= parent cur) nil parent))))))

(defun leff-vault--read-keyfile-bytes (keyfile-path)
  "Read raw unibyte bytes from KEYFILE-PATH, or return nil if KEYFILE-PATH is nil.
Signals `leff-vault-config-error' if KEYFILE-PATH is non-nil but unreadable."
  (when (and (stringp keyfile-path) (not (string-empty-p keyfile-path)))
    (let ((abs (expand-file-name keyfile-path)))
      (unless (and (file-regular-p abs) (file-readable-p abs))
        (signal 'leff-vault-config-error
                (list (leff-t 'vault-invalid-keyfile abs))))
      (leff-vault--read-raw-file abs))))

;; ============================================================================
;; Key Derivation & Binary Crypto-Container (Encrypt-then-MAC Cascade)
;; ============================================================================

(defun leff-vault--expand-key (hash-sym prk info out-len)
  "Expand PRK with domain INFO into OUT-LEN unibyte bytes via HMAC-HASH-SYM.
Uses the RFC 5869 HKDF-Expand counter construction:
  T(1) = HMAC(PRK, INFO || 0x01)
  T(k) = HMAC(PRK, T(k-1) || INFO || k) for k = 1..255."
  (let* ((spec (leff-crypto-hash-spec hash-sym))
         (hlen (or (plist-get spec :digest-size) leff-vault--mac-size))
         (n (/ (+ out-len hlen -1) hlen)))
    (when (or (<= out-len 0) (> n 255))
      (signal 'leff-vault-config-error
              (list (leff-t 'vault-invalid-key-expansion-length out-len))))
    (let ((blocks nil)
          (prev (unibyte-string))
          (counter 1)
          (full nil)
          (out nil))
      (unwind-protect
          (progn
            (while (<= counter n)
              (let ((msg nil)
                    (blk nil))
                (unwind-protect
                    (progn
                      (setq msg (concat prev info (unibyte-string counter))
                            blk (leff-crypto-hmac hash-sym prk msg))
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
        (dolist (blk blocks)
          (leff-sec-wipe-string blk))
        (leff-sec-wipe-string full)))))

(defun leff-vault--derive-container-keys
    (hash-sym hash-id cipher-specs salt iterations pass-bytes keyfile-bytes
              &optional version master-key)
  "Derive independent cascade cipher keys and 64-byte MAC key for a container.
For VERSION 1 (default), derives PRK via `leff-crypto-pbkdf2' from
PASS-BYTES and optional KEYFILE-BYTES.  For VERSION 2, derives PRK via
HKDF-Extract (`HMAC(salt, master-key)') from 64-byte MASTER-KEY.

Returns `(CIPHER-KEYS . MAC-KEY)'.  Callers must wipe every returned key."
  (let* ((ver (or version leff-vault--format-version-v1))
         (v2-p (= ver leff-vault--format-version-v2))
         (cipher-domain (if v2-p
                            leff-vault--domain-v2-cipher-key
                          leff-vault--domain-cipher-key))
         (mac-domain (if v2-p
                         leff-vault--domain-v2-mac-key
                       leff-vault--domain-mac-key))
         (mixed nil)
         (prk nil)
         (cipher-keys nil)
         (mac-key nil)
         (ok nil))
    (unwind-protect
        (progn
          (if v2-p
              (progn
                (unless (and (stringp master-key)
                             (not (multibyte-string-p master-key))
                             (= (length master-key) leff-vault--master-key-size))
                  (signal 'leff-vault-error
                          (list (leff-t 'vault-master-key-required))))
                (setq prk (leff-crypto-hmac hash-sym salt master-key)))
            (setq mixed (leff-crypto-mix-keyfile pass-bytes keyfile-bytes hash-sym)
                  prk (leff-crypto-pbkdf2 hash-sym mixed salt iterations
                                          leff-vault--mac-size)))
          ;; Derive an independent key of exact `:key-size' for each cascade layer.
          (let ((idx 0))
            (dolist (spec cipher-specs)
              (let* ((cid (plist-get spec :id))
                     (klen (plist-get spec :key-size))
                     (info (concat cipher-domain
                                   (unibyte-string idx cid)
                                   (leff-vault--u32-be klen)))
                     (ckey (leff-vault--expand-key hash-sym prk info klen)))
                (push ckey cipher-keys))
              (setq idx (1+ idx))))
          (setq cipher-keys (nreverse cipher-keys))
          ;; Derive a separate 64-byte authentication MAC key.
          (let ((mac-info (concat mac-domain
                                  (unibyte-string hash-id)
                                  (leff-vault--u32-be leff-vault--mac-size))))
            (setq mac-key (leff-vault--expand-key
                           hash-sym prk mac-info leff-vault--mac-size)))
          (setq ok t)
          (cons cipher-keys mac-key))
      (leff-sec-wipe-string mixed)
      (leff-sec-wipe-string prk)
      (unless ok
        (dolist (k cipher-keys)
          (leff-sec-wipe-string k))
        (leff-sec-wipe-string mac-key)))))

(defun leff-vault--parse-container (container-bytes)
  "Parse and validate header structure of unibyte CONTAINER-BYTES.
Supports container versions 1 (PBKDF2) and 2 (HKDF master key).
Returns a metadata plist without requiring the passphrase."
  (unless (and (stringp container-bytes) (not (multibyte-string-p container-bytes)))
    (signal 'leff-vault-format-error
            (list (leff-t 'vault-invalid-format))))
  (let ((total-len (length container-bytes)))
    ;; Minimum fixed prefix: magic(4) + ver(1) + hash-id(1) + iter(4) + count(1) = 11.
    (when (< total-len 11)
      (signal 'leff-vault-format-error
              (list (leff-t 'vault-invalid-format))))
    (unless (string= (substring container-bytes 0 4) leff-vault--magic)
      (signal 'leff-vault-format-error
              (list (leff-t 'vault-invalid-format))))
    (let ((version (aref container-bytes 4)))
      (unless (or (= version leff-vault--format-version-v1)
                  (= version leff-vault--format-version-v2))
        (signal 'leff-vault-format-error
                (list (leff-t 'vault-unsupported-version version))))
      (let* ((hash-id (aref container-bytes 5))
             (hash-sym (leff-crypto-hash-by-id hash-id))
             (hash-spec (and hash-sym (leff-crypto-hash-spec hash-sym))))
        (unless (and hash-sym hash-spec
                     (= (or (plist-get hash-spec :digest-size) 0)
                        leff-vault--mac-size))
          (signal 'leff-vault-format-error
                  (list (leff-t 'vault-unknown-hash-id hash-id))))
        (let ((iterations (leff-vault--read-u32-be container-bytes 6))
              (cipher-count (aref container-bytes 10)))
          (when (and (= version leff-vault--format-version-v1)
                     (< iterations 1))
            (signal 'leff-vault-format-error
                    (list (leff-t 'vault-invalid-iterations iterations))))
          (when (or (< cipher-count leff-vault--min-ciphers)
                    (> cipher-count leff-vault--max-ciphers))
            (signal 'leff-vault-format-error
                    (list (leff-t 'vault-invalid-cipher-count cipher-count))))
          (let ((salt-start (+ 11 cipher-count))
                (iv-start (+ 11 cipher-count leff-vault--salt-size)))
            (when (< total-len (+ iv-start leff-vault--mac-size))
              (signal 'leff-vault-format-error
                      (list (leff-t 'vault-invalid-format))))
            ;; Resolve cipher IDs and required IV sizes.
            (let ((cipher-ids nil)
                  (cipher-syms nil)
                  (cipher-specs nil)
                  (iv-lengths nil)
                  (total-iv-len 0)
                  (i 0))
              (while (< i cipher-count)
                (let* ((cid (aref container-bytes (+ 11 i)))
                       (csym (leff-crypto-cipher-by-id cid))
                       (cspec (and csym (leff-crypto-cipher-spec csym)))
                       (iv-len (and cspec (plist-get cspec :iv-size))))
                  (unless (and csym cspec (integerp iv-len) (> iv-len 0))
                    (signal 'leff-vault-format-error
                            (list (leff-t 'vault-unknown-cipher-id cid))))
                  (push cid cipher-ids)
                  (push csym cipher-syms)
                  (push cspec cipher-specs)
                  (push iv-len iv-lengths)
                  (setq total-iv-len (+ total-iv-len iv-len)))
                (setq i (1+ i)))
              (setq cipher-ids (nreverse cipher-ids)
                    cipher-syms (nreverse cipher-syms)
                    cipher-specs (nreverse cipher-specs)
                    iv-lengths (nreverse iv-lengths))
              (let ((header-len (+ iv-start total-iv-len)))
                (when (< total-len (+ header-len leff-vault--mac-size))
                  (signal 'leff-vault-format-error
                          (list (leff-t 'vault-invalid-format))))
                (let ((salt (substring container-bytes salt-start iv-start))
                      (ivs nil)
                      (pos iv-start))
                  (dolist (iv-len iv-lengths)
                    (push (substring container-bytes pos (+ pos iv-len)) ivs)
                    (setq pos (+ pos iv-len)))
                  (let ((auth-end (- total-len leff-vault--mac-size)))
                    (list :version version
                          :hash hash-sym
                          :hash-id hash-id
                          :iterations iterations
                          :cipher-count cipher-count
                          :ciphers cipher-syms
                          :cipher-ids cipher-ids
                          :cipher-specs cipher-specs
                          :salt salt
                          :salt-length leff-vault--salt-size
                          :ivs (nreverse ivs)
                          :iv-lengths iv-lengths
                          :header-length header-len
                          :ciphertext-length (- auth-end header-len)
                          :auth-end auth-end
                          :mac-length leff-vault--mac-size)))))))))))

(defun leff-vault-inspect-container (container-bytes)
  "Inspect unibyte CONTAINER-BYTES and return a metadata summary plist.
Does not require the passphrase or decrypt the payload.  Returned keys:
`:version', `:hash', `:hash-id', `:iterations', `:cipher-count',
`:ciphers', `:cipher-ids', `:salt-length', `:iv-lengths',
`:header-length', `:ciphertext-length', and `:mac-length'."
  (let ((parsed (leff-vault--parse-container container-bytes)))
    (list :version (plist-get parsed :version)
          :hash (plist-get parsed :hash)
          :hash-id (plist-get parsed :hash-id)
          :iterations (plist-get parsed :iterations)
          :cipher-count (plist-get parsed :cipher-count)
          :ciphers (plist-get parsed :ciphers)
          :cipher-ids (plist-get parsed :cipher-ids)
          :salt-length (plist-get parsed :salt-length)
          :iv-lengths (plist-get parsed :iv-lengths)
          :header-length (plist-get parsed :header-length)
          :ciphertext-length (plist-get parsed :ciphertext-length)
          :mac-length (plist-get parsed :mac-length))))

(defun leff-vault--encrypt-bytes-raw
    (plaintext-bytes pass-bytes keyfile-bytes hash-sym ciphers iterations
                     &optional master-key)
  "Encrypt unibyte PLAINTEXT-BYTES into a LEFF binary container.
When MASTER-KEY (64-byte unibyte) is non-nil, writes a fast v2 container
using HKDF; otherwise writes a standalone v1 PBKDF2 container."
  (unless (and (stringp plaintext-bytes) (not (multibyte-string-p plaintext-bytes)))
    (signal 'leff-vault-error (list (leff-t 'vault-not-string))))
  (let* ((version (if master-key
                      leff-vault--format-version-v2
                    leff-vault--format-version-v1))
         (hdr-iters (if master-key 0 iterations))
         (hash-spec (leff-vault--validate-hash hash-sym))
         (hash-id (plist-get hash-spec :id))
         (cipher-specs (leff-vault--validate-ciphers ciphers))
         (cipher-count (length cipher-specs))
         (salt (progn
                 (when (= version leff-vault--format-version-v1)
                   (leff-vault--validate-iterations iterations))
                 (leff-crypto-random-bytes leff-vault--salt-size)))
         (ivs nil)
         (cipher-id-str (make-string cipher-count 0))
         (keys-pair nil)
         (header nil)
         (ciphertext nil)
         (auth-data nil)
         (mac nil))
    (unwind-protect
        (progn
          ;; Collect cipher IDs and generate an independent random IV per layer.
          (let ((i 0))
            (dolist (spec cipher-specs)
              (aset cipher-id-str i (plist-get spec :id))
              (push (leff-crypto-random-bytes (plist-get spec :iv-size)) ivs)
              (setq i (1+ i))))
          (setq ivs (nreverse ivs))
          (setq header (concat leff-vault--magic
                               (unibyte-string version hash-id)
                               (leff-vault--u32-be hdr-iters)
                               (unibyte-string cipher-count)
                               cipher-id-str
                               salt
                               (apply #'concat ivs)))
          ;; Derive independent per-cipher keys and 64-byte MAC key.
          (setq keys-pair (leff-vault--derive-container-keys
                           hash-sym hash-id cipher-specs salt hdr-iters
                           pass-bytes keyfile-bytes version master-key))
          ;; Cascade encryption: C_0 -> C_1 -> ... -> C_{K-1}.
          (let ((cur plaintext-bytes)
                (specs cipher-specs)
                (ckeys (car keys-pair))
                (civs ivs))
            (unwind-protect
                (progn
                  (while specs
                    (let* ((csym (plist-get (car specs) :sym))
                           (next (leff-crypto-stream-xcrypt
                                  csym (car ckeys) (car civs) cur)))
                      (unless (eq cur plaintext-bytes)
                        (leff-sec-wipe-string cur))
                      (setq cur next
                            specs (cdr specs)
                            ckeys (cdr ckeys)
                            civs (cdr civs))))
                  (setq ciphertext cur
                        cur nil))
              (when (and cur (not (eq cur plaintext-bytes)))
                (leff-sec-wipe-string cur))))
          ;; Encrypt-then-MAC over full header || ciphertext.
          (setq auth-data (concat header ciphertext)
                mac (leff-crypto-hmac hash-sym (cdr keys-pair) auth-data))
          (concat auth-data mac))
      (when keys-pair
        (dolist (k (car keys-pair))
          (leff-sec-wipe-string k))
        (leff-sec-wipe-string (cdr keys-pair)))
      (leff-sec-wipe-string auth-data)
      (unless (eq ciphertext plaintext-bytes)
        (leff-sec-wipe-string ciphertext))
      (leff-sec-wipe-string mac))))

(defun leff-vault--decrypt-bytes-raw
    (container-bytes pass-bytes keyfile-bytes &optional master-key)
  "Authenticate and decrypt unibyte CONTAINER-BYTES into unibyte plaintext.
Verifies the 64-byte Encrypt-then-MAC tag in constant time BEFORE
decrypting any ciphertext.  Signals `leff-vault-tamper-error' on MAC
mismatch and `leff-vault-format-error' on malformed containers."
  (let* ((parsed (leff-vault--parse-container container-bytes))
         (version (plist-get parsed :version))
         (hash-sym (plist-get parsed :hash))
         (hash-id (plist-get parsed :hash-id))
         (iterations (plist-get parsed :iterations))
         (cipher-specs (plist-get parsed :cipher-specs))
         (salt (plist-get parsed :salt))
         (ivs (plist-get parsed :ivs))
         (header-len (plist-get parsed :header-length))
         (auth-end (plist-get parsed :auth-end))
         (auth-data (substring container-bytes 0 auth-end))
         (stored-mac (substring container-bytes auth-end))
         (keys-pair nil)
         (computed-mac nil)
         (cur nil)
         (result nil))
    (unwind-protect
        (progn
          (setq keys-pair (leff-vault--derive-container-keys
                           hash-sym hash-id cipher-specs salt iterations
                           pass-bytes keyfile-bytes version master-key))
          ;; Authenticate header + ciphertext BEFORE decrypting.
          (setq computed-mac (leff-crypto-hmac hash-sym (cdr keys-pair) auth-data))
          (unless (leff-crypto-constant-time-equal-p stored-mac computed-mac)
            (signal 'leff-vault-tamper-error
                    (list (leff-t 'vault-tamper-detected))))
          (when (and (= version leff-vault--format-version-v2)
                     (/= iterations 0))
            (signal 'leff-vault-format-error
                    (list (leff-t 'vault-invalid-iterations iterations))))
          ;; Decrypt in reverse cascade order: C_{K-1} -> ... -> C_0.
          (setq cur (substring container-bytes header-len auth-end))
          (let ((rev-specs (reverse cipher-specs))
                (rev-keys (reverse (car keys-pair)))
                (rev-ivs (reverse ivs)))
            (while rev-specs
              (let* ((csym (plist-get (car rev-specs) :sym))
                     (next (leff-crypto-stream-xcrypt
                            csym (car rev-keys) (car rev-ivs) cur)))
                (leff-sec-wipe-string cur)
                (setq cur next
                      rev-specs (cdr rev-specs)
                      rev-keys (cdr rev-keys)
                      rev-ivs (cdr rev-ivs)))))
          (setq result cur
                cur nil)
          result)
      (when keys-pair
        (dolist (k (car keys-pair))
          (leff-sec-wipe-string k))
        (leff-sec-wipe-string (cdr keys-pair)))
      (leff-sec-wipe-string auth-data)
      (leff-sec-wipe-string stored-mac)
      (leff-sec-wipe-string computed-mac)
      (leff-sec-wipe-string cur))))

(defun leff-vault-encrypt-bytes
    (plaintext-bytes passphrase &optional keyfile-bytes hash-sym ciphers iterations)
  "Encrypt unibyte PLAINTEXT-BYTES using PASSPHRASE into a LEFF container.
Optional KEYFILE-BYTES is a unibyte string mixed with PASSPHRASE.
HASH-SYM, CIPHERS, and ITERATIONS default to `leff-vault-hash',
`leff-vault-ciphers', and `leff-vault-kdf-iterations'."
  (let ((pass-bytes (leff-vault--utf8-to-unibyte passphrase)))
    (unwind-protect
        (leff-vault--encrypt-bytes-raw
         plaintext-bytes
         pass-bytes
         keyfile-bytes
         (or hash-sym leff-vault-hash)
         (or ciphers leff-vault-ciphers)
         (or iterations leff-vault-kdf-iterations))
      (leff-sec-wipe-string pass-bytes))))

(defun leff-vault-decrypt-bytes
    (container-bytes passphrase &optional keyfile-bytes master-key)
  "Verify MAC and decrypt unibyte CONTAINER-BYTES using PASSPHRASE.
Optional KEYFILE-BYTES is a unibyte string mixed with PASSPHRASE.
Optional MASTER-KEY is a 64-byte unibyte vault master key for v2
containers; when omitted for a v2 container, unwraps `vault-key.leff'
in `leff-vault-directory' using PASSPHRASE and KEYFILE-BYTES.
Signals `leff-vault-tamper-error' if MAC verification fails."
  (let ((pass-bytes (leff-vault--utf8-to-unibyte passphrase))
        (resolved-mk nil))
    (unwind-protect
        (progn
          (when (and (null master-key)
                     (stringp container-bytes)
                     (not (multibyte-string-p container-bytes))
                     (>= (length container-bytes) 5)
                     (string= (substring container-bytes 0 4) leff-vault--magic)
                     (= (aref container-bytes 4) leff-vault--format-version-v2))
            (let ((kpath (leff-vault--key-file-path (leff-vault--vault-root))))
              (when (file-regular-p kpath)
                (let ((kraw (leff-vault--read-raw-file kpath)))
                  (unwind-protect
                      (setq resolved-mk (leff-vault--decrypt-bytes-raw
                                         kraw pass-bytes keyfile-bytes nil))
                    (leff-sec-wipe-string kraw))))))
          (leff-vault--decrypt-bytes-raw
           container-bytes pass-bytes keyfile-bytes (or master-key resolved-mk)))
      (leff-sec-wipe-string pass-bytes)
      (leff-sec-wipe-string resolved-mk))))

;; ============================================================================
;; Session Key Cache, Locking & Action Passphrase Scope
;; ============================================================================

(defun leff-vault--clear-manifest-cache ()
  "Clear the in-memory manifest cache."
  (setq leff-vault--manifest-cache nil))

(defun leff-vault--clear-master-key-cache ()
  "Zero and clear the cached 64-byte vault master key."
  (when leff-vault--master-key-cache
    (let ((mk (plist-get leff-vault--master-key-cache :master-key)))
      (when (stringp mk)
        (leff-sec-wipe-string mk)))
    (setq leff-vault--master-key-cache nil)))

(defun leff-vault--key-file-path (vault-dir)
  "Return absolute path to `vault-key.leff' inside VAULT-DIR."
  (expand-file-name leff-vault--key-filename vault-dir))

(defun leff-vault--store-master-key-cache (cfg master-key)
  "Store a fresh copy of 64-byte MASTER-KEY in session cache for CFG."
  (leff-vault--clear-master-key-cache)
  (let* ((dir (plist-get cfg :dir))
         (kpath (leff-vault--key-file-path dir))
         (kf-path (plist-get cfg :keyfile-path))
         (kf-sig (and kf-path
                      (leff-vault--file-signature (expand-file-name kf-path)))))
    (setq leff-vault--master-key-cache
          (list :dir dir
                :keyfile-path kf-path
                :keyfile-sig kf-sig
                :sig (leff-vault--file-signature kpath)
                :master-key (copy-sequence master-key)))))

(defun leff-vault--acquire-master-key
    (cfg pass-bytes keyfile-bytes &optional create-if-missing use-cache)
  "Load or create the 64-byte master key from `vault-key.leff' for CFG.
Returns a fresh unibyte copy that the caller must wipe, or nil if
`vault-key.leff' does not exist and CREATE-IF-MISSING is nil."
  (let* ((dir (plist-get cfg :dir))
         (kpath (leff-vault--key-file-path dir))
         (sig (leff-vault--file-signature kpath))
         (kf-path (plist-get cfg :keyfile-path))
         (kf-sig (and kf-path
                      (leff-vault--file-signature (expand-file-name kf-path)))))
    (cond
     ((and sig
           use-cache
           leff-vault--master-key-cache
           (equal (plist-get leff-vault--master-key-cache :dir) dir)
           (equal (plist-get leff-vault--master-key-cache :keyfile-path) kf-path)
           (equal (plist-get leff-vault--master-key-cache :keyfile-sig) kf-sig)
           (equal (plist-get leff-vault--master-key-cache :sig) sig))
      (copy-sequence (plist-get leff-vault--master-key-cache :master-key)))
     (sig
      (let ((raw (leff-vault--read-raw-file kpath))
            (mk nil))
        (unwind-protect
            (progn
              (setq mk (leff-vault--decrypt-bytes-raw
                        raw pass-bytes keyfile-bytes nil))
              (unless (and (stringp mk)
                           (not (multibyte-string-p mk))
                           (= (length mk) leff-vault--master-key-size))
                (leff-sec-wipe-string mk)
                (signal 'leff-vault-format-error
                        (list (leff-t 'vault-invalid-master-key))))
              (when (and use-cache
                         (or (leff-sec-should-cache-key-p)
                             leff-vault--action-passphrase))
                (leff-vault--store-master-key-cache cfg mk))
              mk)
          (leff-sec-wipe-string raw))))
     (create-if-missing
      (let* ((kdf-hash (leff-vault--effective-kdf-hash
                        (plist-get cfg :hash) (plist-get cfg :kdf-hash)))
             (mk (leff-crypto-random-bytes leff-vault--master-key-size))
             (wrapped nil)
             (ok nil))
        (unwind-protect
            (progn
              (setq wrapped (leff-vault--encrypt-bytes-raw
                             mk pass-bytes keyfile-bytes
                             kdf-hash
                             (plist-get cfg :ciphers)
                             (plist-get cfg :kdf-iterations)
                             nil))
              (leff-vault--atomic-write-bytes kpath wrapped)
              (when (and use-cache
                         (or (leff-sec-should-cache-key-p)
                             leff-vault--action-passphrase))
                (leff-vault--store-master-key-cache cfg mk))
              (setq ok t)
              mk)
          (leff-sec-wipe-string wrapped)
          (unless ok
            (leff-sec-wipe-string mk)))))
     (t nil))))

(defun leff-vault--lock-hook ()
  "Zero cached vault secrets and caches; registered with `leff-sec'.
Returns non-nil if an unlocked passphrase was wiped."
  (let ((was-unlocked (not (null leff-vault--cached-passphrase))))
    (when leff-vault--cached-passphrase
      (setq leff-vault--cached-passphrase
            (leff-sec-wipe-string leff-vault--cached-passphrase)))
    (leff-vault--clear-master-key-cache)
    (leff-vault--clear-manifest-cache)
    (when was-unlocked
      (leff-bus-publish :vault-locked 'lock))
    was-unlocked))

(leff-sec-register-lock-hook #'leff-vault--lock-hook)

(defun leff-vault-unlocked-p ()
  "Return non-nil if the vault currently holds a cached passphrase in memory."
  (and (stringp leff-vault--cached-passphrase) t))

;;;###autoload
(defun leff-vault-lock (&optional reason)
  "Immediately lock the LEFF vault and wipe cached secrets from memory.
Optional REASON (default `manual') is published with `:vault-locked' on
`leff-bus'.  Returns non-nil if the vault was previously unlocked."
  (interactive)
  (let ((was-unlocked (not (null leff-vault--cached-passphrase))))
    (when leff-vault--cached-passphrase
      (setq leff-vault--cached-passphrase
            (leff-sec-wipe-string leff-vault--cached-passphrase)))
    (leff-vault--clear-master-key-cache)
    (leff-vault--clear-manifest-cache)
    (when was-unlocked
      (leff-bus-publish :vault-locked (or reason 'manual)))
    (when (called-interactively-p 'interactive)
      (message "%s" (leff-t 'vault-locked)))
    was-unlocked))

;;;###autoload
(defun leff-vault-unlock (&optional passphrase)
  "Unlock the LEFF vault by caching PASSPHRASE according to `leff-sec' policy.
When `vault-key.leff' exists, immediately verifies PASSPHRASE and caches
the unwrapped 64-byte master key so subsequent file operations skip PBKDF2.
Under `per-action' policy, refuses to cache and returns nil."
  (interactive)
  (if (not (leff-sec-should-cache-key-p))
      (progn
        (when (called-interactively-p 'interactive)
          (message "%s" (leff-t 'vault-cache-disabled-per-action)))
        nil)
    (let* ((raw-pass (or passphrase
                         (leff-sec-read-password
                          (leff-t 'vault-passphrase-prompt))))
           (pass-bytes nil)
           (verified-mk nil))
      (unwind-protect
          (progn
            (setq pass-bytes (leff-vault--utf8-to-unibyte raw-pass))
            (when (and leff-vault-encrypt-p
                       leff-vault-use-master-key-p
                       (file-regular-p
                        (leff-vault--key-file-path (leff-vault--vault-root))))
              (let ((cfg (leff-vault--current-config))
                    (kf-bytes nil))
                (unwind-protect
                    (progn
                      (setq kf-bytes (leff-vault--read-keyfile-bytes
                                      (plist-get cfg :keyfile-path))
                            verified-mk (leff-vault--acquire-master-key
                                         cfg pass-bytes kf-bytes nil nil)))
                  (leff-sec-wipe-string kf-bytes))))
            (when leff-vault--cached-passphrase
              (leff-sec-wipe-string leff-vault--cached-passphrase))
            (setq leff-vault--cached-passphrase pass-bytes
                  pass-bytes nil)
            (if verified-mk
                (leff-vault--store-master-key-cache
                 (leff-vault--current-config) verified-mk)
              (leff-vault--clear-master-key-cache))
            (leff-sec-arm-lock-timer)
            (when (called-interactively-p 'interactive)
              (message "%s" (leff-t 'vault-unlocked)))
            t)
        (unless passphrase
          (leff-sec-wipe-string raw-pass))
        (leff-sec-wipe-string pass-bytes)
        (leff-sec-wipe-string verified-mk)))))

(defmacro leff-vault-with-passphrase (passphrase &rest body)
  "Evaluate BODY with PASSPHRASE bound for all vault operations inside BODY.
Isolates and wipes the temporary passphrase and master-key cache on exit
without modifying the global session cache."
  (declare (indent 1) (debug t))
  (let ((copy-sym (make-symbol "leff-vault-pass-copy")))
    `(let ((,copy-sym (leff-vault--utf8-to-unibyte ,passphrase))
           (leff-vault--master-key-cache nil)
           (leff-vault--manifest-cache nil))
       (unwind-protect
           (let ((leff-vault--action-passphrase ,copy-sym)
                 (leff-vault--action-passphrase-fresh nil))
             ,@body)
         (leff-vault--clear-master-key-cache)
         (leff-sec-wipe-string ,copy-sym)))))

(defun leff-vault--acquire-action-passphrase ()
  "Return the unibyte passphrase for the active vault action.
Reuses `leff-vault--action-passphrase' or `leff-vault--cached-passphrase'
when available; otherwise prompts via `leff-sec-read-password'."
  (cond
   (leff-vault--action-passphrase
    leff-vault--action-passphrase)
   ((and (leff-sec-should-cache-key-p) leff-vault--cached-passphrase)
    (setq leff-vault--action-passphrase
          (copy-sequence leff-vault--cached-passphrase)
          leff-vault--action-passphrase-fresh nil)
    leff-vault--action-passphrase)
   (t
    (let ((entered (leff-sec-read-password
                    (leff-t 'vault-passphrase-prompt))))
      (unwind-protect
          (progn
            (setq leff-vault--action-passphrase
                  (leff-vault--utf8-to-unibyte entered)
                  leff-vault--action-passphrase-fresh t)
            leff-vault--action-passphrase)
        (leff-sec-wipe-string entered))))))

(defun leff-vault--call-with-action-scope (fn)
  "Run zero-argument FN inside a passphrase-scoped vault action.
If a passphrase was freshly prompted and FN completes without error,
commits a copy to `leff-vault--cached-passphrase' when permitted by
`leff-sec-key-cache-policy'.  Always wipes the action-local passphrase
on exit and clears manifest cache under `per-action' policy."
  (if leff-vault--action-passphrase
      ;; Already inside an enclosing action or `leff-vault-with-passphrase'.
      (funcall fn)
    (let ((leff-vault--action-passphrase nil)
          (leff-vault--action-passphrase-fresh nil)
          (succeeded nil))
      (unwind-protect
          (prog1 (funcall fn)
            (setq succeeded t)
            (when (and leff-vault--action-passphrase
                       leff-vault--action-passphrase-fresh
                       (leff-sec-should-cache-key-p))
              (when leff-vault--cached-passphrase
                (leff-sec-wipe-string leff-vault--cached-passphrase))
              (setq leff-vault--cached-passphrase
                    (copy-sequence leff-vault--action-passphrase))
              (leff-sec-arm-lock-timer)))
        (when leff-vault--action-passphrase
          (leff-sec-wipe-string leff-vault--action-passphrase)
          (setq leff-vault--action-passphrase nil))
        (unless (and succeeded (leff-sec-should-cache-key-p))
          (leff-vault--clear-master-key-cache)
          (leff-vault--clear-manifest-cache))))))

;; ============================================================================
;; Explicit Configuration Representation (Used by Regular I/O & Migration)
;; ============================================================================

(defun leff-vault--current-config ()
  "Capture current active vault settings as an immutable plist."
  (list :dir (leff-vault--vault-root)
        :encrypt-p (and leff-vault-encrypt-p t)
        :obfuscate-names-p (and leff-vault-obfuscate-names-p t)
        :hash leff-vault-hash
        :ciphers (copy-sequence leff-vault-ciphers)
        :kdf-iterations leff-vault-kdf-iterations
        :keyfile-path leff-vault-keyfile-path
        :use-master-key-p (and leff-vault-use-master-key-p t)
        :kdf-hash leff-vault-kdf-hash))

(defun leff-vault--write-payload-file
    (file-path utf8-bytes cfg pass-bytes keyfile-bytes &optional master-key)
  "Write UTF8-BYTES to physical FILE-PATH according to vault config CFG."
  (if (plist-get cfg :encrypt-p)
      (let ((container (leff-vault--encrypt-bytes-raw
                        utf8-bytes
                        pass-bytes
                        keyfile-bytes
                        (plist-get cfg :hash)
                        (plist-get cfg :ciphers)
                        (plist-get cfg :kdf-iterations)
                        master-key)))
        (unwind-protect
            (leff-vault--atomic-write-bytes file-path container)
          (leff-sec-wipe-string container)))
    (leff-vault--atomic-write-bytes file-path utf8-bytes)))

(defun leff-vault--read-payload-file
    (file-path cfg pass-bytes keyfile-bytes &optional master-key)
  "Read and optionally decrypt physical FILE-PATH according to vault config CFG.
Returns raw unibyte UTF-8 bytes; caller must wipe if sensitive."
  (let ((raw (leff-vault--read-raw-file file-path)))
    (if (plist-get cfg :encrypt-p)
        (unwind-protect
            (leff-vault--decrypt-bytes-raw
             raw pass-bytes keyfile-bytes master-key)
          (leff-sec-wipe-string raw))
      raw)))

;; ============================================================================
;; Manifest Management (`manifest.leff' for UUID Obfuscation Mode)
;; ============================================================================

(defun leff-vault--manifest-path (vault-dir)
  "Return absolute path to `manifest.leff' inside VAULT-DIR."
  (expand-file-name leff-vault--manifest-filename vault-dir))

(defun leff-vault--file-signature (file-path)
  "Return a `(MTIME SIZE INODE)' signature for FILE-PATH, or nil if absent."
  (let ((attrs (file-attributes file-path)))
    (when attrs
      (list (file-attribute-modification-time attrs)
            (file-attribute-size attrs)
            (file-attribute-inode-number attrs)))))

(defun leff-vault--serialize-manifest-bytes (entries)
  "Serialize sorted `(LOGICAL-PATH . UUID)' alist ENTRIES to UTF-8 unibyte bytes."
  (let* ((sorted (sort (copy-sequence entries)
                       (lambda (a b) (string< (car a) (car b)))))
         (payload (list :version leff-vault--manifest-version
                        :entries sorted))
         (print-level nil)
         (print-length nil)
         (print-escape-newlines t)
         (print-escape-nonascii nil)
         (text (concat (prin1-to-string payload) "\n")))
    (unwind-protect
        (leff-vault--utf8-to-unibyte text)
      (leff-sec-wipe-string text))))

(defun leff-vault--parse-manifest-bytes (utf8-bytes)
  "Parse and validate unibyte UTF-8 manifest bytes into an entries alist.
Signals `leff-vault-format-error' if the manifest structure is invalid."
  (let ((text (leff-vault--unibyte-to-utf8 utf8-bytes))
        (parsed nil))
    (unwind-protect
        (progn
          (condition-case nil
              (setq parsed (car (read-from-string text)))
            (error
             (signal 'leff-vault-format-error
                     (list (leff-t 'vault-invalid-manifest)))))
          (unless (and (leff-vault--plist-p parsed)
                       (eql (plist-get parsed :version)
                            leff-vault--manifest-version)
                       (listp (plist-get parsed :entries)))
            (signal 'leff-vault-format-error
                    (list (leff-t 'vault-invalid-manifest))))
          (let ((seen-paths (make-hash-table :test 'equal))
                (seen-uuids (make-hash-table :test 'equal))
                (result nil))
            (dolist (entry (plist-get parsed :entries))
              (unless (and (consp entry)
                           (stringp (car entry))
                           (leff-vault--valid-uuid-p (cdr entry)))
                (signal 'leff-vault-format-error
                        (list (leff-t 'vault-invalid-manifest))))
              (leff-vault--validate-logical-path (car entry))
              (when (or (gethash (car entry) seen-paths)
                        (gethash (cdr entry) seen-uuids))
                (signal 'leff-vault-format-error
                        (list (leff-t 'vault-invalid-manifest))))
              (puthash (car entry) t seen-paths)
              (puthash (cdr entry) t seen-uuids)
              (push (cons (car entry) (cdr entry)) result))
            (nreverse result)))
      (leff-sec-wipe-string text))))

(defun leff-vault--load-manifest-with-cfg
    (cfg pass-bytes keyfile-bytes &optional use-cache master-key)
  "Load manifest entries alist for vault config CFG.
Returns nil if `manifest.leff' does not exist yet."
  (let* ((dir (plist-get cfg :dir))
         (mpath (leff-vault--manifest-path dir))
         (sig (leff-vault--file-signature mpath)))
    (cond
     ((null sig)
      nil)
     ((and use-cache
           leff-vault--manifest-cache
           (equal (plist-get leff-vault--manifest-cache :dir) dir)
           (eq (plist-get leff-vault--manifest-cache :encrypt-p)
               (plist-get cfg :encrypt-p))
           (equal (plist-get leff-vault--manifest-cache :keyfile-path)
                  (plist-get cfg :keyfile-path))
           (equal (plist-get leff-vault--manifest-cache :sig) sig))
      (copy-alist (plist-get leff-vault--manifest-cache :entries)))
     (t
      (let* ((plain (leff-vault--read-payload-file
                     mpath cfg pass-bytes keyfile-bytes master-key))
             (entries (unwind-protect
                          (leff-vault--parse-manifest-bytes plain)
                        (leff-sec-wipe-string plain))))
        (when (and use-cache (leff-sec-should-cache-key-p))
          (setq leff-vault--manifest-cache
                (list :dir dir
                      :encrypt-p (plist-get cfg :encrypt-p)
                      :keyfile-path (plist-get cfg :keyfile-path)
                      :sig sig
                      :entries (copy-alist entries))))
        entries)))))

(defun leff-vault--save-manifest-with-cfg
    (entries cfg pass-bytes keyfile-bytes &optional update-cache master-key)
  "Atomically write manifest ENTRIES for vault config CFG."
  (let* ((dir (plist-get cfg :dir))
         (mpath (leff-vault--manifest-path dir))
         (bytes (leff-vault--serialize-manifest-bytes entries)))
    (unwind-protect
        (leff-vault--write-payload-file
         mpath bytes cfg pass-bytes keyfile-bytes master-key)
      (leff-sec-wipe-string bytes))
    (if (and update-cache (leff-sec-should-cache-key-p))
        (setq leff-vault--manifest-cache
              (list :dir dir
                    :encrypt-p (plist-get cfg :encrypt-p)
                    :keyfile-path (plist-get cfg :keyfile-path)
                    :sig (leff-vault--file-signature mpath)
                    :entries (copy-alist entries)))
      (when update-cache
        (leff-vault--clear-manifest-cache)))
    entries))

(defun leff-vault--allocate-unique-uuid (entries vault-dir)
  "Generate a UUID v4 not present in ENTRIES and not existing in VAULT-DIR."
  (let ((uuid (leff-vault--generate-uuid-v4)))
    (while (or (rassoc uuid entries)
               (file-exists-p (expand-file-name uuid vault-dir)))
      (setq uuid (leff-vault--generate-uuid-v4)))
    uuid))

;; ============================================================================
;; Directory Scanning (Non-Obfuscated Mode)
;; ============================================================================

(defun leff-vault--scan-plain-files (vault-dir)
  "Recursively collect sorted logical paths stored directly under VAULT-DIR.
Skips symlinks, `manifest.leff', and internal `.leff-*' temporary entries."
  (let ((root (directory-file-name (expand-file-name vault-dir)))
        (results nil))
    (when (file-directory-p root)
      (cl-labels
          ((walk (abs-dir rel-prefix)
             (dolist (name (directory-files
                            abs-dir nil directory-files-no-dot-files-regexp t))
               (unless (or (string-prefix-p leff-vault--temp-prefix name)
                           (and (null rel-prefix)
                                (or (string= name leff-vault--manifest-filename)
                                    (string= name leff-vault--key-filename))))
                 (let ((full (expand-file-name name abs-dir))
                       (rel (if rel-prefix
                                (concat rel-prefix "/" name)
                              name)))
                   (unless (file-symlink-p full)
                     (cond
                      ((file-directory-p full)
                       (walk full rel))
                      ((file-regular-p full)
                       (push rel results)))))))))
        (walk root nil)))
    (sort results #'string<)))

(defun leff-vault--list-files-with-cfg
    (cfg prefix pass-bytes keyfile-bytes &optional use-cache master-key)
  "List sorted logical paths matching PREFIX in vault described by CFG."
  (let* ((norm-prefix (leff-vault--validate-prefix prefix))
         (all-files
          (if (plist-get cfg :obfuscate-names-p)
              (let ((entries (leff-vault--load-manifest-with-cfg
                              cfg pass-bytes keyfile-bytes use-cache master-key)))
                (sort (mapcar #'car entries) #'string<))
            (leff-vault--scan-plain-files (plist-get cfg :dir)))))
    (if (string-empty-p norm-prefix)
        all-files
      (cl-remove-if-not (lambda (path) (string-prefix-p norm-prefix path))
                        all-files))))

;; ============================================================================
;; Public Storage API
;; ============================================================================

(defun leff-vault-read-string (logical-path)
  "Read logical file LOGICAL-PATH from the LEFF vault as a UTF-8 string.
When `leff-vault-encrypt-p' is non-nil, verifies the 64-byte MAC tag
before decrypting and signals `leff-vault-tamper-error' if authentication
fails.  Signals `leff-vault-not-found-error' if the file does not exist."
  (leff-vault--validate-logical-path logical-path)
  (let ((cfg (leff-vault--current-config)))
    (leff-vault--call-with-action-scope
     (lambda ()
       (let ((keyfile-bytes nil)
             (pass-bytes nil)
             (master-key nil)
             (plain-bytes nil))
         (unwind-protect
             (let* ((dir (plist-get cfg :dir))
                    (obf (plist-get cfg :obfuscate-names-p))
                    (enc (plist-get cfg :encrypt-p))
                    (phys-path nil))
               ;; Fast existence check when manifest/file is plainly missing.
               (when (and obf (not (file-regular-p (leff-vault--manifest-path dir))))
                 (signal 'leff-vault-not-found-error
                         (list (leff-t 'vault-not-found logical-path))))
               (when (and (not obf)
                          (not (file-regular-p (expand-file-name logical-path dir))))
                 (signal 'leff-vault-not-found-error
                         (list (leff-t 'vault-not-found logical-path))))
               (when enc
                 (setq keyfile-bytes (leff-vault--read-keyfile-bytes
                                      (plist-get cfg :keyfile-path))
                       pass-bytes (leff-vault--acquire-action-passphrase))
                 (when (plist-get cfg :use-master-key-p)
                   (setq master-key (leff-vault--acquire-master-key
                                     cfg pass-bytes keyfile-bytes nil t))))
               (if obf
                   (let* ((entries (leff-vault--load-manifest-with-cfg
                                    cfg pass-bytes keyfile-bytes t master-key))
                          (pair (assoc logical-path entries)))
                     (unless pair
                       (signal 'leff-vault-not-found-error
                               (list (leff-t 'vault-not-found logical-path))))
                     (setq phys-path (expand-file-name (cdr pair) dir)))
                 (setq phys-path (expand-file-name logical-path dir)))
               (unless (file-regular-p phys-path)
                 (signal 'leff-vault-not-found-error
                         (list (leff-t 'vault-not-found logical-path))))
               (setq plain-bytes (leff-vault--read-payload-file
                                  phys-path cfg pass-bytes keyfile-bytes master-key))
               (leff-vault--unibyte-to-utf8 plain-bytes))
           (leff-sec-wipe-string keyfile-bytes)
           (leff-sec-wipe-string master-key)
           (leff-sec-wipe-string plain-bytes)))))))

(defun leff-vault-write-string (logical-path utf8-string)
  "Atomically write UTF8-STRING to LOGICAL-PATH in the LEFF vault.
Uses a temporary file in the target directory followed by `rename-file'.
Returns LOGICAL-PATH."
  (leff-vault--validate-logical-path logical-path)
  (unless (stringp utf8-string)
    (signal 'leff-vault-error (list (leff-t 'vault-not-string))))
  (let ((cfg (leff-vault--current-config)))
    (when (plist-get cfg :encrypt-p)
      (leff-vault--validate-hash (plist-get cfg :hash))
      (leff-vault--validate-ciphers (plist-get cfg :ciphers))
      (leff-vault--validate-iterations (plist-get cfg :kdf-iterations))
      (leff-vault--validate-kdf-hash (plist-get cfg :kdf-hash)))
    (leff-vault--call-with-action-scope
     (lambda ()
       (let ((keyfile-bytes nil)
             (pass-bytes nil)
             (master-key nil)
             (utf8-bytes nil))
         (unwind-protect
             (let ((dir (leff-vault--ensure-directory (plist-get cfg :dir)))
                   (obf (plist-get cfg :obfuscate-names-p))
                   (enc (plist-get cfg :encrypt-p)))
               (when enc
                 (setq keyfile-bytes (leff-vault--read-keyfile-bytes
                                      (plist-get cfg :keyfile-path))
                       pass-bytes (leff-vault--acquire-action-passphrase))
                 (when (plist-get cfg :use-master-key-p)
                   (setq master-key (leff-vault--acquire-master-key
                                     cfg pass-bytes keyfile-bytes t t))))
               (setq utf8-bytes (leff-vault--utf8-to-unibyte utf8-string))
               (if obf
                   (let* ((entries (leff-vault--load-manifest-with-cfg
                                    cfg pass-bytes keyfile-bytes t master-key))
                          (existing (assoc logical-path entries))
                          (uuid (if existing
                                    (cdr existing)
                                  (leff-vault--allocate-unique-uuid entries dir)))
                          (phys-path (expand-file-name uuid dir)))
                     ;; Write data file BEFORE updating manifest so manifest
                     ;; never references a non-existent UUID after a crash.
                     (leff-vault--write-payload-file
                      phys-path utf8-bytes cfg pass-bytes keyfile-bytes master-key)
                     (unless existing
                       (setq entries (cons (cons logical-path uuid) entries))
                       (leff-vault--save-manifest-with-cfg
                        entries cfg pass-bytes keyfile-bytes t master-key)))
                 (let ((phys-path (expand-file-name logical-path dir)))
                   (leff-vault--write-payload-file
                    phys-path utf8-bytes cfg pass-bytes keyfile-bytes master-key)))
               logical-path)
           (leff-sec-wipe-string keyfile-bytes)
           (leff-sec-wipe-string master-key)
           (leff-sec-wipe-string utf8-bytes)))))))

(defun leff-vault-exists-p (logical-path)
  "Return non-nil if LOGICAL-PATH exists as a regular file in the LEFF vault."
  (leff-vault--validate-logical-path logical-path)
  (let* ((cfg (leff-vault--current-config))
         (dir (plist-get cfg :dir)))
    (if (not (plist-get cfg :obfuscate-names-p))
        (and (file-regular-p (expand-file-name logical-path dir)) t)
      (if (not (file-regular-p (leff-vault--manifest-path dir)))
          nil
        (leff-vault--call-with-action-scope
         (lambda ()
           (let ((keyfile-bytes nil)
                 (pass-bytes nil)
                 (master-key nil))
             (unwind-protect
                 (progn
                   (when (plist-get cfg :encrypt-p)
                     (setq keyfile-bytes (leff-vault--read-keyfile-bytes
                                          (plist-get cfg :keyfile-path))
                           pass-bytes (leff-vault--acquire-action-passphrase))
                     (when (plist-get cfg :use-master-key-p)
                       (setq master-key (leff-vault--acquire-master-key
                                         cfg pass-bytes keyfile-bytes nil t))))
                   (let* ((entries (leff-vault--load-manifest-with-cfg
                                    cfg pass-bytes keyfile-bytes t master-key))
                          (pair (assoc logical-path entries)))
                     (and pair
                          (file-regular-p (expand-file-name (cdr pair) dir))
                          t)))
               (leff-sec-wipe-string keyfile-bytes)
               (leff-sec-wipe-string master-key)))))))))

(defun leff-vault-delete (logical-path)
  "Delete LOGICAL-PATH from the LEFF vault.
Returns t if the entry existed and was deleted, or nil if it was absent."
  (leff-vault--validate-logical-path logical-path)
  (let* ((cfg (leff-vault--current-config))
         (dir (plist-get cfg :dir)))
    (if (not (plist-get cfg :obfuscate-names-p))
        (let ((phys (expand-file-name logical-path dir)))
          (when (file-regular-p phys)
            (delete-file phys)
            (leff-vault--prune-empty-parents phys dir)
            t))
      (if (not (file-regular-p (leff-vault--manifest-path dir)))
          nil
        (leff-vault--call-with-action-scope
         (lambda ()
           (let ((keyfile-bytes nil)
                 (pass-bytes nil)
                 (master-key nil))
             (unwind-protect
                 (progn
                   (when (plist-get cfg :encrypt-p)
                     (setq keyfile-bytes (leff-vault--read-keyfile-bytes
                                          (plist-get cfg :keyfile-path))
                           pass-bytes (leff-vault--acquire-action-passphrase))
                     (when (plist-get cfg :use-master-key-p)
                       (setq master-key (leff-vault--acquire-master-key
                                         cfg pass-bytes keyfile-bytes nil t))))
                   (let* ((entries (leff-vault--load-manifest-with-cfg
                                    cfg pass-bytes keyfile-bytes t master-key))
                          (pair (assoc logical-path entries)))
                     (when pair
                       (let ((remaining (cl-remove logical-path entries
                                                   :key #'car :test #'string=))
                             (phys (expand-file-name (cdr pair) dir)))
                         ;; Update manifest BEFORE unlinking UUID file so
                         ;; manifest never contains a dangling pointer.
                         (leff-vault--save-manifest-with-cfg
                          remaining cfg pass-bytes keyfile-bytes t master-key)
                         (when (file-exists-p phys)
                           (delete-file phys))
                         t))))
               (leff-sec-wipe-string keyfile-bytes)
               (leff-sec-wipe-string master-key)))))))))

(defun leff-vault-list-files (&optional prefix)
  "Return a sorted list of logical paths in the LEFF vault matching PREFIX.
When PREFIX is nil or empty, returns all logical files in the vault."
  (let* ((norm-prefix (leff-vault--validate-prefix prefix))
         (cfg (leff-vault--current-config))
         (dir (plist-get cfg :dir)))
    (if (not (plist-get cfg :obfuscate-names-p))
        (leff-vault--list-files-with-cfg cfg norm-prefix nil nil nil)
      (if (not (file-regular-p (leff-vault--manifest-path dir)))
          nil
        (leff-vault--call-with-action-scope
         (lambda ()
           (let ((keyfile-bytes nil)
                 (pass-bytes nil)
                 (master-key nil))
             (unwind-protect
                 (progn
                   (when (plist-get cfg :encrypt-p)
                     (setq keyfile-bytes (leff-vault--read-keyfile-bytes
                                          (plist-get cfg :keyfile-path))
                           pass-bytes (leff-vault--acquire-action-passphrase))
                     (when (plist-get cfg :use-master-key-p)
                       (setq master-key (leff-vault--acquire-master-key
                                         cfg pass-bytes keyfile-bytes nil t))))
                   (leff-vault--list-files-with-cfg
                    cfg norm-prefix pass-bytes keyfile-bytes t master-key))
               (leff-sec-wipe-string keyfile-bytes)
               (leff-sec-wipe-string master-key)))))))))

;; ============================================================================
;; Atomic Vault Migration
;; ============================================================================

(defun leff-vault--resolve-migration-config (old-cfg new-config)
  "Merge NEW-CONFIG plist onto OLD-CFG and validate the target configuration."
  (unless (leff-vault--plist-p new-config)
    (signal 'leff-vault-config-error
            (list (leff-t 'vault-invalid-config new-config))))
  (let* ((enc (if (plist-member new-config :encrypt-p)
                  (and (plist-get new-config :encrypt-p) t)
                (plist-get old-cfg :encrypt-p)))
         (obf (if (plist-member new-config :obfuscate-names-p)
                  (and (plist-get new-config :obfuscate-names-p) t)
                (plist-get old-cfg :obfuscate-names-p)))
         (hash (if (plist-member new-config :hash)
                   (plist-get new-config :hash)
                 (plist-get old-cfg :hash)))
         (ciphers (if (plist-member new-config :ciphers)
                      (copy-sequence (plist-get new-config :ciphers))
                    (copy-sequence (plist-get old-cfg :ciphers))))
         (iters (if (plist-member new-config :kdf-iterations)
                    (plist-get new-config :kdf-iterations)
                  (plist-get old-cfg :kdf-iterations)))
         (use-mk (if (plist-member new-config :use-master-key-p)
                     (and (plist-get new-config :use-master-key-p) t)
                   (plist-get old-cfg :use-master-key-p)))
         (kdf-hash (if (plist-member new-config :kdf-hash)
                       (plist-get new-config :kdf-hash)
                     (plist-get old-cfg :kdf-hash)))
         (kf-raw (cond
                  ((plist-member new-config :new-keyfile-path)
                   (plist-get new-config :new-keyfile-path))
                  ((plist-member new-config :keyfile-path)
                   (plist-get new-config :keyfile-path))
                  (t
                   (plist-get old-cfg :keyfile-path))))
         (kf (if (and (stringp kf-raw) (not (string-empty-p kf-raw)))
                 kf-raw
               nil)))
    (when enc
      (leff-vault--validate-hash hash)
      (leff-vault--validate-ciphers ciphers)
      (leff-vault--validate-iterations iters)
      (leff-vault--validate-kdf-hash kdf-hash))
    (list :dir (plist-get old-cfg :dir)
          :encrypt-p enc
          :obfuscate-names-p obf
          :hash hash
          :ciphers ciphers
          :kdf-iterations iters
          :keyfile-path kf
          :use-master-key-p use-mk
          :kdf-hash kdf-hash)))

(defun leff-vault--read-all-for-migration
    (old-cfg old-pass old-kf-bytes &optional old-master-key)
  "Read every logical file from OLD-CFG into an alist of `(PATH . UNIBYTE)'."
  (let* ((dir (plist-get old-cfg :dir))
         (obf (plist-get old-cfg :obfuscate-names-p))
         (records nil)
         (ok nil))
    (unwind-protect
        (progn
          (when (file-directory-p dir)
            (if obf
                (when (file-regular-p (leff-vault--manifest-path dir))
                  (let ((entries (leff-vault--load-manifest-with-cfg
                                  old-cfg old-pass old-kf-bytes nil old-master-key)))
                    (dolist (pair (sort (copy-sequence entries)
                                        (lambda (a b) (string< (car a) (car b)))))
                      (let* ((logical (car pair))
                             (phys (expand-file-name (cdr pair) dir)))
                        (unless (file-regular-p phys)
                          (signal 'leff-vault-not-found-error
                                  (list (leff-t 'vault-not-found logical))))
                        (push (cons logical
                                    (leff-vault--read-payload-file
                                     phys old-cfg old-pass old-kf-bytes
                                     old-master-key))
                              records)))))
              (dolist (logical (leff-vault--scan-plain-files dir))
                (let ((phys (expand-file-name logical dir)))
                  (push (cons logical
                              (leff-vault--read-payload-file
                               phys old-cfg old-pass old-kf-bytes
                               old-master-key))
                        records)))))
          (setq ok t)
          (nreverse records))
      (unless ok
        (dolist (rec records)
          (leff-sec-wipe-string (cdr rec)))))))

(defun leff-vault--populate-staging-dir
    (staging-cfg records new-pass new-kf-bytes)
  "Write all `(LOGICAL-PATH . UNIBYTE)' RECORDS into STAGING-CFG directory."
  (let ((dir (leff-vault--ensure-directory (plist-get staging-cfg :dir)))
        (obf (plist-get staging-cfg :obfuscate-names-p))
        (enc (plist-get staging-cfg :encrypt-p))
        (use-mk (plist-get staging-cfg :use-master-key-p))
        (staging-mk nil))
    (unwind-protect
        (progn
          (when (and enc use-mk)
            (setq staging-mk (leff-vault--acquire-master-key
                              staging-cfg new-pass new-kf-bytes t nil)))
          (if obf
              (let ((entries nil))
                (dolist (rec records)
                  (let* ((logical (car rec))
                         (bytes (cdr rec))
                         (uuid (leff-vault--allocate-unique-uuid entries dir))
                         (phys (expand-file-name uuid dir)))
                    (leff-vault--write-payload-file
                     phys bytes staging-cfg new-pass new-kf-bytes staging-mk)
                    (push (cons logical uuid) entries)))
                (leff-vault--save-manifest-with-cfg
                 (nreverse entries) staging-cfg new-pass new-kf-bytes
                 nil staging-mk))
            (dolist (rec records)
              (let ((phys (expand-file-name (car rec) dir)))
                (leff-vault--write-payload-file
                 phys (cdr rec) staging-cfg new-pass new-kf-bytes staging-mk)))))
      (leff-sec-wipe-string staging-mk))))

(defun leff-vault--verify-staging-dir
    (staging-cfg records new-pass new-kf-bytes)
  "Fully verify every file in STAGING-CFG against original RECORDS.
Checks `vault-key.leff' (in v2 master-key mode), file inventory, headers,
MAC authentication, and exact byte-for-byte plaintext equality."
  (let* ((dir (plist-get staging-cfg :dir))
         (enc (plist-get staging-cfg :encrypt-p))
         (obf (plist-get staging-cfg :obfuscate-names-p))
         (use-mk (and enc (plist-get staging-cfg :use-master-key-p)))
         (expected-ver (if use-mk
                           leff-vault--format-version-v2
                         leff-vault--format-version-v1))
         (expected-iters (if use-mk 0 (plist-get staging-cfg :kdf-iterations)))
         (expected-paths (sort (mapcar #'car records) #'string<))
         (verified-mk nil))
    (unwind-protect
        (progn
          (when use-mk
            (let* ((kpath (leff-vault--key-file-path dir))
                   (kraw (progn
                           (unless (file-regular-p kpath)
                             (signal 'leff-vault-migration-error
                                     (list (leff-t 'vault-migration-verify-failed
                                                   leff-vault--key-filename))))
                           (leff-vault--read-raw-file kpath)))
                   (kmeta (unwind-protect
                              (leff-vault-inspect-container kraw)
                            (leff-sec-wipe-string kraw)))
                   (exp-kdf-hash (leff-vault--effective-kdf-hash
                                  (plist-get staging-cfg :hash)
                                  (plist-get staging-cfg :kdf-hash))))
              (unless (and (= (plist-get kmeta :version)
                              leff-vault--format-version-v1)
                           (eq (plist-get kmeta :hash) exp-kdf-hash)
                           (equal (plist-get kmeta :ciphers)
                                  (plist-get staging-cfg :ciphers))
                           (= (plist-get kmeta :iterations)
                              (plist-get staging-cfg :kdf-iterations)))
                (signal 'leff-vault-migration-error
                        (list (leff-t 'vault-migration-verify-failed
                                      leff-vault--key-filename))))
              (setq verified-mk (leff-vault--acquire-master-key
                                 staging-cfg new-pass new-kf-bytes nil nil))))
          (let* ((actual-paths (leff-vault--list-files-with-cfg
                                staging-cfg "" new-pass new-kf-bytes
                                nil verified-mk))
                 (manifest-entries
                  (when obf
                    (leff-vault--load-manifest-with-cfg
                     staging-cfg new-pass new-kf-bytes nil verified-mk))))
            (unless (equal expected-paths actual-paths)
              (signal 'leff-vault-migration-error
                      (list (leff-t 'vault-migration-verify-failed
                                    leff-vault--manifest-filename))))
            (when (and enc obf)
              (let* ((mraw (leff-vault--read-raw-file
                            (leff-vault--manifest-path dir)))
                     (mmeta (unwind-protect
                                (leff-vault-inspect-container mraw)
                              (leff-sec-wipe-string mraw))))
                (unless (and (= (plist-get mmeta :version) expected-ver)
                             (eq (plist-get mmeta :hash)
                                 (plist-get staging-cfg :hash))
                             (equal (plist-get mmeta :ciphers)
                                    (plist-get staging-cfg :ciphers))
                             (= (plist-get mmeta :iterations) expected-iters))
                  (signal 'leff-vault-migration-error
                          (list (leff-t 'vault-migration-verify-failed
                                        leff-vault--manifest-filename))))))
            (dolist (rec records)
              (let* ((logical (car rec))
                     (expected-bytes (cdr rec))
                     (phys (if obf
                               (let ((pair (assoc logical manifest-entries)))
                                 (unless pair
                                   (signal 'leff-vault-migration-error
                                           (list (leff-t 'vault-migration-verify-failed
                                                         logical))))
                                 (expand-file-name (cdr pair) dir))
                             (expand-file-name logical dir)))
                     (raw (leff-vault--read-raw-file phys))
                     (verified nil))
                (unwind-protect
                    (progn
                      (when enc
                        (let ((meta (leff-vault-inspect-container raw)))
                          (unless (and (= (plist-get meta :version) expected-ver)
                                       (eq (plist-get meta :hash)
                                           (plist-get staging-cfg :hash))
                                       (equal (plist-get meta :ciphers)
                                              (plist-get staging-cfg :ciphers))
                                       (= (plist-get meta :iterations)
                                          expected-iters))
                            (signal 'leff-vault-migration-error
                                    (list (leff-t 'vault-migration-verify-failed
                                                  logical)))))
                        (setq verified (leff-vault--decrypt-bytes-raw
                                        raw new-pass new-kf-bytes verified-mk)))
                      (unless enc
                        (setq verified raw
                              raw nil))
                      (unless (string= verified expected-bytes)
                        (signal 'leff-vault-migration-error
                                (list (leff-t 'vault-migration-verify-failed
                                              logical)))))
                  (leff-sec-wipe-string raw)
                  (leff-sec-wipe-string verified)))))
          t)
      (leff-sec-wipe-string verified-mk))))

(defun leff-vault--apply-live-config (cfg)
  "Apply vault configuration plist CFG to live `leff-vault-*' variables."
  (setq leff-vault-encrypt-p (plist-get cfg :encrypt-p)
        leff-vault-obfuscate-names-p (plist-get cfg :obfuscate-names-p)
        leff-vault-hash (plist-get cfg :hash)
        leff-vault-ciphers (copy-sequence (plist-get cfg :ciphers))
        leff-vault-kdf-iterations (plist-get cfg :kdf-iterations)
        leff-vault-keyfile-path (plist-get cfg :keyfile-path)
        leff-vault-use-master-key-p (plist-get cfg :use-master-key-p)
        leff-vault-kdf-hash (plist-get cfg :kdf-hash)))

(defun leff-vault--publish-config-changes (old-cfg new-cfg)
  "Publish `:settings-changed' events on `leff-bus' for changed vault settings."
  (dolist (pair '((:encrypt-p . leff-vault-encrypt-p)
                  (:obfuscate-names-p . leff-vault-obfuscate-names-p)
                  (:hash . leff-vault-hash)
                  (:ciphers . leff-vault-ciphers)
                  (:kdf-iterations . leff-vault-kdf-iterations)
                  (:keyfile-path . leff-vault-keyfile-path)
                  (:use-master-key-p . leff-vault-use-master-key-p)
                  (:kdf-hash . leff-vault-kdf-hash)))
    (let ((old-val (plist-get old-cfg (car pair)))
          (new-val (plist-get new-cfg (car pair))))
      (unless (equal old-val new-val)
        (leff-bus-publish :settings-changed (cdr pair) new-val old-val)))))

(defun leff-vault-migrate (new-config)
  "Atomically migrate the entire LEFF vault to NEW-CONFIG.
NEW-CONFIG is a property list supporting any combination of:
- `:encrypt-p'         - enable or disable encryption (boolean)
- `:obfuscate-names-p' - enable or disable UUID v4 filenames (boolean)
- `:hash'              - 512-bit hash algorithm symbol
- `:ciphers'           - list of 1 to 3 registered cipher symbols
- `:kdf-iterations'    - PBKDF2 iteration count (uint32 >= 1)
- `:keyfile-path'      - new keyfile path or nil (alias `:new-keyfile-path')
- `:new-passphrase'    - new passphrase string (alias `:passphrase')
- `:old-passphrase'    - explicit current passphrase for non-interactive use
- `:change-passphrase' - when non-nil and no `:new-passphrase' is given,
                         prompt interactively for a new passphrase

Migration writes all data into a sibling staging directory, fully
re-reads and verifies every file (including MACs, headers, and exact
plaintext equality), and only then atomically swaps directories.  Any
failure before or during the swap rolls back cleanly leaving the
original vault and settings intact.

Returns a summary plist with `:migrated-files' and the new configuration."
  (let* ((old-cfg (leff-vault--current-config))
         (target-cfg (leff-vault--resolve-migration-config old-cfg new-config))
         (vault-dir (plist-get old-cfg :dir))
         (parent-dir (directory-file-name (file-name-directory vault-dir)))
         (staging-dir (expand-file-name
                       (format "%svault-migrate-%d-%s"
                               leff-vault--temp-prefix
                               (emacs-pid)
                               (leff-vault--random-hex 8))
                       parent-dir))
         (backup-dir (expand-file-name
                      (format "%svault-backup-%d-%s"
                              leff-vault--temp-prefix
                              (emacs-pid)
                              (leff-vault--random-hex 8))
                      parent-dir))
         (staging-cfg (plist-put (copy-sequence target-cfg) :dir staging-dir))
         (old-pass nil)
         (new-pass nil)
         (old-kf-bytes nil)
         (new-kf-bytes nil)
         (old-mk nil)
         (records nil)
         (moved-old nil)
         (moved-staging nil))
    (unwind-protect
        (progn
          ;; Phase 1: Validate keyfiles and acquire old/new credentials.
          (when (plist-get old-cfg :encrypt-p)
            (setq old-kf-bytes (leff-vault--read-keyfile-bytes
                                (plist-get old-cfg :keyfile-path))))
          (when (plist-get target-cfg :encrypt-p)
            (setq new-kf-bytes (leff-vault--read-keyfile-bytes
                                (plist-get target-cfg :keyfile-path))))

          ;; Acquire current passphrase if existing vault needs decryption.
          (when (and (plist-get old-cfg :encrypt-p)
                     (file-directory-p vault-dir)
                     (not (leff-vault--directory-empty-p vault-dir)))
            (cond
             ((plist-member new-config :old-passphrase)
              (setq old-pass (leff-vault--utf8-to-unibyte
                              (plist-get new-config :old-passphrase))))
             (leff-vault--action-passphrase
              (setq old-pass (copy-sequence leff-vault--action-passphrase)))
             ((and (leff-sec-should-cache-key-p) leff-vault--cached-passphrase)
              (setq old-pass (copy-sequence leff-vault--cached-passphrase)))
             (t
              (let ((entered (leff-sec-read-password
                              (leff-t 'vault-passphrase-prompt))))
                (unwind-protect
                    (setq old-pass (leff-vault--utf8-to-unibyte entered))
                  (leff-sec-wipe-string entered))))))

          ;; Determine target passphrase if target vault is encrypted.
          (when (plist-get target-cfg :encrypt-p)
            (cond
             ((plist-member new-config :new-passphrase)
              (setq new-pass (leff-vault--utf8-to-unibyte
                              (plist-get new-config :new-passphrase))))
             ((plist-member new-config :passphrase)
              (setq new-pass (leff-vault--utf8-to-unibyte
                              (plist-get new-config :passphrase))))
             ((and (not (plist-get new-config :change-passphrase)) old-pass)
              (setq new-pass (copy-sequence old-pass)))
             ((and (not (plist-get new-config :change-passphrase))
                   (plist-get old-cfg :encrypt-p)
                   leff-vault--action-passphrase)
              (setq new-pass (copy-sequence leff-vault--action-passphrase)))
             ((and (not (plist-get new-config :change-passphrase))
                   (plist-get old-cfg :encrypt-p)
                   (leff-sec-should-cache-key-p)
                   leff-vault--cached-passphrase)
              (setq new-pass (copy-sequence leff-vault--cached-passphrase)))
             (t
              (let ((entered (leff-sec-read-password
                              (leff-t 'vault-new-passphrase-prompt) t)))
                (unwind-protect
                    (setq new-pass (leff-vault--utf8-to-unibyte entered))
                  (leff-sec-wipe-string entered))))))

          ;; Phase 2: Read and authenticate all files from existing vault.
          (leff-vault--clear-manifest-cache)
          (leff-vault--clear-master-key-cache)
          (when (and (plist-get old-cfg :encrypt-p)
                     (file-regular-p (leff-vault--key-file-path vault-dir)))
            (setq old-mk (leff-vault--acquire-master-key
                          old-cfg old-pass old-kf-bytes nil nil)))
          (setq records (leff-vault--read-all-for-migration
                         old-cfg old-pass old-kf-bytes old-mk))

          ;; Phase 3: Write migrated vault into isolated staging directory.
          (leff-vault--ensure-directory parent-dir)
          (leff-vault--ensure-directory staging-dir)
          (leff-vault--populate-staging-dir
           staging-cfg records new-pass new-kf-bytes)

          ;; Phase 4: Full independent verification BEFORE touching originals.
          (leff-vault--verify-staging-dir
           staging-cfg records new-pass new-kf-bytes)

          ;; Phase 5: Atomic swap with automatic rollback on any error.
          (condition-case err
              (progn
                (when (file-exists-p vault-dir)
                  (rename-file vault-dir backup-dir)
                  (setq moved-old t))
                (rename-file staging-dir vault-dir)
                (setq moved-staging t)
                ;; Commit live configuration and session cache state.
                (leff-vault--apply-live-config target-cfg)
                (leff-vault--clear-manifest-cache)
                (leff-vault--clear-master-key-cache)
                (when leff-vault--cached-passphrase
                  (setq leff-vault--cached-passphrase
                        (leff-sec-wipe-string leff-vault--cached-passphrase)))
                (when (and (plist-get target-cfg :encrypt-p)
                           new-pass
                           (leff-sec-should-cache-key-p))
                  (setq leff-vault--cached-passphrase (copy-sequence new-pass))
                  (leff-sec-arm-lock-timer)))
            (error
             ;; Roll back directory swap and restore old settings.
             (condition-case nil
                 (progn
                   (when (and moved-staging (file-exists-p vault-dir))
                     (if (not (file-exists-p staging-dir))
                         (rename-file vault-dir staging-dir)
                       (delete-directory vault-dir t)))
                   (when (and moved-old
                              (file-exists-p backup-dir)
                              (not (file-exists-p vault-dir)))
                     (rename-file backup-dir vault-dir)))
               (error nil))
             (leff-vault--apply-live-config old-cfg)
             (leff-vault--clear-manifest-cache)
             (leff-vault--clear-master-key-cache)
             (signal 'leff-vault-migration-error
                     (list (leff-t 'vault-migration-failed
                                   (error-message-string err))))))

          ;; Best-effort cleanup of backup directory after atomic commit.
          (when (and moved-old (file-exists-p backup-dir))
            (condition-case nil
                (delete-directory backup-dir t)
              (error nil)))

          (leff-vault--publish-config-changes old-cfg target-cfg)
          (message "%s" (leff-t 'vault-migration-complete (length records)))
          (list :migrated-files (length records)
                :encrypt-p (plist-get target-cfg :encrypt-p)
                :obfuscate-names-p (plist-get target-cfg :obfuscate-names-p)
                :hash (plist-get target-cfg :hash)
                :ciphers (copy-sequence (plist-get target-cfg :ciphers))
                :kdf-iterations (plist-get target-cfg :kdf-iterations)
                :keyfile-path (plist-get target-cfg :keyfile-path)))
      ;; Cleanup: always wipe secrets, plaintext buffers, and leftover staging dir.
      (leff-sec-wipe-string old-pass)
      (leff-sec-wipe-string new-pass)
      (leff-sec-wipe-string old-kf-bytes)
      (leff-sec-wipe-string new-kf-bytes)
      (leff-sec-wipe-string old-mk)
      (dolist (rec records)
        (leff-sec-wipe-string (cdr rec)))
      (when (and (not moved-staging) (file-exists-p staging-dir))
        (condition-case nil
            (delete-directory staging-dir t)
          (error nil))))))

(provide 'leff-vault)

;;; leff-vault.el ends here
