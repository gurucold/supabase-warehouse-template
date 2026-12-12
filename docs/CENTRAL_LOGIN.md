# Central login: the facility side

The association runs a central identity service that proves who a person is.
The app gets from it a short-lived signed token for **one** facility and hands
it to that facility. This document is the facility half of that contract: how
this backend checks the token and what it answers.

The overall design, the app screens and the open questions are in the app
repository's
[docs/CENTRAL_LOGIN.md](https://github.com/gurucold/rn-warehouse-template/blob/main/docs/CENTRAL_LOGIN.md).

Central login is **off** until the operator configures the association's
issuer (see [Operator settings](#operator-settings)). Local SMS sign-in
(`functions/operator-otp`) is unchanged and keeps working, for the first
administrator and for installations that are not members.

## What the facility relies on the central service for

A facility that turns central login on trusts the central service for one
statement: **this phone number belongs to this central account** (`sub`).

It relies on that statement in three places:

- **A new access request.** A person this facility has never seen becomes a
  pending request under the name and number the token carries. An
  administrator of this facility still decides; until then the person sees
  nothing.
- **Sign-ins of a profile that is already linked** to that central account.
  Whoever can make the central service issue a token for the account gets
  that profile's session here. A compromised central service, or a compromised
  central account, therefore reaches every profile linked to it, for as long
  as the profile is active.
- **Opening an existing profile the first time** (owner decision of
  2026-10-15; before it this needed this facility's own SMS code). A profile
  that exists here and is not linked yet (the administrator created at
  installation, staff and customers who enrolled with an SMS code) is found by
  the phone number the token carries and linked to the central account. The
  reason: one association sign-in, with one code sent by the association, should
  open every facility. **Accepted consequence:** whoever controls the central
  service, or the SMS of a number at the central service, can open any person
  profile with that number at a facility that leaves the extra code off,
  administrators included. A facility that does not accept this for its administrators answers **no** to the trust question
  (`setup.sh --central-admin-trust no`, [below](#a-facilitys-own-code)); one that does not accept it for anyone switches on
  [its own code](#a-facilitys-own-code) (`setup.sh --central-local-code on`).
  A profile marked as a **service account** (migration 78, a machine) is never
  opened this way: `account_unavailable`, and it is not linked.

It does **not** rely on it for these:

- **Approving anything.** A request is approved, limited to customers,
  rejected or disabled here.
- **Staying in.** Deactivating a user here ends the sessions at once, whatever
  the central service says afterwards.

The central service never sees this facility's data and is not told what the
facility decided.

## The identity token

A JWT signed by the central service.

| Part | Requirement |
|---|---|
| Header `alg` | `ES256`. Nothing else is accepted. |
| Header `typ` | `facility-identity+jwt`, exactly. |
| Header `kid` | The id of the signing key in the issuer's key set. |
| `iss` | The issuer. Compared with `CENTRAL_ISSUER` as an exact string. |
| `aud` | This facility's canonical origin (`SUPABASE_PUBLIC_URL`, for example `https://warehouse.example.com`) and nothing else: that string, or a list with that one entry. A token that also names another audience is refused. |
| `sub` | The central user id: 1 to 64 characters of `A-Z a-z 0-9 _ -`. |
| `phone_number` | `91` followed by ten digits. |
| `phone_number_verified` | `true`. |
| `iat`, `exp` | `exp - iat` is at most 600 seconds. Clock tolerance: 30 seconds. |
| `jti` | 16 to 128 characters of `A-Z a-z 0-9 _ -`. A `jti` is accepted **once**. |
| `name` | Optional text. Used for a new access request when the app sends no name; cleaned like a name typed before an SMS sign-in. |

A token for another facility, from another issuer, of another type, expired,
too long-lived, already used, or signed with a key the facility does not hold
is refused.

## Keys

The facility checks the signature against the issuer's public keys. Only
public `EC` / `P-256` signature keys that carry a `kid` are used. A key set
that names one `kid` twice is not used at all (the answer is
`central_keys_unavailable`): which key signs would be ambiguous.

The operator chooses one of two sources.

**An address** (`CENTRAL_JWKS_URL`). The facility fetches the key set: `https`
only, no redirects, a 5 second timeout, at most 64 KB.

- A fetched set is used for at most **4 minutes**, counted from the start of
  the fetch. If the answer carries `Cache-Control: max-age=N` the facility
  uses it for at most `min(240 s, N - Age)` (`Age` is the header a cache on the
  way would add; no `max-age` means the 4 minutes). The fetch asks for a fresh
  answer (`cache: 'no-store'` and `Cache-Control: no-cache`), so no cache the
  facility controls holds the set. It is held in the memory of
  the function's worker and is gone when that worker ends. The router creates
  workers with a 60 second timeout, so in practice the keys may be fetched
  about once a minute while sign-ins arrive. **How long a worker really lives
  has not been measured on the edge runtime**; it can only shorten the window.
- **The withdrawal promise.** A key the association removes from its key set
  stops being accepted by every facility that uses an address no later than
  **300 seconds** after the association starts serving the reduced set: up to
  4 minutes of use of the old set, plus the fetch. The association's side of the
  promise is that its key-set response is not held by any shared or edge cache
  (`s-maxage=0`, and a CDN or tunnel bypass for `/.well-known/jwks.json`;
  see the central service's operator guide). The window is a limit on keys only:
  a token that was already exchanged keeps the session it created, which
  revocation (`update_user_status(false)`) ends.
- A token that names a `kid` the facility does not hold causes a new fetch, at
  most once a minute, so a rotated key is picked up without anyone acting.
- After a fetch that failed, none is started for 30 seconds; central sign-in
  answers `central_keys_unavailable` meanwhile. These limits are per worker.

**A file** (`CENTRAL_JWKS_FILE`). The operator gives `setup.sh` a key set file
from the association; it is checked and copied into the installation
(`<state>/public/central-jwks.json`). The facility then **never** fetches
anything: a token that names a `kid` the file does not hold is simply invalid.

| | Address | File |
|---|---|---|
| Outbound connection from the facility | needed at sign-in time | none |
| The association rotates its keys | picked up automatically | the association must send every facility the new file **before** it signs with the new key; each operator reruns `setup.sh` with it. Until then central sign-in fails with "could not be verified"; SMS sign-in is unaffected. |
| The association withdraws a key | refused within 300 seconds (4 minutes of use plus the fetch) | stays trusted until the operator installs a file without it: see [the emergency step](OPERATOR_INSTALL.md#central-sign-in) |
| The issuer's site is down | central sign-in unavailable when the keys are next needed | no effect |

Choose the address unless the facility's server may not make outbound
connections or you do not want sign-in to depend on reaching the association.

## Endpoint

`POST /functions/v1/central-exchange`, public like `operator-otp` (the caller
has only the anon key).

```json
{ "identity_token": "<jwt>", "otp_code": "optional, six digits", "name": "optional", "display_name": "optional" }
```

`name` and `display_name` are used only when this exchange creates a new access
request. `otp_code` is used only where the facility asks for [its own code](#a-facilitys-own-code).
The answers have the shape of `operator-otp/verify`, plus a `code` on every
failure:

| Case | Status | Body |
|---|---|---|
| Approved, active profile | 200 | `{ "success": true, "data": { "action": "login", "user": {…}, "session": {…} } }` |
| Unknown person (request created), or request still pending | 200 | `{ "success": true, "data": { "action": "pending", "enrollment_token": "…", "expires_at": "…", "user": {…} } }` |
| Central login not configured here | 503 | `code: "central_unavailable"`, `error: "Central sign-in is not available at this facility"` |
| Token invalid in any way | 401 | `code: "invalid_identity_token"`, `error: "Sign-in could not be verified"` |
| Token already used | 401 | `code: "identity_token_used"`, the same `error` |
| Rejected, disabled or deactivated profile, or a service account | 403 | `code: "account_unavailable"`, `error: "Account unavailable"` |
| This facility asks for its own code (`central_local_code` on), the profile is approved and no `otp_code` was sent | 409 | `code: "link_required"`, `error: "This facility asks for its own code each time you sign in."` |
| `otp_code` was sent for such a profile and is wrong, expired or used up | 400 | `code: "invalid_otp"`, `error: "Invalid or expired OTP"` |
| Too many wrong codes from this address | 429 | `code: "rate_limited"`, `error: "Too many OTP requests. Try again later."` |
| This phone's profile is linked to another central identity | 409 | `code: "identity_conflict"`, `error: "This phone number is linked to another sign-in. Ask the facility administrator."` |
| Too many new access requests | 429 | `code: "enrollment_limited"`, `error: "Too many new access requests. Try again tomorrow."` |
| The issuer's keys cannot be fetched, or the key set or key file is unusable | 503 | `code: "central_keys_unavailable"`, `error: "Sign-in is temporarily unavailable. Try again."` |
| No JSON body with an `identity_token`, or an `otp_code` that is not six digits | 400 | `code: "invalid_request"` |
| The facility's database cannot be reached | 503 | `code: "unavailable"` |

Every reason for an invalid token gets the same message. The reason is written
to the functions log (`docker compose logs functions`), without the token, the
code and the identity it carried.

Every token that passes verification is spent by the call, whatever the answer
(also `link_required`, `invalid_otp` and `identity_conflict`). The app asks the
central service for a fresh token for each call.

The `session` is this facility's ordinary session (access token and refresh
token); it is refreshed, checked and revoked like one from an SMS sign-in. The
`enrollment_token` is read with `operator-otp/status` as today.

`GET /functions/v1/get-public-config` carries `centralLogin`: `{ "issuer": "…",
"localCode": true|false }` when central login is configured here with usable
values, `null` when it is not, so the app knows whether to offer it.
`localCode` tells the app in advance that this facility will ask for its own
code; an app that ignores it is answered `link_required` at the exchange.

## How a profile is found

1. By the central identity `(iss, sub)` it is linked to. Such a profile is used
   even when its mobile number differs from the token's: the facility's record
   of the number is **not** changed, and the number is marked verified only
   when the two are equal.
2. Otherwise by the token's phone number.
   - A profile found this way that is linked to **another** identity is a
     conflict: `identity_conflict`, and nothing changes (a correct `otp_code`
     does not change that, and is not consumed).
   - A profile found this way that is **not linked** is linked to the identity
     (the token's phone number is the proof) and then treated like any
     linked profile below, unless it is a service account or is rejected,
     disabled or deactivated (`account_unavailable`, not linked).
3. Otherwise a new pending profile is created with the identity, under the
   same limit on new access requests as an SMS sign-in (3 per source address
   and 30 for the facility in 24 hours).

## The decision order

`operator_central_exchange` (migration 49, patched by 64 and 81) decides in this
order, after the issuer, argument and single-use checks:

1. Find the profile by `(iss, sub)`, else by `mobile` = the token's phone.
2. Found by phone and linked to another identity: `identity_conflict`.
3. A service account (`is_service_account`): `account_unavailable`; not linked.
4. No profile: a pending profile and an enrollment token, no code.
5. Rejected, disabled or deactivated: `account_unavailable`. A refusal writes
   nothing on the profile (migrations 81 and 96): it is not linked, not marked
   verified, and its row, `updated_at` and audit rows stay as they were. Only the
   single-use token row is written, as replay protection.
6. Found by phone and not linked, and not refused above: it is linked to the
   identity and its mobile is marked verified. A profile found by `(iss, sub)`
   whose mobile equals the token's phone is marked verified here too (after the
   refusals; before migration 96 this happened before step 5).
7. Pending: an enrollment token; the pending answer names the link
   (`central_issuer`, `central_subject`) in its short `data.user`.
8. Approved: with `central_local_code` off (the default) the session is issued;
   with it on, see the next section.

## A facility's own code

**For administrators only (WH-148, migration 168).** `setup.sh --central-admin-trust no` (the default is `yes`; setup asks whenever
`--central-issuer` is given) stores `warehouse_security.auth_config` key `central_admin_trust` = `no`. Then a central sign-in to a
profile whose role is administrator follows the steps below exactly as if `central_local_code` were on, and no other role is asked.
`central_local_code` on covers everyone and wins. A changed answer applies from the next central sign-in of an administrator.

Off by default. A facility that wants more than the association's sign-in
switches it on with `setup.sh --central-local-code on`; the database then holds
`warehouse_security.auth_config` key `central_local_code` = `on`. Then **every**
exchange that would issue a facility session for an approved profile, linked or
not, asks for a code of this facility (refreshing a session is not a new
sign-in):

1. The app calls `central-exchange` with the identity token. The answer is
   409 `link_required` (the wire code is the one earlier app builds already
   handle). No session is issued, and a profile found by phone number is not
   linked yet (migration 154): the central identity is written to it only once a
   correct code is checked in step 2.
2. The app asks this facility for a code for that phone number
   (`POST /functions/v1/operator-otp/request`), the person reads it from the
   SMS, and the app calls `central-exchange` again with a **fresh** identity
   token and `otp_code`.

In step 2 the code is checked by the SMS sign-in itself
(`operator_verify_otp`, for the profile's own mobile), with all of its limits:
five wrong attempts per code, the per-address limit on wrong codes, the send
limits of `operator-otp/request`. Its answer is the answer, and a success is
the session of that SMS sign-in; the facility sets `central_issuer` and
`central_subject` in the answer's `data.user` (migration 64 did so for the
first link; 81 does so for every code sign-in), so `data.user` is the stored
profile. A wrong code is `invalid_otp` and uses one attempt of the code.

New people (a pending request, no code), profiles already linked and pending,
rejected, disabled and service-account profiles never get `link_required`. An
unlinked pending profile found by phone number does (migration 154): its pending
answer is given with the correct code, which also links it. A correct code is
marked used only when a session or a pending answer is given (migration 154); a
refused profile leaves it usable until it expires or its attempts run out. The next sign-in of the
same person asks again.

**When the association's SMS is down.** A facility that signs in through the association keeps its own SMS provider (`setup.sh
--central-issuer` is refused without `--provider-env`, WH-148), so its own SMS sign-in stays open for every profile the facility has
approved, customers included; the app offers it when the central sign-in cannot send a code. A worker whose session has ended signs in with a **break-glass code from the facility**:

1. *The operator* (anyone who can open a terminal on the facility's server) runs
   `bash scripts/break-glass-admin.sh <the worker's 10-digit number>` ([OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#break-glass-administrator-sign-in)).
   It works for an active, approved administrator, supervisor or staff member and never for a customer, and prints a six-digit code once.
   The operator gives it to the worker in person or by a call they trust.
2. *The worker*, on the app's **Sign in** screen (the one that asks for the association sign-in), taps **Sign in with a code from your
   facility**, chooses the facility from **My facilities** (its stored local address is used, so this works on the facility Wi-Fi with no
   internet), enters their mobile number and the code. The app calls `operator-otp/break-glass` of that facility
   ([API_CONTRACT.md](API_CONTRACT.md), "Break-glass sign-in") and, on success, holds the facility's own session exactly as after a
   central sign-in. No association token is involved.
3. The code works once, for 10 minutes, and ends after five wrong tries. The session lasts **24 hours** from that sign-in, whatever the
   use, and then the worker signs in again, through the association if it works, else with a new code. It works over the plain-HTTP LAN
   path as the LAN fallback does (the code crosses the Wi-Fi in clear; it is single use).

Sessions that are already open are unaffected: a session of an approved profile slides (30 days idle, 90 days at most, by default).
Making and using a code are written to `public.audit_log` (`table_name` `break_glass`). A break-glass sign-in on the association's side
is not built (see "Built, and not built").

## What the facility administrator does

- **Approve or reject** a request: Enrollment Review, as for SMS sign-ins
  (`operator_review_enrollment`). Until then the person sees nothing.
- **Revoke**: deactivate the user (`update_user_status(false)`). The sessions
  are deleted at once and every later exchange answers `account_unavailable`.
  The central service is not involved and cannot undo it.
- **Resolve a conflict, or cut a link**: `clear_user_central_identity(user id)`,
  administrators only. It removes the link from the profile and signs the
  profile out, without changing its role, status or number. Afterwards:
  - the profile is linked again, to the same or another central account, by
    the next token for its phone number (and the facility's own code, where it
    asks for one);
  - the central account that was removed is unknown here again. If it later
    presents a token for **another** phone number that has no profile, that
    is a new pending request like anyone's; the administrator judges it in
    Enrollment Review. Unlinking does not ban a central account.

  Use it when a person legitimately has a new central account. When a phone
  number has changed hands, correct or disable the profile first. The app has
  no screen for it yet; call the RPC as a signed-in administrator.

A person who deletes the own account (`delete_user_account`) gives up the link
together with the phone number and can ask for access again.

## What is stored

| Where | What |
|---|---|
| `public.user_profiles.central_issuer`, `central_subject` | The identity a profile is linked to. Both set or both empty; one identity belongs to one profile. |
| `warehouse_security.central_token_use` | One row per accepted token: the SHA-256 of `iss`, a space and `jti`, with the time after which the token is refused anyway. Removed when the next token is recorded and by `npm run retention:apply`. |
| `warehouse_security.auth_config`, key `central_issuer` | The trusted issuer. `public.operator_central_exchange` refuses every other issuer, also from a caller that holds the service key. Written by `setup.sh`. |
| `warehouse_security.auth_config`, key `central_admin_trust` | `no` when a central sign-in alone may not open an administrator's profile (administrators also enter this facility's code); absent = yes. Written by `setup.sh` (migration 168). |
| `warehouse_security.auth_config`, key `central_local_code` | `on` when this facility asks for its own code at every central sign-in; absent = off. Written by `setup.sh`. |
| `config/compose.env`: `CENTRAL_ISSUER`, `CENTRAL_JWKS_URL`, `CENTRAL_JWKS_FILE`, `CENTRAL_LOCAL_CODE` | The operator's settings. |
| `public/central-jwks.json` in the state directory | The key file, when keys come from a file. Public keys only. `db:backup` copies it into the backup as `central-jwks.json` (checksummed and signed with the rest), `db:verify-restore` checks it and `db:restore-host` puts it back. A backup written before that holds no copy: `db:restore-host` then prints the `setup.sh` rerun that restores it. `doctor` fails while the file named by `CENTRAL_JWKS_FILE` is missing or not a usable key set. |

A session made by a central sign-in records, like every session (migration 140), the source address (`CF-Connecting-IP`) and the user agent
that `functions/central-exchange` passes to `operator_central_exchange` (`p_ip_address`, `p_user_agent`; the older nine-argument form
passes no user agent). Administrators see them, the address masked, in `list_user_sessions` and can sign out a device with
`revoke_session`; a person keeps at most their newest 10 sessions ([API_CONTRACT.md](API_CONTRACT.md), "Signed-in devices").

The token itself is never stored or logged. The table `public.central_user_links`
of an earlier design (migration 0) was never written and is dropped by
migration 51; the link is the two profile columns above.

## Operator settings

All empty by default. Central login is on when the issuer and exactly one key
source are set.

| Setting | Meaning |
|---|---|
| `CENTRAL_ISSUER` | The association's issuer, an `https://` origin or URL, exactly as the tokens name it in `iss`. |
| `CENTRAL_JWKS_URL` | The `https://` address of the issuer's public keys (JWKS). |
| `CENTRAL_JWKS_FILE` | `central-jwks.json` when the keys were installed from a file with `setup.sh --central-jwks-file`. |
| `CENTRAL_ADMIN_TRUST` | `yes` (default) or `no`: see `central_admin_trust` above (`setup.sh --central-admin-trust`). Meaningful only with central login on; turning central login off clears it. |
| `CENTRAL_LOCAL_CODE` | `on` = this facility also asks for its own SMS code at every central sign-in (`setup.sh --central-local-code on`); empty or off = the association's sign-in alone (default). Meaningful only with central login on; turning central login off clears it. |

Set, replace or remove them with `setup.sh`; see
[OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#central-sign-in). The trusted issuer
in the database is written by `setup.sh`, so after restoring a database that
disagrees with `config/compose.env` (backed up before central login was turned on, off or changed) run `setup.sh` again.
A lost-host restore (`db:restore-host`) brings back the configuration, the database and, for a backup that carries it, the
key file; for an older backup it prints the one rerun that puts the key file back.

## Built, and not built

Built: the central identity service (the public, open source repository [gurucold/central-identity-template](https://github.com/gurucold/central-identity-template)), the app's central sign-in, My facilities and the code step for
a facility that asks for its own code, and this endpoint with migration 81 (the association's sign-in opens an existing
person profile; a facility's own code only when it asks; service accounts refused).

Not built: an administrator screen for `clear_user_central_identity` (call the RPC as a signed-in administrator),
binding a token to a device key (DPoP), and a way to sign in while the association's service cannot send codes (the
facility's break-glass code covers the facility's own SMS only, see "A facility's own code").

## Tested, and not tested

Tested: the handler under Node and the database function in a disposable database (`npm test`, `npm run test:migrations`;
`tests/central_login.sql`, `tests/configure.test.mjs`); `curl` against the endpoint in the real edge runtime of a development
installation; and the app on an Android phone, by hand and as 18 Maestro flows. The phone and `curl` runs were made before
migration 64 and migration 81, whose answers are covered by `tests/central_login.sql` only.

Not tested: real SMS delivery (MSG91) for the link code; keys fetched by URL (`CENTRAL_JWKS_URL`); `setup.sh` with the
central options on a fresh installation; concurrent exchanges under load (two exchanges for one phone or one central
account are serialized by advisory locks, which is checked by reading the code).
