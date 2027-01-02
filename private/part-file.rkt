#lang racket/base
;; The files of a download: the bytes go into a file of the SDK's own beside the path,
;; whose name holds the job and the options, and only a whole file is moved onto the path.
(require ffi/unsafe
         (only-in file/sha1 bytes->hex-string)
         (only-in racket/random crypto-random-bytes)
         "errors.rkt")
(provide windows? settle part-path check-part continuable open-new-part open-kept-part part-size delete-part move-part)

;; On Windows an open file and its name do not give the same device, so a part file cannot be checked to be the very file
;; that was opened. There every call writes a new one under a name that nobody can guess, never goes on with one, and
;; deletes its own when it fails; a link at the path is refused.
(define windows? (eq? (system-type 'os) 'windows))

;; What the system says of a file; of a link itself with link?, but on Windows always of what the link leads to. #f when
;; there is none.
(define (stat path link?)
  (with-handlers ([exn:fail:filesystem? (lambda (e) #f)])
    (file-or-directory-stat path link?)))

(define (regular? found) (= (bitwise-and (hash-ref found 'mode) #o170000) #o100000))
(define (identity found) (cons (hash-ref found 'device-id) (hash-ref found 'inode)))

;; The user this program acts as; #f on Windows, where no kept file is continued.
(define user
  (and (not windows?)
       (let ([geteuid (get-ffi-obj "geteuid" #f (_fun -> _uint) (lambda () #f))])
         (and geteuid (geteuid)))))

;; Whether a complete path is a link, on Windows. There link-exists? also says yes to a file that is kept in the cloud, as
;; by OneDrive: resolve-path gives that one's own path back, as for any file, but the target of a link.
(define (windows-link? path)
  (and (link-exists? path) (not (equal? (resolve-path path) (cleanse-path path)))))

;; The file a path stands for, a link followed to its end, so that the move replaces the link's target and never the
;; link; on Windows a link is refused. Raises Racket's file error for a link that leads nowhere and for anything but a
;; regular file.
(define (settle path)
  (define given (path->complete-path path))
  (when (and windows? (windows-link? given))
    (raise-file-error "The download path is a link, which is not followed on Windows" given))
  (define target
    (let loop ([path given] [left 40])
      (cond [(or windows? (not (link-exists? path))) path]
            [(zero? left) (raise-file-error "The download path is a link that never ends" given)]
            [else
             (define-values (folder name directory?) (split-path path))
             (define to (resolve-path path))
             (loop (if (complete-path? to) to (build-path folder to)) (sub1 left))])))
  (define found (stat target #f))
  (when (and (not found) (link-exists? given))
    (raise-file-error "The download path is a link that leads nowhere" given))
  (when (and found (not (regular? found)))
    (raise-file-error "The download path is not a regular file" given))
  target)

(define (part-path target job-id shape)
  (define own (if windows? (string-append "." (bytes->hex-string (crypto-random-bytes 16))) ""))
  (bytes->path (bytes-append (path->bytes target) (string->bytes/utf-8 (string-append "." job-id "." shape own ".part")))))

;; Raises the file error for a link, a folder or anything else but a regular file under the part file's name.
(define (check-part part)
  (define found (stat part #t))
  (when (if found (not (regular? found)) (link-exists? part))
    (raise-file-error "The partial download is not a regular file" part))
  found)

;; What the system says of a part file that may be continued: one of this user, with one name and some bytes; else #f.
(define (continuable part)
  (define found (check-part part))
  (and found user
       (= (hash-ref found 'user-id) user)
       (= (hash-ref found 'hardlink-count) 1)
       (positive? (hash-ref found 'size))
       found))

;; Both give the port to write to and the identity of its file.
(define (open-new-part part)
  (when (or (link-exists? part) (file-exists? part)) (delete-file part))
  ;; 'error: made by this call alone, never opened through a link. Windows knows only the bit #o2 of the permissions: a file
  ;; made without it is read-only there, and nothing can be moved onto it later
  (define out (open-output-file part #:exists 'error #:permissions (if windows? #o666 #o600)))
  (values out (identity (port-file-stat out))))

(define (open-kept-part part before)
  (define out (open-output-file part #:exists 'update))
  (define found (port-file-stat out))
  ;; the very file looked at before the request, not one that was put in its place since
  (unless (and (regular? found)
               (equal? (identity found) (identity before))
               (= (hash-ref found 'hardlink-count) 1)
               (= (hash-ref found 'size) (hash-ref before 'size)))
    (close-output-port out)
    (raise-file-error "The partial download was changed by another program" part))
  (file-position out eof)
  (unless (= (bitwise-and (hash-ref found 'mode) #o777) #o600)
    (file-or-directory-permissions part #o600))
  (values out (identity found)))

;; The size of the finished part file, which must still be the file that was written (on Windows: a file, not a link).
(define (part-size part written)
  (define found (stat part #t))
  (unless (and found (regular? found)
               (if windows?
                   (not (windows-link? part))
                   (and (equal? (identity found) written) (= (hash-ref found 'hardlink-count) 1))))
    (raise-file-error "The partial download was changed by another program" part))
  (hash-ref found 'size))

(define (delete-part part)
  (with-handlers ([exn:fail:filesystem? void]) (delete-file part)))

;; Moves the part file onto the path in one step, with the permissions of a file already there, else for this user alone;
;; the file's size. On Windows the file gets the folder's permissions, and a read-only file is replaced too: 1.0.1 and 1.0.2
;; left every download read-only. It stays read-only when the move fails.
(define (move-part part target)
  (define there (stat target #t))
  (unless windows?
    (file-or-directory-permissions part (if there (bitwise-and (hash-ref there 'mode) #o777) #o600)))
  (define read-only?
    (and windows? there (regular? there) (zero? (bitwise-and (hash-ref there 'mode) #o200))))
  ;; the two numbers that Racket takes for a file on Windows: one that may be written, and a read-only one
  (when read-only? (file-or-directory-permissions target #o777))
  (with-handlers ([(lambda (e) read-only?)
                   (lambda (e)
                     (with-handlers ([exn:fail:filesystem? void]) (file-or-directory-permissions target #o555))
                     (raise e))])
    (rename-file-or-directory part target #t))
  (file-size target))
