#lang racket/base
;; The email-validation.org API. The names are short, so give them a prefix:
;;   (require (prefix-in ev: email-validation))
(require "private/bulk.rkt"
         "private/client.rkt"
         "private/errors.rkt"
         "private/transport.rkt"
         "private/vocabulary.rkt"
         "private/webhooks.rkt")

(provide
 ;; the client and the calls without a job
 make-client client? validate credits usage status
 ;; bulk jobs
 bulk-create bulk-get bulk-start bulk-cancel bulk-wait bulk-results bulk-results-for-each bulk-download
 ;; what a failed call raises
 api-error? api-error-kind api-error-status api-error-code api-error-message api-error-request-id
 api-error-retry-after
 invalid-request-error? authentication-error? insufficient-credits-error? permission-denied-error?
 not-found-error? conflict-error? rate-limit-error? service-unavailable-error? server-error? connection-error?
 ;; webhooks
 verify-webhook sign-webhook webhook-verification-error?
 ;; a transport of your own
 request? request-method request-url request-headers request-body request-timeout request-transfer? request-drain
 request-progress! make-response raise-transport-failure
 ;; the words of the API
 (all-from-out "private/vocabulary.rkt"))
