#lang racket/base
;; What a call raises: one family for every failed call; a wrong argument is Racket's own exn:fail:contract, without the
;; value it was given (that could be the key or an address).
(provide (except-out (all-defined-out) define-kinds))

;; message: for people, it may change; branch on the kind or the code. request-id: a string or #f. retry-after: whole
;; seconds, when the answer said how long to wait, or #f.
(struct api-error exn:fail (kind status code message request-id retry-after))
;; the answer 416, with its Content-Range (bulk.rkt)
(struct range-error api-error (content-range))

(define (describe kind status code message request-id)
  (format "~a (status ~a, code ~a~a): ~a"
          kind status code (if request-id (string-append ", request id " request-id) "") message))

(define (new-api-error kind status code message #:request-id [id #f] #:retry-after [after #f]
                       #:content-range [content-range #f])
  (define text (describe kind status code message id))
  (define marks (current-continuation-marks))
  (if (= status 416)
      (range-error text marks kind status code message id after content-range)
      (api-error text marks kind status code message id after)))

(define-syntax-rule (define-kinds [predicate kind] ...)
  (begin (define (predicate e) (and (api-error? e) (eq? (api-error-kind e) 'kind))) ...))

(define-kinds
  [invalid-request-error? invalid-request-error]           ; 400, 411, 413 and other 4xx; status 0: a malformed job id
  [authentication-error? authentication-error]             ; 401
  [insufficient-credits-error? insufficient-credits-error] ; 402, nothing was charged
  [permission-denied-error? permission-denied-error]       ; 403
  [not-found-error? not-found-error]                       ; 404
  [conflict-error? conflict-error]                         ; 409
  [rate-limit-error? rate-limit-error]                     ; 429
  [service-unavailable-error? service-unavailable-error]   ; 503
  [server-error? server-error]                             ; 500, other 5xx, a redirect (never followed)
  [connection-error? connection-error])                    ; no answer: code connection_error or timeout

(define (kind-of-status status)
  (case status
    [(401) 'authentication-error]
    [(402) 'insufficient-credits-error]
    [(403) 'permission-denied-error]
    [(404) 'not-found-error]
    [(409) 'conflict-error]
    [(429) 'rate-limit-error]
    [(503) 'service-unavailable-error]
    [else (if (<= 400 status 499) 'invalid-request-error 'server-error)]))

(define (connection-failure timeout?)
  (if timeout?
      (new-api-error 'connection-error 0 "timeout" "The request timed out.")
      (new-api-error 'connection-error 0 "connection_error" "The API could not be reached.")))

(struct webhook-verification-error exn:fail ())

(define (check who ok? message)
  (unless ok?
    (raise (exn:fail:contract (format "~a: ~a" who message) (current-continuation-marks)))))

(define (raise-file-error message path)
  (raise (exn:fail:filesystem (format "~a: ~a" message path) (current-continuation-marks))))
