# Changelog

All notable changes to the Racket SDK (`email-validation-sdk`). The format follows [Keep a
Changelog](https://keepachangelog.com/en/1.1.0/) and the SDK uses [Semantic Versioning](https://semver.org/): a new
vocabulary value, option or operation is a minor release; a removed or renamed public symbol is a major one. Racket
writes versions without a last `.0`, so `info.rkt` says 1.0 for 1.0.0.

## [1.0.4] - 2027-01-02

### Changed

- README: the usage example asked for days in October 2026, which the API refuses once they are more than 90 days ago. It
  takes the last 90 days now. And it says that only on macOS and Linux a new downloaded file is readable only by you. Only
  the version number changes in the code. Please update to 1.0.4.

## [1.0.3] - 2027-01-01

### Fixed

- On Windows, `bulk-download` with 1.0.1 and 1.0.2 marked each file it wrote as read-only, so a second download to the same
  path failed with "Access is denied". A new file is no longer read-only, and a read-only file at the path is replaced. When
  the download fails, that file stays as it was. Nothing changes on macOS and Linux. Please update to 1.0.3.

## [1.0.2] - 2026-12-31

### Security

- Security fixes. Please update to 1.0.2.

## [1.0.1] - 2026-12-30

### Fixed

- On Windows, every `bulk-download` of 1.0.0 failed after the last byte with "The partial download was changed by another
  program". There each call now writes a new file of its own, moves it onto the path when it is complete and deletes it
  when the call fails. A partial file is never continued on Windows, so a download cut short starts over. A symbolic link
  at the path is refused, and the file gets the folder's permissions, also while it is being written. Nothing changes on
  macOS and Linux.
- The `.part` files that 1.0.0 left beside the path on Windows are not used any more and can be deleted. They hold
  result rows.
- The tests for Windows ran on Windows 11 with Racket 9.4. Two cases ran only on Linux, with the answers of Windows: a file
  kept in the cloud, as by OneDrive, and a link put in the partial file's place.

## [1.0.0]

The first version. For Racket 9.3 or later, on the `base` package alone.

### Added

- `make-client`, `validate`, `credits`, `usage` and `status`.
- `bulk-create` from a list or a file, `bulk-get`, `bulk-start`, `bulk-cancel`, `bulk-wait`, `bulk-results`,
  `bulk-results-for-each` and `bulk-download`, which goes on with a download that broke off.
- `api-error?` and a predicate for each kind of failure.
- `verify-webhook` and `sign-webhook` (the Standard Webhooks scheme).
- The API's words as lists: `statuses`, `reasons`, `actions` and more.
- The server's certificate and host name are always checked, and redirects are never followed.
- `#:region` takes `us` or `eu`; a blank or any other text is refused.
- `bulk-create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list sent again after a lost
  answer makes one job and is charged once. It is retried after a network failure or a timeout, and after a `409` with
  `Retry-After` (the first upload is still being stored). `#:idempotency-key` sets your own key, for a program that may
  run twice.
- A `429` or `503` that is not our own answer, such as a proxy's page, never sends a check, a start or a cancel again.
- A transport is a procedure, so you can bring your own HTTP client.
