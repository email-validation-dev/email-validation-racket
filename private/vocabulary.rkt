#lang racket/base
;; The words of the API. In results every word is a string, so one that the API adds later reaches you as it is.
(provide (except-out (all-defined-out) reason-actions list-with))

;; the version of this SDK, sent in the User-Agent header
(define sdk-version "1.0.2")
(define default-base-url "https://api.email-validation.org")
;; EU data residency: the same API, validated and stored in the EU
(define eu-base-url "https://api-eu.email-validation.org")
(define sandbox-domain "sandbox.email-validation.org")
;; seconds a delivery's timestamp may be from now
(define default-webhook-tolerance 300)

(define statuses '("valid" "invalid" "catch_all" "unknown" "disposable"))

;; each status with its reasons
(define reasons-by-status
  '(("valid" "accepted" "alias" "normalized" "low_engagement" "high_engagement" "trusted_catch_all" "ai_agent"
             "role_account" "abuse_linked" "suppressed" "trap_pattern" "spamtrap" "complainer")
    ("invalid" "no_mailbox" "no_inbound_mail" "invalid_syntax" "likely_typo" "no_dns" "mailbox_full" "unroutable"
             "unspecified")
    ("catch_all" "catch_all" "role_catch_all" "forwarding_domain")
    ("unknown" "server_unavailable" "temporary_error" "greylisted" "anti_spam_block" "timeout" "internal_error")
    ("disposable" "disposable")))

;; every reason, the ones of unknown last
(define reasons
  '("accepted" "alias" "normalized" "low_engagement" "high_engagement" "trusted_catch_all" "ai_agent" "role_account"
    "abuse_linked" "suppressed" "trap_pattern" "spamtrap" "complainer" "no_mailbox" "no_inbound_mail"
    "invalid_syntax" "likely_typo" "no_dns" "mailbox_full" "unroutable" "unspecified" "catch_all" "role_catch_all"
    "forwarding_domain" "disposable" "server_unavailable" "temporary_error" "greylisted" "anti_spam_block" "timeout"
    "internal_error"))

;; what to do with an address
(define actions '("send" "send_with_caution" "remove" "retry_later"))

(define reason-actions
  '(("send" "accepted" "alias" "normalized" "high_engagement" "trusted_catch_all")
    ("send_with_caution" "low_engagement" "ai_agent" "role_account" "catch_all" "role_catch_all" "forwarding_domain")
    ("remove" "abuse_linked" "suppressed" "trap_pattern" "spamtrap" "complainer" "no_mailbox" "no_inbound_mail"
              "invalid_syntax" "likely_typo" "no_dns" "mailbox_full" "unroutable" "unspecified" "disposable")
    ("retry_later" "server_unavailable" "temporary_error" "greylisted" "anti_spam_block" "timeout" "internal_error")))

(define smtp-providers
  '("google" "microsoft" "yahoo" "apple" "zoho" "proton" "fastmail" "gmx" "yandex" "mailru" "amazon" "mimecast"
    "proofpoint" "barracuda" "other"))

(define bulk-job-statuses
  '("analyzing" "ready" "queued" "running" "cancelling" "finalizing" "completed" "failed" "cancelled" "expired"))

;; a job in one of these never changes again
(define terminal-bulk-job-statuses '("completed" "failed" "cancelled" "expired"))

;; why a job failed, or waits in ready
(define bulk-job-error-codes
  '("invalid_csv" "too_many_rows" "empty_file" "email_column_not_found" "upload_missing" "pipeline_mismatch"
    "missing_results" "internal_error" "insufficient_credits" "upstream_capacity" "account_suspended" "billing_hold"
    "invalid_key" "forbidden_scope" "key_daily_cap" "upload_expired"))

(define error-codes
  '("invalid_request" "unauthorized" "insufficient_credits" "forbidden" "forbidden_origin" "not_found" "conflict"
    "length_required" "payload_too_large" "rate_limited" "abuse_throttled" "key_daily_cap" "internal_error"
    "service_unavailable" "upstream_capacity"))

;; the SDK's own codes
(define client-error-codes '("connection_error" "timeout" "unexpected_response"))

(define webhook-events '("bulk.completed" "bulk.failed" "credits.low" "credits.expiring" "webhook.test"))

(define (status-word? word) (and (member word statuses) #t))
(define (reason-word? word) (and (member word reasons) #t))

(define (list-with reason lists)
  (for/first ([entry (in-list lists)] #:when (member reason (cdr entry))) (car entry)))

;; the status a reason belongs to, and its action; #f for a reason this version does not know
(define (reason-status reason) (list-with reason reasons-by-status))
(define (reason-action reason) (list-with reason reason-actions))

;; the free test address that answers this reason
(define (sandbox-address reason) (string-append reason "@" sandbox-domain))
