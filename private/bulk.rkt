#lang racket/base
;; Bulk jobs: create, follow, start, cancel, and the results as bytes, in pieces, or into a file.
(require file/sha1
         json
         racket/port
         racket/random
         racket/string
         "client.rkt"
         "errors.rkt"
         "part-file.rkt"
         "transport.rkt"
         "vocabulary.rkt")
(provide bulk-create bulk-get bulk-start bulk-cancel bulk-wait bulk-results bulk-results-for-each bulk-download)

(define (check-job-id job-id)
  (unless (and (string? job-id) (regexp-match? #px"^job_[0-9A-Za-z]{22}$" job-id))
    (raise (new-api-error 'invalid-request-error 0 "invalid_request"
                          "Not a bulk job id (expected job_ followed by 22 letters and digits)."))))

(define (file-bytes file)
  (cond [(bytes? file) file]
        [(string? file) (string->bytes/utf-8 file)]
        [(path? file) (call-with-input-file file port->bytes)]
        [(input-port? file) (port->bytes file)]
        [else (check 'bulk-create #f "#:file must be a path, bytes, a string with the content, or an input port.")]))

;; The caller's Idempotency-Key, checked (a line break would add a header), or a random one for one call.
(define (list-key given)
  (cond [given
         (check 'bulk-create (and (string? given) (regexp-match? #px"^[!-~]{1,255}$" given))
                "The idempotency key must be 1 to 255 visible ASCII characters without spaces.")
         given]
        [else (bytes->hex-string (crypto-random-bytes 16))]))

;; Creates a job, which is analyzed first; the job. Exactly one of:
;;   emails: a list of addresses, up to 100,000
;;   file: up to 100 MB: a path (string->path "list.csv"), or the content as bytes, a string or an input port
;; content-type: "text/csv", or "text/plain" with one address per line. column: the header or the number, from 1, of the
;; column with the addresses. start? #f: the job waits in ready until you start it. idempotency-key: your own key for this
;; list, the same each time you send the same list; without it each call makes a random one, which protects only that
;; call's own retries. A call that still ends in a connection-error may have created the job: call it again with your own
;; key, or look under Bulk lists in the dashboard first.
(define (bulk-create c #:emails [emails #f] #:file [file #f] #:content-type [content-type "text/csv"]
                     #:column [column #f] #:has-header? [has-header? unset] #:start? [start? unset]
                     #:webhook-endpoint-id [webhook-endpoint-id #f] #:idempotency-key [idempotency-key #f]
                     #:request-timeout [request-timeout #f])
  (check 'bulk-create (if emails (not file) file) "Pass exactly one of #:emails and #:file.")
  (check 'bulk-create (member content-type '("text/csv" "text/plain")) "The content type must be text/csv or text/plain.")
  (check 'bulk-create (or (not emails) (and (list? emails) (andmap string? emails)))
         "The emails must be a list of strings.")
  (check 'bulk-create (or (not column) (string? column) (exact-integer? column)) "The column must be a name or a number.")
  (define key (list-key idempotency-key))
  (call-json c "POST"
             (string-append "/v1/bulk" (query-string (list "column" (or column unset))
                                                     (list "has_header" (yes-or-no has-header?))
                                                     (list "start" (yes-or-no start?))
                                                     (list "webhook_endpoint_id" (or webhook-endpoint-id unset))))
             #:body (if emails (jsexpr->bytes (hasheq 'emails emails) #:null 'null) (file-bytes file))
             #:content-type (if emails "application/json" content-type)
             #:transfer? (and file #t)
             #:key key
             #:request-timeout request-timeout))

(define (yes-or-no value) (if (eq? value unset) unset (and value #t)))

(define (call-job c method job-id suffix request-timeout)
  (check-job-id job-id)
  (call-json c method (string-append "/v1/bulk/" job-id suffix) #:request-timeout request-timeout))

;; The job as it is now.
(define (bulk-get c job-id #:request-timeout [request-timeout #f]) (call-job c "GET" job-id "" request-timeout))

;; Starts a job that is ready; its credits are held now.
(define (bulk-start c job-id #:request-timeout [request-timeout #f]) (call-job c "POST" job-id "/start" request-timeout))

;; Cancels a job; the credits it held and did not use are free again.
(define (bulk-cancel c job-id #:request-timeout [request-timeout #f]) (call-job c "DELETE" job-id "" request-timeout))

;; Looks at a job until it has ended, or is ready with an error_code: it could not start and will not go on by itself; the
;; job. A job created with #:start? #f stays ready: start it first.
;;   interval: seconds between two looks, 1 at least. timeout: seconds, after which a connection-error is raised; none
;;   unless you set it. on-progress: called with the job at every look
(define (bulk-wait c job-id #:interval [interval 5] #:timeout [timeout #f] #:on-progress [on-progress void]
                   #:request-timeout [request-timeout #f])
  (check-job-id job-id)
  (check 'bulk-wait (or (not timeout) (positive-seconds? timeout)) "The timeout must be a positive number of seconds.")
  (check 'bulk-wait (or (not interval) (and (real? interval) (< interval 1e9))) "The interval must be a number of seconds.")
  (define (now) ((current-monotonic-seconds)))
  (define pause (max 1 (or interval 5)))
  (define end (and timeout (+ (now) timeout)))
  (let loop ()
    (define job (bulk-get c job-id #:request-timeout request-timeout))
    (define status (hash-ref job 'status #f))
    (on-progress job)
    (cond [(or (member status terminal-bulk-job-statuses)
               (and (equal? status "ready") (not (member (hash-ref job 'error_code 'null) '(null "")))))
           job]
          [(and end (> (+ (now) pause) end))
           (raise (new-api-error 'connection-error 0 "timeout" (format "Bulk job ~a is still ~a." job-id
                                        ;; only a status of ours: the answer could quote the key
                                        (if (member status bulk-job-statuses) status "in an unknown state"))))]
          [else ((current-pause) pause) (loop)])))

;;; results

;; The value of the filter parameter: "all", one status, or a list of them.
(define (filter-text who filter)
  (define words (if (list? filter) filter (list filter)))
  (check who (or (equal? filter "all") (and (pair? words) (andmap status-word? words)))
         "The filter must be \"all\", one status or a list of statuses.")
  (string-join words ","))

;; What came in place of a CSV file. The header is a stranger's text, so only three types are named.
(define (type-name type)
  (cond [(string=? type "") "no content type"]
        [(member type '("text/html" "text/plain" "application/json")) type]
        [else "another type"]))

(define (media-type answer)
  (define value (or (header (response-headers answer) "Content-Type") ""))
  (string-downcase (string-trim (car (regexp-match #rx"^[^;]*" value)))))

;; The open exchange of a results call. Nothing of the body is read before the answer is known to be the file: a
;; company's proxy or a hotel's sign-in page answers 200 too.
(define (open-results who c job-id filter columns escape-formulas? range request-timeout #:whole-too? [whole-too? #f])
  (check-job-id job-id)
  (check who (or (eq? columns unset) (member columns '("original" "email_only")))
         "The columns must be \"original\" or \"email_only\".")
  (check who (or (not range) (and (string? range) (regexp-match? #px"^[!-~]+$" range)))
         "The range must be a text such as bytes=0-1048575.")
  (define path
    (string-append "/v1/bulk/" job-id "/results"
                   (query-string (list "filter" (if (eq? filter unset) unset (filter-text who filter)))
                                 (list "columns" columns)
                                 (list "escape_formulas" (yes-or-no escape-formulas?)))))
  (define (accept x)
    (define answer (exchange-response x))
    (define status (response-status answer))
    (define type (media-type answer))
    (unless (string=? type "text/csv")
      (raise (unexpected x (format "The API answered with something other than CSV (HTTP ~a, ~a)."
                                   status (type-name type)))))
    (when (and range (not whole-too?) (not (= status 206)))
      (raise (new-api-error 'invalid-request-error status "invalid_request"
                            (string-append "This download cannot be fetched in parts: use #:filter \"all\" (or valid, "
                                           "invalid or unknown alone with #:escape-formulas? #f) and #:columns "
                                           "\"original\" with a range.")
                            #:request-id (header (response-headers answer) "X-Request-Id"))))
    x)
  (call-api c "GET" path accept #:accept "text/csv" #:range range #:transfer? #t #:request-timeout request-timeout
            #:leave-open? #t))

;; Calls `use` with each piece of the body (a buffer and the number of its bytes) and ends the exchange, whatever happens.
(define (each-piece x use)
  (define buffer (make-bytes 65536))
  (dynamic-wind
   void
   (lambda ()
     (let loop ()
       (define n (read-some x buffer))
       (unless (eof-object? n)
         (use buffer n)
         (loop))))
   (lambda () (exchange-stop x))))

;; Calls `use` with the bytes of the results, a CSV file (UTF-8), piece by piece as they arrive. A piece ends anywhere, in
;; the middle of a line too. A failure in between is raised, never taken for the end.
;;   filter: "all", one status, or a list of statuses. columns: "original" or "email_only". escape-formulas? #f: cells
;;   that a spreadsheet would run as a formula stay as they are. range: a part of the file, such as "bytes=0-1048575"
(define (bulk-results-for-each c job-id use #:filter [filter unset] #:columns [columns unset]
                               #:escape-formulas? [escape-formulas? unset] #:range [range #f]
                               #:request-timeout [request-timeout #f])
  (check 'bulk-results-for-each (and (procedure? use) (procedure-arity-includes? use 1))
         "The third argument must be a procedure that takes bytes.")
  (define x (open-results 'bulk-results-for-each c job-id filter columns escape-formulas? range request-timeout))
  (each-piece x (lambda (buffer n) (use (subbytes buffer 0 n)))))

;; The results as bytes, all in memory, with the options of bulk-results-for-each. For a large list use that one or
;; bulk-download.
(define (bulk-results c job-id #:filter [filter unset] #:columns [columns unset]
                      #:escape-formulas? [escape-formulas? unset] #:range [range #f]
                      #:request-timeout [request-timeout #f])
  (define x (open-results 'bulk-results c job-id filter columns escape-formulas? range request-timeout))
  (define all (open-output-bytes))
  (each-piece x (lambda (buffer n) (write-bytes buffer all 0 n)))
  (get-output-bytes all))

;; Writes the results into the file `path` without holding them in memory, and gives its size in bytes. The options are
;; those of bulk-results-for-each, without a range.
;;
;; The bytes go into <path>.<job id>.<options>.part and are moved onto the path when they are complete: a file already
;; there is replaced only then, and a call that fails leaves it as it was. A link at the path is followed. The next call
;; goes on with what the part file holds, where the API serves a part of this file; resume? #f starts over.
;;
;; On Windows every call starts over, in a new <path>.<job id>.<options>.<random>.part that it deletes when it fails. A
;; link at the path is refused before any request.
(define (bulk-download c job-id path #:filter [filter unset] #:columns [columns unset]
                       #:escape-formulas? [escape-formulas? unset] #:resume? [resume? #t]
                       #:request-timeout [request-timeout #f])
  (define who 'bulk-download)
  (check-job-id job-id)
  (check who (path-string? path) "The path must be a path or a string.")
  (define words (if (eq? filter unset) "all" (filter-text who filter)))
  (define raw? (and (not (eq? escape-formulas? unset)) (not escape-formulas?)))
  (define original? (or (eq? columns unset) (equal? columns "original")))
  (define shape (string-append (string-replace words "," "+") "-" (if original? "original" "email_only") "-"
                               (if raw? "raw" "escaped")))
  ;; the files that the API serves in parts; on Windows no part file is kept (part-file.rkt)
  (define resumable?
    (and (not windows?) original? (or (string=? words "all") (and raw? (member words '("valid" "invalid" "unknown")) #t))))
  (define target (settle path))
  (define part (part-path target job-id shape))
  (define before (if (and resume? resumable?) (continuable part) (begin (check-part part) #f)))
  (define size (if before (hash-ref before 'size) 0))
  (define opened
    (with-handlers ([(lambda (e) (and before (range-error? e))) values])
      (open-results who c job-id filter columns escape-formulas? (and before (format "bytes=~a-" size))
                    request-timeout #:whole-too? #t)))
  (cond [windows? ; no part was asked for; whatever stops the call, a break too, the part file goes
         (with-handlers ([(lambda (e) #t) (lambda (e) (delete-part part) (raise e))])
           (write-part opened part before resumable?)
           (move-part part target))]
        [(not (range-error? opened))
         (write-part opened part before resumable?)
         (move-part part target)]
        ;; nothing is missing: an earlier call ended just before its move
        [(equal? (range-error-content-range opened) (format "bytes */~a" size))
         (part-size part (cons (hash-ref before 'device-id) (hash-ref before 'inode)))
         (move-part part target)]
        ;; longer than the file it should be the beginning of
        [else (delete-part part) (raise opened)]))

(define (write-part x part before resumable?)
  (define answer (exchange-response x))
  (define continued? (and before (= (response-status answer) 206)))
  (define (mismatch) (raise (unexpected x "The partial download does not match the result file.")))
  (define done? #f)
  (define out #f)
  (dynamic-wind
   void
   (lambda ()
     (define total
       (and continued?
            (let ([m (regexp-match #px"^bytes ([0-9]+)-([0-9]+)/([0-9]+)$"
                                   (or (header (response-headers answer) "Content-Range") ""))])
              (unless m (mismatch))
              (define-values (first last all) (apply values (map string->number (cdr m))))
              (unless (and (= first (hash-ref before 'size)) (<= first last) (< last all)) (mismatch))
              all)))
     (define-values (port written) (if continued? (open-kept-part part before) (open-new-part part)))
     (set! out port)
     (each-piece x (lambda (buffer n) (write-bytes buffer port 0 n)))
     (close-output-port port)
     (define size (part-size part written))
     (when (and total (not (= size total))) (mismatch))
     (set! done? #t))
   (lambda ()
     (exchange-stop x)
     (unless done?
       ;; what has arrived stays for the next call, where that call can go on with it
       (when out
         (with-handlers ([exn:fail? void]) (close-output-port out))
         (unless resumable? (delete-part part)))))))
