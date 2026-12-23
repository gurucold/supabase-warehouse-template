# Mobile/backend API coverage

The app and the backend are checked as a pair. CI's `contract` job checks out
the app at the pinned commit ([CONTRIBUTING.md](../CONTRIBUTING.md#mobile-companion-pin-mobile_ref)) and
runs the checker against it; locally, with the app checked out beside this
repository:

```bash
npm run check:contract -- ../rn-warehouse-template
```

(`check:contract` is `node scripts/check-mobile-contract.mjs`; `--live` also
compares overloads, SQL return types and effective grants against a running
database.) The checker parses the app's TypeScript calls to `.rpc()` and
`executeRPC()`, direct table calls, `functions.invoke()` and literal Edge URLs.
Comments and tests are excluded.

What it reports, for the pinned pair: the app's RPC names (none missing), its typed RPC calls with argument names
compared (no mismatches), its direct table names and its literal Edge Function names (none missing). Five dynamic RPC
calls (the name is in a variable: `src/config/supabaseConfig.ts`, `src/utils/serviceErrorHandler.ts`,
`src/services/stock-service.ts`, `src/services/sensor-service.ts`, and the template `delete_${kind}_image` in
`src/services/imageDeletion.ts`) are not checked. An older pin than the current one may still call a function that this release drops
(for example `get_dispatch_list`), so it must not be used.
`get-config` still publishes `urls.realtime` for older app builds that require it; it will be removed only in a release whose app-compat minimum excludes them. The printing functions (`print-grn-preprinted`, `print-dispatch-preprinted`, `print-invoice-preprinted`,
`get-printer-status`) are served by the router (`functions/main/index.ts`) and answer 503 `PRINTING_OFF` only while the `printing` capability is off; the app names the three preprinted ones through a variable, so they are not in the literal
count. There is no `manage-print-jobs` function. `cancel-print-job` stops a job for real (IPP Cancel-Job, then the row; admin, supervisor and staff may cancel any job; a job the print service cannot stop answers 409 `CANNOT_CANCEL`) and `sweep-print-jobs` (service-role key only, called by the checker) settles jobs stuck `queued` or `printing` after 5 minutes as `unknown`. The database function `cancel_print_job`, which only marked the row while the paper came out, reads and changes nothing since migration 302 and refuses everybody with 42501 (HTTP 403): the oldest app still allowed calls it, looks at the HTTP status only and then says that the job could not be cancelled. It goes when `minimumClientVersion` rises above the builds that call it. `get_print_jobs` (the print "View jobs" sheet) is open to admin, supervisor and staff since migration 123; customers and anon are refused. Since migration 183 `get_print_jobs` also answers `server_now` (the server's time of the read), which the sheet compares with each job's `updated_at` instead of the phone's clock.

The checker exits 1 only for a missing name or, with `--live`, a mismatch. Name presence is not signature, security or
behaviour validation, and a missing endpoint is never replaced with a success stub to make the check pass.

**Topics:** [Conventions, error shapes and tests](#conventions-error-shapes-and-tests); [Writes: refusals, version tokens, request codes and locks](#writes-refusals-version-tokens-request-codes-and-locks); [Users, roles and service accounts](#users-roles-and-service-accounts); [Customers](#customers); [Items, rates and pricing](#items-rates-and-pricing); [GRNs](#grns); [Dispatches and orders](#dispatches-and-orders); [Invoices and invoice data](#invoices-and-invoice-data); [Images](#images); [Sensors](#sensors).

Each topic's sections keep their original headings (and anchors); a section's migration number and date say when its rule arrived, and the rule itself is current unless a note says superseded.

## Conventions, error shapes and tests

How answers are shaped, what is tested, and what is deliberately not API. Migration numbers below 113 name the migrations that are now folded into the one baseline (`migrations/00000000000000_baseline.sql`); 113 and later are separate files. Migration 125 (load-test fixes: rewrites of the dispatch list, invoices list and customer invoice summary, new indexes, the next dispatch and GRN number lookups) changed no function signature and no answer, so it has no section.

### Error shapes

Refusals do not have one shape; each family has its own, and the app reads the one of the function it calls.
- **Customer functions** (migrations 112, 116, 117, 118): `{success:false, data:null, message, error:{code, field?, details?}}`.
  One exception: `set_customer_active` answers an uncoded `{success:false, message}` (an unknown id, a missing
  argument), except `DUPLICATE_MOBILE`, which carries `error:{code, field, details}`.
- **Dispatch, GRN, invoice and order writes** (`NUMBER_TAKEN`, migration 120; the refusals of migration 121): `{success:false, error_code:'WH409',
  reason, error, message, ...fields}`, the fields at the top level, `error` and `message` the same English sentence; the app switches on `reason`
  ([Review decisions](#review-decisions-migration-121-2026-10-20); the warning `POSSIBLE_DUPLICATE` of migration 124: [Possible duplicate](#possible-duplicate-migration-124-2026-10-21)). The legacy GRN length refusals keep `{success:false, error, error_code, data:{limit}, message}`.
- **Users, items, pricing and sensors:** a flat `error_code`. Users put the code in `error` too (`error` = the code, `message` = the text);
  items put the English text in `error` and the code in `error_code`. `delete_item_safe` sets `error_code` only on `NOT_FOUND`.

### The gateway's "upgrading" answer (maintenance mode; stable)

While an upgrade runs, or has stopped half way and left the API closed on purpose, **every request for `/rest/v1/`, `/storage/v1/` and
`/functions/v1/`** is answered by the gateway, on the public path and on the LAN path alike, before the key check and before anything reaches
a service, with HTTP **503**, the header `Retry-After: 120` and the body

```json
{"code":"upgrading","message":"The facility's server is being updated. Try again in a few minutes."}
```

The answer carries the CORS headers and `X-Warehouse-Path` like every answer the gateway makes. The CORS preflight (`OPTIONS`) is answered 204 as
always, so a browser can send the request whose answer it reads; `/health` is unchanged. `code` is the word to test (`upgrading`; it will not
change), `message` can be shown as it is. Do not sign the user out on it (a stale key is also answered 503 then, not 401), and do not retry faster
than `Retry-After`. Any other 503 from the gateway keeps the body `{"message":"The upstream server is unavailable"}` and has no `Retry-After`.
It lasts for the backup, its verification and the migrations of one upgrade, and for the few seconds a stand-alone backup (`db:backup`, the nightly one) holds the services stopped: the gateways stay up in maintenance mode for that time, so a phone gets this answer and not a refused connection (a 502 from the tunnel) ([OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#rerun-and-upgrade), "While it
upgrades"). The edge functions' own 503 bodies (below and in [CENTRAL_LOGIN.md](CENTRAL_LOGIN.md)) are unrelated.

### Which app builds a release supports, and what the backend tells the app

**Policy.** A backend release supports the newest app release. An older build is told to update, not served by a compatibility
shim: `get-public-config` answers `minimumClientVersion`, and the app refuses to open a facility whose minimum is above its own
version ("requires app version ..."). Where a section below says an older app keeps working (an optional parameter that defaults as
before, a check that is skipped when the argument is absent), that describes behaviour kept for other callers such as fas-sync; it is
not a promise to older builds, and the policy decides.

The minimum is a window, not a pin: `minimumClientVersion` is the oldest build the release still answers, and CI checks the app commits that
carry it (`MOBILE_MIN_REF` in `.github/workflows/ci.yml`, one per build handed out with that version) against every release, so nothing those
builds call is dropped without the minimum being raised first
([CONTRIBUTING.md](../CONTRIBUTING.md#the-oldest-supported-apps-mobile_min_ref)). CI compares names; changed argument names and grants are
caught only by the live comparison of the release checklist, which runs against each of those commits.

`get-public-config` (no sign-in) answers, besides the fields of the instance manifest:

| Field | Where it comes from |
|---|---|
| `minimumClientVersion` | `app-compat.json` of the running release (`setup.sh` copies it to `<state>/public/app-compat.json`). It is no longer read from `instance.json`, which keeps the field for readers of older releases and is not used. A missing or malformed file makes the function answer 503; `setup.sh` writes it on every run. |
| `backendRelease` | `public/release.json`: the tag (or `git describe --tags --always`) of the checkout `setup.sh` ran from, `unknown` for a source archive without `.git`. `null` when the file is absent. |
| `schemaHead` | `public/release.json`: the name of the newest applied migration. `null` when the file is absent. |
| `version` | `api_configurations.app_version`, seeded `0.2.0` and not updated by releases. Do not use it as the backend's version. |
| `capabilities.lanEncryption`, `lanServerKey` | Only while the warehouse network is encrypted: `true`, and the server's public key ([Encryption on the LAN path](#encryption-on-the-lan-path-wh-701-migration-323), item 7). |
| `maintenanceMode` | Always `false` (WH-28). The "upgrading" 503 from the gateway is the only upgrade signal; the key stays only because apps before WH-28 reject a configuration without it. `get-config` carries the same fixed `features.maintenanceMode`. The `api_configurations.maintenance_mode` column and the `maintenance_mode` key of `get_public_config` are no longer read by any function. |

`get-config` (signed in) reports the same `backendRelease` as `data.environment.backendRelease`. `release.json` holds, besides those two,
`backendCommit` and `writtenAt`; it is not part of a backup and a restore never brings it back (`setup.sh` and `restore.sh` write it
again for the checkout they run from, so it is right after a rollback too). `backendRelease` and `schemaHead` are public: `get-public-config` needs no
sign-in, so anyone who can reach the facility can read which release it runs.

### What the app may match: codes, not texts

Every refusal the app reacts to, as the real REST service (the pinned PostgREST image) answers it. `tests/postgrest-contract.test.mjs`
runs each row against that service in `npm run test:migrations`; a change that moves a status or a code fails there. **Code** means the
app may rely on the code (a client should switch on the code and show its own words); **text** means the app still matches the English
words of the message today. Those words must not change until the app's next release stops matching them, and a new client should not.

| Case | Status | Code | Message | The app matches |
|---|---|---|---|---|
| `unknown-function` | 404 | `PGRST202` | Could not find the function public.NAME without parameters in the schema cache | code |
| `unknown-parameter` | 404 | `PGRST202` | Could not find the function public.NAME(PARAMETER) in the schema cache | code |
| `unknown-table` | 404 | `PGRST205` | Could not find the table 'public.NAME' in the schema cache | code |
| `unknown-column` | 400 | `42703` | column TABLE.NAME does not exist | code |
| `bad-uuid` | 400 | `22P02` | invalid input syntax for type uuid: "VALUE" | code |
| `jwt-expired` | 401 | `PGRST303` | JWT expired | text |
| `jwt-wrong-key` | 401 | `PGRST301` | No suitable key or wrong key type | code |
| `jwt-garbage` | 401 | `PGRST301` | JWT cryptographic operation failed | code |
| `anon-denied` | 401 | `42501` | permission denied for function NAME | code |
| `session-revoked` | 403 | `42501` | Session expired or revoked | text |
| `account-inactive` | 403 | `42501` | Session expired or revoked | text |
| `staff-required` | 403 | `42501` | Staff access required | text |
| `administrator-required` | 403 | `42501` | Administrator required | text |
| `customer-denied` | 403 | `42501` | Customer access denied | text |
| `read-only-get` | 405 | `25006` | cannot execute INSERT in a read-only transaction | code |

Answers that are an HTTP 200 with an envelope (see [Error shapes](#error-shapes)):

| Case | Envelope | The app matches |
|---|---|---|
| `wrapped-refusal` | a guard refusal inside a function that wraps errors, such as `update_user_role`: `{success:false, error_code:'INTERNAL_ERROR', message:'Failed to update user role: Administrator required'}` | text |
| `report-refusal` | report functions such as `get_customer_grn_activity`: `{success:false, error_code:'42501', error:'Failed to retrieve ...: Customer access denied'}` | code |
| `duplicate-item-name` | `create_item` and `update_item`: `{success:false, error_code:'DUPLICATE_NAME', error, message}` | code |
| `duplicate-customer-name` | `create_customer` and `update_customer`: `{success:false, error:{code:'DUPLICATE_NAME', field:'name', details}, message}` | code |

The gateway answers a missing API key `401 {"message":"No API key found in request"}` and a wrong one `401 {"message":"Unauthorized"}` (`docker/nginx/`); after
`scripts/rotate-keys.sh` an installed app reads "Unauthorized" to end its session and reload the configuration, so these two words are text the app matches.
"Active account required" is the guard's word for a caller with no active role; over HTTP the session check answers first with `Session expired or revoked`
(the `account-inactive` row), so the sentence is reached only inside the database. The test checks that `authorize_rpc` still says all four guard texts
(`Staff access required`, `Administrator required`, `Customer access denied`, `Active account required`).

### Tested runtime behaviour

CI's install job runs four operator fixture drivers against a fresh installation (`operator-api-core.mjs`,
`operator-api-final.mjs`, `operator-api-rotation.mjs` and `operator-api-restore.mjs`; see
[DEVELOPER_HANDOFF.md](DEVELOPER_HANDOFF.md)). `npm run test:migrations` tests the database itself: real roles, effective
grants and the role policy of every granted function.

The customer-item selector has one six-argument RPC; it returns `{ success, data: [], pagination }`.

The four PDF functions return the mobile contract:
`{ success, pdf_url, expires_in, document }`. Their layouts are generic starter
documents, not the original company's branded/preprinted forms. All business
reads use the caller's JWT/RLS; only subsequent private PDF upload uses the
server key.

The imported schema includes unexposed internal/legacy/admin functions.
Do not grant blanket API execution to make an unsupported call work.
See [PRODUCTION_DEPENDENCIES.md](PRODUCTION_DEPENDENCIES.md) for the remaining business, Storage and native acceptance.

### Legacy and dormant functions

There is no accounting integration (migration 71 removed the unused Tally one, with the dead baseline functions that
nothing called). Recorded payments remain: the `payments` table and its policies drive Paid and Pending in
`get_customer_invoice_summary` and `get_customer_activity_detail`. A future accounting integration starts from a new design.

### Payments (migration 172)

With the facility's Record payments setting on (`set_record_payments(p_enabled)`, administrators; served as
`capabilities.payments` by get-public-config), administrators and supervisors call
`record_payment(p_invoice_id, p_paid_on, p_amount, p_mode, p_note, p_request_id, p_expected_customer_id)`,
`update_payment(p_id, p_paid_on, p_amount, p_mode, p_expected_updated_at, p_note, p_request_id)` and
`delete_payment(p_id, p_expected_updated_at, p_request_id)`. Modes: `cash`, `upi`, `bank_transfer`, `cheque`, `other`; note up to
200 characters. Refusals (`reason`): `PAYMENTS_OFF`, `PAYMENT_DATE_FUTURE` and `PAYMENT_BEFORE_INVOICE` (error_code WH422),
`PAYMENT_OVER_DUE` {due}, `INVOICE_CANCELLED`, `INVOICE_NOT_FOUND`, `INVOICE_OTHER_CUSTOMER` (`record_payment` only, below),
`PAYMENT_NOT_FOUND`, `PAYMENT_NOT_EDITABLE` (rows from the old
accounting link), `STALE_RECORD`; an amount of 0 or less, a bad mode or a long note raise 22023. `cancel_invoice` and `delete_invoice`
refuse an invoice with payments (`INVOICE_HAS_PAYMENTS` {inv_no}); `update_invoice` refuses a total below the paid sum
(`TOTAL_BELOW_PAID` {paid, total}) and moving an invoice with payments to another customer's GRN (`INVOICE_HAS_PAYMENTS`, with other
fields and no count: "One refusal envelope"; WH-726, migration 290). `get_invoices_list` (filter `p_payment_status`), `get_invoice_detail` (with `payments[]`) and
`get_invoice_data` answer `paid_amount`, `due_amount` and `payment_status` (`due`, `part_paid`, `paid`) to administrators,
supervisors and the invoice's customer. The service role and the database owner can still write the table directly.

`p_expected_customer_id` (WH-775, migration 297): the invoice's customer as the form showed it when it was opened. Has the invoice another
one by now, nothing is recorded: `INVOICE_OTHER_CUSTOMER` {invoice_id, inv_no, inv_fin_year, invoice_label}, before every other check of the
invoice but "not found"; the answer names no customer. Not sent: no check. A repeated request still gets its first answer.

### GST documents (migration 173)

- **Settings** (administrators): `get_gst_details()` answers `{success, data: {saved, registered, gstin, state_code, state_name,
  legal_name, address, sac_storage, sac_labour, saved_at, saved_by, saved_by_name, bills_allowed, states: [{code, name}]}}`; `saved`
  false means the details were never saved. `bills_allowed` (migration 206) is true only when they are saved, registered and hold a valid
  GSTIN; until then `save_invoice` refuses every new bill with `GST_DETAILS_REQUIRED` (WH409). `can_make_bills()` (administrators,
  supervisors, staff) answers `{success, data: {allowed}}` with the same value. `set_gst_details(p_details)` takes `{registered (optional;
  when sent it must be true, else 22023 "Bills need a GSTIN: enter the warehouse's GSTIN."), gstin (required), address (required, up to
  300), legal_name, sac_storage, sac_labour}` (a SAC is 4 to 8 digits, empty =
  996721 / 996719; `legal_name` left out keeps the stored one, shared with the legal settings) and answers `{success, data}` as the getter.
  A bad value raises 22023 and changes nothing; each change writes one `audit_log` row (`facility_gst`).
- **Items**: `items.gst_treatment` (`taxable` default, `exempt_agri`), read from the table; `set_item_gst_treatment(p_item_id,
  p_gst_treatment)` (administrators and supervisors; audited) answers `{success, data: {item_id, gst_treatment, changed}}`.
- **Customers**: `customers.state_code` is generated from `customers.state` (the state's name from the list, matched without case or
  punctuation; NULL when not one state for certain). The customer form's pick list writes the name.
- **Review step**: `preview_invoice_documents(p_gr_id, p_disp_trl_ids, p_invoice_id default null, p_duration_mode default null)` (staff and
  above) answers `{success, documents: [{doc_type, disp_trl_ids, item_names, subtotal, tax, total, tax_head, place_of_supply, cgst_amount,
  sgst_amount, igst_amount}], document_count, current_doc_type, type_changes}`; totals are before any discount (a discount goes on the
  first document). Refusals: `UNKNOWN_LINE`, `EDIT_NEEDS_TWO_DOCUMENTS` (an edit).
- **Save and edit**: `save_invoice` answers `doc_type`, `linked_invoice_id` and `documents: [{invoice_id, inv_no, inv_fin_year, doc_type,
  total}]`; a two-document save uses the number sent and the next one. `expected_total` is the sum of both totals. New refusals:
  `NUMBER_TAKEN` (with the second number), `NUMBER_OUT_OF_RANGE`, `EDIT_NEEDS_TWO_DOCUMENTS`. `update_invoice` answers `doc_type`.
- **Delete**: the two documents of a pair are deleted together. `delete_invoice` refuses one of them (`INVOICE_PAIR`, with
  `linked_invoice {id, inv_no, inv_fin_year, doc_type}`); `delete_invoice_pair(p_invoice_id, p_expected_updated_at, p_linked_expected_updated_at)`
  (administrators and supervisors) deletes both in one transaction and answers `{success, deleted: 2, invoices: [two delete_invoice answers]}`,
  or the refusal of either with `deleted: 0` and nothing deleted (`INVOICE_HAS_PAYMENTS`, `STALE_RECORD`, `Invoice not found`); `NOT_A_PAIR`
  when the invoice has no live other document.
- **Reads**: `get_invoices_list` rows carry `doc_type` and `linked_invoice_id`, filter `p_doc_type`; `get_invoice_detail` (`invoice`) and
  `get_invoice_data` (`header`) carry `doc_type`, `linked_invoice` and `gst` (null for `invoice`). Rules: [INVOICE_RULES.md](INVOICE_RULES.md),
  "GST documents".

The baseline still holds other functions that are not granted to `anon` or
`authenticated`. They are not API: do not grant one to make a call work; add a
guarded RPC in a new migration instead.

The four printing functions (`print-grn-preprinted`, `print-dispatch-preprinted`,
`print-invoice-preprinted`, `get-printer-status`) answer 503
`{"code": "PRINTING_OFF"}` from the router while the `printing` capability is off, and work once it is on
([PRINTING.md](PRINTING.md)). `print-via-ipp` was removed (WH-734): it answers 404 like any unknown function. `cancel-print-job` is not behind that switch, so a job already on its way can still be stopped.

**Print request ids and cancel.** The three preprinted functions take an optional `request_id` (uuid) in the body, one per user print
action and reused for that action's retries (migration 151: `print_jobs.request_id`, unique with `user_id`). A request already handled
is answered `200 {"success": true, "duplicate": true, "print_job": {...}}` and nothing is printed again; a repeat of a job the printer
never confirmed answers the same `502 PRINT_UNCONFIRMED` plus `duplicate: true`; a repeat of a request whose send failed
(status `failed`) prints. A malformed `request_id` is `400 INVALID_REQUEST_ID`. A `request_id` used for another kind or
range is `409 REQUEST_ID_REUSED`; a start or end number that is not a text of 1 to 40 characters is `400 INVALID_RANGE` (WH-754). The row is
written before the send, also without `request_id` (older apps); when it cannot be written nothing is printed and the answer is
`502 PRINTER_FAILED`. Before migration 151 a request with an id is recorded after the send. `POST cancel-print-job {"print_job_id": "<uuid>"}` (admin, supervisor, staff): `200` once CUPS
cancelled the job and the row is `cancelled`; `409 INVALID_STATUS` for a finished or cancelled job; `409 CANNOT_CANCEL` for a job the
print service cannot stop (a bridge job, a row without a CUPS id, or one CUPS no longer holds; an `unknown` job that CUPS still holds is cancelled, WH-754); `502
CANCEL_FAILED` when CUPS could not be reached; `400 INVALID_REQUEST` for a missing id.

**At most 100 documents in one print.** A range that holds more is refused by the three preprinted functions with
`422 {"success": false, "code": "TOO_MANY_DOCUMENTS", "error": "…", "max": 100}`; nothing is printed and no `print_jobs` row is
written. Cancelled invoices of the range and numbers that do not exist do not count; an invoice that is in the range and is then
skipped because it does not fit the form does. A request cannot change the limit.

**Which numbers a range holds (migration 302, WH-744).** A GRN or dispatch number is read as what stands in front, digits, and letters behind
(`A0998`, `A1000B`, `9998`, `GRN/26-27/0998`). When both ends have the same front, the digits are compared as a number: 9998 to 10002 is five
numbers, 1200 to 1210 holds no 12000. Otherwise the ends are compared as text. Capital and small letters count the same. A GRN number given
as both ends is that number only.

**The customer on the pre-printed invoice (migration 292, WH-733).** For a document made with the GST details (`doc_type` other than
`invoice`) `get_invoice_range_for_print` answers `gstin` and `address` as they were saved with the document (`address` without the PIN code)
and `city` null, because the saved address already names the city; both can be empty. For an `invoice` they are the customer's record of today.
`mobile` is always today's.

### Removed in migration 123 (2026-10-21) and the public configuration

`tests/rpc_callers_exist.sql` lists every function the app, the edge functions and fas-sync call and proves it exists after all
migrations. About 115 functions that nothing called are dropped (116 `DROP FUNCTION` statements, overloads counted), among them (their entries elsewhere in this file are history, marked "removed in 123"):

- `save_invoice(jsonb)` (the one-argument form; `save_invoice(uuid, jsonb, jsonb[])` is the only save path) and the unused
  `get_invoiceable_grns(integer, integer)` overload;
- `create_item_storage_price`, `update_item_storage_price` (both overloads), `delete_item_storage_price` and
  `find_or_create_item_storage_price`: rates are written by `replace_item_rates`, `set_standard_rate` and the GRN `p_rates`;
- `get_cart_dispatches`, `get_item_dispatch_records`, `get_item_grn_rates(p_item_id)` (`get_grn_item_rates(p_grn_id)` stays),
  `recalculate_invoice_items` and `update_order_metadata`;
- the table `sensor_health_events` and 15 other empty tables, 8 views, 12 columns and 13 indexes. The migration refuses to run if
  one of those tables or columns holds data (it names each and says to export or empty it first).

`build_invoice_recalculation_rows` stays (tests and the lot-rate reader use it). The invoice-save path, `create_dispatch_with_stock_check`
(four-argument form, called by fas-sync) and `trg_restore_stock_on_dispatch_delete` are kept on purpose. Since migration 130 the trigger refuses any `DELETE` on `dispatch` that does not come from `delete_dispatch_with_order_cleanup` (SQLSTATE `WH409`, "Delete dispatches with delete_dispatch_with_order_cleanup."); the function marks its own delete with the transaction-local setting `warehouse.dispatch_delete_via_rpc`.

**`get_public_config(p_environment text)`** returns `json {app_version, maintenance_mode, feature_flags}` (`feature_flags` an object of
name to enabled), or NULL when the environment has no active row (the edge function `get-public-config` then answers 503, "not
seeded"). It is the one RPC callable by `anon` (and `service_role`): it is a narrow read of `api_configurations` and `feature_flags`,
so the function no longer holds the service-role key. Like `check_session` and `refresh_jwt_token`, it is the exception to "every
RPC calls `authorize_rpc` first". It does not exist before migration 123, so `get-public-config` answers 503 between the code update and
the migration.

`/rest/v1/` serves no OpenAPI document and exposes only the `public` schema (`PGRST_DB_SCHEMAS=public`, `PGRST_OPENAPI_MODE=disabled`).

### List freshness (migration 106, 2026-10-19)

Every list RPC reads the tables, so a write that has committed is in the next list read: there is no
refresh job and no delay. `get_list_freshness()`, the legacy `get_dispatch_list` and the `get_all_grn_items(p_catalog_id, ...)`
overload no longer exist (migration 106). `get_invoices_list`
keeps its arguments, sorts, filters and answer; rows that tie on every sort key now come back in a fixed order
(by invoice id). The answer of a write RPC (`save_grn`, `update_grn`, `create_dispatch_with_stock_check`,
`update_dispatch_smart`, `save_invoice`, `update_invoice`, ...) is still the authoritative result of that
write.

### The packaging word on invoice and report lines (migration 141)

Additive only: every key that was there is unchanged. The value is `goodsreceived_trl.packaging` of the line's receipt lot (the same column the GRN and dispatch RPCs answer).

| RPC | Where | New key |
|---|---|---|
| `generate_invoice_data_for_grn_with_pricing` (through `build_invoice_form_lines`) | `items[]` | `grn_items_packaging` |
| `get_invoice_detail` | `items[]` | `packaging` |
| `get_customer_dispatch_activity` | `dispatches[].items[]` | `packaging` |
| `get_customer_activity_detail` | `top_stock_items[]` | `packaging` (the lots' word; `null` when the lots of that item have different words) |

`get_invoice_data` (`items[].grn_item.packaging`, `items[].catalog.packaging`) and `get_customer_grn_activity` (`grns[].items[].packaging`) already answered it. `get_all_customer_activity_summary`, `get_all_dispatch_activity` and `get_all_grn_activity` list customers, not items, and have no line to carry it. Test: `tests/packaging_lines_141.sql`.

### The packaging word as entered (migration 144)

Replaces the rule of migration 142 below. Bag, Box and Crate keep their text (`bag`/`bags` and a blank word are `Bag`, `box`/`boxes` is `Box`, `crate`/`crates` is `Crate`); any other word (`Katta`, `Trey`, `Unit`, `Sack`, `Carton` ...) is the word as typed. Outer spaces and the invisible characters U+00A0, U+2007, U+202F and U+FEFF never change a word, and matching ignores case (`warehouse_security.clean_packaging`, `packaging_key`, `packaging_word`; `shared_packaging` uses them: the one word when every lot agrees, the lexicographically smallest spelling if they spell it differently, `null` when they differ). `create_item` / `update_item` store the word without outer spaces and invisible characters and require it. `get_item_wise_stock_list` rows carry the lots' shared word (`null` when they differ). `get_customer_activity_detail.top_stock_items` is one row per item id. No blank word is rewritten.

### The packaging rule of stock and preview rows (migration 142)

Additive only; `null` still means "the lots differ". One rule (`warehouse_security.shared_packaging`) decides the word of a set of lots, as the app reads a packaging word: `Box`/`Boxes` is `Box`, `Crate`/`Crates` is `Crate`, and everything else (`Bag`, `Unit`, `Sack`, any other text, `NULL`, blank) is `Bag`, compared after trim (tabs, line breaks and no-break spaces included) and case folding. The answer is `Bag`, `Box` or `Crate` when every lot agrees, and `null` when they differ (`Box` next to a `NULL` lot is mixed). Migration 141 answered `null` for an item whose lots all had `NULL` packaging and compared the raw text.

| RPC | Where | Key |
|---|---|---|
| `get_customer_activity_detail` | `top_stock_items[]` | `packaging` (now by the rule) |
| `get_customer_activity_detail` | `recent_grns[]` | `packaging` (new; the receipt's lots) |
| `get_customer_activity_detail` | `recent_dispatches[]` | `packaging` (new; the receipt lots the dispatch took from) |
| `get_customer_activity_detail` | `data.summary` | `current_stock_packaging` (new; the rule over every lot the customer still holds, the same lots as `summary.current_stock`; `Bag` at zero stock; `null` when they differ) |

Test: `tests/packaging_rule_142.sql`.

### Direct table reads and list page sizes (migrations 137 and 138)

- **Direct table reads return at most 2,000 rows; page with `Range`.** The PostgREST setting `PGRST_DB_MAX_ROWS` is 2000 in
  `docker/docker-compose.yml`, so a read of `dispatch_trl`, `goodsreceived_trl` or any of the 12 readable tables is cut at 2,000 rows
  whatever `limit` or `Range` it asks for. The app's paged direct reads ask for at most 500 rows per request. RPCs answer one `jsonb`
  value and are not cut.
- **`get_dispatch_list_with_items`** clamps `p_limit` to 1..200 (a missing value is 10) and `p_page` to at least 1; the answer's `limit` and
  `current_page` are the values used. **`get_invoices_list`** clamps `p_limit` to 1..200 (a missing value is 50) and `p_offset` to at least 0
  (a negative offset used to fail). A client that needs more rows pages through the list.
- **A list gives at most 5,000 rows, a report covers at most 50 years (migration 314, WH-752).** `get_all_grn_items`,
  `get_customer_dispatch_items`, `get_customer_items_for_order_selection`, `search_customer_items_for_order`, `get_invoiceable_grns`,
  `get_items`, `search_items_autocomplete` (only with `p_keep_limit`, below), `get_item_storage_prices`, `get_item_wise_stock_list`, `get_order_change_log`,
  `get_recent_dispatched_orders`, `get_vehicle_suggestions` and `search_customers` gave as many rows as were asked for; the answer's `limit`
  is the value used. `get_customer_dispatch_list` (100) and `get_dispatch_autocomplete` (50) keep their own lower limits; an empty `p_limit`
  is 100 in the first and 10 in the second. `get_customer_activity_detail`, `get_all_customer_activity_summary`, `get_all_grn_activity`,
  `get_all_dispatch_activity`, `get_customer_grn_activity`, `get_customer_dispatch_activity`, `get_customer_invoice_summary` and
  `get_operations_dashboard` answer `{success:false, error, error_code:'INVALID_INPUT'}` for a range that is empty, runs backwards or is
  longer than 50 years (in `get_customer_invoice_summary` a last day after today counts as today for the length, so "everything up to 2999" is
  answered). `submit_connection_notes` stores at most 2,000 notes of one login in 24 hours and answers further ones as done.
- **Staff read payments in the reports (owner, 2026-12-22, WH-764).** `get_customer_invoice_summary` (each invoice's payments, `paid` and pending
  amounts) and `get_customer_activity_detail` (the sums) answer staff as they answer administrators and supervisors. Where staff get no
  payments, the invoice list (`get_invoices_list`) and the phone's copy, it stays so.
- **A supervisor gets no mobile number of an administrator (migration 316, WH-764).** `user_profiles` gives a supervisor no row of an
  administrator; `get_supervisors` has no `phone` on such a row; `supervisor_details` of `get_grn_details` and `get_dispatch_details` has no
  `mobile` for one. Name and role stay. An administrator's answers do not change.
- **`dispatch` and `invoice` are granted by column (`dispatch` since migration 315): name the columns, `*` is refused.** A customer account
  gets no row of `grn_images` and `dispatch_images`.
- **One page instead of the whole history (migration 320 `customer_lists_by_page`, WH-766).** Three calls for an app that asks for no more than it
  shows. An older backend answers PGRST202 to each of them; the app then asks as before.
  - `get_own_dispatch_list(p_filters, p_sort_by, p_sort_order, p_limit, p_offset, p_include_items)`, for customer accounts: one page of the
    dispatches of the account's own customers. `p_filters` (an object; blank values and unknown keys filter nothing): `customer_ids` (none
    or an empty list = all of its own; one that is not its own is refused, 42501), `search`, `package_mark`, `item_ids`, `disp_no_from`,
    `disp_no_to`, `date_from`, `date_to`, `disp_qty_min`, `disp_qty_max`, with the meaning they have in `get_dispatch_list_with_items`. That
    list's `qty_min` and `qty_max` (the quantity RECEIVED) are not filters here: a customer account is not told what another customer
    received. `p_sort_by` `dispatch_date` (default; within a date by number) or `disp_no`; `p_sort_order` `desc` (default) or `asc`;
    `p_limit` is held to 1..100 (default 20). The answer is the one of `get_customer_dispatch_list`: `data.dispatches[]`, `data.pagination`
    `{total_count, limit, offset, has_more}`, where `total_count` counts the matches. A value that is no date, number or id: `{success:false,
    message:'Invalid filter'}`. Staff are refused, and so is an administrator or
    supervisor to whom no customer is assigned.
  - `get_customer_invoice_summary(..., p_with_lines)`: `false` leaves `line_items` out of each invoice (`item_count` and `total_quantity`
    stay). Left out or `true`: as before.
  - `get_grn_dispatches(p_grn_id)`: `data.items[]`, one for each lot, `{grn_item_id, dispatches, summary}`, where `dispatches` and `summary`
    are what `get_grn_item_dispatches` answers for that lot. A lot that it does not answer (`success` false) is left out; there is never an
    empty entry. Same callers, same refusals.
- **Customers do not see deleted documents**, in the direct reads and in `get_grn_details`, `get_grn_item_dispatches`, `get_dispatch_details`,
  `get_customer_dispatch_items` and `get_customer_stock_analysis_v2` (a deleted receipt or dispatch is "not found"; its lines are left out):
  see [STAFF_GRN_POLICY.md](STAFF_GRN_POLICY.md).

### Sync: the phone's copy and what changed (migration "sync change log", WH-297)

The server logs every change a phone's copy needs (`warehouse_sync.change_log`, written by the `zz_change_feed` triggers, which are
ENABLE ALWAYS: they also fire under `session_replication_role = replica`). Nothing may switch the user triggers of those tables off or
on wholesale. The app uses these RPCs only when `capabilities.sync` is true in `get-public-config` (off by default; `scripts/set-capability.mjs
sync on`) and it knows the answer's `format`; otherwise, or against a server without them (PGRST202), it works as before. The format
is 8 since migration 243 "sync scope GRN and stock only" (WH-381); a copy of an earlier format answers `reload_all` `FORMAT_CHANGED`. Before: 2 by "sync GRN invoice state and lot emptied time" (WH-299), 3 by "sync GST details" (WH-328, WH-348), 4 by "replaced entries list and feed" (WH-303), 5 by "sync held items" (WH-304), 6 by "sync money marks" (migration 238), 7 by "customer account copy" (migration 239).

- **Positions** are decimal strings of 64-bit transaction ids; the phone stores and returns them, never computes with them. A position may
  also lie inside one transaction (migration 300, WH-737): 19 digits, 10^18 + transaction id × 1000 + the next part, always with
  `more: true`. Both kinds are at most 20 digits, and every RPC that takes a position takes both. The copy key (`copy`) is opaque:
  `<format>.<log id>.<access>`.
- **`get_sync_start()`** → `{success, format, copy, position, as_of, page_limit: 2000, entities[]}`. The position is fixed before page one.
  Entities by role: administrators and supervisors `customers, items, settings, goodsreceived, goodsreceived_trl, grn_images, dispatch,
  dispatch_trl, dispatch_images, invoice, invoice_trl, orders, order_items, payments, grn_rates, item_storage_prices, standard_rate_tiers,
  item_price_history, grn_lock, user_profiles, users_customers_new`; supervisors the same; staff the same without `payments`, `item_storage_prices`,
  `standard_rate_tiers`, `item_price_history`, `user_profiles` and `users_customers_new`, with `people` (what `get_supervisors('')` answers staff);
  customer accounts `customers, items`, the document tables, `orders`, `order_items`, `payments` and `grn_rates` (of their own customers).
- **`get_sync_page(p_entity, p_after DEFAULT NULL, p_limit DEFAULT 2000)`** → `{success, entity, copy, rows: [{id, v, row}], next_after}`,
  keyset by id, `p_limit` clamped to 1..2000, `next_after` null on the last page. `v` = first 16 hex digits of `md5(row::text)`. Rows and
  columns are what the caller reads directly today (migration 137's row rules, invoice's granted columns). Administrators, supervisors and
  staff receive soft-deleted rows with `deleted_at` set; a customer account receives only live rows of its own customers and none of
  `created_by, updated_by, deleted_by, supervisor_id, sender_id, import_batch_id, uploaded_by`. In a supervisor's `user_profiles` an
  administrator's `mobile` is null (migration 316; the upgrade answers each supervisor's older copy `ACCESS_CHANGED` once). `grn_lock` (by GRN id) is
  `get_grn_edit_state`'s data plus `imported`, `rated_item_ids` and, from format 2, `invoice_state` (`not_invoiced` | `invoiced` |
  `partly_invoiced`, the GRN list's `invoice_state`; one function builds both). From format 2 a `goodsreceived_trl` row also carries
  `emptied_at`: the latest stock movement that left the lot at zero (what `get_customer_stock_summary` dates an emptied lot by), null
  when there is none, for every role that receives the lot; it stays after the lot is refilled. `settings`: `rack_presets`, `numbering`
  (staff: the GRN rule without `updated_at` and `updated_by`, and of dispatch and invoice only `server_issues`; migration 287, WH-693), `charging_rule` (administrators only), `gst_details` (administrators only; `{data}` as `get_gst_details` answers) and `bills_allowed` (`{allowed}`; administrators, supervisors,
  staff).
  From format 3: `orders` (every column but `revisions`, plus `updated_by_name` and `updated_by_display_name`) and `order_items` (every column but
  `revisions`) for every role, soft-deleted orders with `deleted_at` set for administrators, supervisors and staff; `payments` (`payment_json` plus
  `payment_date` and the invoice's `customer_id`; only payments with an invoice; never in a staff member's copy: staff read paid and pending figures in the reports only, see below); `grn_rates`, `item_storage_prices`,
  `standard_rate_tiers` and `item_price_history` (every column, id as text; the last three administrators and supervisors only); a `dispatch` row
  made from an order carries `created_by_name`; an `invoice_trl` row `storage_amount`; an `invoice` row `payment_state` (not for staff). A
  customer account's rows of these lose the columns above, and `entered_by` and `updated_by` of a payment.
  From format 4 (WH-303): `grn_replacements`, the unchecked replaced entries in `get_grn_replacements`' row shape, for administrators,
  supervisors and staff only; an entry checked is a delete, and any change of an entry brings its GRN (`goodsreceived`) as an upsert.
  From format 5 (WH-304): `held_items`, for administrators, supervisors and staff only (never a customer account). The recorder holds their
  own rows that are held, or decided and not yet seen (`id, kind, what, customer_name, recorded_by_name, recorded_at, phone, reason,
  reason_data, state, follows, needs_decision, decided_by_name, decided_at, reject_reason, result, body, accepted_body, lines, grn_id,
  dispatch_id, seen_at`); administrators and supervisors also every other person's held row as exactly `id, kind, state, needs_decision,
  lines`; staff also every other person's held `newDispatch` row as exactly `id, kind, state, lines`. A row that leaves a phone's set (decided,
  or seen) arrives as a delete.
- **`get_sync_changes(p_position, p_copy, p_limit DEFAULT 2000, p_after_reload DEFAULT false)`** → `{success, format, position, as_of, more, reload_all, reload[], changes[]}`.
  Changes come from finished transactions only, whole transactions per page, at most `p_limit` entries (plus any GRN-family closure below), one per entity and id, each the
  row as it is now: `{e, id, op: "upsert", v, row}`, `{e, id, op: "delete"}`, or `{e: "money", id: <customer>, op: "stale"}` (that
  customer's dues and statement are out of date). A changed GRN brings all its lots, photos and `grn_lock`; a dispatch its lines and
  photos; an invoice its lines. **Atomic GRN closure (WH-418):** whenever a page includes any change for a GRN (including via `grn_images`, `grn_rates`, `grn_replacements`, `grn_lock`, or `lot_rate`), the server closes over all committed GRN-family changes (`goodsreceived`, `goodsreceived_trl`, `grn_images`, `grn_rates`, `grn_lock`, `grn_replacements`, filtered by role) visible in the call's snapshot at or after the page's end position without advancing `position` or `as_of` past the safe mark and without emitting premature `money` marks. When `p_after_reload` is `true` (used immediately after a first load or entity reload) and the page reaches the safe mark (`more: false`, empty `reload`), the server closes over all committed GRN-family changes visible at or after `position` in the same way so a GRN modified mid-load is reconciled before the copy opens. A row the caller may no longer read arrives as a delete (a GRN moved to another customer, a customer
  account's soft-deleted document). The phone applies a `delete` of `goodsreceived` to its lots, photos and `grn_lock`, of `dispatch` to
  its lines and photos, of `invoice` to its lines. A transaction larger than a page answers `reload: [entities]` (reload them with
  `get_sync_page`, then carry on from `position`; a reload of `invoice` also means every money figure is out of date). **A changed item rate**
  (migration 300, WH-737) brings only the lots whose rate it can still move (on no live invoice, no rate of their own GRN that applies), and
  never orders a reload of `goodsreceived_trl`: when they are more than a page, what else the transaction changed goes first, then the lots in
  parts, each answer with a `position` inside the transaction. A rate changed again before the safe mark brings its lots once, with the last
  change. A change of the
  charging rule's `invoice_as_goods_leave` answers `reload: ["grn_lock"]` to administrators, supervisors and staff. `reload_all:
  {reason}` means erase the copy and load again; `position` is then not stored. Reasons: `FORMAT_CHANGED`, `RESTORED`, `BULK_IMPORT`,
  `TRUNCATED`, `RESET`, `LOG_PURGED` (the log is kept 120 days, retention key `sync_change_log`), `ACCESS_CHANGED` (role, profile or a
  customer account's customers changed), `POSITION_AHEAD`. While a transaction stays open, later changes wait for it; `as_of` is then its
  start time.
- **`get_sync_checksums(p_position, p_copy, p_entities DEFAULT NULL)`** → `{success, position, entities: [{e, count, sum, settled}]}`:
  `sum` is the sum over the caller's rows of the first 15 hex digits of `v` as an integer, modulo 2^60, as a decimal string; `settled` is
  false when the entity changed at or after `p_position` (compare later).
- **Refusals** (the one envelope): `SYNC_BAD_POSITION` (`position`), `SYNC_BAD_COPY`, `SYNC_UNKNOWN_ENTITY` (`entity`; also for an entity
  the caller's role does not load). No active session: 42501 as everywhere.
- **Operators:** `scripts/restore.sh` rotates the log (`RESTORED`); `SELECT warehouse_sync.rotate_log('RESET')` as `supabase_admin` makes
  every phone reload.

### Sessions: the refresh lifetime and the break-glass code (migration 126, 2026-10-26)

No function changes its arguments or the shape of an answer; the app needs no change. What changed is how long a refresh token's session lasts and one more code that `operator-otp/verify` accepts.

- **Session lifetime.** `refresh_jwt_token` and the sign-in answers (`operator_verify_otp`, `operator_central_exchange`) return the same fields as before (`access_token`, `expires_at` and `expires_in` of the access token, `refresh_token`; the refresh token's own end is not an answer field and the app does not read it). A session of an active, approved profile now ends `session_idle_seconds` (default 30 days) after its last refresh, never later than `session_max_seconds` (default 90 days) after sign-in; before, it ended 7 days after sign-in whatever the use. Any other active profile keeps the fixed 7 days. A refresh of a session past its absolute end answers by raising `Session expired` (`P0001`), the definitive answer the app already treats as "sign in again" (`isDefinitiveRefreshException`); every other rejection is still the data answer `{success:false, message:'Invalid refresh token'}`. Switching a user off (`update_user_status(false)`) deletes their sessions as before. Operator view and the two keys: [OPERATOR_INSTALL.md](OPERATOR_INSTALL.md), "Authentication and OTP limits", Sessions.
- **Per-source limits.** The answers of `operator-otp/request` and `/verify` are unchanged (429 "Too many OTP requests. Try again later."); the two limits per address (30 requests, 20 failed verifications an hour) are now `auth_config` keys, and a listed address gets more requests ([OPERATOR_INSTALL.md](OPERATOR_INSTALL.md), "The facility's own Wi-Fi address").
- **Break-glass code.** `operator-otp/verify` (`operator_verify_otp`) also accepts a six-digit code the operator made for an active administrator with `scripts/break-glass-admin.sh`: the same request, the same `{success:true, data:{action:'login', user, session}}` answer, and `invalid_otp` (400 "Invalid or expired OTP") for a wrong, used, expired or ended code. While such a code is open for the number, `operator-otp/request` answers `{success:true, ...}` ("OTP sent successfully") even when the SMS provider refuses the request (otherwise 503 "SMS delivery unavailable"), so the app reaches its code screen. `public.operator_break_glass_open(p_phone_number)` (service role only) is what the edge function asks; the function that makes a code, `warehouse_security.break_glass_code`, is for `supabase_admin` alone and is not an API.

### Break-glass sign-in (`operator-otp/break-glass`, migration 132)

For a worker whose session has ended while neither the association's sign-in nor SMS can be used. The operator makes a one-time code on the
facility's server (`scripts/break-glass-admin.sh <number>`: administrator, supervisor or staff, never a customer); the app's Sign in screen
has the link "Sign in with a code from your facility", which asks for the facility, the mobile number and the code.

- **Request.** `POST {facility}/functions/v1/operator-otp/break-glass`, no session needed (public like `verify`), JSON `{"phone_number": "9XXXXXXXXX" (10 digits, `91` or `+91` allowed), "code": "NNNNNN" (six digits)}`. It may go over the LAN path (plain HTTP): the code is single use and valid 10 minutes, and nothing else restricts the transport. To a server that says it encrypts, an app sends it there only sealed ([Encryption on the LAN path](#encryption-on-the-lan-path-wh-701-migration-323), item 6).
- **Success, 200.** The shape of `verify`: `{"success": true, "data": {"action": "login", "user": {...the user_profiles row...}, "session": {"access_token", "expires_at", "expires_in", "token_type", "refresh_token", "session_ends_at"}}}`. The app stores it as after any facility sign-in.
- **Session length the app must respect.** The session ends **24 hours** after this sign-in (`session.session_ends_at`, an ISO timestamp), whatever the use. `refresh_jwt_token` keeps working until then and never extends the end; afterwards a refresh is refused (the data answer `{success:false, message:'Invalid refresh token'}` or the raised `Session expired`, both already "sign in again"), and signed-in calls answer 42501 "Session expired or revoked". The app signs the worker out at `session_ends_at` (or on that refusal) and shows the Sign in screen.
- **Refusals.** `{"success": false, "error": "<text>", "code": "<code>"}`: `invalid_code` 400 (wrong code, no code open, an unknown number, or the number of a customer or other non-worker, all answered alike so that a probe learns nothing; "Invalid facility code"), `code_used` 400, `code_expired` 400, `code_locked` 400 (five wrong tries ended it; all three: ask the operator for a new code; these three are answered only to someone who presents the code that was issued, a wrong code always gets `invalid_code`). There is no `customer_not_allowed`: a customer can never sign in with a code, and gets `invalid_code`. `rate_limited` 429 (the per-address failed-verification limit, as `verify`: "Too many OTP requests. Try again later."), `invalid_request` 400 (the number or code is malformed), 503 when the facility is not in operator mode or the database does not answer. Every refusal except `rate_limited` and `invalid_request` counts as a failed verification of the caller's address.
- **Also.** `operator-otp/verify` (the older SMS code screen) accepts the same codes for the same workers and gives the same 24 hour session. `operator-otp/request` on an installation with no SMS provider (central sign-in alone) answers 503 `{success:false, code:'sms_not_configured', error:'SMS sign-in is not set up on this facility. Use the association sign-in.'}`.
- **Database.** `public.operator_break_glass_sign_in(p_phone_number, p_code, p_ip_address)` is for the service role only (the edge function), like `operator_verify_otp`, and is not in `authorize_rpc`; the function that makes a code, `warehouse_security.break_glass_code`, is for `supabase_admin` alone and is not an API.

### Signed-in devices: list and sign out one device (migration 140)

A person keeps at most the **newest 10 sessions** (one per signed-in device). A sign-in first deletes that person's expired sessions, and
one that would still make an 11th deletes the session used least recently (and the tokens recorded for it, so neither its current nor an earlier refresh token is accepted again); the app shows the
Sign in screen on that device the next time it calls. A refresh never creates or deletes a session. Each session records the sign-in's
source address (`CF-Connecting-IP`, IPv4 or IPv6, else none), the user agent (cut to 300 characters) and when it was last refreshed.

- **Sign-in parameters (all optional).** `operator_verify_otp`, `operator_central_exchange` and `operator_break_glass_sign_in` take a last
  parameter `p_user_agent text`; the source address is the `p_ip_address` they already take. The edge functions (`operator-otp/verify`,
  `operator-otp/break-glass`, `central-exchange`) send both from the request headers. The previous signatures stay (they pass no user
  agent), so an edge function that was not updated keeps working; answers are unchanged. These are service-role RPCs, not app calls.
- **`list_user_sessions(p_user_id uuid)`** (`user_profiles.id`). Administrators; supervisors for everyone but administrators. Others:
  42501 `Administrator required`. Answer, newest session first, unexpired sessions only:

  ```json
  {"success": true, "data": {"sessions": [
    {"id": "uuid", "user_agent": "WarehouseApp/1.2 (Android 15)", "device_name": "Samsung SM-A156E · 7F3A",
     "created_ip": "203.0.113.0/24", "created_at": "2026-11-01T10:00:00+00:00",
     "last_refreshed_at": "2026-11-01T10:30:00+00:00", "expires_at": "2026-12-01T10:30:00+00:00", "is_current": true}]}}
  ```

  `device_name` is the phone's own name (migration 248) or `null` when none is stored. `created_ip` is masked (IPv4 to its /24 as `a.b.c.0/24`, IPv6 to its /48 as `x:y:z::/48`; the full address is never returned) and `null`
  when none was recorded. `last_refreshed_at` is the sign-in time for a session never refreshed. `is_current` is true for the session the
  request itself is signed in with (`session_id` of the access token), so for another person's list it is false everywhere. Refusals are
  `{success:false, error, message}`: `NOT_FOUND` (unknown or deleted person), `INVALID_INPUT` (null id), `PERMISSION_DENIED` (a supervisor
  asking for an administrator's sessions).
- **`list_own_sessions()`** (no parameters; WH-432, topic `own_sessions_list`). Any signed-in active role (`admin`, `supervisor`, `staff`,
  `customer`); inactive, soft-deleted, or unauthenticated callers are refused (`42501`). Reads `auth.uid()` and `auth.jwt()->>'session_id'`
  (never accepts a user ID); `service_role` without a `sub` claim returns `{"success": true, "data": {"sessions": []}}`. Returns up to 10
  newest unexpired sessions (`ORDER BY created_at DESC, id LIMIT 10`) in the exact same row shape as `list_user_sessions`.
- **`revoke_session(p_session_id uuid)`** (`id` from the list). The session's owner (any role, customers included), an administrator, or a
  supervisor for a session of anyone but an administrator. Deletes the session and the tokens recorded for it; the access token of that device
  fails `check_session` (42501 `Session expired or revoked`) at once. Answer `{success:true, revoked_current:<bool>}`, where
  `revoked_current` is true when the session signed out is the one making the request (the app then goes to the Sign in screen). An unknown
  id, and a session the caller may not revoke, get `{success:true, revoked_current:false}` and nothing changes, so the answer does not tell
  whether a session exists; to an administrator (or the service key) an unknown id is `{success:false, error:'NOT_FOUND', message}`. `null`
  is `INVALID_INPUT`. Each deletion is written to `audit_log` (`table_name='refresh_sessions'`, `action='REVOKE'`, `user_id` = the caller,
  `old_data` = session id and owner).
- All three are granted to `authenticated` and the service role, guarded by `authorize_rpc` (`list_user_sessions` with the user-management
  group, `list_own_sessions` and `revoke_session` for any signed-in active account), and classified in `tests/role_allowlist.sql`. Tests:
  `tests/session_devices_140.sql`, `tests/own_sessions_list_432.sql`.

### The LAN address in `get-config` (`urls.lan`, 2026-10-26)

`get-config` (signed-in users only) carries one more field in `data.urls` while the operator has the LAN fallback on
(`bash scripts/lan.sh on`, [OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#lan-fallback-plain-http-on-the-warehouse-network)):

```json
"urls": { "api": "...", "storage": "...", "auth": "...", "lan": "http://192.168.1.20:8080" }
```

- **Optional.** `urls.lan` is absent while the fallback is off, and also when the configured address is not a private IPv4 address or
  the port is invalid (a damaged value is left out, never offered). A client treats a missing `urls.lan` as "no fallback" and removes
  an address it saved earlier (and any address typed in Settings).
- **`get-public-config` never has it.** That answer is readable by anyone on the internet; the facility's LAN address is for its own
  signed-in users. A client refreshes the saved address from every successful `get-config`, which also comes back over the LAN path.
- **Format.** `http://<IPv4 in 10/8, 172.16/12 or 192.168/16>:<port>`, the port always explicit (1024-65535), no path, no trailing slash.
  Validate it on the client with the same rule (`functions/_shared/lan-url.ts`) and refuse anything else, a typed address included.
- **Plain http, by owner decision (2026-10-26).** It is an origin with no path. It serves the same `/rest/v1`, `/storage/v1` and
  `/functions/v1` routes as the public origin. A client uses it only after a transport failure of the public path (the request is
  rejected, no answer in time, or HTTP 530 from Cloudflare), never when the public path works, and never resends a write that may have
  been applied (the lost-answer rule, [Request codes](#request-codes-and-get_submission_result-owner-decision-d22-one-rule-for-a-lost-answer)).
  Tokens and signed URLs are the same on both paths, and the identity of the installation (`instanceId`, the canonical origin, the
  token store key and the client URL) stays the public origin: the transport rewrites only scheme, host and port and keeps path and query,
  also in URLs the server hands out (storage signed URLs, the `pdf_url` of the PDF functions, which are built on the canonical host).

#### What the client does with the LAN path (the hand-off for the app; stable)

These are the rules the server is built to and tested against. `urls.lan`, the `X-Warehouse-Path` header and the status codes below
are stable: they are the interface, and a change to them is announced here.

1. **Which path answered.** The response header `X-Warehouse-Path` is `lan` or `public` on every answer the gateway makes: success and
   401/403/404/413/429/502/503/504, and the preflight. Answers that Cloudflare makes (530, 52x) do not carry it; a public-path error
   **without** the header is a Cloudflare or tunnel failure, not the server. The LAN `403` (an HTML page, not JSON) carries it.
   Every answer of `/rest/v1/` and `/functions/v1/`, and every error the gateway makes itself, also says `Cache-Control: no-store` on both
   paths (WH-768): no part of the phone may keep it outside the app's locked copy. Files of `/storage/v1/` keep the value they were
   uploaded with (`max-age=3600` for the server's own PDFs).
2. **Probe before sending credentials to the LAN origin.** `GET <lan>/functions/v1/get-public-config` with no `Authorization` header.
   Accept the path only if the status is 200, `X-Warehouse-Path: lan` is present, and `data.instanceId` equals the saved
   `OperatorServer.instanceId`. Liveness only: `GET <lan>/functions/v1/hello` (public, 200, body `"Hello from Edge Functions!"`).
   Both count against the functions bucket (100 at once, then one every 0.6 s, per phone). The body's `canonicalOrigin` is the public
   https origin: do not apply the bootstrap origin-equality check to the LAN origin. The request must carry the host the way the URL
   writes it (`Host: <address>:<port>`, which any HTTP client does by itself): see the status codes.
3. **Check it while the internet is up.** While the phone is on Wi-Fi and the public path works, the app is to probe the saved LAN
   address (item 2, no credentials) about once a day and to show "reachable", "refused" or "unreachable" in Settings, so a wrong range,
   client isolation or a stale address shows before the outage and not during it. The server asks nothing more for this than to keep
   `urls.lan` and `X-Warehouse-Path` stable.
4. **The address can change** (DHCP). The probe is also what stops a phone from sending tokens to whichever device now holds an old
   address. The operator reads the current address with `bash scripts/lan.sh status` or `node scripts/doctor.mjs --local`
   (`LAN address for the app: http://...`).
5. **Status codes specific to the LAN path.**
   - `403` with `X-Warehouse-Path: lan` (nginx's HTML page): this phone's address is outside the allowed range. The LAN is unusable from
     this network. Do not retry in a loop.
   - `404` with `X-Warehouse-Path: lan` and the JSON body `{"message":"no Route matched with those values"}` on a path that exists on the
     public origin: the request carried another `Host` than the server's own address (the listener is pinned to it). The client used a name
     or another address for it. Treat the path as unusable.
   - Connection refused or a timeout: the listener is down or the address is stale. The LAN is unusable.
   - **`401` with a gateway key message (`{"message":"Unauthorized"}` or `{"message":"No API key found in request"}`) received over the LAN
     path: mark the LAN path unusable and do not end the session.** Ending the session is right only on the public path. Over the LAN it
     means the `gateway-lan` container holds other keys than the installation (after `rotate-keys.sh`, until it is recreated), and
     sign-in needs the internet, so signing the phone out would leave it unable to work until the line is back.
   - `429` and 5xx are answers from the server, not transport failures: they do not trigger a switch of path.
6. **Limits on the LAN path are per phone**: REST is a burst of 1800, then 30 a second; functions a burst of 100, then one every
   0.6 s. `429` carries `Retry-After: 1`.
7. **Sign-in.** `central-exchange` goes over the public path only. **`operator-otp` (`request`, `verify` and, since migration 132, `break-glass`) may go over the LAN path, for
   a worker's break-glass sign-in during an outage (the app's own entry is `break-glass`, which needs no SMS request):** with no internet the SMS provider cannot be reached, and while the operator has
   made a break-glass code for the number, `operator-otp/request` answers the normal success body ("OTP sent successfully") even though no
   SMS was sent, as in the break-glass item above, so the app reaches its code screen; any other number gets 503 "SMS delivery
   unavailable". The request can take up to 10 seconds to answer in that case (the provider call has a 10-second limit). The code
   is typed in clear on the Wi-Fi (valid 10 minutes, once). The refresh RPC (REST) may use the LAN path.
8. **Writes** are never resent after a transport failure or a switch of path (the lost-answer rule above).

### Signing on the LAN path (WH-133, migration 163)

From this release every request on the LAN path (`urls.lan`) is signed by the phone and every answer by the server, with the
**warehouse network key** of the phone's session (HMAC-SHA256). The server side is `docker/lan-signer/signer.ts` (the canonical strings
are its `canonicalRequest`, `canonicalAnswer`, `canonicalProof`); the app mirrors this section exactly. The public (https) path is
unchanged. It replaces rule 2 of the hand-off below (the `instanceId` probe) with the proof in item 3.

1. **The key.** 32 bytes, sent as 64 lowercase hex characters; its id is the session id (a UUID, lowercase), the `session_id` claim of
   the access token. Use the 32 decoded bytes as the HMAC key. It is delivered:
   - in every sign-in answer that makes a new session (`operator-otp/verify`, `operator-otp/break-glass`, `central-exchange`; any answer
     whose session comes from `warehouse_security.issue_session` without a session id): `data.session.lan_key_id` and
     `data.session.lan_key`, beside `access_token` and
     `refresh_token`. A refresh answer (`refresh_jwt_token`) never carries it; the key stays the same across refreshes.
   - in the signed-in `get-config` answer as `data.lanKey: { "id": "<uuid>", "key": "<64 hex>" }`, only when the request came over the
     public https address. It is absent over the LAN path, on a plain-http public address, and when the session has ended.
   Keep it with that facility's session tokens and remove it with them. Never send it to another facility or another origin.
2. **Hex and hashes.** Every hash and signature is lowercase hex. `sha256(body)` is SHA-256 of the body bytes exactly as sent or as
   received after the transport's own decompression (what `arrayBuffer()` gives); an empty body is
   `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`. Times are whole Unix seconds in decimal, no leading zero.
   Lines are joined with `\n` (LF), no newline at the end, encoded as UTF-8 (every part is printable ASCII).
3. **Identity proof before any credential** (replaces the `instanceId` check). `GET <lan>/functions/v1/get-public-config`, no
   `Authorization`, with `X-Lan-Key-Id: <key id>` and `X-Lan-Challenge: <64 hex, 32 fresh random bytes>`. A good answer has status 200,
   `X-Warehouse-Path: lan`, `X-Lan-Server-Time: <seconds>` and `X-Lan-Proof: <hex>` where
   ```
   proof = HMAC(key, "WH-LAN-PROOF-1\n<key id>\n<challenge>\n<X-Lan-Server-Time>\n<status>\n<sha256(body)>")
   ```
   and `data.instanceId` is the saved one. Compare the proof in constant time. Anything else (no or wrong proof, another status, an
   unsigned 403 `lan_key_unknown`) means "another device" (or a key the server no longer has): send nothing with credentials to that
   address. Keep `offset = X-Lan-Server-Time - local seconds at receipt` for item 4.
4. **Every other request is signed.** Headers:
   - `X-Lan-Key-Id`: the key id;
   - `X-Lan-Time`: `local seconds + offset` (the offset from the last proof or the last signed answer);
   - `X-Lan-Request-Id`: 32 lowercase hex characters, 16 fresh random bytes per request (a retry is a new request with a new id);
   - `X-Lan-Signature`: `HMAC(key, canonical request)`, where the canonical request is
   ```
   WH-LAN-REQ-1
   <METHOD, upper case>
   <request target: path and query exactly as on the request line, e.g. /rest/v1/rpc/save_grn or /rest/v1/items?select=id&limit=50>
   <key id>
   <X-Lan-Time>
   <X-Lan-Request-Id>
   <sha256(request body)>
   accept:<value>
   accept-profile:<value>
   apikey:<value>
   authorization:<value>
   cache-control:<value>
   content-profile:<value>
   content-type:<value>
   prefer:<value>
   range:<value>
   x-upsert:<value>
   ```
   Each header value with leading and trailing spaces and tabs removed, empty when the header is not sent; names exactly as listed,
   in this order. **Only these ten headers reach the server** (others, `x-client-info` and `user-agent` included, are dropped), so set
   every one you need explicitly, `Content-Type` whenever there is a body; a header that the platform adds and the signature does not
   cover breaks it. The target must be in the form a WHATWG `URL` gives (`url.pathname + url.search`, no `#`, nothing that a URL parser
   would re-encode, no `..`); otherwise the request is refused (`lan_malformed` or `lan_request_target`). The body is hashed whole, so
   a body must be bytes the app knows (a string, an ArrayBuffer); a multipart body that the platform builds cannot be signed. A bearer
   token must belong to the same session as the key (`lan_session_mismatch`). Do not set `Accept-Encoding`.
5. **Every answer to a signed request is signed** (the inner server's own 401/403/404/413/429/502/503/504 and the signer's refusals
   after the signature checked out included). Headers: `X-Lan-Request-Id` (echo), `X-Lan-Server-Time`, `X-Lan-Signature` =
   ```
   HMAC(key, "WH-LAN-ANS-1\n<key id>\n<the request id the phone sent>\n<X-Lan-Server-Time>\n<status>\n<sha256(body)>\n
     content-disposition:<v>\ncontent-range:<v>\ncontent-type:<v>\nlocation:<v>\npreference-applied:<v>\nretry-after:<v>\n
     www-authenticate:<v>\nx-request-id:<v>")
   ```
   (one string; the line breaks inside the block are only for reading; values as in item 4, empty when absent). Only these eight
   answer headers, `X-Warehouse-Path`, `Cache-Control` (not signed) and the `X-Lan-*` headers are passed on. Use the request id the phone sent, not the echo. Check
   the signature in constant time over the whole body before using any of it; on success, update the offset from `X-Lan-Server-Time`.
6. **Refusals and unsigned answers.** The signer's refusals are JSON `{"message", "code"}` with `X-Warehouse-Path: lan`:

   | Status | `code` | Signed | When |
   |---|---|---|---|
   | 403 | `lan_not_signed` | no | no `X-Lan-Signature` on a request that needs one |
   | 403 | `lan_malformed` | no | a signature header or the target is malformed |
   | 403 | `lan_key_unknown` | no | the key id is not a live session's |
   | 403 | `lan_signature` | no | the signature does not match |
   | 413 | `lan_body_too_large` | no | body over 50 MB (or over the limit of an unsigned request) |
   | 503 | `lan_key_lookup`, `lan_busy` | no | the key could not be read; no room in memory for the body (after up to 10 s of waiting), or the upload was too slow (over 2 minutes in all) |
   | 403 | `lan_time` | yes | `X-Lan-Time` more than 300 s from the server's clock, or before the signer started (never after the latest time it accepted before a restart) |
   | 403 | `lan_request_target` | yes | the target is not in canonical form |
   | 403 | `lan_replayed` | yes | the key id and request id were used in the last 10 minutes |
   | 403 | `lan_session_mismatch` | yes | the bearer token is another session's |
   | 503 | `lan_busy` | yes | too many request ids remembered, or no room in memory to pass the request on or for its answer. In the last case the request has run: `lan_busy` never says that nothing was done |
   | 503 | `lan_state` | yes | the signer could not record the request's time (its replay mark); nothing was passed on |
   | 502, 504 | `lan_upstream`, `lan_answer_too_large`, `lan_timeout` | yes | the inner server failed |

   gateway-lan's outer server also answers unsigned, with `X-Warehouse-Path: lan`: 403 `lan_address` (outside `LAN_CIDR`), 404 (wrong
   `Host`), 413, 429, 502 `lan_signer_down`, 504. A 403 is never a sign-out. An unsigned or wrongly signed answer to a signed request is
   not the server's own: discard it and leave the LAN path. A request is never resent on the LAN path (a write ends as a lost answer).
7. **Requests without a signature.** Exactly these (method and target as written, no query): `GET /functions/v1/hello`,
   `GET /functions/v1/get-public-config` (the proof of item 3, or a plain answer without one), `GET /rest/v1/` (the operator's key check)
   `POST /functions/v1/operator-otp/break-glass` (at most 4 KB; no key exists yet), `POST /functions/v1/pairing-redeem` (at most 1 KB;
   local-only facilities, WH-146: its answer has its own proof and encryption), and `GET /app` and `GET /app/warehouse.apk` (the download
   page; no credential is passed on; the package is checked against `X-Apk-Sha256`). Their answers are not signed, except the proof.
   This break-glass answer carries the new session's key in clear over the Wi-Fi (accepted for older apps; that session lasts 24 hours at
   most). An app that knows the server encrypts uses the sealed sign-in instead (item 6 of the next section).

### Encryption on the LAN path (WH-701, migration 323)

The signer also takes a request, and gives its answer, as one encrypted message ("version 2"). It is on by default and said by the server
(item 7). An app that holds a session's key may ask any server for the key proof, `GET /lan/2/proof` (item 3): a phone that was paired
before its server encrypted learns it that way. It sends nothing to `POST /lan/2` or `POST /lan/2/code` before the server has said that
it encrypts: over https, in a pairing answer or by a passed proof; for `/lan/2/code` the QR code of item 8 counts too. Where the
encryption is off, and on an older server that signs (migration 163), all three addresses get the unsigned 403 `lan_not_signed` of any
address the signer does not know; a server from before the signing answers the gateway's 404. Neither is proof of anything: it does not
make a phone that knows the server as encrypting go back (item 7). The signed requests above stay as they are for every session that sends
no encrypted one (item 5). The code is `docker/lan-signer/envelope.ts`, `server-key.ts` and `signer.ts`:

1. **Request and answer.** `POST <lan>/lan/2`, the body an envelope. A sealed answer is HTTP 200, `application/octet-stream`; the real
   status and headers are inside.
   ```
   header = "WHL2" | type (1 byte: 1 request, 2 answer) | key id (16) | time (8, Unix seconds) | rid (16)  [| sid (16), answers only]
   plain  = length of meta (4) | meta (JSON, at most 16,384 bytes) | the HTTP body
   body   = plain in chunks of 1,048,576 bytes (only the last may be shorter), each AES-256-GCM ciphertext | tag (16)
   ```
   Numbers are big-endian. `rid` is 16 fresh random bytes per request and takes the place of the request id, `sid` 16 per answer.
   Request meta is `{"m": method, "t": target, "h": {...}}` with all ten headers of item 4 above, answer meta `{"s": status, "h": {...}}`
   with all eight of item 5; an absent header is an empty string, and any other or missing name is refused.
2. **Keys.** From the session's warehouse network key `K`, one key per message: HKDF-SHA256 with salt `rid` and info `WH-LAN-2 req` for
   a request, salt `rid | sid` and info `WH-LAN-2 ans` for an answer. The nonce of chunk i is 7 zero bytes, i (4 bytes), and 1 for the
   last chunk or 0; the additional data of every chunk is the header.
3. **Key proof.** `GET <lan>/lan/2/proof` with `X-Lan-Key-Id` and `X-Lan-Challenge` as in item 3 above; the answer is 200 with no body,
   `X-Lan-Server-Time` and `X-Lan-Proof` =
   `HMAC(K, "WH-LAN-PROOF-2\n<key id>\n<challenge>\n<X-Lan-Server-Time>\n<instance id>")`, the instance id exactly as
   `get-public-config` gives it (a UUID in lower case).
4. **Checks and refusals.** The time window, the memory of request ids, the replay mark and the rules for the target and the token are
   those of the signed requests, with one memory for both. Time and replay are checked once chunk 0 has opened, before the other
   chunks, and nothing is passed on before the last chunk has opened. The limits (50 MB, 52 MB) count the HTTP body, not the envelope.
   The codes are those of item 6 above, sealed where item 6 says signed, plus an unsealed 403 `lan_seal` (a chunk does not open).
   `lan_malformed`, `lan_key_unknown`, `lan_key_lookup` and 413 are never sealed; `lan_busy` is sealed once chunk 0 has opened. A
   `Content-Length` that is not the real length, and a GET or HEAD with a body, are `lan_malformed`.
5. **No way back to the readable format.** The session is marked in the database (migration 323) when its first sealed request is
   accepted, before that request is passed on. From then on a signed request of that session, and the proof of item 3 above for its key,
   get an unsigned 403 `lan_sealed_only`; nothing clears the mark while the session lives. A signed request that was passed on before
   that still gets its answer. When the mark cannot be written, the sealed request is refused (sealed 503 `lan_state`) and not passed on.
   A session that never sends a sealed request is not affected.
6. **Sign-in with a code, sealed.** `POST <lan>/lan/2/code`, for a phone that has no session. It is sealed to the server's X25519 public
   key `P`, which the phone has from item 7 or from a QR code (item 8). For each attempt the phone makes a new key pair, with the public
   half `E`:
   ```
   header = "WHL2" | type (17 request, 18 answer) | name (16: the start of sha256(P)) | time (8) | rid (16)  [| sid (16), answers only]
   body   = request: header | E (32) | one chunk        answer: header | one chunk
   S      = HKDF(X25519(own private key, the other public key), salt E | P, info "WH-LAN-2 code")
   key    = request: HKDF(S, salt rid, info "WH-LAN-2 code req")   answer: HKDF(S, salt rid | sid, info "WH-LAN-2 code ans")
   ```
   The chunk is that of items 1 and 2 (it is the only and last one); its additional data is `header | E` for a request and the header for
   an answer. A shared secret of only zeros is refused, on both sides. Inside, the meta is `POST /functions/v1/operator-otp/break-glass`
   and the body the JSON of [Break-glass sign-in](#break-glass-sign-in-operator-otpbreak-glass-migration-132); any other address is a sealed 403
   `lan_request_target`. At most 4,096 bytes of plaintext in a request and 65,536 in an answer. The answer is that function's own, a refusal
   included, and a successful one has the facility beside the session: `data.facility: { "origin": "https://...", "name": "...",
   "instance_id": "<uuid>" }`. Unsealed refusals: 403 `lan_malformed`, `lan_key_unknown` (sealed to another key than this server's),
   `lan_seal` (it does not open), 413, 503 `lan_busy`, and gateway-lan's 429 (4 at once from one address, then one every 10 seconds).
   A refusal of the signer or the gateway leaves the code unused. The readable way of "Requests without a signature" stays for older apps.
7. **What the server says.** Only while the signer encrypts:
   - `capabilities.lanEncryption: true` in `get-public-config` and in `get-config` (there the only entry of `data.capabilities`). It is
     absent, not false, otherwise.
   - `lanServerKey`: `P`, 64 lowercase hex characters, in the `data` of both, only when the answer goes over https through the public
     address, never over the LAN path or a plain-http address. A phone takes the key from nowhere else than https, a pairing answer or a QR code.
   - In a local-only facility, in the encrypted session of a [pairing answer](#local-only-facility-pairing-and-server-alerts-wh-146):
     `lan_encryption: true`, `instance_id` and `lan_server_key`.

   An app that was told so sends this server no signed (readable) request and no readable sign-in code any more. It goes back only after an
   https answer without `lanEncryption` or, in a local-only facility, which has no https, after the encrypted answer of a new pairing without
   `lan_encryption`; nothing it receives in clear on the LAN path changes that. `rotate-keys.sh` makes a new `P`.
8. **The QR code of a sign-in code.** `scripts/break-glass-admin.sh` shows it while the encryption is on. JSON, exactly these fields:
   `{"v":1,"kind":"signin","addr":"http://<lan address>:<port>","instance_id":"<uuid>","code":"<six digits>","phone":"<ten digits>","key":"<P>"}`.
   A phone refuses an answer whose `data.facility.instance_id` is not the `instance_id` of the QR code.

## Writes: refusals, version tokens, request codes and locks

Rules shared by the dispatch, GRN, invoice and order writes. History: migrations 120, 121 and 124 (2026-10-20 and 21).

### Order, dispatch, GRN and invoice review fixes (migration 120, 2026-10-20)

Same signatures and grants as before (one new RPC, `get_submission_result`). Every new answer field and request option is
optional: an app that does not read or send it works as before.

### Review decisions (migration 121, 2026-10-20)

Server side of the owner decisions D1 to D18, D23 and D24 on dispatch, GRN, invoice and order writes. Every new request key and
trailing parameter is optional (absent: no check, the call behaves as before); every new answer field is optional to read. `fas-sync`
sends no version token, so D1 never refuses it; its date pushes go through D3 (and D23), its weight pushes through D2, and it never
sends a GRN number on an edit (D6).

### One refusal envelope

Every new refusal has the shape of `NUMBER_TAKEN`, plus `message`; its fields are top-level keys:

```
{ "success": false, "error_code": "WH409", "reason": "<CONSTANT>", "error": "<English sentence>", "message": "<same sentence>", ...fields }
```

The app switches on `reason`, not on the English. It is built by `warehouse_security.refuse(reason, text, fields)` (not granted to any
app role). A refusal is returned before the function's first write. The refusals that can only be known after a write (`RATES_NEED_MANAGER`,
`RATES_WOULD_DROP`, `TOTAL_CHANGED`) are raised as `rate_fail` with the refusal in `DETAIL`; the handler of `update_grn`, `update_invoice`
and `save_invoice_internal` rolls the whole block back and answers it (nothing is saved). The three legacy length refusals of the GRN
(`item_name_too_long`, `packaging_too_long`, and new `registration_too_long`, which the dispatch create and `update_dispatch_smart` also answer, limit 20 since migration 130) keep the older shape `{success:false, error, error_code, data:{limit, index?}, message}`. The dispatch create and `update_dispatch_smart` also answer `registration_invalid` ("Registration must be text") for a vehicle sent as a JSON object, array or boolean; its data is `{field}` (`field: 'registration'`), not `{limit, index?}`. A JSON number is stored as text.

| `reason` | Returned by | Fields (top level) | English `error` |
|---|---|---|---|
| `STALE_RECORD` | `update_dispatch_smart`, `update_grn`, `update_invoice`, `update_order_item_quantity`, `remove_item_from_order` | `what` (`dispatch`, `grn`, `invoice`, `order_line`), `id`, `expected_updated_at`, `current_updated_at` | Someone else changed this {dispatch / GRN / invoice / order line}. Open it again. |
| `LOT_INVOICED` | `update_grn` | `line_id`, `item_name`, `invoice_no`, `inv_fin_year`, `fields` (list of `item`, `packaging`, `weight`) | {item} is on invoice {no}. Item, packing and weight can't be changed. Delete or edit the invoice first. |
| `LOT_DISPATCHED` | `update_grn` | `line_id`, `item_name`, `fields` (`item`, `packaging`) | {item} has been dispatched. Its item and packing can't be changed. |
| `DISPATCH_INVOICED` | `update_dispatch_smart` | `dispatch_no`, `invoice_no`, `inv_fin_year`, `fields` (`disp_date`, `disp_no`) | Dispatch {no} is on invoice {inv}. Its date and number can't be changed. Delete or edit the invoice first. |
| `DISPATCH_DATE_FUTURE` | dispatch create, `update_dispatch_smart` | `date`, `today` (IST day, `YYYY-MM-DD`) | A dispatch can't be dated in the future. Today is {today}. |
| `GRN_DATE_FUTURE` | `save_grn`, `update_grn` (when the day changes) | `date`, `today` (IST day, `YYYY-MM-DD`) | A GRN can't be dated in the future. Today is {today}. |
| `GRN_PHOTO_REQUIRED` | `delete_grn_image`, `update_grn` | `gr_no` (and `grn_id`, `image_id` from `delete_grn_image`) | A GRN needs at least one photo. Add another before deleting this one. |
| `DISPATCH_NUMBER_SPACES` | dispatch create, `update_dispatch_smart` (a changed number), `check_dispatch_exists` | `number` | A dispatch number can't contain spaces. |
| `GRN_NUMBER_SPACES` | `save_grn` | `gr_no` | A GRN number can't contain spaces. |
| `SENDER_REQUIRED` | `save_grn` (a new GRN: the sender name is NULL or blank); `update_grn` (the GRN would be left with a blank sender name, whatever it held before; an argument left NULL keeps the stored value). `fas-sync` is recognised only when both hold: the connection's login (`session_user`) is `supabase_admin`, and the transaction has `fas.session` set and not blank; a call through the API, or from a `fas-sync` target whose `write_user` is not `supabase_admin`, is not. On a new GRN, `fas-sync` with no sender saves with the customer's name as the sender name. On an edit, two saves may leave a sender that is already blank as it is: `fas-sync`'s updates, and a save that changes only the rates (`p_rates` sent, every other field and photo as `update_grn` would store it equal to what is stored: WH-250, WH-251); both are still refused when they change a filled sender name to blank (WH-248). | none | Sender name is required |
| `SUPERVISOR_REQUIRED` | `save_grn` (a new GRN: no supervisor id, or the supervisor name is NULL or blank); `update_grn` (the GRN would be left without a supervisor id or name, whatever it held before; an argument left NULL keeps the stored value, so an edit may complete a half-filled supervisor. `fas-sync`'s updates and a save that changes only the rates, as for `SENDER_REQUIRED`, may leave the supervisor as stored, and are refused when they change it and leave it without an id or a name; WH-248) | none | Supervisor is required |
| `DISPATCH_BEFORE_GRN` | dispatch create, `update_dispatch_smart` | `date`, `gr_no`, `grn_date` (the latest GRN day among the lots) | The dispatch date {date} is before GRN {gr_no} ({grn_date}). |
| `GRN_DATE_AFTER_DISPATCH` | `update_grn` | `gr_no`, `date`, `first_dispatch_date`, `dispatch_no` | GRN {gr_no} can't be dated {date}: dispatch {no} took goods from it on {first}. |
| `GRN_DATE_LOCKED` | `update_grn` | `gr_no`, `date`, `invoice_no`, `inv_fin_year` | This GRN is invoiced. Delete or edit the invoice first. |
| `ORDER_CHANGED` | dispatch create | `source_order_id`, `expected_updated_at`, `current_updated_at` | This order changed after you opened it. |
| `GRN_NUMBER_LOCKED` | `update_grn` | `gr_no` (stored), `requested` | The GRN number can't be changed. Delete the GRN and enter it again. |
| `GRN_HAS_STOCK` | `save_invoice` (both signatures), `update_invoice` | `gr_no`, `stock` (sum of the lots' stock), `lots` (lots with stock) | GRN {gr_no} still has {stock} in stock. Dispatch it first, then make the invoice. |
| `GRN_INVOICED` | `update_grn` | `gr_no`, `invoice_no`, `inv_fin_year` | GRN {gr_no} is on invoice {no}. A line can't be added. Delete the invoice first. |
| `RATES_NEED_MANAGER` | `update_grn` (staff only) | `gr_no`, `rates` (count dropped), `items` (their item names) | Ask a manager to make this change: it would remove a rate that was set for this GRN. |
| `RATES_WOULD_DROP` | `update_grn` (administrators and supervisors) | `gr_no`, `rates` (count), `items` | This change removes the rate set for this GRN. Set a new rate in Rates. |
| `LINE_ON_ORDER` | `update_grn` | `line_id`, `item_name`, `customer_name` | {item} is on {customer}'s order. Remove it from the order first. |
| `LINE_DISPATCHED_BEFORE` | `update_grn` | `line_id`, `item_name` | {item} was dispatched before, so this line can't be removed. |
| `DISPATCH_LINE_CHANGED` | `save_invoice(uuid,jsonb,jsonb[])`, `update_invoice` (a line of another GRN or of a deleted dispatch, not already on the invoice being edited; since WH-536, migration 261, no longer a line of a dispatch for another customer than the GRN's) | `dispatch_no`, `disp_trl_id` (the first such line in the order sent) | Dispatch {dispatch_no} changed after this invoice was started. Close the invoice and start it again. |
| `TOTAL_CHANGED` | `save_invoice(uuid,jsonb,jsonb[])`, `update_invoice` | `current_total`, `expected_total`, `lines` (`[{disp_trl_id, duration, no_of_days}]` as the server recomputed them) | The total is now {current}, not {expected}. Review the figures and save again. |
| `INVOICE_DATE_FUTURE` | `save_invoice(uuid,jsonb,jsonb[])`, `update_invoice` (only when the invoice day changes) | `date`, `today` (India days, `YYYY-MM-DD`) | An invoice can't be dated in the future. Today is {today}. |
| `INVOICE_PAIR_OTHER_YEAR` | `update_invoice` (a live document of a GST pair whose new date or `inv_fin_year` is in another financial year) | `first`, `second` (the two full numbers, lower first), `invoice_id`, `linked_invoice_id`, `fin_year` (the pair's), `new_fin_year` | This invoice has two documents, {first} and {second}. Their date can't move to another financial year. Delete both and make the invoice again. |
| `INVOICE_PAIR_OTHER_GRN` | `update_invoice` (a live document of a GST pair and another GRN than its own, paid or not, whoever the customer is; a partner that is cancelled or in another financial year is no pair; WH-726, migration 290) | `first`, `second` (the two full numbers, lower first), `invoice_id`, `linked_invoice_id`, `saved_gr_no` (the GRN it is saved with) | This invoice has two documents, {first} and {second}, so its GRN can't be changed. Choose GRN {saved_gr_no} again. |
| `INVOICE_HAS_PAYMENTS` | `update_invoice` (a payment refers to the invoice and the new GRN is another customer's; WH-726, migration 290). `cancel_invoice` and `delete_invoice` answer the same reason with their own text and keys. | `invoice_id`, `inv_no`, `inv_fin_year`, `invoice_label`, `saved_gr_no`, `saved_customer_name` (the GRN and customer it is saved with); no number of payments, because staff may edit an invoice and do not read payments | This invoice has payments recorded, so it can't be moved to another customer. Choose GRN {saved_gr_no} again, or another GRN of {saved_customer_name}. |
| `INVOICE_OTHER_CUSTOMER` | `record_payment` (the invoice has another customer than `p_expected_customer_id`, the one the payment form showed; nothing is recorded; WH-775, migration 297) | `invoice_id`, `inv_no`, `inv_fin_year`, `invoice_label`; no customer | This invoice now belongs to another customer, so the payment was not recorded. Close this screen and check which invoice the payment is for. |
| `INVOICE_AFTER_PAYMENT` | `update_invoice` (only when the invoice day changes) | `date` (the earliest payment day on the invoice or on the live other document of its GST pair, `YYYY-MM-DD`), `invoice_date` (the day asked for), `invoice_id`, `payment_invoice_id` | This invoice has a payment dated {date}. The invoice date can't be after it. (Payments without a `paid_on` day, from the old accounting link, are ignored.) |
| `INVOICE_BEFORE_DISPATCH` | `save_invoice(uuid,jsonb,jsonb[])`, `update_invoice` (only when the invoice day or the set of lines changes) | `invoice_date`, `dispatch_no`, `dispatch_date` (the latest dispatch of the lines; days as `YYYY-MM-DD`) | The invoice date {invoice_date} is before dispatch {no} ({dispatch_date}). |
| `DISCOUNT_TOTAL_ZERO` | `save_invoice(uuid,jsonb,jsonb[])`, `update_invoice` | `discount`, `total_before_discount` | A discount can't take the total to zero. To charge nothing, set the charge to 0 and give a reason. |
| `RATES_CHANGED` | `save_invoice(uuid,jsonb,jsonb[])`, `update_invoice` | `lines`: `[{disp_trl_id, fields, looked_up, current}]`, `fields` the names (`charge`, `labour_rate`, `tax`) that differ, `looked_up` as sent, `current = {charge, labour_rate, tax}` as the form would look them up now | The rates changed since you opened this invoice. Check the new figures. |

`invoice_no` is the integer invoice number of the live invoice (the first by financial year and number); the app writes it in its own
form. Order RPCs still answer `{success:false, message, error:{code:'ORDER_NOT_OPEN'}}` when the order is not open; the new order
refusals carry `error` as a string.

### The version token (D1, `STALE_RECORD`)

The token is the row's `updated_at`: `dispatch.updated_at`, `goodsreceived.updated_at`, `order_items.updated_at` (all bumped by their
existing `BEFORE UPDATE` triggers) and the new `invoice.updated_at` (`NOT NULL DEFAULT now()`, trigger `trigger_invoice_updated_at`;
every existing invoice has the migration time until it is edited; the app role has no column grant on it, it is read only through the
RPCs). The caller sends the string it read, unchanged:

- `update_dispatch_smart`: `p_dispatch_data->>'expected_updated_at'`. `update_invoice`: `p_invoice_data->>'expected_updated_at'`.
- `update_grn`, `update_order_item_quantity`, `remove_item_from_order`: a new last parameter `p_expected_updated_at timestamptz DEFAULT NULL`
  (the old signatures are dropped; a call without it, by name or by position, still works). A call that names it on a server without
  migration 121 fails with PGRST202: the app repeats it without the parameter.

Compared to the millisecond (`date_trunc('milliseconds', ...)`), so a JavaScript `Date` round trip survives. An absent or NULL token:
no check. A token against a NULL stored value is stale. Nothing is written for a refusal. **Where it runs:** after the saved-answer
replay of a request code (D22), so a resend of one's own lost save is never refused: `update_dispatch_smart` right after the row lock
and "Dispatch not found"; `update_grn` inside the block after lock 71040, with the GRN row now locked (`FOR UPDATE`) and after its
idempotency lookup; `update_invoice` on its first read, which now locks the live invoice; `update_order_item_quantity` and
`remove_item_from_order` after the line's row lock and "Order item not found", before the order-not-open check (they take no
advisory lock). Every success answer carries the new token: `update_dispatch_smart` top-level `updated_at`; `update_grn`
`grn.updated_at`; `update_invoice` top-level `updated_at`; `update_order_item_quantity` and `add_item_to_order` `data.updated_at`
(the line's). `get_dispatch_details` (`data.dispatch.updated_at`) and `get_order_with_items` (`order_data.updated_at`, `items[].updated_at`)
already returned theirs; `get_invoice_detail` returns it as `invoice.updated_at` and `get_invoice_data` as `data.header.updated_at`.

Known and accepted: any write to the row bumps the token, so a dispatch that empties a lot (it flips `goodsreceived.out_of_stock`)
makes an open edit of that GRN stale, and after a lost answer the user's own retry reads as stale unless its request code replays first.

### Locks after dispatch and invoice (D2, D23)

A lot is *dispatched* when `dispatch_trl` rows point at it, *invoiced* when one of those lines is on a live invoice. `update_grn`,
per listed line that has an `id`, before any write, and only where a value really differs from the stored one (item = `item_id`;
packaging compared as `COALESCE(x,'')`; weight as `COALESCE(x,0)`): an invoiced lot whose item, packaging or weight changes is
`LOT_INVOICED` (the first offending line in the order sent, `fields` all its changed fields); else a dispatched lot whose item or
packaging changes is `LOT_DISPATCHED`. A dispatched lot keeps its stored `item_name` (the edit does not overwrite it); its weight and
the GRN date stay editable unless it is invoiced. WH-303 (topic "GRN save never skips a quantity"): an invoiced lot's quantity is locked
too (`LOT_INVOICED`, `qty` in `fields`, checked first); a dispatched lot's changed quantity below what has left it is
`QTY_BELOW_DISPATCHED` (`lot_id`, `item_name`, `dispatched_qty`, `requested`), nothing written; at or above it, it is written with
`stock = qty − dispatched`. A quantity is never skipped: `stats.items_skipped_stock` is always `[]` (kept for older apps). D23: the GRN date of an invoiced GRN (a live invoice, or `invoiced` set) is locked:
a day (IST) that differs from the stored one is `GRN_DATE_LOCKED`; the same day sent back, at any time, is not a change.
`update_dispatch_smart`: when a line of the dispatch is on a live invoice and the request changes the date or the number it answers
`DISPATCH_INVOICED`. "Changed": `disp_no` differs from the stored text; the day sent (a date) differs from the IST day of the
stored `disp_date`; the UTC day plays no part (a legacy row with an odd time of day is not changed by the app sending its own day). Other header fields stay editable.

### Date rules (D3, IST days)

Dispatch create, after the deleted-lots check and before the stock check: a day after today is `DISPATCH_DATE_FUTURE`; a day before the
GRN day of any listed lot is `DISPATCH_BEFORE_GRN` (the latest GRN day and its number are reported). `update_dispatch_smart`, before the
header update: the same two checks when the day is changed (then against every line after the edit, or the present lines when no list
is sent), and with an unchanged day only the before-GRN check against the lines the edit adds; a legacy back-dated or future dispatch
therefore stays editable. A request without `disp_date` is not checked. `update_grn`: a `p_date` whose IST day differs from the stored
one and is later than the IST day of the earliest live dispatch line of any lot is `GRN_DATE_AFTER_DISPATCH`.

### `NUMBER_TAKEN`

A dispatch or invoice number that another document holds is answered by name, before anything is written, instead of the raw
unique-key error (SQLSTATE `23505`):

```
{ "success": false, "error_code": "WH409", "reason": "NUMBER_TAKEN", "number": "<the number>", "error": "<English text>" }
```

From `create_dispatch_with_stock_check` (`dispatch_disp_no_key`, checked over all rows, deleted ones too), `update_dispatch_smart`
(a number another dispatch holds), `save_invoice` (both signatures) and `update_invoice` (`unique_inv_no_per_year`, within the
financial year; an invoice that keeps its own number is not refused). The invoice answers of the three-argument path also carry
`function_version`. `save_grn` already refuses a duplicate GRN number by name and is unchanged. The answer has no `holder`.

### Charging rule (migration 164, WH-137)

The rule is `{step_days, minimum_days, days_counted, rounding}`: `step_days` 15, 30 or 1; `minimum_days` 0 (one step), 15, 30, 60 or 90,
not between 0 and `step_days`; `days_counted` `legacy` or `standard`; `rounding` `up`, `nearest` or `none`. Default `{15, 30, legacy, up}`.
The figures are in [INVOICE_RULES.md](INVOICE_RULES.md), "Charging rule".

- `get_charging_rule()`: administrators (`Administrator required`, 42501, for anyone else). `{success:true, rule:{step_days, minimum_days, days_counted, rounding, updated_at, updated_by, updated_by_name}}`.
- `set_charging_rule(p_rule jsonb)`: administrators. All four fields are required; a missing or wrong one, or a minimum shorter than
  one step, is raised as SQLSTATE `22023` with a sentence. Answers `{success:true, changed, rule, previous_rule}`; the same rule again
  changes and records nothing. Invoices already saved keep their rule.
- `generate_invoice_data_for_grn_with_pricing(p_gr_id, p_duration_mode DEFAULT NULL, p_invoice_id DEFAULT NULL)` answers `charging` and
  `storage_amount` on each item; `totals` follow the rule's rounding. Without `p_invoice_id` the rule is the facility's; with the id of a
  live invoice (an edit, a move to another GRN included) it is that invoice's stored rule, the one `update_invoice` saves with
  (`Invoice not found` for any other id). `p_duration_mode` defaults to NULL: the rule's `days_counted`.
- `update_invoice` always works the durations out under the invoice's stored rule; no server check compares an edit with the facility's
  current minimum. The app's own minimum check on an edit uses `get_invoice_detail`'s `invoice.charging.minimum_days` (0 = one step:
  `step_days`).
- `save_invoice` and `update_invoice` ignore `p_invoice_data.customer_name` and `.gr_no` (migration 306, WH-749): the name and the GRN number
  are the store's own ([INVOICE_RULES.md](INVOICE_RULES.md#gst-documents-migration-173)). A client may leave both out.
- `save_invoice(p_invoice_id, p_invoice_data, p_invoice_items)`: `p_invoice_data.charging` is the rule the form showed. When it is
  not the facility's rule now the save is refused with `{success:false, error_code:'WH409', reason:'CHARGING_CHANGED', charging, sent, error, message}`
  and nothing is saved. Without the key there is no check.
- `get_invoice_detail` (`invoice.charging`, `items[].storage_amount`) and `get_invoice_data` (`data.header.charging`,
  `data.items[].storage_amount`) answer the invoice's stored rule and each line's storage under it (null for a line with no quantity).

### Invoicing goods as they leave (migration 165, WH-138)

- `get_charging_rule()` and `set_charging_rule(p_rule)` carry `invoice_as_goods_leave` (boolean; optional in `p_rule`, left out: unchanged;
  `previous_rule` carries it too). Turning it off while a GRN with stock has a live invoice answers
  `{success:false, error_code:'WH409', reason:'PARTIAL_INVOICES_OPEN', count, gr_nos, error, message}` and changes nothing.
- With it on: `save_invoice`/`update_invoice` skip `GRN_HAS_STOCK`; a second invoice on a GRN is allowed; a line on another live invoice is
  refused with `A dispatch line is already on another invoice` (WH409). `generate_invoice_data_for_grn_with_pricing` answers a GRN with
  stock or another invoice and lists only free dispatch lines (none: `items` is `[]`).
- A dispatch line on another live invoice (setting on or off) is answered `{success:false, error_code:'WH409', reason:'DISPATCH_LINE_INVOICED',
  error:'A dispatch line is already on another invoice', message}` by `save_invoice` and `update_invoice`.
- `get_all_grn_items`: each row has `invoice_state`. The GRN activity PDF (`invoicing`) also takes `'partly_invoiced'`.
- `get_grn_list`: each GRN has `invoice_state` (`not_invoiced`, `partly_invoiced`, `invoiced`); the filter `invoiced` also takes
  `'partly_invoiced'`. `get_grn_details`: the invoice summary has `invoice_state` and `invoices` [{id, inv_no, inv_fin_year, inv_date, total}].
  `get_customer_grn_activity`: the invoice status has `invoiced_amount` (all live invoices of the GRN) and `invoice_state`.
- Migration 174 (WH-162): the setting defaults to true (turned on by the upgrade where no administrator changed it). `get_grn_details`'s
  invoice summary has `can_create_invoice` (boolean): not deleted, listed by `get_invoiceable_grns`' rule, and a dispatch line on no live invoice.
- WH-511 (topic migration "invoice other customer dispatches"): an invoice made from a GRN takes only the dispatch lines whose dispatch is
  for the GRN's customer, which the save always required (`Invoice contains a missing, duplicate or unrelated dispatch line`). Such
  dispatches exist only in data entered before migration 39. `generate_invoice_data_for_grn_with_pricing` does not offer another
  customer's line (a line already on the invoice being edited, `p_invoice_id`, stays) and answers `other_customer_dispatches` (integer):
  how many dispatches of the GRN have a line left out by this rule. `get_invoiceable_grns` (and `can_create_invoice`) needs a dispatch
  line on no live invoice, not taken as billed, whose dispatch (not deleted) is for the GRN's customer; with the setting off this is
  added to out of stock and not invoiced. The GRN's `invoice_state`, Customer dues and the statement are unchanged. `save_invoice` and
  `update_invoice` name such a line before writing (after the other line refusals): a line of another GRN, of a deleted dispatch or of a
  dispatch for another customer, not already on the invoice being edited, answers `{success:false, error_code:'WH409',
  reason:'DISPATCH_LINE_CHANGED', error, message, dispatch_no, disp_trl_id}` (the first such line in the order sent). A line that does
  not exist and a duplicate keep the old answer. An invoice that already holds another customer's line keeps it, and its edits save:
  `update_invoice` waives the customer test for the lines the invoice held before the edit (only that test; another GRN, a deleted
  dispatch, a missing or duplicate line, a line on another invoice and the rate, total and date checks still refuse). Removing such a
  line in an edit is allowed; adding one is refused as above.
- WH-536 (migration 261, "invoice bills other customer dispatches") replaces the WH-511 rule above: an invoice made from a GRN bills
  every dispatch line of the GRN, also a line whose dispatch went to another customer, to the GRN's customer at the GRN customer's rate
  (the dispatch's customer plays no part in the price). `generate_invoice_data_for_grn_with_pricing` offers every unbilled line, and
  `other_customer_dispatches` stays in the answer as the constant 0. `get_invoiceable_grns` and `can_create_invoice` are migration 174's
  rule again (setting on: a dispatch line on no live invoice; off: out of stock and not invoiced). `save_invoice` and `update_invoice`
  accept such a line, new or kept; `DISPATCH_LINE_CHANGED` names a line of another GRN or of a deleted dispatch only. Customer dues and
  the statement are unchanged: they always counted these lines as the GRN customer's goods that have left, and the receiving customer
  is not billed for them.

### Document numbering (migration 127, 2026-10-27)

Each facility has one numbering rule per document type (`warehouse_security.document_numbering`, no direct grant: only these RPCs read or write it;
every change is kept in `document_numbering_history`). A rule is `{scheme, prefix, width, start, first_letter, per_letter, check}`; `check` (boolean) says whether a number outside the rule is refused on save (below):

| scheme | number | takes |
|---|---|---|
| `letters` | `A0001` ... `A1000`, `B0001` ... (GRN and dispatch) | `first_letter` (default `A`; `W` or `X` follows FAS: W, X, Y, Z, A, B ...), `width` (4, 1 to 7), `per_letter` (1000) |
| `year` | `GRN/26-27/0001`, starting again on 1 April (GRN and dispatch). For an invoice: a whole number that starts again every financial year | `prefix` (up to 10 of `A-Z 0-9 / -`), `width` (4), `start` (1). An invoice takes `start` only |
| `sequence` | `I0001`, or `1001` with no prefix. For an invoice: a whole number that keeps counting across years | `prefix`, `width`, `start` |
| `free` | any text of up to 20 characters, typed by hand (GRN and dispatch) | nothing |

**The extra letter on the paper (WH-809, migration 324 `register_number_letter`).** The GRN rule also has `paper_letter`: the letter the facility's paper register
prints before the app's own number (`A`: AA283 on the paper is A0283). It changes one thing, the GRN number of a [register page read from its photo](#a-grn-register-page-read-from-its-photo-wh-706-migration-288-register_photo_count),
and only while the scheme is `letters`. Every facility starts without one. An app knows that a server has it by `schemaHead` (324 or later) in `get-public-config`.
- Read: the rule has the key `paper_letter` (one capital letter) only while a letter is stored, whatever the scheme is; without the key there is none. So in `get_document_numbering`, in `rule` and
  `previous_rule`, in the history and in the phones' copy (`settings`, `numbering`, for staff too).
- Set: `set_document_numbering('grn', {scheme:'letters', ..., paper_letter})` with one capital letter `A` to `Z`, or `null` or `''` for none. Anything else is refused with `22023` and
  `The extra letter on the paper must be one capital letter, or empty.`; so is the key in a rule of another scheme, or for dispatch or invoice (`paper_letter does not belong to a <scheme> rule for <type>.`).
- Unlike the other fields it has no default: left out, the stored letter stays, also when the scheme changes. An app or a `setup.sh --grn-numbering` that does not know it never empties it.
- A change of it alone is a change (`changed` true, a row in the history, the new rule on the phones). No number changes, and `next_number` stays.

Defaults, all with `check` true except where the migration found a number of the type that does not follow the rule it starts with (then that type starts with `check` false and the migration prints how many): GRN `letters` (from `W` where the facility held both W and X numbers when the migration ran, from `X` where it held X, Y or Z numbers), dispatch `sequence` with prefix `I`,
invoice `year`. Numbers have at most 20 characters (`gr_no` and `disp_no` are `varchar(20)`), and at most 7 digits after the prefix; a sequence ends at 9999999.

- `suggest_document_number(p_document_type text, p_date date DEFAULT NULL)`: `grn`, `dispatch` or `invoice`; staff and above. Answers
  `{success:true, number, hint, scheme, reason}`. `hint` is the pattern for the placeholder (`A####`, `GRN/26-27/####` with the year of `p_date`, `I####`, `#`; null for `free`).
  `number` is null with `reason` `TYPE_IT` (free text: the person types it) or `SERIES_FULL` (no number is left: all letters used, the digits no longer fit 20 characters,
  9999999 reached, or for an invoice the ceiling of 99999999).
  The order of the letters always starts after the longest run of unused letters, counted around the alphabet (so a facility whose books run W, X, Y, Z, A is offered A0258 after A0257 whether its rule says W, X or A,
  and a stray letter far from the series, such as Q0001, does not take the suggestion over; with a series that runs W to A, one between B and K can, and so can one at L when the rule says W). Of two runs of the same length (the L case) the
  one nearer `first_letter` wins; with no letter in use, or all 26, the order starts at `first_letter`. The suggestion is the same whether `check` is true or false. A suggestion reserves nothing: two phones are offered the same number and the second save is refused by
  name (`GRN number already exists`, `NUMBER_TAKEN`). Under a `year` rule the number depends on `p_date`: ask again when the date crosses 1 April.
- `get_document_numbering()`: administrators and supervisors. `{success:true, rules:[{document_type, scheme, prefix, width, start, first_letter, per_letter, check, fy_reset, hint, existing_documents, not_following, updated_at, updated_by}]}`
  in the order grn, dispatch, invoice; `existing_documents` counts the live documents that keep their numbers when the rule changes; `not_following` counts the numbers (deleted documents included) that do not follow the rule (always 0 for an invoice).
- `set_document_numbering(p_document_type text, p_rule jsonb)`: administrators (`Administrator required` for anyone else). A field left out takes its default; a field that does not
  belong to the scheme, a wrong value or a rule that does not fit 20 characters is raised as SQLSTATE `22023` with a sentence that says what to change. `check` (true or false) is allowed in a `letters`, `year` or `sequence` rule of a GRN or dispatch; left out, it stays as stored
  (a `free` rule has `check` true, and the rule after it starts with it true). It is refused for an invoice and for `free`. Switching `check` on where existing numbers do not follow the rule is allowed: they keep their numbers, and `not_following` says how many they are (show it in the confirm step). Answers
  `{success:true, changed, document_type, rule, previous_rule, existing_documents, not_following, next_number, hint, reason}` (`rule` and `previous_rule` carry `check`); the same rule again changes and records nothing, and a change of `check` alone is a change and is recorded. Existing numbers never change.
- `get_next_grn_number()`, `get_next_dispatch_number()` and `get_next_invoice_number(p_fin_year)` keep their signatures and return the suggestion's number. Where there is none they
  raise: `Type the GRN number.` (`free`, SQLSTATE `WH409`), `All GRN numbers A0001-Z1000 are used` (`WH409`), `Dispatch number sequence exhausted at I9999999` (`22003`, as before),
  `No invoice number is left in financial year N` (`WH409`, as before; `No invoice number is left` under a `sequence` rule, which counts across years).
- `NUMBER_FORMAT`: with `check` true, `save_grn`, `create_dispatch_with_stock_check` and `update_dispatch_smart` (only when the number is changed; the stored number may be sent back) answer a number that does not
  follow the rule with `{success:false, error_code:'WH409', reason:'NUMBER_FORMAT', number, document_type, pattern, error, message}` and write nothing. The message is
  `This number does not follow this facility's numbering (<pattern>)`; for `free`, and for any rule whose `check` is false, a number of more than 20 characters is refused with `This number can have at most 20 characters` and `pattern` null; with `check` false nothing else is refused (the duplicate check stays).
  The check comes before the duplicate check and is not made for an empty number (its own answer stays). A `letters` rule accepts any capital letter followed by at least `width` digits,
  whatever its first letter; a `year` rule accepts its prefix, two consecutive years (`26-27`, not `26-28`) and the digits, whichever year the date is in. An invoice number is a whole number
  from 1 to 99999999 whatever the rule (`WH422` as before); its rule decides the suggestion only. `update_grn` keeps `GRN_NUMBER_LOCKED`.
- Lists keep sorting by `document_number_sort_key`: numbers of the earlier letter form first, then by the text before the trailing digits, then the digits as a number.

### Rack presets (migration 131)

The Floor and Chamber buttons of the GRN item form: one list per facility, the same on every phone. A rack is still typed text; the presets only fill it,
and racks already saved never change. They also divide the rack, floor and chamber of a register page read from its photo (WH-810). The rows start as BASE, F1, F2, F3, F4 (floor) and C4, C7, C2, Anti-Ch (chamber), version 1.

- `get_rack_presets()`: administrators, supervisors and staff (a customer: `Customer access denied`). `{success:true, floor:[label,...], chamber:[label,...], version, updated_at, max_label_length:12, max_per_list:20}`,
  each list in the order to show. An older backend answers PGRST202 (the app falls back to its built-in buttons and hides the settings row).
- `set_rack_presets(p_floor text[], p_chamber text[], p_version integer)`: administrators and supervisors (staff: `Staff access required`, SQLSTATE `42501`). Replaces both lists in one transaction;
  `p_version` is the `version` of the answer the screen was built from. The answer on success is the `get_rack_presets` answer plus `changed` (false when the lists sent are the lists stored: nothing
  is written and the version stays, so a resend after a lost answer is a success). Spaces around a label are cut; the answer carries the stored labels.
- Refusals have the usual envelope (`success:false, error_code:'WH409', reason, error, message`, fields at the top level); nothing is saved:

| `reason` | Fields | When |
|---|---|---|
| `PRESETS_CHANGED` | the `get_rack_presets` answer: `floor`, `chamber`, `version`, `updated_at`, limits | `p_version` is not the current version and the lists differ from the stored ones: someone else saved first. Show the English `message` in the app's own words and offer to reload; the answer already holds the current lists. |
| `LABEL_EMPTY` | `list` (`floor` or `chamber`), `index` (from 1) | a label is NULL or only spaces |
| `LABEL_TOO_LONG` | `list`, `index`, `label`, `limit` (12) | more than 12 characters |
| `LABEL_CHARACTER` | `list`, `index`, `label` | a `/` (the separator of the rack text) or a control character |
| `LABEL_DUPLICATE` | `list`, `index`, `label` | the label is already in either list; case does not matter (`f1` is `F1`) |
| `TOO_MANY` | `list`, `limit` (20) | more than 20 labels in a list (a list may be empty) |
| `LIST_REQUIRED` | none | `p_floor` or `p_chamber` is NULL |
| `VERSION_REQUIRED` | none | `p_version` is NULL |

There is no history of earlier lists. The tables have no grant for an app role.

### Request codes and `get_submission_result` (owner decision D22: one rule for a lost answer)

- **Request code.** `update_dispatch_smart` reads `p_dispatch_data->>'request_key'`; the three-argument `save_invoice` and
  `update_invoice` read `p_invoice_data->>'request_key'`. When present, then under the document lock (advisory 71040) and before
  any other check, a saved success answer of the calling user for that code (same function, and for an edit the same dispatch /
  invoice, not expired) is returned as it was while the record it saved still exists (dispatch or invoice not deleted); so a resend
  of a save whose answer was lost is never refused for what its own first try changed. After a successful write the answer is stored
  in `idempotency_keys` for 7 days (an expired row of the same code is replaced; a code another user or function holds is left
  alone). Without `request_key` nothing changes. The creates keep their own keys: `p_idempotency_key` of
  `create_dispatch_with_stock_check` and `save_grn` / `update_grn`; a replayed dispatch create or GRN save is not returned once its
  dispatch / GRN is deleted (the key is dropped and the call creates normally), `delete_dispatch_with_order_cleanup` and
  `delete_grn_safe` drop the keys that point at what they delete, and the `save_grn` key lives 7 days (it was 1 hour).
- **`get_submission_result(p_key text) RETURNS jsonb`.** For the calling user only: `{found:true, response:<the saved answer>}`
  for a non-expired saved success answer under `p_key` (any of the six keyed writes above) whose record still exists (dispatch or
  invoice not deleted; GRN not deleted, taken from `data.grn_id` of `save_grn` and `grn.id` of `update_grn`), else
  `{found:false}`. It never returns another user's answer and never hides a database error as `found:false` (an error is raised, so
  the caller asks again rather than sending the save again). Allowed for administrators, supervisors and staff (`authorize_rpc`);
  a customer account is refused (`Staff access required`).

### Possible duplicate (migration 124, 2026-10-21)

A WARNING on GRN create and on direct dispatch create, never a block, and **opt-in**: only a call that asks for it is checked
(`save_grn`: `p_warn_duplicate => true`; the dispatch: `warn_duplicate: true` in `p_dispatch_data`) and that sends a request key
(`p_idempotency_key`; the app always does). A call that does not ask (an older app build, `fas-sync`'s bulk push) behaves exactly as before
and never gets `POSSIBLE_DUPLICATE`; a call without a request key is not checked either, so an unkeyed resend cannot be warned about its own
first try. A call that asked is answered `POSSIBLE_DUPLICATE` and writes nothing; the same call sent again with the flag false (or absent)
saves. Owner decision of 2026-10-21.

**What counts as a duplicate.**
- **GRN** (`save_grn`): a live GRN (`deleted_at IS NULL`) of the same customer, created in the last 30 minutes by anyone, with the same
  GRN day (the Asia/Kolkata calendar day of `p_date`) and the same SET of (item, packaging) lines. The item is the item id; the
  packaging is compared trimmed, in one case, with runs of white space (tabs and new lines too) as one space. Quantity, weight, rack and
  package mark are ignored; line order and a repeated line do not matter.
- **Direct dispatch** (`create_dispatch_with_stock_check`, both signatures): only when `source_order_id` is absent. A live dispatch (from an order
  or not) of the same customer, created in the last 30 minutes, with the same SET of lots (`goodsreceived_trl` ids) and the same vehicle
  registration, compared upper-cased with spaces and hyphens removed (two blank registrations are the same vehicle). Quantity is ignored.
  A dispatch made from an order never gets the warning: its order line is used up.
- With several matches the newest is reported.

**Where it runs.** After the saved-answer lookup (a resend of a request that was saved returns its stored answer, not the warning) and
after every other validation and refusal, so a person who confirms "Save anyway" is not refused for another reason afterwards: it is the
**last step** of the write block. For `save_grn` that is after the lines, images and rates are written, so every refusal of the block
(a quantity or weight, an image path, `RATE_MISSING`, `RATE_PLANNED`, the rate start floor, a foreign-key or unique violation) is answered
instead of the warning; for the dispatch it is after the dispatch, its lines, the stock, the movements and the customer's cart are written, so
a stock, cart or trigger error comes first. A match raises `dup_warn` with the answer in `DETAIL`, the handler that already answers
`rate_fail` (`save_grn`) or the function's own handler (dispatch) returns it, and the rollback of the block leaves nothing behind (no GRN, no line, no
rate, no stock movement, no cart change). The answer is never stored under the request key.

**Answer** (HTTP 200), built by `warehouse_security.refuse('POSSIBLE_DUPLICATE', ...)` like `ORDER_CHANGED`:

```
{ "success": false, "error_code": "WH409", "reason": "POSSIBLE_DUPLICATE", "error": "<English sentence>", "message": "<same sentence>",
  "kind": "grn" | "dispatch",
  "existing_id": "<uuid>", "existing_number": "<gr_no / disp_no>",
  "existing_created_at": "<timestamptz, ISO 8601>", "existing_created_by": "<display name, or null>",
  "customer_name": "<text>",
  "items": [ { "item_name", "packaging" } ]                       // GRN
          | [ { "gr_no", "item_name", "packaging" } ],             // dispatch
  "vehicle": "<registration as stored>",                           // dispatch only
  "window_minutes": 30 }
```

`existing_created_by` is `user_profiles.name`, else `display_name`, else `null`. The sentence is "GRN {no} for {customer} was created
{just now | 1 minute ago | n minutes ago} with the same items." and "Dispatch {no} for {customer} was created {...} with the same lots and
vehicle."; the app words its own text from the fields. The dispatch wrappers add `retry_count` as for every answer.

**The flag.**
- `save_grn` gains the trailing parameter `p_warn_duplicate boolean DEFAULT false` (after `p_rates`); every existing argument keeps its
  name and position. The old 17-argument function is dropped and the new one made with the same owner, `SECURITY DEFINER`,
  `search_path`, `jit = off` and grants (`authenticated`, `service_role`), so PostgREST sees one `save_grn`. Absent, `NULL` and `false`
  mean no check; only `true` checks.
- The dispatch reads `warn_duplicate` (JSON `true`) in `p_dispatch_data`; no signature change. Absent, `false` or any other value means no check.
- The app sends `true` on a normal create and `false` after the person confirms "Save anyway". The flag is part of the request body, so
  the request key changes with it.

**Bulk callers.** `fas-sync` calls `save_grn` and `create_dispatch_with_stock_check` by name without the flag, so its pushes are not
checked and never get this answer.

**Implementation.** The lookups are `warehouse_security.possible_duplicate_grn` and `possible_duplicate_dispatch` (not granted to any API
role; they take the id of the record being written and skip it; fail-open: an error inside one is logged as a `WARNING` and means no warning, so
a malformed line is answered by the save as before). The GRN lookup is bounded by customer and by the business day, as a range of `date`
(served by `idx_goodsreceived_customer_deleted_active`); the dispatch lookup starts from `idx_dispatch_customer_id` and filters by `created_at`.
No index is added (measured: 0.16 ms and 0.5 ms for a customer with 3,000 rows). Tests: `tests/duplicate_warning_124.sql`, and two-session cases
in `tests/concurrent_rules.sh` (case 12).

## Users, roles and service accounts

History: migrations 76 to 78, 113, 116 and 118.

### Users screens (migrations 113, 116 and 118, tweak batch 2026-10-20)

All answers below are `{ success, ... }`; a refusal is `{ success: false, error, error_code, message }` (`error` keeps its
earlier value, `error_code` is the stable code the app reads). The user row carries the same keys in `get_users_list`
(`users[]`) and `get_user_details` (`user`).

- **`delete_user_account`** also sets `enrollment_status = 'disabled'` (migration 118), so a deleted profile never reads as approved.
- **`user_profiles.deleted_at`**: set by `delete_user_account`; accounts deleted earlier are backfilled (mobile `DEL` plus 12 hex
  characters, name `Deleted User`; whatever their state, they are also set inactive and `disabled`). A deleted profile keeps its row.
- **New row keys** in both reads: `enrollment_status` (`'pending'`, `'rejected'` or `null`: approved and disabled are `null`),
  `is_deleted` (boolean), `deleted_at` (timestamp or `null`). A deleted account has `mobile: null` (no phone is shown or
  searched).
- **`get_users_list(p_search_query, p_role_filter, p_active_filter, p_limit, p_offset)`** (signature unchanged).
  `pagination.total_count` counts live accounts only; new `pagination.total_with_deleted` counts every row the list can return.
  Rows are ordered live accounts first (by name, then id), deleted accounts after them, so the first `total_count` rows are live;
  `has_more` is `offset + limit < total_with_deleted`. Errors: `PERMISSION_DENIED`, `INTERNAL_ERROR`.
- **`get_user_details(p_user_id)`**: `assigned_customers[]` is sorted by customer name, then id, and each entry has the new key
  `customer_active` (the business's `active`). Errors: `PERMISSION_DENIED` (not admin or supervisor, or a supervisor asking for an
  administrator), `INVALID_INPUT`, `NOT_FOUND`, `INTERNAL_ERROR`. A staff or customer caller is refused by the guard with SQLSTATE 42501
  'Staff access required', but this function (and `get_users_list`) catches every error, so the caller actually gets
  `{ success: false, error: 'INTERNAL_ERROR', error_code: 'INTERNAL_ERROR', message: 'Failed to retrieve user details: Staff access required' }`
  (an old pattern, unchanged); the app must treat that as a refusal.
- **`update_user_status(p_user_id, p_active)`** (unchanged signature). Order of refusals: `PERMISSION_DENIED` (caller),
  `INVALID_INPUT`, `NOT_FOUND`, `ACCOUNT_DELETED`, `SERVICE_ACCOUNT_READ_ONLY` (switching a service account on),
  `PERMISSION_DENIED` (a supervisor switching a service account off: the FAS sync "Disconnect" is administrator only),
  `SELF_EDIT_FORBIDDEN`, `CANNOT_MODIFY_ADMIN` (supervisor on an administrator), `ENROLLMENT_NOT_APPROVED` (supervisor on a
  person whose access is not approved), `ENROLLMENT_PENDING` / `ENROLLMENT_REJECTED` (only when `p_active` is true: the switch
  never approves an access request; the pending one is reviewed in Access requests, the rejected one with `review_enrollment_again`),
  `LAST_ADMIN`, `INTERNAL_ERROR`. Setting a pending or rejected person inactive is "Status unchanged" (success).
- **`update_user_role(p_user_id, p_new_role)`** (unchanged signature). A Customer given another role has all active customer
  assignments set inactive in the same transaction; the answer has the new key `removed_customer_count` (integer, 0 when none or
  when the role is unchanged). Errors: `PERMISSION_DENIED`, `INVALID_INPUT`, `NOT_FOUND`, `ACCOUNT_DELETED`,
  `SERVICE_ACCOUNT_READ_ONLY`, `SELF_EDIT_FORBIDDEN`, `CANNOT_MODIFY_ADMIN` (supervisor on an administrator; `error` is still
  `PERMISSION_DENIED` for old apps), `CANNOT_PROMOTE_TO_ADMIN`, `ENROLLMENT_PENDING`, `ENROLLMENT_REJECTED` (a rejected person's role cannot be changed; use
  `review_enrollment_again` first), `ENROLLMENT_NOT_APPROVED`, `LAST_ADMIN`,
  `INTERNAL_ERROR`.
- **`review_enrollment_again(p_user_id uuid)`** (new, administrators only; a supervisor gets `PERMISSION_DENIED`, staff and
  customers are refused by the guard: the call raises SQLSTATE 42501, it is not turned into an INTERNAL_ERROR answer). A rejected
  request becomes `pending` with role `customer` (the request's original state; approval picks the role), the profile stays
  inactive, and it shows in Access requests again. Answer `{ success: true, user_id, enrollment_status: 'pending', changed, message }`; `changed` is
  `false` when it was already pending (idempotent). Errors: `PERMISSION_DENIED`, `INVALID_INPUT`, `NOT_FOUND`, `ACCOUNT_DELETED`,
  `SERVICE_ACCOUNT_READ_ONLY`, `NOT_REJECTED` (approved or disabled), `INTERNAL_ERROR`.
- **`assign_customer_to_user(target_user_mobile, target_customer_id, assigner_comment)`** and
  **`remove_customer_assignment(target_user_mobile, target_customer_id)`** still return a boolean and raise on refusal; the
  exception message now starts with a stable code and a colon (`CODE: text`): `PERMISSION_DENIED`, `NOT_FOUND` (person not found or
  inactive, or the customer does not exist or is deleted), `SELF_EDIT_FORBIDDEN` and `CANNOT_MODIFY_ADMIN` (supervisor, SQLSTATE
  42501), `SERVICE_ACCOUNT_READ_ONLY`, and for assign only `CUSTOMER_INACTIVE` (a deactivated business) and `ROLE_NOT_CUSTOMER`
  (owner decision 2026-10-20: the person's role is not Customer; message `ROLE_NOT_CUSTOMER: Customer assignments apply only to the
  Customer role.`, checked after the administrator and service-account rules, before the customer is looked up). Removing an
  assignment is allowed for any role, so a stale assignment of a person who is no longer a Customer can still be removed.
- **`delete_user_account()`**: a caller whose account is already deleted gets `{ success: true, message: 'Account deleted',
  already_deleted: true }` (the retry of a timed-out delete). Other answers unchanged; `LAST_ADMIN` now also carries `error_code`.
- **`warehouse_security.other_active_admin_exists`** leaves out deleted accounts.

### `operator_review_enrollment(p_user_id uuid, p_decision text, p_customer_ids uuid[] DEFAULT '{}', p_role text DEFAULT 'customer')`

Administrators only. `p_role` is `customer`, `staff` or `supervisor`. For staff and supervisor
`p_customer_ids` must be empty (`CUSTOMERS_NOT_ALLOWED`) and the profile takes that role with no
assignment; `customer` is as before. Answer `{success:true, data:{status, role}}`. `INVALID_ROLE`
for any other value; the earlier refusals are unchanged. Returned as `error_code` and `code`.

### Service accounts

- `user_profiles.is_service_account`; returned by `get_users_list` (each row) and `get_user_details` (`user`).
- `update_user_role`, `update_user_status`, `delete_user_account`, `clear_user_central_identity` and
  `operator_review_enrollment` answer `error_code` `SERVICE_ACCOUNT_READ_ONLY` for such a profile;
  `assign_customer_to_user` and `remove_customer_assignment` raise an exception whose message starts
  with `SERVICE_ACCOUNT_READ_ONLY`. A service account does not count as another
  administrator for the last-administrator rule.
- `set_service_account(p_user_id uuid, p_is_service boolean)`: administrators (and the service key).
  Answer `{success:true, user_id, is_service_account, message}`; `error_code` `INVALID_INPUT`,
  `NOT_FOUND`, `SELF_EDIT_FORBIDDEN`, `LAST_ADMIN`.

## Customers

History: migrations 82, 83, 112, 117, 118 and 121.

### Customers: deactivate, delete, restore (migration 82, 2026-10-15)

A deactivated business (`active = false`) is offered by no staff customer picker (`search_customers`: new GRN, dispatch, order, and the list-filter
customer search) and not by the all-customers branch of `search_customer_items_for_order`, and
`assign_customer_to_user` cannot give it a new customer login (and refuses any person whose role is not Customer: `ROLE_NOT_CUSTOMER`). Everything else keeps working for it: its
customer logins read all past records and order their goods out,
staff and administrators still see its stock, invoices and activity, and dispatch creation accepts it
(`update_grn` too, so an existing GRN can still be edited). Since migration 83 `save_grn` (a NEW GRN) refuses
it with `This business is deactivated. Activate it in Customers to receive new goods.` (P0001, every caller, bare text). Since migration 84 `update_grn` refuses to move an existing GRN onto a deactivated business with the same text (a deleted business keeps `Business is not active`); editing a GRN that already belongs to a deactivated business, without changing the business, stays allowed. A DELETED business (`deleted_at` set) is refused by `get_or_create_cart`, `save_grn`, `update_grn` (when moving a GRN to it) and both
`create_dispatch_with_stock_check` overloads with `Business is not active` (P0001). Nothing with data is
ever deleted.

- `set_customer_active(p_customer_id uuid, p_active boolean)`: administrators and supervisors (staff and
  customers get 42501). `false` sets `active = false` only (no stock check, never `deleted_at`); `true` sets
  `active = true` and clears `deleted_at` / `deleted_by`. Answer `{success:true, message, data:{id, active}}`
  (message `... is already inactive` / `... is already active` when nothing changes); `{success:false,
  message}` for an unknown id (`Customer not found`) or a missing argument. `true` is refused with `DUPLICATE_MOBILE` when another
  active customer uses the same mobile (owner decision 2026-10-20; details in "Customers: duplicates, stale edit, deactivated search").
- `update_customer(..., p_active)` (migration 83): `p_active = true` also clears `deleted_at` / `deleted_by`, so a
  business is never active and deleted at once; `false` and NULL leave `deleted_at` untouched.
- `get_orders_list` leaves out orders of a deleted business. Since migration 135 the page size `p_limit` is held to 1..200 (default 50; a larger value answers 200 rows, and `data.pagination.limit` and `offset` say what was used), `p_offset` below 0 is 0, and `p_user_id` counts only for `service_role` (an authenticated caller is always the session user; an unknown `p_user_id` no longer fails the call). For `service_role`, `p_user_id` only names the profile that must exist; it never chooses whose orders are listed. `p_limit => NULL` now means 50 (it used to mean every row). The list is built for the page only, so a screen that refreshes should ask for the rows it shows, not for the whole queue.
- `get_orders_list` (WH-440, migration `orders_list_waiting_and_live_stock`) adds two fields to every order in `data.orders[]`. `waiting_since` (timestamptz) is the time the oldest line still pending was first added (`order_items.created_at`); changing a line's quantity does not restart it. `short_items` (integer) counts the pending lines whose `requested_quantity` is more than the stock on hand now, the figure `get_order_with_items` returns as `current_stock` (`goodsreceived_trl.stock`, else the line's own `current_stock`), not the stale `current_stock` inside `items[]`. Both are `null` for a customer account and for an order with nothing pending (`p_has_items=false`). Order of the list: administrator, supervisor and staff get the longest-waiting order first (`waiting_since` ascending, orders without one last, then the former order, then the order id); a customer account keeps the former order (latest change first). Paging by `p_offset` is stable under both. Old fields and the argument list are unchanged.
- Five readers that no longer hide a deactivated business from staff and administrators (filter is
  `deleted_at IS NULL`): `get_invoices_list`, `get_all_stock_summary`, `get_item_wise_stock_list` (all
  customers), `get_all_customer_activity_summary`, `get_item_dispatch_records`.

### Customers: duplicates, stale edit, deactivated search (migrations 112, 117 and 118)

Errors use the shape `{success:false, data:null, message, error:{code, field?, details?}}`.

- **Mobile key** (`utils.mobile_key`, used for every comparison). The digits of the number; a 12-digit number starting `91`
  is read as its 10-digit national number and an 11-digit number with a leading trunk `0` loses that `0` (the app's
  `nationalMobileDigits`). `+91 98765 43210`, `919876543210` and `9876543210` are one key.
- **Input clean-up.** `create_customer` and `update_customer` remove only spaces, `+`, `(`, `)`, `-` and `.` from `p_mobile`,
  then require 10-15 digits; anything else (letters) is `VALIDATION_FAILED` (`field:'mobile'`), never turned into other
  digits. The stored text is the digits as sent; no shortening (the app sends the 12-digit `91...` form today).
- **Who may call.** `create_customer`: active administrators, supervisors and, since migration 280, staff; `update_customer`:
  administrators and supervisors only.
- `create_customer(...)` (signature unchanged): `DUPLICATE_MOBILE` (`field:'mobile'`) when another ACTIVE, undeleted customer
  has the same key; a deactivated customer's number does not block. `DUPLICATE_NAME` (`field:'name'`) for
  `customers_name_key`, a plain case-sensitive UNIQUE(name) that also covers deactivated and deleted rows. For both,
  `error.details` is a JSON object `{customer_id, name, active}` of the clashing customer (absent only if it cannot be
  found). Names that differ only in capitals or spaces are the same name (`utils.customer_name_key`: trimmed, runs of white space
  made one space, lower case) and are refused with `DUPLICATE_NAME` against every customer, active, deactivated or deleted;
  `details.name` is the stored name of the holder. The unique index `customers_name_norm_key` backs it, and so does the older `customers_name_key`
  (UNIQUE(name)); either violation is answered as `DUPLICATE_NAME`. A name whose key is empty (only tabs, new lines, no-break or other Unicode spaces) is
  `VALIDATION_FAILED` with `field:'name'` (migration 118). Any other unique violation is `DATABASE_ERROR`. Other codes: `PERMISSION_DENIED` (not administrator or
  supervisor), `VALIDATION_FAILED` (`field` `name` or `mobile`), `DATABASE_ERROR`.
- `update_customer(..., p_image_urls, p_expected_updated_at timestamptz DEFAULT NULL)`: the mobile is checked only when
  `p_mobile` is sent AND its key differs from the customer's own (pairs that already share a number stay editable; a
  deactivated customer's number is allowed); same `DUPLICATE_MOBILE` / `DUPLICATE_NAME` / `details` object as above.
  The name is checked only when `p_name` is sent AND its key differs from the customer's own (an unchanged name, in any capitals or spacing, never refuses).
  With `p_expected_updated_at` given and different from the row's `updated_at`, answers `STALE_CUSTOMER` (no `field`) and
  changes nothing. Send `updated_at` back exactly as the string read from `customers` (microseconds): a JavaScript `Date`
  round-trip truncates to milliseconds and would always answer `STALE_CUSTOMER`. A blank `p_name` (also only tabs or no-break spaces, migration 118) is `VALIDATION_FAILED`;
  a name is trimmed. Other codes: `PERMISSION_DENIED`, `CUSTOMER_NOT_FOUND` (unknown id), `DATABASE_ERROR`.
  `set_customer_active` has no `error.code` for an unknown id or a missing argument (it answers `{success:false, message}`).
  **Activate re-checks the mobile (owner decision 2026-10-20).** `set_customer_active(id, true)`, `update_customer(..., p_active => true)`
  on a deactivated or deleted customer (the number checked is the one sent in the same call, else the stored one) answer `{success:false, data:null, message:'<other name> already uses this mobile number. Change one of the numbers
  first.', error:{code:'DUPLICATE_MOBILE', field:'mobile', details:{customer_id, name, active:true}}}` when another ACTIVE, undeleted
  customer has the same mobile key; `details` is the OTHER customer, and nothing changes. A customer with no mobile is never refused,
  and an already active customer is not re-checked on a normal edit (`update_customer` with `p_active = true` on an active customer).
- `search_customers(p_search_query text, p_limit integer DEFAULT 20, p_include_inactive boolean DEFAULT false)`: rows
  now also carry `active` and `deleted` (booleans). `p_include_inactive = true` is honoured for administrators,
  supervisors and staff (since migration 147) and then also returns deactivated customers; customers are refused by the guard. Soft-deleted customers are never returned. A query made only of digits and number punctuation
  also matches the mobile by its digits, by its key, and (when it starts `91` and is longer than 2 digits) by the digits
  after `91`, all as prefixes; any such match ranks first.
- `search_similar_customers(p_search_query text, p_limit integer DEFAULT 5, p_include_inactive boolean DEFAULT false)` (migration 281,
  WH-647): the customers whose names are similar to the searched text, for a picker whose exact search found nothing. Same callers,
  same customers (`p_include_inactive` as above; soft-deleted never) and the same row shape as `search_customers`; at most 5 rows
  whatever `p_limit` says, fewest differences first, then names that begin with the first searched word, then by name. `data` is `[]`
  when the text has fewer than 3 letters or digits (spaces and punctuation not counted) or no letter (a number never gets similar
  names), and when `search_customers` with the same text would answer any row. The rule is `utils.similar_name_differences(search, name)`
  (not callable by the app): lower case without punctuation, English letters also by sound (double letters, sh = s, x = ks = ksh,
  ee = i, oo = u, w = v, ph = f, z = j, h after a consonant or at a word's end); every typed word needs a name word within 1
  difference (3 to 6 letters) or 2 (7 and more), none below 3; for 3 and 4 letters a different first letter is never close, but since
  migration 283 the first letter may be missing or extra (4 letters: "Hari" finds "Ari", not "Gari"; 3 letters: only a leading h missing from
  what was typed, "Umi" finds "Humi", "Hon" does not find "On"); two typed words read as one (Ram Dev = Ramdev) allow the differences of the shorter of the two; the last word may be the beginning
  of a longer one; words in any order. Gujarati script is compared by letters only. A client knows a server has it
  from `schemaHead` (281 or above).
- `search_grn_names(p_search text, p_mode text DEFAULT 'correct', p_limit integer DEFAULT 5, p_exclude_customer_ids uuid[] DEFAULT NULL,
  p_exclude_item_ids uuid[] DEFAULT NULL, p_kind text DEFAULT NULL)` (migration 283, WH-652; `p_kind` migration 285): the customer and item names the GRN list offers, never GRNs; it
  takes no list filter. Any signed-in account; administrators, supervisors and staff get every active, not deleted customer and every
  active item; a customer account its own active, not deleted customers (none when it holds only one) and only the active items with a
  line in a not deleted GRN of those customers; other roles nothing. A deactivated account is refused with 42501, an unknown mode with
  22023. The text is split at white space; a word with a digit (also Gujarati and Devanagari digits) is never compared or replaced.
  Each name is `{kind: 'customer'|'item', id, name, detail (the city or the packaging, or null), replaces}`, `replaces` being the
  typed words, as typed, that a tap removes; at most 5 names whatever `p_limit` says; excluded ids are never returned.
  - `correct` (after the list's exact search found nothing): `data` is `{outcome: 'none'|'one'|'several', typed, corrected_search,
    names}`. `none` when the compared words have fewer than 3 letters together or every word is in some name the caller sees. Otherwise
    the compared words together against whole names; when no name is close, each unknown word alone (a word with no close name: `none`).
    `one`: the only close name, or the only one with no difference (with several unknown words, each so); `corrected_search` is the
    typed text with those words replaced by the name, other words as typed. `several`: fewest differences, then names that begin with
    the typed words, then by name; `corrected_search` null. `typed` is the corrected words as typed.
  - `suggest` (the dropdown): `data` is `{tier, names}`, each name with its own `tier`; the top-level `tier` is the first name's, null
    with no name. Nothing under 2 characters or with a digit. `all_words`: names that hold every typed word. Else `similar` names close
    to the whole text (from 3 letters) first, then `last_word` names that hold the last word, in the places left. Else `similar` names
    close to the words no name holds. Within a group names that begin with the typed words first, then by name; when customers and
    items both have names, at least 2 of each (or all there are). A client knows a server has it from `schemaHead` (283 or above).
  - `p_kind` (migration 285, WH-671): `'customer'` reads customer names only, for the Invoices search. Both modes then judge the text
    against customer names alone (also which typed words are in no name), no item is ever returned, and a customer account with one
    customer gets no name. Left out or null: customers and items, as above. Any other value is refused with 22023. The response shape
    is the same. A client sends it only to a server whose `schemaHead` is 285 or above; an older server has no such parameter and
    answers PostgREST `PGRST202` (HTTP 404).
  - Limits (since migration 283, also for `search_similar_customers`): a text over 120 characters or over 8 words (as typed, or once
    punctuation splits words) gets no name (`none`, `[]`), before any comparison; it is not shortened. More than 100 ids in either
    `p_exclude_*` list also gets no name. Since migration 284 `search_similar_customers` also prepares nothing from the text before the
    caller and these limits are checked. Since migration 286 both read the customers the account may see once per call, after these
    checks, instead of once per customer row; the answers are the same.
- The Customers list and the Edit form read the `customers` table directly (no list RPC): the "Deactivated" filter is
  `active = false` and the two counts are two `count: 'exact', head: true` reads (`active = true`, `active = false`);
  `updated_at` is already a column of that read.

### Deactivated business (D16, corrected)

A deactivated business may still order and be dispatched: migration 121 adds no refusal to dispatch create, edit or delete, to
`add_item_to_order`, `update_order_item_quantity` or `remove_item_from_order`. Only a new GRN for it is refused, as before
(migrations 80 to 84: `save_grn`, and `update_grn` when it moves the GRN to a deactivated customer).

## Items, rates and pricing

History: migrations 76 to 78, 85, 86, 87, 90 and 114.

### Settings UX batch (migrations 76 to 78, 2026-10-14)

**Staff lose item pricing (migration 90, 2026-10-16, owner decision).** Every function of this section
and of the next ones that reads or writes rates (`get_item_storage_prices`, `create_item_storage_price`,
`update_item_storage_price`, `delete_item_storage_price`, `replace_item_rates`, `undo_rate_change`,
`get_standard_rate`, `set_standard_rate`, `get_item_grn_rates`; the `create/update/delete_item_storage_price` helpers and `get_item_grn_rates` were removed in 123) is for administrators and supervisors
only: a staff call is refused by the guard with SQLSTATE 42501 and the message 'Staff access required'
(the price functions that catch errors answer `{ success: false, error: 'Staff access required', error_code: '42501' }`).
The staff rules described below for these functions (`PAST_DATE_NOT_ALLOWED` for staff,
`RATE_IN_FORCE_MANAGER_ONLY`, `STANDARD_RATE_MANAGER_ONLY`) are therefore unreachable. New error code
`RATES_MANAGER_ONLY`: `save_grn` or `update_grn` called by staff with `p_rates` (see below). Staff keep
`get_grn_item_rates` and `generate_invoice_data_for_grn_with_pricing`.

Errors of `replace_item_rates`, `undo_rate_change` and the rate functions are
`{ success: false, error, error_code, data }`. The service-account answers (`set_service_account`
and `SERVICE_ACCOUNT_READ_ONLY`) are `{ success: false, error, error_code, message }` with no `data`
(`delete_user_account` and `operator_review_enrollment` also carry `code`); `assign_customer_to_user`
and `remove_customer_assignment` return a boolean and raise an exception whose message starts with
`SERVICE_ACCOUNT_READ_ONLY`. Days are India
days (`warehouse_security.business_date(now())`), not UTC days.

#### `replace_item_rates(p_item_id uuid, p_customer_id uuid, p_price_type text, p_starts_on date, p_bands jsonb, p_replace_later boolean DEFAULT false, p_mode text DEFAULT 'change', p_move_from date DEFAULT NULL, p_seen_rows uuid[] DEFAULT NULL, p_request_key text DEFAULT NULL)`

Changes one scope (item, customer or NULL for the default rate, price type) "from a date" in one
transaction (a refusal after the first write undoes all of them). A band is
`{weight_min, weight_max, unit_price, labour_rate, tax_percent}` (up to 10; whole kilograms; amounts
with at most two decimals; labour is not read and is stored as 0 for `one_time`). Default-rate bands
must start at 0 and follow on without gaps; customer bands may have gaps. Roles: admin, supervisor
(staff are refused since migration 90).

- `p_mode = 'change'` (default): rows in force on `p_starts_on` end the day before, rows starting on
  that day that are already in force are deleted, the bands are added from that day. A rate
  planned (not begun) to start on that day or later is refused with `LATER_RATES_EXIST` unless
  `p_replace_later` is true, which deletes it. Since migration 129 a rate that starts after `p_starts_on` is a later rate whether it has
  begun or is only planned (before, a begun one was deleted without a word); each entry of `data.later` is
  `{effective_from, weight_min, weight_max, unit_price, begun}`, `begun` true when it started on or before today. Exception: new bands (not a stop) that start on a
  planned rate's own start day replace it when its id is listed in `p_seen_rows`.
  `p_bands = []` stops the rate. If every row in force that day shares one last day E and no row
  starts later, the new rows keep that stop (`effective_to = E`); `data.kept_end` is E, else null.
- `p_mode = 'correct'`: `p_starts_on` must be the start of the rows in force that day
  (`NOT_A_RATE_START` otherwise). Exactly the rows starting that day are replaced, the new rows keep
  their last day (`data.kept_end`, null when open), later rows are never touched and
  `p_replace_later` is ignored (`LATER_RATES_EXIST` is never returned). `p_bands` needs at least
  one band.
- `p_move_from` (only with `'change'`, else `INVALID_MODE`): first undoes the change that starts on
  `p_move_from` (as `undo_rate_change`: its rows go, the rows it ended are opened again,
  `data.reopened`), then applies the change from `p_starts_on`, in the same transaction.
  `NOTHING_TO_MOVE` if nothing starts on `p_move_from`.
- `p_seen_rows` (optional): the ids of the rows the editor loaded for this scope. A row the call would
  end, move or delete that is not listed was changed by someone else: the answer is `STALE_RATES`
  (`data.ids` = the unseen ids) and nothing is written. NULL skips the check. Moving or undoing a
  planned rate that carried a scheduled stop gives the stop back to the rows it reopens.
- `p_request_key` (optional, migration 129): a client-made key for this save. The first successful answer is stored for 7 days under the
  caller; a resend with the same key for the same item, customer, price type and start day returns that answer as it was (`data` and all),
  before any other check, and writes nothing; `get_submission_result(p_key)` finds it (`{found: true, response}`). A refusal is not stored,
  another user's key is not replayed, no key behaves as before.
- Staff (before migration 90; now refused by the guard): `p_starts_on` today or later, and for a move both `p_move_from` and `p_starts_on` after
  today (`PAST_DATE_NOT_ALLOWED`); rows of the scope that start on `p_starts_on` when that day is
  today give `RATE_IN_FORCE_MANAGER_ONLY` (a rate that began today is for administrators and
  supervisors), in either mode.

Answer: `{success:true, message:'Rates saved', data:{item_id, customer_id, price_type, starts_on, mode, move_from, kept_end, ended:[{id,effective_from,effective_to}], removed:[{id,effective_from}], reopened:[{id,effective_from,effective_to}], added:[{id,weight_min,weight_max,unit_price,labour_rate,tax_percent}]}}`.
`error_code`: `INVALID_PRICE_TYPE`, `INVALID_MODE`, `INVALID_DATE` (outside 3 years back to 2 years
ahead; also for `p_move_from`), `PAST_DATE_NOT_ALLOWED`, `RATE_IN_FORCE_MANAGER_ONLY`,
`ITEM_NOT_FOUND`, `CUSTOMER_NOT_FOUND`, `INVALID_BANDS`, `INVALID_BAND` (`data.index`, and
`data.field` when a weight is wrong), `INVALID_AMOUNT` (`data.index`, `data.field`), `BANDS_OVERLAP`,
`BANDS_GAP` (`data.expected_min`), `LATER_RATES_EXIST` (`data.later`, change mode only),
`NOT_A_RATE_START`, `NOTHING_TO_MOVE`, `NOTHING_TO_STOP`. A customer account is refused with
SQLSTATE 42501.

`find_or_create_item_storage_price` (removed in migration 123) was for administrators and supervisors only (no app code called
it); it uses the India day, stores labour 0 for one-time and refuses an overlapping row
(`BANDS_OVERLAP`). `get_item_storage_prices` without `include_expired` hides rows that ended before
the India day.

#### `undo_rate_change(p_item_id uuid, p_customer_id uuid, p_price_type text, p_starts_on date, p_seen_rows uuid[] DEFAULT NULL)`

Undoes the change of one scope that starts on `p_starts_on` in one transaction: the rows with
`effective_from = p_starts_on` are deleted, and the rows that ended the day before
(`effective_to = p_starts_on - 1`) are opened again, up to the day before the next planned rate of
the scope, or without an end if there is none. This is how "cancel the new rate" and "undo the
stop" work: the rate in force before the change continues. Roles: admin, supervisor (staff are refused
since migration 90; before it staff could undo only a change that had not begun).
The history trigger records the deletes and updates. Answer:
`{success:true, message:'Change undone', data:{item_id, customer_id, price_type, starts_on, removed:[{id,effective_from}], reopened:[{id,effective_from,effective_to}]}}`.
`error_code`: `INVALID_PRICE_TYPE`, `INVALID_DATE` (same range as `replace_item_rates`; since migration 86 the earliest day is the rate start floor, `data.earliest`),
`PAST_DATE_NOT_ALLOWED` (unreachable since migration 90: it was staff, change starting today or earlier), `ITEM_NOT_FOUND`,
`CUSTOMER_NOT_FOUND`, `NOTHING_TO_UNDO` ("There is no change starting on that day to undo"),
`BANDS_OVERLAP` (reopening would overlap another row; nothing is changed), `STALE_RATES` (pricing review migration, below). A customer account is
refused with SQLSTATE 42501.

`p_seen_rows` (pricing review migration, default NULL = no check; an older app that sends four arguments is unchanged): the ids of the
rows the editor loaded for this scope (item, customer, price type), as in `replace_item_rates`. The caller must send EVERY row id
of the scope it loaded, ended and planned rows included (like `replace_item_rates`' `p_seen_rows`): a row of the scope that is
missing from the list and that the call would touch (see below) makes the answer `STALE_RATES`, so an app that leaves out a
planned later change always gets `STALE_RATES` when it cancels an earlier change. After the scope is locked,
a row of the scope that this call would delete (starts on `p_starts_on`), reopen (ended the day before) or that decides
where the reopened rate ends (starts later, or has no end) and whose id is not listed was added or changed by someone else:
nothing is written, answer `STALE_RATES` with `data.ids` = the unlisted ids that triggered it (sorted). Checked before `NOTHING_TO_UNDO`.
A row that ended before `p_starts_on - 1` is never touched and never counts, listed or not. A new app that sends `p_seen_rows` to a
facility without this migration gets PGRST202 (no such function), because the old signature has four arguments.

#### Changed price functions

(`create_item_storage_price`, `update_item_storage_price` and `delete_item_storage_price` were removed in migration 123; this list is history.)

- `create_item_storage_price`, `update_item_storage_price`: refuse an overlap of the same item,
  customer, price type, weight and days (`BANDS_OVERLAP`); a one-day rate is valid
  (`effective_to >= effective_from`); `one_time` stores labour 0. Roles: admin, supervisor. Staff were
  given `RATE_IN_FORCE_MANAGER_ONLY` (message "Only administrators and supervisors can change a rate
  that is already in force") when the row had started or the new start was in the past; since
  migration 90 staff are refused by the guard and that answer is unreachable.
- `delete_item_storage_price`: admin, supervisor (the same staff rule above, now unreachable). The old
  nine-argument `update_item_storage_price` follows the same rule.
- `get_item_storage_prices`: admin, supervisor (staff were admitted from migration 45 to migration 90).
- `get_item_storage_prices`: a final `id` sort key. `search_customers`: every typed word may occur
  anywhere in the name (mobile still by prefix); names starting with the text come first.

### Standard rate (migration 85, 2026-10-15)

The facility's standard monthly rate: weight tiers (whole kilograms, inclusive, from 0, no gaps) with
rent, labour and tax, kept in `standard_rate_tiers` (read by administrators and supervisors through `get_standard_rate` only since migration 123, which took the direct read away; written
only by `set_standard_rate`). A tier is
`{ weight_min, weight_max, unit_price, labour_rate, tax_percent }`. Errors are
`{ success: false, error, error_code, data }`. A later change of the standard rate never changes an
item that already has a rate.

#### `get_standard_rate()`

Roles: admin, supervisor (staff are refused by the guard since migration 90). Answer
`{ success: true, data: { tiers: [tier, ...] (by weight_min; [] when never saved), updated_at, updated_by_name } }`
(`updated_at` and `updated_by_name` are null when never saved).

#### `set_standard_rate(p_tiers jsonb, p_expected_updated_at timestamptz DEFAULT NULL, p_dry_run boolean DEFAULT false, p_request_key text DEFAULT NULL)`

Roles: admin, supervisor. Staff and customers are refused by the guard (SQLSTATE 42501) whatever tiers they
send; `STANDARD_RATE_MANAGER_ONLY`, which migration 85 answered to staff from the body, is unreachable since
migration 90. The
checks, in this order and with the limits and texts of `replace_item_rates`: not a list, no tier or more than 10 -> `INVALID_BANDS`; weights not whole 0 to
100000 or start after end -> `INVALID_BAND` (`data.index`, `data.field`); rent and labour 0 to 999999,
tax 0 to 100, two decimals at most, all three required -> `INVALID_AMOUNT` (`data.index`,
`data.field`); sorted by start, an overlap -> `BANDS_OVERLAP` (`data.index`), a first tier not at 0 or
a gap -> `BANDS_GAP` (`data.index`, `data.expected_min`). Tiers may be sent in any order.

In one transaction it replaces the tiers, then gives every **active item with no default rate row at
all** (any dates; customer rates do not count) one monthly default row per tier, starting on the India
day of the item's first GRN that is not deleted, else today, without an end date, authored by the
caller (so the price history names them). Items whose default rate ended or was stopped, and inactive
items, are not touched. Answer
`{ success: true, data: { tiers: [tier, ...], items_priced, dry_run: false, updated_at } }`
(`updated_at`: the new version, also what `get_standard_rate` returns next).

The two extra arguments belong to the pricing review migration. Older apps that send only `p_tiers` are unchanged; a new app that
sends the new arguments to a facility without this migration gets PGRST202 (no such function).

- `p_expected_updated_at`: the `updated_at` that `get_standard_rate` returned when the editor loaded the rate. After the
  validation and the save lock, if it is given and differs from the current version (`max(updated_at)` of the tiers; all
  tiers of a save carry one time) nothing is written and the answer is `error_code` `STALE_STANDARD_RATE`
  ("The standard rate was changed by someone else; reload and try again", `data.updated_at` = the current version, null if none).
  NULL skips the check (older apps). `'-infinity'` means "I loaded no tiers" (the rate was never saved): it matches only an empty
  tier table, so the very first save is protected too (a rate saved meanwhile gives `STALE_STANDARD_RATE`). An app must send the
  value as the `updated_at` STRING exactly as `get_standard_rate` returned it, or as the last `set_standard_rate` answer carried it
  (`data.updated_at`), never through a JS `Date` (milliseconds would cut the microseconds and every save would be stale). It must
  be the value from when the draft was built, not one from a later background refresh, or the check would not see the change.
- `p_dry_run`: true runs every check above (and the stale check), writes nothing and answers
  `{ success: true, data: { dry_run: true, items_priced, tiers: <as sent>, updated_at: <current> } }`, where `items_priced` is
  the number of **active items that never had a default rate row** (no `item_storage_prices` row with `customer_id` null, of any
  price type, dated any day) that a real save would price right now: the count for "Give this rate to N items that have no rate?".
  Only default rows matter, so an item with only customer rows is counted and priced. Not counted and not priced: inactive items,
  items whose default rate ended or was stopped, and items whose only default rate is planned (starts later). The app's "No rate"
  label (no default rate in force today) is therefore wider than this count. A real save can differ if items change between the
  two calls.
- Other `error_code`s of this function: `STANDARD_RATE_MANAGER_ONLY` (unreachable), `INVALID_BANDS`, `INVALID_BAND`,
  `INVALID_AMOUNT`, `BANDS_OVERLAP`, `BANDS_GAP` (all existed); `STALE_STANDARD_RATE` is new.

#### `create_item(p_name, p_packaging, p_description, p_active, p_rate_from_item uuid DEFAULT NULL)`

One overload (the four-argument call works unchanged). Same checks and answer as before, and
`data.rate_source`: `copied` when `p_rate_from_item` has default rows in force today, which are copied
(monthly and one-time, one-time labour 0, no customer rates) as new rows from today without an end;
else `standard` when a standard rate is saved (its tiers from today); else `none` and no rate rows.

Staff may call it since migration 145 (WH-42, the "Add item" sheet of the GRN items step): the item is created active with a name and a packaging word and no rate rows, even when a standard rate is saved (`rate_source` `none`). A staff call with `p_rate_from_item` or with `p_active` false is refused with `PERMISSION_DENIED`; the role is decided in the function. Customers are refused by the guard (SQLSTATE 42501). Nothing reads the standard rate for an item without rate rows, so such an item has no rate at the invoice until an administrator or supervisor sets one (`get_items_without_rate` lists it).

#### `update_item` (signature unchanged)

An item that turns from inactive to active and has no default rate row at all gets the standard tiers
from today (nothing when no standard rate is saved). The answer is unchanged.

### Items screens (migration 114, tweak 2026-10-20)

Refusals of `create_item`, `update_item` and `get_item_usage` are `{ success: false, error_code, error, message }`
(`error_code` and `error` are new on these refusals; `message` is the English text they had before. The app reads
`error_code`). Codes:
`DUPLICATE_NAME` (another item has this name and the same packaging word (migration 144): the match ignores upper/lower case and spaces around the name (on both the sent and the stored name), and
covers deactivated items; "Egg" + "Box" and "Egg" + "Trey" are two items, "Egg" with no word and "Egg" + "Bag" are one; saving an item under the name and word it already has is never refused, even if an older item differs from it only in case; the unique key `items_name_packaging_key` (name, packaging key) also maps to it when two saves race),
`NOT_FOUND` (`update_item`, `get_item_usage`: the item does not exist, for example deleted by someone else),
`INVALID_INPUT` (blank name; blank packaging (`Packaging is required`, migration 144; `update_item` accepts a blank word only for a call that changes nothing but `p_active` on an item that has none); name over 80 characters; packaging or description over 40),
`PERMISSION_DENIED` (role check inside the body). Customers never reach the body, and staff reach only `create_item` (migration 145): the guard raises
SQLSTATE 42501 first.

- `create_item`: signature unchanged; the codes above (`DUPLICATE_NAME`, `INVALID_INPUT`, `PERMISSION_DENIED`).
- `update_item(p_item_id, p_name, p_packaging DEFAULT NULL, p_description DEFAULT NULL, p_active DEFAULT NULL)`:
  `p_active` not sent or NULL keeps the item's current value (it used to default to true and re-activate the item).
  Sending true or false sets it as before. `p_packaging` and `p_description` are different: not sent or NULL
  CLEARS them (as before), so the app must always send the current values. `create_item` with `p_active` NULL
  creates an active item. Codes: `NOT_FOUND`, `DUPLICATE_NAME`, `INVALID_INPUT`, `PERMISSION_DENIED`.
  The name is compared with the stored name after trimming both, so an item stored as `Garlic ` saved as `Garlic` is not re-checked for a duplicate.
  When the save switches an item from inactive to active and that gave it the standard rate tiers, `data` also carries `rate_source: 'standard'`; otherwise `data` has no `rate_source`.
- `delete_item_safe(p_item_id)`: for an item that does not exist the refusal also carries `error_code: 'NOT_FOUND'` (still `{ success: false, message: 'Item not found' }`); its other refusals and texts are unchanged.
- `get_items`: the search text also matches `packaging` (case-insensitive substring, like name and description).
  Order, paging and the answer are unchanged. Who may call it: every signed-in role (administrator, supervisor, staff and customer):
  `warehouse_security.authorize_rpc` lets `get_items`, `get_item` and `search_items_autocomplete` through without a role check. (The
  "administrators and supervisors only" comment in migration 114 belongs to `get_item_usage` below, not to `get_items`.)
- `search_items_autocomplete(p_search_query, p_active_only, p_limit, p_keep_limit)` answers `{items, total_count}`. `p_keep_limit` (migration 321
  `item_search_keeps_limit`, WH-765; default false): with `true`, `items` holds at most `p_limit` of the best hits (default 50) and
  `total_count` is the number of all hits, so an app can say that there are more. Without it every hit is sent, whatever `p_limit` says, as
  before; an older backend answers PGRST202 to a call that names it. Found is an item whose name, packing or description holds the whole typed
  text, and an item in whose name or packing each typed word occurs (the text split at spaces, any order). The order: name begins with the typed
  text; name contains it; the rest of these; then the items found by their words only, first those whose name, a space and packing (none
  counts as empty) begin with the text exactly as typed, then the others. Within each group by name, then by id. `%` and `_` are wildcards, as before.
- `get_item_usage(p_item_id uuid)`, read-only, administrators and supervisors: answer
  `{ success: true, data: { item_id, name, active, grn_lines, order_lines, grn_rates, price_rows, rate_count,
  in_use, can_delete } }`. `grn_lines` (GRN lines, including lines of deleted GRNs, as `delete_item_safe` counts them), `order_lines` and `grn_rates` are what makes
  `delete_item_safe` refuse; `in_use` is true when any of the three is above 0 and `can_delete` is its opposite.
  `price_rows` are the item's storage price rows (deleted with the item) and `rate_count` the same rows counted as
  the Item pricing screens do (one per customer or default, price type and start date). Unknown id: `NOT_FOUND`.

### The rate start floor

`warehouse_security.rate_start_floor()` is the earlier of the India day of the first GRN that is not
deleted and today minus 1095 days (so never later than the old three-year window; a facility with older
GRNs can start rates further back, one with no GRN keeps today minus 1095). `replace_item_rates` (`p_starts_on`, `p_move_from`) and
`undo_rate_change` (`p_starts_on`) accept a start from the floor to two years after today (it used to be
always three years before today). `INVALID_DATE` reads 'The start date must be on or after <floor> and within
two years after today' and carries `data.earliest` (ISO date). `get_item_storage_prices` answers
`earliest_start` (ISO date) as a key of the answer next to `data` and `pagination` (`data` is the list of
rows). `create_item_storage_price` has no window, as before.

### Users and rates

- `update_user_role` and `update_user_status` take the user lock (advisory 71043) after the caller check and
  read the target row `FOR UPDATE`: a supervisor who acts at the same moment as an administrator promoting
  the target waits and is refused (`Supervisors cannot modify admin users`).
- `create_item_storage_price` (with `p_price_type`), both `update_item_storage_price` overloads,
  `find_or_create_item_storage_price` and `delete_item_storage_price` take the same per-scope advisory lock as
  `replace_item_rates` (item, customer or `default`, price type) before they read the scope, so writers of one
  scope take turns and the later one sees the earlier one's rows (`BANDS_OVERLAP` for an overlap).
  `find_storage_price` breaks a last tie by row id (a fixed tie-break, the lower row id).
  Since migration 129 an item's first default rate (its earliest start day, every band of it) also covers every earlier day in `find_storage_price`, so a GRN
  or an invoice dated before the item was priced finds it; a later change and a customer's own rate start on their own day.

## GRNs

History: migrations 86, 88, 89, 95, 98, 120 and 121.

### Rates on the GRN sheet and the rate start floor (migration 86, 2026-10-15)

Errors are `{ success: false, error, error_code, data }`; those of `save_grn` and `update_grn` also carry
`message` (the same text), which is what the app reads there. Dates are India days. A band is whole
kilograms, inclusive at both ends.

Line lengths (migration 95): a GRN line's `item_name` can have 80 characters and its `packaging` 40, as the
catalog (`items.name`, `items.packaging`). `save_grn` and `update_grn` check every line first and write nothing
when one is longer: `{ success: false, error_code: 'item_name_too_long' | 'packaging_too_long', error, message,
data: { limit: 80 | 40, index } }`, `index` being the line's position in `p_items`, counted from 0.

#### `save_grn(..., p_rates jsonb DEFAULT NULL, p_warn_duplicate boolean DEFAULT false)` and `update_grn(..., p_rates jsonb DEFAULT NULL)`

`p_rates` is the last parameter of each (one overload each; every call that does not name it, the
app's before this migration and fas-sync's, works unchanged). Roles as before: admin, supervisor, staff.
**Migration 90: `p_rates` is for administrators and supervisors.** A staff call that carries `p_rates`
(any value that is not NULL, `[]` included) is answered
`{ success: false, error: 'Only administrators and supervisors can set rates on a GRN', error_code: 'RATES_MANAGER_ONLY', data: {} }`
before anything is written; without `p_rates` a staff call works as before.

`update_grn` with `p_images`: a photo not in the list is removed only if it is confirmed, or still pending and uploaded by the caller or older than 15 minutes; another person's recent pending upload stays.

- `p_rates` NULL: exactly the old behaviour. No rate is checked or changed; a GRN with an unpriced line
  still saves.
- `p_rates` a list (also `[]`): checked and applied inside the GRN's transaction, after the GRN and its
  lines are written. A failure rolls the whole call back: the GRN is not saved, an update is undone.
  Entries are
  `{scope:'grn', item_id, weight_min, weight_max, unit_price, labour_rate, tax_percent}` or
  `{scope:'customer'|'everyone', item_id, weight_min, weight_max, to:'YYYY-MM-DD'|null, unit_price, labour_rate, tax_percent}`;
  a customer / everyone entry may also carry `seen_ids` (migration 120, see
  [Order, dispatch, GRN and invoice review fixes](#order-dispatch-grn-and-invoice-review-fixes-migration-120-2026-10-20)).
  A monthly GRN needs labour; a ONE_TIME GRN does not read it and stores 0.
  1. Validation: not a list or an entry not an object -> `INVALID_BANDS`; unknown scope ->
     `INVALID_SCOPE`; weights -> `INVALID_BAND` (`data.index`, `data.field`); amounts ->
     `INVALID_AMOUNT` (`data.index`, `data.field`); `to` not a date or before the GRN day ->
     `INVALID_DATE` (`data.index`); an item that is not on the GRN, or a band that holds none of that
     item's line weights (a line without weight counts as 0 kg) -> `RATE_NOT_FOR_GRN` (`data.index`,
     `data.item_id`; not checked for the `grn` entries of an invoiced GRN, whose stored set may no longer fit
     a changed line); two GRN-only bands of one item that share a weight -> `BANDS_OVERLAP`.
  2. `customer` (the GRN's business) and `everyone` (the default rate) entries are refused for an invoiced GRN (`GRN_INVOICED`,
     `data.index` and `data.scope` of the first such entry, before anything else is read; migration 129); otherwise they change the item's rate
     of the GRN's price type from the GRN's India day, any day (the staff past-day rule
     of `replace_item_rates` does not apply here; staff cannot send `p_rates` since migration 90). For the rows of that scope that share a weight and a
     day with the days from the GRN day to `to`: a row of a different band -> `BANDS_OVERLAP`
     (`data.index`, `data.starts_on` = the earliest start of the clashing rows); a row of the same band that starts after the GRN day -> `RATE_PLANNED`
     (`data.index`, `data.starts_on`); a row of the same band that starts on the GRN day is replaced,
     else it ends the day before the GRN day; with `to` set and the old row open or ending after `to`,
     a copy of it with its old figures starts the day after `to`. The new row runs from the GRN day to
     `to` (open when `to` is null: the old row then ends for good). The other bands of the scope that
     are in force on the GRN day follow on the same days (ended the day before, copied unchanged from the
     GRN day to `to`, resumed after `to`), so every band of the scope still starts and ends together and
     Item pricing's Correct and Undo work on the day. Entries are applied in list order; the history rows
     name the caller.
  3. The `grn` entries replace the GRN's own rates in `grn_rates`, by item and band: a row that is no
     longer listed goes, a new one is added, an unchanged one keeps its id, author and time, a changed one
     gets `updated_by` / `updated_at`. When the GRN is invoiced and the new
     set differs from the stored one (item, band, figures) -> `GRN_INVOICED` ('The rates of an invoiced
     GRN cannot change'); an equal set is accepted without change.
  4. Every line must have a rate: a GRN-only rate whose band holds the line's weight, else the item's
     rate (`find_storage_price`, for the GRN's business, India day and price type). Otherwise
     `RATE_MISSING` with `data.lines = [{item_id, item_name, weight}]` (distinct, by item name and
     weight). Not checked for an invoiced GRN (its invoice carries its own figures); a note-only edit of an
     invoiced GRN saves even when a line has no rate.
  `update_grn` also deletes, whether or not `p_rates` came, the GRN's own rates of another pricing kind and
  those whose band holds no weight of that item's lines any more (not for an invoiced GRN, which keeps its
  archived rates). `delete_item_safe` refuses an item that has GRN-only rates, like one on a line.
- The success answers are unchanged.

#### `grn_rates` and where a GRN-only rate is used

`grn_rates` (`gr_id`, `item_id`, `price_type`, `weight_min`, `weight_max`, `unit_price`, `labour_rate`,
`tax_percent`, `created_by`, `created_at`, `updated_by`, `updated_at`) is written only by `save_grn` / `update_grn`; administrators,
supervisors could read it directly (like `item_storage_prices`) until migration 123 removed the direct read of both: the rates come through `get_grn_details` and `get_grn_item_rates`; customer accounts never could. Invoice rows
take rent, labour and tax of a line from one source: the GRN-only rate whose band holds the line's weight (the
narrowest wins), else the item's rate. The invoice form's preview (`build_invoice_form_lines`, migration 102) never
reads `invoice_trl`: it prices the GRN's dispatched lines afresh, with the duration from `calculate_invoice_duration`.
`save_invoice` calls `calculate_invoice_duration` itself and takes charge, tax and labour from the lines it is sent.
`build_invoice_recalculation_rows` (which also takes the stored invoice figure of an already invoiced line) is now
called only by tests and the lot-rate reader (`recalculate_invoice_items` was removed in 123); `get_grn_item_rates` also takes
the stored invoice figure first (`source 'invoice'`, from the lines of any live invoice of the lot, migration 88),
then follows its rule. Once an invoice is saved its figures win and the GRN-only rate is "archived"; delete the
invoice and it applies again.

### `get_grn_details(p_grn_id)`: `data.grn.rates`

The `grn` object gains `rates`: `[{id, item_id, item_name, price_type, weight_min, weight_max,
unit_price, labour_rate, tax_percent, archived}]` ordered by item name and `weight_min` (`[]` when none);
`archived` is true when the GRN is invoiced. For a customer account and, since migration 90, for staff, `rates` is always `[]`.

### `get_item_grn_rates(p_item_id uuid)` (removed in migration 123)

Roles: admin, supervisor (since migration 90; staff and a customer account are refused with SQLSTATE 42501). Answer
`{success:true, data:{rates:[{id, gr_id, gr_no, grn_date:'YYYY-MM-DD', customer_id, customer_name,
price_type, weight_min, weight_max, unit_price, labour_rate, tax_percent, archived, created_at}]}}` for
GRNs that are not deleted: not archived first, then newest GRN first, then GRN number.

### `get_grn_item_rates(p_grn_id uuid)` (migration 88)

Roles: admin, supervisor, staff, and a customer account for the GRNs of a customer it owns (owner decision of
2026-10-16; `get_grn_details` still answers `grn.rates = []` to a customer account). Another customer's GRN is
refused with 'Customer access denied' (42501). The rate each lot is invoiced at, chosen as
`build_invoice_recalculation_rows` does. Answer
`{success:true, data:{gr_id, grn_date:'YYYY-MM-DD', price_type:'monthly'|'one_time', invoiced, rates:[{grn_item_id,
item_id, item_name, weight, source:'invoice'|'grn'|'customer'|'item'|null, unit_price, labour_rate, tax_percent,
weight_min, weight_max, varies}]}}`, one entry per lot in the order of `get_grn_details` (by lot id). `source`:
`invoice` = the first line (by dispatch date, then id) of the lot on an invoice that is not deleted or cancelled
(`weight_min`/`weight_max` null; `varies` true when the lot's lines carry more than one charge / labour / tax);
`grn` = a GRN-only rate (narrowest band); `customer` / `item` = the business's or the item's default rate from
`find_storage_price`; null = no rate (figures null). A missing or deleted GRN answers
`{success:false, error:'GRN not found', error_code:'GRN_NOT_FOUND', data:null}`.

**A customer account's answer (migration 89, owner decision of 2026-10-16):** the same header, lots, order,
figures and `varies`, but `source` is `customer` for every rate that is not an invoice figure (`grn`,
`customer` and `item` alike: the rate is presented as the customer's own) and `weight_min` / `weight_max`
are null on every entry. `invoice` and null are unchanged. Staff, and a caller with no app role (service
role), get the full answer above.

### `seen_ids` and `STALE_RATES` on the GRN rates

Each `customer` / `everyone` entry of `p_rates` (`save_grn`, `update_grn`) MAY carry `seen_ids`: the list of the
`item_storage_prices` ids of that scope (the item for the GRN's business, or for everyone) that the sheet showed in force on the
GRN day. When it is present and a row of that scope, price type and band (`weight_min`, `weight_max`) that is in force on the GRN
day is not in the list, nothing is written and the answer is `{success:false, error_code:'STALE_RATES', reason:'STALE_RATES',
error, message, data:{index, ids}}`, `data.ids` the unlisted ids (sorted), the same shape family as `replace_item_rates`. A
`seen_ids` that is not a list of uuids is `INVALID_BANDS` (`data.field:'seen_ids'`). Without `seen_ids` nothing is checked (older
apps).

### `get_grn_edit_state(p_grn_id uuid)` (new)

For administrators, supervisors and staff (`authorize_rpc`: the staff list; a customer account is refused `Staff access required`). The
GRN edit form loads its rows by direct table reads, so the token is read here first (a token read after the rows could hide a change):

```
{ success:true, data:{ grn_id, gr_no, date, updated_at,
    invoice: null | {id, inv_no, inv_fin_year},            -- the GRN's first live invoice; when only the `invoiced` flag is set: the object with all three null
    first_dispatch_date: null | 'YYYY-MM-DD',              -- IST day of the earliest live dispatch line of any lot
    lines:[{ id, dispatched_qty, has_history, on_invoice, invoice_no, inv_fin_year, on_order, order_customer_name }] } }
```

`has_history`: a `dispatch_trl` or a `stock_movements` row exists for the lot; `on_invoice` / `invoice_no` / `inv_fin_year`: the lot
is on a line of a live invoice; `on_order`: an `order_items` row of a live order points at it; `order_customer_name`: the GRN's
customer. Not found (or deleted): `{success:false, error:'GRN not found', message:'GRN not found'}`.

### GRN number (D6, D8)

`update_grn`: a non-blank `p_gr_no` that differs from the stored number is `GRN_NUMBER_LOCKED` (after the blank-number check, before the
duplicate check); equal or NULL is fine. `get_next_grn_number` takes the letter from the highest letter in use
(`max(left(gr_no,1))` among `^[A-Z][0-9]{1,7}$`), not from the last-entered GRN; then as before: the highest number of that letter's
series, `>= 1000` moves to the next letter (`Z` to `A`): with `0001`, or, when that letter's series exists already, its next number; no GRN: `A0001`.
(Migration 127 replaced this generator: [Document numbering](#document-numbering-migration-127-2026-10-27). The default rule is the same up to Z; after Z the series is full.)

### GRN rates dropped by an edit (D10, D24)

`update_grn`'s clean-up of the GRN's own rates (a rate whose band holds no weight of its item's lines any more, or of another pricing
kind; an invoiced GRN keeps its rates) now collects what it removes. Staff (`warehouse_security.active_role() = 'staff'`): a removal of a rate that fitted a line before the edit is
`RATES_NEED_MANAGER` (they cannot send rates; a manager makes the change). Administrators and supervisors: `RATES_WOULD_DROP` when a line
whose weight, or the GRN's pricing mode, was changed by this save lost its GRN-only rate and is not priced by this save: not by a rate of any
scope for that item and weight in `p_rates`, and not by a GRN-only rate it still has. A rate removed on purpose in the Rates step, a removed
line, a changed item, and a service-key call are not this case. Both raise `rate_fail`: the whole edit rolls back.

### Removing a GRN line (D11)

`update_grn`, before writes, for each stored line missing from `p_items`: a lot with a `dispatch_trl` or a `stock_movements` row is
`LINE_DISPATCHED_BEFORE`; else a lot on an order line of a live order is `LINE_ON_ORDER` (this replaces the raw foreign-key text). The
in-loop `Cannot delete item "..." - has N existing dispatches` stays as a backstop.

### GRN history (D12), lengths (D13), rack and package mark (D15)

`public.audit_trigger_func()` (the audit of customers, dispatches and orders) is attached to `goodsreceived` and `goodsreceived_trl`:
every insert and delete, and every update except one that changes only `updated_at`, `updated_by`, `out_of_stock` or `invoiced` of a GRN, or
only the `stock` of a line (every dispatch moves stock; `stock_movements` records it). `delete_grn_safe` still hard-deletes and the DELETE
triggers keep a copy of the GRN and of each line; `audit_log.user_id` is the JWT `sub` (null for a service connection). History starts at the
deploy; `audit_log` is purged only by its retention (8 years, 2920 days; migration 134, below). `save_grn` and `update_grn` also refuse a registration over 20 characters:
`{success:false, error:'Registration can have at most 20 characters', error_code:'registration_too_long', data:{limit:20}, message}` (the column is
`varchar(20)`; before, a database text). `warehouse_security.ascii_digits(text)` turns Gujarati, Devanagari, Arabic-Indic and extended
Arabic-Indic digits into 0-9; `save_grn` and `update_grn` store `rack` and `package_mark` through it. Rows already stored are not converted.

The vehicle number (`registration`) of `save_grn`, `update_grn`, `create_dispatch_with_stock_check` and `update_dispatch_smart` is cleaned the same way (migration 130 and the definition files): spaces, tabs, line breaks and non-breaking spaces at either end are removed, each run of white space inside becomes one space (`GJ01   AB1234` is stored as `GJ01 AB1234`), and a blank value is stored as NULL. The 20-character limit counts the cleaned value. On `update_grn` and `update_dispatch_smart`, a vehicle that is sent blank clears the stored one (NULL); a call that leaves the vehicle out (parameter omitted, key absent, or JSON null on a dispatch) keeps it. Rows already stored are not converted.

The sender name (`p_sender_name`) and the supervisor name (`p_supervisor_name`) of `save_grn` and `update_grn` are stored without white space at either end (the characters `SENDER_REQUIRED` and `SUPERVISOR_REQUIRED` count as blank: spaces, tabs, line breaks, non-breaking and zero-width spaces); white space inside is kept (`  Ramesh  Patel ` is stored as `Ramesh  Patel`), and a name that is empty or only white space is stored as NULL, never as `''` (WH-237). On `update_grn` a name left out (NULL) keeps the stored one, and the edit rules of the two refusals judge the trimmed value. Rows already stored are not converted.

### GRN lists by receipt, and low stock (migration 98, 2026-10-18)

`get_all_grn_items(p_date_from, p_date_to, p_filters, p_sort_by, p_sort_order, p_limit, p_offset)` (staff;
reads the tables) and `get_customer_grn_items(p_customer_id, p_date_from, p_date_to, p_filters, p_sort_by,
p_sort_order, p_limit, p_offset)` (a customer's own receipts) page item lines by default, so one receipt can
be split across two pages. Both accept one more, opt-in key in `p_filters`:

- **`page_by: 'receipt'`.** `p_limit` and `p_offset` then count receipts, and every line of each receipt on the
  page that passes the filters is returned (a receipt page is not bounded in lines). `pagination.total_count`
  (the customer function also `pagination.total` and `aggregations.total_count`) counts the receipts with at
  least one matching line; the sums (`aggregates` / `aggregations`: qty, stock, weight) stay over all filtered
  lines. The customer `has_more` follows the receipt count, and the `p_limit` 1 to 100 check counts receipts.
  Receipts are ordered by the sort, then by receipt number (raw text) for equal values; lines of one receipt are
  never interleaved with another's.
- **Sorts in receipt mode** are `date`, `gr_no` and `customer_name` only. In the staff function a NULL sort means
  `date`. The customer function accepts a NULL sort (and a NULL order) and does not default it: no sort term
  applies, so receipt mode orders by raw receipt number (text, ascending) alone, and line mode by line id alone.
  Any other sort answers `{success: false, message: 'Invalid list parameters', data: null}`.
- **`pagination.unit`** is `'receipt'` or `'line'` in both functions (new field; `'line'` without the key).
  Without `page_by` (or with any other value) nothing else changes, so older app builds keep working.
- **Staff list data order** is now explicit: `row_num`, then `grn_item_id` (line mode returned this order
  incidentally).
- **`stock_status: 'low_stock'`** selects lines with `0 < stock < 0.2 * qty` (exactly 20% is not low). The
  staff list ignored the value before; the customer list matched nothing. `in_stock`, `out_of_stock` and `all`
  are unchanged, and other unknown values still match nothing in the customer list.

`tests/grn_receipt_pages_98.sql` covers both functions. `get_all_grn_items` finds the page first and
reads only its lines (WH-730, migration 293). No answer, order, filter or grant changes.

## Dispatches and orders

History: migrations 87 (the outside review fixes of 2026-10-15), 120 and 121.

### Dispatch

- `create_dispatch_with_stock_check` (both overloads) and `update_dispatch_smart` refuse the same lot
  twice in the lines: `The same lot appears twice in the dispatch lines` (SQLSTATE `WH409`; the create answer
  is `{success:false, error, error_code:'WH409'}`, the edit answer `{success:false, error}`). Nothing is stored.
- A dispatch may take lots of another customer's GRN (WH-537, migration 262): `create_dispatch_with_stock_check` and
  `update_dispatch_smart` no longer refuse such a line (`Item belongs to another customer`), and the edit may change the dispatch's
  customer with its lines kept (`Cannot change the dispatch customer: ...` is gone). The lot stays its GRN customer's: that stock falls,
  and that customer is billed for it (WH-536). `update_grn` still refuses a customer change on a GRN with dispatch lines.
- A dispatch made from a cart (`source_order_id`) must be for the cart's customer: create refuses a missing,
  deleted or other customer's cart with `The order belongs to another customer` (`WH409`);
  `update_dispatch_smart` refuses moving a dispatch that has a `source_order_id` to a customer other than
  the cart's (same text and code; a dispatch already for another customer can still be edited without
  changing its customer). `get_cart_dispatches` (removed in 123), `get_orders_list` and `get_order_with_items` show only a dispatch of the cart customer's own.
- Create takes the document lock (advisory 71040) before it looks up the idempotency key, so a retry that
  overlaps its first call waits and is then answered from the cache (`from_cache:true`), never with a
  unique-key error. A dispatch from a cart reads the cart line `FOR UPDATE`: a concurrent change of the line's
  quantity is not lost.
- `get_grn_list` (`total_weight`) and `get_customer_dispatch_items` (`total_weight`) sum weight as numeric: a
  total above 2147483647 kg is a number, not an error.

### `set_lot_rack_and_mark(p_lot_id uuid, p_changes jsonb, p_request_key text)` (topic "lot rack and mark change", WH-302)

Changes one lot's rack and package mark, nothing else. Administrators, supervisors and staff; a customer account is refused by the gate (42501).
`p_changes` = `{ rack?: {to, from}, package_mark?: {to, from}, recorded_at?: ISO time }`; `from` is the value the phone held when the person made the
change. `recorded_at` is the phone time of the change (not a field: alone, with an unknown key or not a time it is `LOT_CHANGE_INVALID`); it goes to the
replaced entry, and a time later than the server time is stored as the server time. A missing field, an unknown key or a blank `p_request_key` is `LOT_CHANGE_INVALID`.
Values are trimmed, given the digits 0-9, blank is NULL; then rack is limited to 30 and mark to 60 characters (`RACK_TOO_LONG`, `MARK_TOO_LONG`, with `limit`).
A lot or GRN that is gone is `LOT_NOT_FOUND`. Dispatched, billed and on-order lots, imported lots (the imported guard lets this function alone change rack and
mark of an imported line), lots of a deactivated customer and GRNs with no sender or supervisor are accepted. Last sent wins per field: the stored value
becomes `to`; when it differed from both `from` and `to`, a `grn_replacements` entry is recorded and listed in `replaced`
(`{id, field, newer, sent, newer_by_name, newer_at, sent_by_name, sent_at, recorded_at}`), except when the caller set the stored value themselves. `to`
equal to the stored value writes nothing. A call that writes moves the GRN's `updated_at`/`updated_by` (an Edit GRN opened before is refused `STALE_RECORD`).
Answer: `{success, lot: {id, gr_id, rack, package_mark}, grn: {id, gr_no, updated_at}, changed: [field], replaced: [entry]}`. The first answer of a key is kept
with no expiry: a repeat of the key (by the same person, for the same lot) gets it again plus `idempotent: true` and writes nothing, and `get_submission_result`
finds it while the lot exists; the same key for another lot is `REQUEST_KEY_REUSED`. Field marks (`warehouse_security.grn_field_marks`: who last set a lot's
rack and mark, and when) are kept by a trigger on `goodsreceived_trl`.

### `apply_grn_changes(p_grn_id uuid, p_changes jsonb, p_request_key text)` (topic "edit GRN by field changes", WH-303)

A GRN edit made with no connection, sent as field changes, never the whole GRN. Administrators, supervisors and staff; a customer account
is refused by the gate (42501). `p_changes` = `{v: 1, grnId, loadedAt, recordedAt, header?: {field: {from, to}}, lots?: {lotId: {field:
{from, to}}}, linesAdded?: [{clientLineId, item_id, item_name, packaging, qty, weight, rack, package_mark}], linesRemoved?: [{lotId,
item_name, qty}]}`; header fields `date`, `customer_id` (`{id, name}`), `sender` and `supervisor` (`{id, name}`), `registration`, `note`,
`leon`, `pricing_mode`; lot fields `item` (`{id, name}`), `packaging`, `qty`, `weight`, `rack`, `package_mark`. No rates, no GRN number,
no photos. A body not understood, nothing to change or a blank key is `GRN_CHANGE_INVALID`. Last sent wins (no `STALE_RECORD`); a `to`
equal to the stored value is applied and writes nothing. The checks and the write are `update_grn`'s (the stored GRN with the changes on
top), plus `GRN_NOT_FOUND`, `IMPORTED_READ_ONLY`, `LOT_NOT_FOUND` (also a change to a line deleted meanwhile), `GRN_CUSTOMER_LOCKED` and
`GRN_PRICING_MODE_LOCKED`. All or nothing: a refusal is the first refused change's (order header, lots, linesAdded, linesRemoved) with
`refused: [{path, code}]` for every refused change (`path` `header.<field>`, `lots.<lotId>.<field>`, `linesAdded.<clientLineId>`,
`linesRemoved.<lotId>`). Only the first 10 changes are tried alone (migration 301, WH-737): every change after the tenth is listed with the
whole edit's code, or left out when the edit was refused before the write (for example a locked customer); the trial behind
`get_held_item` tries none. Answer: `{success, grn_id, gr_no, updated_at, applied: {header: [field], lots: {id: [field]}}, lines_added:
[{client_line_id, id}], lines_removed: [id], replaced: [entry], order_effects}`; a write moves the GRN's `updated_at`/`updated_by`. A
stored value that differs from both `from` and `to` is recorded as a replaced entry (`kind` `field`; none when the caller set it
themselves); when the send adds a line and someone else added one after `loadedAt`, one `line_added` entry per such line and per line of
this send. The first answer of a key is kept with no expiry (replay as `set_lot_rack_and_mark`; `get_submission_result` finds it while
the GRN exists). Field marks now cover every field above (triggers on `goodsreceived` and `goodsreceived_trl`).

### Replaced entries (WH-303)

`get_grn_replacements(p_from date, p_to date, p_state text, p_limit int DEFAULT 100, p_offset int DEFAULT 0)`, administrators only:
`{success, rows, total}`, newest first by `sent_at`, India days of `sent_at` between `p_from` and `p_to` (NULL = open), `p_state`
`unchecked`, `checked` or NULL (both), else `STATE_INVALID`; at most 2,000 rows. Row: `{id, grn_id, gr_no, customer_name, kind, field,
lot_id, lot_item_name, lot_package_mark, lot_rack, newer_value, newer_by_name, newer_at, sent_value, sent_by_name, sent_at, recorded_at,
checked_by_name, checked_at}` (the `lot_*` keys name the entry's lot by its present item, mark and rack, null for a GRN field or a lot
since removed; `apply_grn_changes`' `replaced` entries carry them too; a name is null when the person is not known; a `field` entry's values are JSON strings, a `line_added` entry's `sent_value` is `{item_name, qty, packaging}`).
`mark_grn_replacements_checked(p_grn_id uuid, p_ids uuid[])`, administrators only: `{success, checked: n}`, the named entries of that GRN
not yet checked; others are skipped. The server never deletes an entry. `get_grn_details` answers `replacements` (the GRN's unchecked
entries, same rows) to administrators, supervisors and staff only.

### Holding list (WH-304)

Items the server refused wait here for a supervisor or administrator; nothing in the list is deleted or dropped for age.

- `hold_items(p_items jsonb, p_recorder uuid DEFAULT NULL, p_device_name text DEFAULT NULL)`: administrators, supervisors and staff (never a customer account). `p_device_name` is the recording phone's own name (maker, model and a short install mark, such as "Samsung SM-A156E · 7F3A"): trimmed, cut to 80 characters (never refused), empty is none; stored on each new row as `device_name` (a repeated request key keeps its first row). A phone that omits it still works. `p_items` is at
  most 50 items in `seq` order, each `{request_key, kind, body, seq, recorded_at, follows_key?, what?, customer_id?, refusal?: {code?, reason?, data?}}`,
  `kind` one of `newGrn`, `newDispatch`, `grnEdit`, `lotChange`, `photos`. `p_recorder` (an administrator only) is another person's auth id: their unsent
  items are moved (`source` moved). Answer `{success, held: [{request_key, id, state} | {request_key, id, state, idempotent: true} |
  {request_key, reason: "REQUEST_KEY_REUSED"}]}` in the order of `p_items`; a repeated key answers its first row. Whole-call refusals (nothing
  written): `HELD_TOO_MANY_ITEMS`, `HELD_ITEM_INVALID`, `HELD_BODY_TOO_LARGE` (`body`, `what`, `refusal` and the request key together over 65,536 bytes; migration 308), `HELD_MOVE_ADMIN_ONLY`,
  `HELD_RECORDER_UNKNOWN` (no such profile), `HELD_RECORDER_INVALID` (`p_recorder` is a profile without a warehouse role, such as a customer
  account, or a deleted profile; a deactivated staff, supervisor or administrator profile is allowed). An item follows only an item of the same recorder, and the
  row's customer is taken from the saved body (a GRN's `p_customer_id`, a dispatch's `customer_id`, else the customer of the record it
  belongs to), never from the item's `customer_id` field.
- Photos of a held item (`register_held_photo_upload`, `confirm_held_photo_upload`, `mark_held_photo_missing`; the recorder, or the
  administrator who moved the item): allowed while the item is held or accepted, and for a rejected item of kind `photos` (its photos are kept
  with it); a rejected item of another kind refuses with `HELD_ALREADY_DECIDED`. A `photos` item that goes with a GRN or dispatch (no decision of
  its own) and is handed over after that item was decided takes the decision at once, and `hold_items` answers that `state`. A
  photo confirmed after the accept is attached at once to the document the accept created; one marked missing after the accept keeps its
  state, reason and `document_id` (the GRN or dispatch). Only that photo is attached (once; one a person removed from the document is not put
  back), and only for items of kind `newGrn`, `newDispatch` and `photos`. `confirm_held_photo_upload` of an accepted item answers the refusal
  `HELD_PHOTO_DOCUMENT_GONE` (the GRN or dispatch was deleted since the accept) or `HELD_PHOTO_LINE_GONE` (the GRN line of an item photo was
  deleted by a later edit): nothing is written and the photo stays pending, so the phone marks it missing with `mark_held_photo_missing`.
- Photos taken with a saved GRN that could not be sent (WH-385): `mark_grn_photo_missing(p_grn_id uuid, p_client_photo_id text, p_role text,
  p_grn_item_id uuid DEFAULT NULL, p_reason text DEFAULT NULL)`, administrators, supervisors and staff (a customer account is refused with
  42501). `p_role` is `header` or `item`. Answers `{success: true, grn_id, client_photo_id, status: 'missing'}`, the same on every repeat
  (idempotent by client photo id). Refusals, nothing written: `GRN_PHOTO_INVALID` (no id or longer than 100 characters; role not `header` or
  `item`), `GRN_NOT_FOUND` (no such GRN, or deleted), `GRN_PHOTO_LINE_GONE` (`p_grn_item_id` is not a line of that GRN). A held photo marked
  missing (before or after the accept) is counted on the GRN the accept made, except with reason `line_gone` or `document_gone`; one confirmed
  late stops counting; a deleted line or GRN takes its photos with it. `get_grn_details` answers the count as `data.grn.photos_missing`
  (integer, 0 when none, for every role that gets the GRN, a customer account included); the `goodsreceived` row of the sync feed carries
  `photos_missing` only when it is above 0. Nothing else about the photos leaves the server.
- `get_held_items(p_limit int DEFAULT 50, p_offset int DEFAULT 0)`, administrators and supervisors: `{success, rows, total}`, open items only,
  oldest first, an item that follows another directly under it; a row `{id, kind, what, customer_name, recorded_by_name, recorded_at, phone, device_name,
  reason, reason_data, state, follows, needs_decision, can_accept, decided_by_name, decided_at, reject_reason, result}` (`device_name` is the name the phone sent, or null: rows held before WH-410 and phones that sent none; `phone` is the handing session's user agent as before, not a name. `reason` is one of
  `stockShort`, `noRate`, `numberUsed`, `numberFormat`, `dateRefused`, `duplicate`, `deleted`, `locked`, `belowDispatched`, `followsHeld`, `moved`,
  `other`; a moved item's `reason_data` is `{admin_name, recorder_name, moved_at}`).
- `get_held_item(p_id uuid)`, administrators and supervisors: `{success, <the list row>, reason_code, body, accepted_body, photos, followers,
  accept_possible, current}`. `accept_possible` is the item's own save run inside a block that is always rolled back (false while an item it
  follows is still held); the reason found is stored on the row. `current` lists, for a held `lotChange` or `grnEdit`, `[{field, line_ref?, current,
  held}]`.
- `decide_held_item(p_id uuid, p_action text, p_decision_key text, p_reason text DEFAULT NULL, p_body jsonb DEFAULT NULL)`, administrators and
  supervisors: `accept` runs the kind's own save under the item's request key, as the recorder (creator, recorded time, request key owner),
  checked as the caller; the document notes `accepted_by`. `p_body` is an accept with changes. The save's own refusal is answered unchanged and
  the item stays held. Rates (`args.p_rates`) of a new GRN that was recorded by a person who may not set them are not saved (WH-751,
  migration 308; the role the server knows, at the recorded time and until the hand-over): the GRN is accepted without them, `get_held_item`
  leaves them out of `body`, and the history log gets an entry `held_items` / `RATES_DROPPED`. Rates a manager recorded, or entered in an accept
  with changes, are saved. `reject` needs `p_reason` (trimmed, at most 500 characters). Success `{success, id, state, result, decided_by_name,
  decided_at, now_acceptable[]}` with `result` `{grn_id, gr_no}` or `{dispatch_id, disp_no}`; a repeated `p_decision_key` answers the first with
  `idempotent: true`. Refusals: `HELD_NOT_FOUND`, `HELD_ALREADY_DECIDED` (+ `state`, `decided_by_name`, `decided_at`), `HELD_NO_DECISION`,
  `HELD_FOLLOWS_UNDECIDED` (accept only), `HELD_REASON_REQUIRED` (reject only), `HELD_ACTION_INVALID`.
- `mark_held_item_seen(p_id uuid)`: the recorder marks a decided item of their own as seen (`HELD_NOT_FOUND`, `HELD_NOT_DECIDED`); a repeat writes nothing.

### Dispatch lists: the GRN of each line (migration 131)

- `get_dispatch_list_with_items(..., p_include_items => true)`: each `data.dispatches[].items[]` object gains `grn_id` (the id of the GRN the lot was
  received on; open it with `get_grn_details`). It already carries `grn_qty` (the quantity received on that lot), `gr_no`, `grn_item_id`, `disp_qty`, `weight`,
  `package_mark` and `rack`. Without items, `items` stays null.
- `get_recent_dispatched_orders(p_limit, p_offset)`: each `data.dispatches[].items[]` object gains `grn_qty` and `grn_id`, beside `item_name`, `disp_qty`, `rack`,
  `package_mark`, `gr_no` and `weight`.
- Fields are only added; signatures, grants and roles are unchanged, so an older app that ignores them keeps working. An older backend lacks them (the app shows plain text).
- WH-537 (migration 262): each `items[]` object of `get_dispatch_list_with_items` also carries `grn_customer_id` and `grn_customer_name`
  (the customer of the lot's GRN, the name as the GRN holds it), as does each item of a customer account's `get_customer_dispatch_list`;
  each line's `grn_details` of `get_dispatch_details` carries `customer_id` next to `customer_name`, for every caller (a customer account
  gets the owner's id and name and nothing else that migration 260 hides). A line whose
  GRN customer differs from the dispatch's `customer_id` is goods of another customer; compare ids, never names.
- WH-541 (migration 263): each `data.dispatches[]` entry of `get_grn_item_dispatches(p_grn_item_id)` whose dispatch is for a customer other
  than the GRN's carries `dispatch_customer_name` (the name as the dispatch holds it). An entry of the GRN's own customer does not have the
  key (nor does one with a blank stored name): the key present is the sign to show it. Every caller who may read the lot gets it.
  `customer_name` stays on every entry, as before.
- WH-544 (migration 264): every entry of `get_grn_item_dispatches` carries the dispatch's own `registration` and `note` (null when the
  dispatch has none), also for the customer account of the GRN on a dispatch made for another customer (migration 260 had left the two keys
  out there). That account still cannot open such a dispatch: `get_dispatch_details` answers it `success: false`, `data: null`, with a
  message ending `Customer access denied`, and row-level security gives it no row of the dispatch, its lines or its photos.
- WH-545 (migration 265): `can_open` (boolean) says whether this caller may open the dispatch with `get_dispatch_details`, on each
  `data.dispatches[]` entry of `get_grn_item_dispatches` and on the `dispatch` object of each item of `get_invoice_data` and
  `get_invoice_items_detailed`. True for administrators, supervisors and staff, and for a customer account that holds the dispatch's
  customer (so an account holding both customers gets true); false otherwise, and when the line has no dispatch. Show the number as a link
  only when it is true; do not work it out from `dispatch_customer_name`, which is absent for a blank stored name. An older backend lacks
  the key.
- WH-547 (migration 266): in the customer reports a dispatch line counts for the customer of its GRN, whichever customer the dispatch was
  made for, so the goods of customer X dispatched for customer Y lower X's figures and none of Y's. `get_customer_activity_detail`:
  `summary.total_dispatches` and `total_dispatch_quantity`, `monthly_trends[].dispatch_count`, `dispatch_quantity` and `stock_level_end`,
  and `recent_dispatches[]` (`total_qty`, `packaging` of the customer's own lines; a dispatch that took none of its goods is not listed).
  `get_all_customer_activity_summary`: `total_dispatches` and the last dispatch activity. `get_customer_stock_summary`:
  `last_dispatch_date` and `last_dispatch_no` (the latest dispatch that took the customer's goods). A dispatch carrying the goods of two
  customers counts once for each. Unchanged: `get_customer_stock_analysis_v2`, `get_stock_aging_report` and `get_customer_grn_activity`
  already count by the lot; `get_customer_dispatch_activity`, `get_all_dispatch_activity` and `get_customer_dispatch_list` list the
  dispatches made for the customer.
- WH-549 (migration 267): `authenticated` holds column-level `SELECT (id, gr_id, gr_trl_id, disp_id, disp_qty, source_type)` on
  `public.dispatch_trl` instead of table-wide `SELECT`, hiding `source_order_item_id` and `cart_quantity_consumed` from direct
  PostgREST reads (so a customer account receiving another customer's lot cannot read that customer's open order line or consumed
  quantity). `service_role` and `supabase_admin` (`SECURITY DEFINER` RPCs) keep full access; staff answers and order bookkeeping are
  unchanged.
- WH-555 (migration 268): direct-dispatch order bookkeeping always targets the lot's GRN customer (X), never the receiving dispatch
  customer (Y). `warehouse_security.restore_to_order` enforces GRN customer ownership across `p_source_order_id`, `p_source_item_id`,
  fallback `OPEN` order lookup, new `OPEN` order creation, and fallback `grns_customer_name`; `delete_dispatch_with_order_cleanup` passes
  `gr.customer_id`; and `update_dispatch_smart` restores and consumes against `gr.customer_id`'s `OPEN` order and guards source-order
  reopening by GRN customer ownership.
- WH-548 (migration 269): a change on `public.dispatch` or `public.dispatch_trl` also emits a `'money'` stale mark in
  `warehouse_sync.change_log` for the customer of each line's GRN (`goodsreceived.customer_id`), in addition to the dispatch's
  customer, so a customer account (and an administrator's kept row for that customer) refreshes kept rent-not-yet-billed figures when a
  dispatch carrying its lot for another customer changes (for example its `disp_date` or `deleted_at`). Feed format stays `8`; no RPC
  signature or response shape changes.
- WH-551 (migration 270): `warehouse_security.can_open_grn(p_grn_id uuid)` (no role
  grant, mirrors `warehouse_security.can_open_dispatch`) returns `true` for administrators, supervisors and staff on any existing GRN,
  and for a customer account on a non-deleted GRN of a customer it holds (`warehouse_security.owns_customer`); `false` otherwise. Added
  fields (kept through migration 260's key subtraction; signatures, grants and callers unchanged): `get_customer_activity_detail`
  `recent_dispatches[].can_open` (boolean via `can_open_dispatch`), `get_dispatch_details` `items[].grn_details.can_open` (boolean via
  `can_open_grn`), `get_customer_dispatch_list` `items[].can_open_grn` (boolean via `can_open_grn`), and
  `get_customer_dispatch_activity` `dispatches[].items[].can_open_grn` (boolean via `can_open_grn`). An older backend lacks these keys.
- WH-563 (migration 271 `customer_dispatch_list_items_carry_grn_id`): `get_customer_dispatch_list` `items[].grn_id` (uuid, the id of
  the line's GRN) is sent for every line, to every caller of the function. It does not say the GRN may be opened: `can_open_grn` does
  (`false` for a GRN of a customer the account does not hold). Signature and grants unchanged. An older backend lacks the key.

### GRN and dispatch details: a deleted participant (migration "deleted participant flag", WH-493)

- `get_grn_details` (`data.grn.supervisor_details`) and `get_dispatch_details` (`data.dispatch.supervisor_details`) add `is_deleted`
  (boolean, never null): true when that person deleted their account (`user_profiles.deleted_at`, or, from the migration "deleted
  participant flag old accounts", a mobile that starts `DEL`: old deletions left `deleted_at` empty). Every role that gets the object gets it,
  a customer account included; a customer account is still not sent `mobile` or `role`. `supervisor_details` stays null when the document
  names no supervisor profile.
- Additive: an older app ignores the key. An older backend lacks it.

### Dispatch create and edit

- **`order_lines_left`.** The success answer of `create_dispatch_with_stock_check` gains `order_lines_left`: an integer, the
  number of the source order's lines that are still open after this dispatch, counted the way the order queue counts them
  (only lines with `item_status = 'pending'`); `null` when the dispatch has no source order. `source_order_cleared` is
  unchanged (true whenever there is a source order, whether or not lines are left).
- **`source_order_no`.** Only the source order's own `order_no`; a client-sent `source_order_no` is ignored, and a dispatch
  without a source order has none (`NULL`).
- **Names.** Create stores `customer_name` and `supervisor_name` from the master tables (`customers.name`,
  `COALESCE(user_profiles.name, user_profiles.display_name)`), whatever names the client sends, and the supervisor must be an
  administrator, supervisor or staff member. `update_dispatch_smart` keeps the stored names unless `customer_id` /
  `supervisor_id` changes; then the stored name is the new customer's or the new supervisor's from the master tables, never the
  client's and never the old person's.
- **Edit.** `update_dispatch_smart` locks the dispatch and answers `{success:false, error:'Dispatch not found'}` for a dispatch
  that is deleted or gone; refuses a line list that is sent but empty (`A dispatch needs at least one line`, `WH409`); never
  removes a line that has no lot (old data); refuses a new or raised line of a deleted GRN (`Item belongs to a deleted GRN: ...`,
  `WH409`); and its stock movements reference the dispatch (the line id is in the note). Create refuses a lot deleted meanwhile
  (`A lot of this dispatch was removed meanwhile; reload and try again`, `WH409`) and the lots of a deleted GRN; `add_item_to_order`
  answers `GRN item not found` for a lot of a deleted GRN. Only live invoices count in the guards of edit and delete.
- **Cancelled invoices keep their lines.** `invoice_trl.disp_trl_id` may be empty and its foreign key is `ON DELETE SET NULL`:
  removing a dispatch line, or the dispatch, keeps the lines and amounts of a soft-deleted invoice with an empty link. A live
  invoice's line still blocks the removal (`Cannot modify invoiced items` for an edit; `Cannot delete dispatch <no>: <n> invoice items exist` for a delete).
  Since migration 143 a cancelled invoice also keeps the details of each line on the line itself: `cancel_invoice` copies, in its own
  transaction, item name, packaging, weight, rack, package mark, dispatched quantity, dispatch number and date, GRN number and date into
  `invoice_trl.kept_*` and sets `details_kept_at` (a refused cancel writes nothing); the migration fills the same for invoices cancelled
  earlier whose dispatch line still exists. For a cancelled invoice `get_invoice_detail` and `get_invoice_data` read the copy, which wins over the
  current dispatch line, GRN and item, and `get_invoice_detail` no longer drops a line whose `disp_trl_id` is empty. New additive keys:
  `details_available` on each line of both answers (`false`: the dispatch went before the copy existed; the amounts stay, the details are empty),
  `grn_no` on each `get_invoice_detail` line, `grn_item.gr_no` and `grn_item.gr_date` on each `get_invoice_data` line. `get_invoice_items_detailed` (WH-39) also lists every line of a cancelled invoice, reads the copy and answers `details_available` per line (`false`: `dispatch_qty`, `tax_amount` and `total_amount` are `null`). Live invoices read as before.
  The `kept_*` columns are readable like the rest of `invoice_trl` (own invoices for a customer); `cancelled_by` stays hidden from customers.

### Generate Dispatch (D5)

`create_dispatch_with_stock_check` (through its wrappers) reads an optional `source_order_updated_at` in `p_dispatch_data` (the
`order_data.updated_at` of `get_order_with_items`). After the "belongs to another customer" check and before any write, when it is present and
a LINE of the order changed after that value (an `order_items.updated_at` later than it, or a line-change entry in `order_revisions`
written more than 2 seconds later: a line removed, or taken by a dispatch): `ORDER_CHANGED`. A changed note, priority or requested date is not a reason. A retry of the user's own committed create is answered from the idempotency
cache first. Absent: no check.

### Dispatch edits and deletes keep the order in step (D4)

A dispatch line records what it took from an order line (`cart_quantity_consumed`, with `source_order_item_id`, migration 67); the rule
after this change is `cart_quantity_consumed <= disp_qty`. New `warehouse_security.restore_to_order(...)` (not granted to any app role) is
the give-back of the delete function, moved out unchanged and shared. `update_dispatch_smart`, when a line list is sent: a line lowered
or removed gives back `GREATEST(consumed - new, 0)` (migration 122; before it `LEAST(consumed, old - new)`) to the order line of its lot:
only the bags that came from the order and are no longer dispatched, so a line raised past its order and lowered again gives back nothing
until it drops below what it took from the order (order of 10, dispatch raised to 15: 15 to 12 gives 0 back, 15 to 2 gives 8 back). The
give-back goes where the delete's goes, whatever the order's status (the dispatch's source order, else the order of the recorded line, else
the customer's OPEN order, else a new one); a source order that is not OPEN (DISPATCHED or soft-deleted) is opened as the delete opens it
(`status` OPEN, `deleted_at` and `deleted_by` cleared) instead of the bags being dropped. The line keeps `cart_quantity_consumed =
LEAST(consumed, new quantity)`. A line raised
or added takes `LEAST(order line, raise)` from the order line of its lot (the source order if it is OPEN, else the customer's OPEN order;
no order, no line or an order that is not OPEN: nothing is taken, the dispatch still gets the full quantity from stock), reducing or
deleting that line as a create does, and records it in `cart_quantity_consumed` / `source_order_item_id`. The answer gains
`order_sync: {given_back, taken}` (bags, 0 when none) and `updated_at`. A save that sends lines but no `p_dispatch_data` moves the
dispatch's `updated_at` too (migration 122), so the answered token is always new. `delete_dispatch_with_order_cleanup` gives back
`LEAST(cart_quantity_consumed, disp_qty)` per line, and writes the `dispatch_deleted` entry of the order's change log for **every** cart
that got something back (`restored_items` lists the lines actually given back to it, with the amount given back; the source order
keeps its entry, empty when nothing went back, and its status reset as before). The order change log (`get_order_change_log`; its entries changed in migrations 128 and 133, see "Order history counts" below)
also shows what a dispatch took (`order_revisions` action `auto_quantity_reduction`, new format `{action, timestamp, by, dispatch_id,
dispatch_no, grn_item_id, previous_quantity, new_quantity}`, from create from an order, a direct create that reduces a line and an
edit that raises) and what an edit gave back (one `UPDATE` entry per order, `changes.source = 'dispatch_edit'`). A dispatch-driven change
is made whatever the state of the business.

### The order effect of a save, told before and after (migration 128)

A save of a dispatch, a GRN edit or a GRN delete can change the customer's order. The app names the order lines it changes before the
person saves, and again in the answer. Every list below is `order_effects`, an array (empty when no order line is touched), one element per
changed line, sorted by customer name, item name, GRN number:

```
{customer_id, customer_name, order_id, order_no, order_item_id, grn_item_id, item_name, package_mark, packaging, grn_no,
 old_quantity, new_quantity, removed, change, available_stock, order_lines_left}
```

`packaging` (migration 133) is the packaging text the order line captured when it was added (`Bag`, `Box`, `Crate`, ...; `''` when none), so the app can
say "boxes" or "crates" instead of always "bags".

`change` is `reduced`, `increased`, `added` (the line is new, `old_quantity` 0), `removed` (`new_quantity` 0, `removed` true) or, for a GRN
edit only, `exceeds_stock` (the order line is unchanged, `old_quantity` = `new_quantity` = what it asks for, `available_stock` = what the lot
holds now; only for a lot whose stock the edit lowered below the ordered quantity). `available_stock` is null for the others.
`order_item_id` is the order line as it was before the save (null for an `added` line: the line did not exist, and a preview cannot know the id).
`order_lines_left` is the number of lines the order has afterwards (0: the order is empty, and an empty order is not listed, see
"No empty orders").

The real saves carry the list: `create_dispatch_with_stock_check` (top-level `order_effects`, next to `order_lines_left`; for a dispatch from
an order the lines it uses up are listed too), `update_dispatch_smart` (next to `order_sync`), `update_grn` (top-level) and
`delete_grn_safe` (top-level; the lines it removes are `removed`). A saved answer replayed from an older key has no `order_effects`.

Four RPCs answer the same list without saving. They run the real save and undo it, so every check is the real one:
`preview_create_dispatch(p_dispatch_data jsonb, p_dispatch_items jsonb[])` (staff and above; a direct dispatch or one from an order, as
`create_dispatch_with_stock_check`; no invoice is generated), `preview_update_dispatch(p_dispatch_id uuid, p_dispatch_data jsonb,
p_dispatch_items jsonb[])` (a `request_key` in the data is ignored), `preview_update_grn(...)` (the arguments of `update_grn`, same names
and defaults; staff and above; the request key is ignored) and `preview_delete_grn(p_grn_id uuid)` (administrators and supervisors, like
the delete). Each answers `{success:true, preview:true, order_effects:[...]}`. When the real save would be refused, the answer is the real
refusal with `preview:true` added (`success:false`, `error_code`/`reason`/`error`, the same fields). The exception is
`preview_update_dispatch`: `update_dispatch_smart` catches every error itself, so a refusal it raises (for example WH409 "A dispatch needs at
least one line") and a fault such as a lock timeout come back as `{success:false, error, preview:true}` with no `error_code`; a privilege
refusal (42501) is caught the same way there. The other three previews raise a save that would raise. Nothing is kept: no row, no stock movement, no revision, no saved answer, no request-key use. The call takes the row locks of the
real save for the length of the statement, so it can wait for a save in progress.

Since migration 309 (WH-750) the two dispatch previews run the save only when an order line can change: a lot of the request is on the
source order or on an OPEN order, or the edited dispatch took more from an order than its lines still dispatch. Otherwise they answer
`{success:true, preview:true, order_effects:[]}` at once, without a lock. So `success:true` with an empty list does not say that the save
will go through: too little stock, a number in use or a stale form is then refused by the save itself, with the same fields as ever.

### No empty orders (migration 128)

An order is made by its first line, is gone from the lists when its last line goes, and is never made by opening it. A customer keeps
one order row for good (`one_cart_per_customer`; dispatches, the order history and the order number point at it), so the rule is about
what the API shows and makes:

- `get_orders_list` leaves out an order that has no line, whatever `p_has_items` is (so `p_has_items=false` answers nothing). The queue's
  "Empty orders" and the empty cart of a deactivated business are gone. An order comes back, with its number and history, when a line comes
  back: `add_item_to_order`, or the give-back of a dispatch edit or delete (`restore_to_order`, unchanged: a dispatch delete that gives
  lines back re-creates the order in the list).
- New `get_customer_order(p_customer_id uuid)`: the customer's own for a customer account, staff and above for any. Answers
  `{success:true, data:{exists, order_id, order_no, status, item_count, updated_at}}`; `exists` is false (the other fields null,
  `item_count` 0) for a customer with no order or an order with no line. It never makes an order. Use `order_id` and `updated_at` for
  `get_order_with_items` and a dispatch from the order.
- `add_item_to_order(p_order_id uuid DEFAULT NULL, p_grn_item_id uuid DEFAULT NULL, p_quantity integer DEFAULT NULL, p_customer_id uuid
  DEFAULT NULL)`. With `p_order_id` it is the call of migration 121 (the order must exist and be OPEN). With only `p_customer_id` it
  finds the customer's order or makes it; an order that has no line starts again as a new one (OPEN, note empty, priority `normal`, dates
  from now, name and contact refreshed; the order number and history stay), and a DISPATCHED order is opened. Answers as before, with
  `data.order_id` and `data.order_created` (true when this line made, or started again, the order). `success:false` with `message` `Order
  not found` when neither id is sent, the customer has no live order row, or the order is soft-deleted; `Customer not found`; `Business is
  not active` (`error.code` `BUSINESS_NOT_ACTIVE`); the rest as before (`Quantity must be greater than zero`, `GRN item not found`, `Item already
  exists in order`, `Insufficient stock...`, `ORDER_NOT_OPEN`; `42501` for an item of another customer).
- `get_or_create_cart` is unchanged for the released app: it still makes the customer's row, which stays out of the lists until it has a line.
- Orders that were empty when migration 128 ran are not deleted (some carry history); they are left out of the list and come back with
  their first line.

### Dispatch and invoice numbers (D7)

Unchanged in code. The number of a dispatch or invoice that was deleted is free again and `get_next_dispatch_number` /
`get_next_invoice_number` offer it again; a saved create answer of a deleted document is not replayed (migration 120), so the same
document can be entered again; `I1` and `I0001` are different strings. A number another document holds is still refused by name
(`NUMBER_TAKEN`).

### Smaller

`confirm_dispatch_image_upload` and `confirm_grn_image_upload` lock the pending row and answer `{success:false, code:'NOT_FOUND'}` when
it went away; `update_order_item_quantity` and `remove_item_from_order` answer `Order item not found` for a cart line that no
longer exists (the guard lets a missing line through; a line of another customer is still refused with `Customer access denied`).

### Searching a customer's items for an order (migration 130)

`search_customer_items_for_order`: a search of only digits (search type `auto`, no weight given) finds the lots of that exact weight and also the
lots whose item name, package mark or GRN number contains the digits (`4455` finds the mark `MK4455`; `50` still lists the 50 kg lots). The type
`weight`, asked for by name, stays an exact-weight search. The count follows the same rule.

## Invoices and invoice data

History: migrations 100, 102, 109, 120 and 121.

### Invoices

- `update_invoice` keeps the stored `notes` and `duration_mode` when the request has no such key (the app sends neither; before, a
  missing key stored `NULL` notes and reset the duration mode to `legacy`). A key that is present is stored as sent (`duration_mode` is
  validated).
- The financial year (`inv_fin_year`) must be the one of the invoice date (`WH422`): checked by both `save_invoice` signatures on
  every save and by `update_invoice` only when the edit changes the invoice date or the year. `save_invoice(jsonb)` without a year
  takes the year of the invoice date (it took today's).
- `update_invoice` moving an invoice to another GRN clears the old GRN's `invoiced` flag only when no other live invoice holds it. An
  invoice with a payment moves only to another GRN of the same customer (`INVOICE_HAS_PAYMENTS`), and one of the two live documents of a GST
  pair not at all (`INVOICE_PAIR_OTHER_GRN`). Both are checked after `STALE_RECORD` and before `GRN_HAS_STOCK`, the pair first (WH-726,
  migration 290).
- The three-argument `save_invoice` no longer refuses on the phone's estimated header `total`, `labour` and `tax_amount` (the
  server recomputes them); the discount keeps its range check. `delete_invoice` locks the live invoice, re-checks payments, and
  clears `goodsreceived.invoiced` only when no other live invoice holds the GRN (also in its trigger).

### Cancelling an invoice (migration 134)

An invoice can be **cancelled** (it keeps its number and its lines, stays visible (a customer account sees it, marked cancelled)
and can not be edited; migration 146 adds back **Delete invoice** beside it, see "Deleting an invoice" below). Owner decision, review finding H5.

`cancel_invoice(p_invoice_id uuid, p_reason text, p_expected_updated_at timestamptz DEFAULT NULL)` (administrators and supervisors; staff and
customers get `Staff access required`, a raised `42501`). The reason is trimmed and must be 3 to 500 characters. `p_expected_updated_at` is the
invoice's `updated_at` as the caller read it (the version token; `NULL` = no check). Success:

```
{ "success": true, "invoice_id": "<uuid>", "invoice_number": 5, "inv_fin_year": 2026, "gr_id": "<uuid>", "cancelled_at": "<timestamptz>",
  "cancelled_by": "<user_profiles.id>", "cancel_reason": "<trimmed>", "updated_at": "<the new token>", "message": "Invoice cancelled successfully" }
```

Refusals (the envelope of "One refusal envelope": `{success:false, error_code:'WH409', reason, error, message, ...}`; nothing is written):

| `reason` | When | Extra keys |
| --- | --- | --- |
| `CANCEL_REASON_INVALID` | reason missing, blank, under 3 or over 500 characters | `min` 3, `max` 500 |
| `STALE_RECORD` | the invoice changed after the caller read it | `what:'invoice'`, `id`, `expected_updated_at`, `current_updated_at` |
| `INVOICE_CANCELLED` | already cancelled | `invoice_id`, `cancelled_at` |
| `INVOICE_HAS_PAYMENTS` | a payment refers to the invoice | `invoice_id`, `payments` (count) |
| `USER_REQUIRED` | a service connection with no person behind it | none |

The reason is trimmed like the discount reason (spaces, no-break spaces and zero-width characters count as blank) and the table refuses a cancelled invoice without a person or with a reason outside 3 to 500 characters. No payment can be recorded for a cancelled invoice (nor moved onto one): the insert fails with `WH409`, "Invoice … is cancelled: no payment can be recorded for it". `get_grn_details` `invoices_summary` counts live invoices only (not deleted, not cancelled) and adds `cancelled_count`. `get_invoice_range_for_print` (preprinted printing) leaves cancelled invoices out of `data` and lists them in `skipped` as `{inv_no, inv_fin_year, invoice_id, reason:'cancelled'}`; `print-invoice-preprinted` returns that list as `skipped`, and refuses a range that holds only cancelled invoices.

An unknown or deleted invoice is `{success:false, error:'Invoice not found'}` (as `update_invoice` answers it). The GRN's `invoiced` flag is cleared
unless another live invoice (not deleted, not cancelled) holds the GRN. A cancelled invoice is **not live**: its dispatch lines can go on a new invoice, and
the GRN and dispatch edit rules, `get_grn_edit_state`, `get_grn_item_rates` and `get_dispatch_details` treat it as no invoice. Its number stays taken:
`NUMBER_TAKEN` for a new invoice with that number, and `get_next_invoice_number` still counts it.

`delete_invoice` refused with `INVOICE_CANCEL_ONLY` from migration 134 to 145; migration 146 brings it back, see "Deleting an invoice" below.
`update_invoice` and the three-argument `save_invoice` over the id of a cancelled invoice answer `{success:false, error_code:'WH409',
reason:'INVOICE_CANCELLED', error:'This invoice is cancelled and can not be changed.', message, invoice_id}` (`save_invoice` adds `function_version`).

New fields: `get_invoice_detail` `invoice.cancelled_at` and `invoice.cancel_reason` (every reader; `null` when not cancelled), and for administrators,
supervisors and staff also `invoice.cancelled_by` and `invoice.cancelled_by_name`; `get_invoices_list` rows carry `cancelled_at` and `cancel_reason`; the
`invoice` table columns `cancelled_at` and `cancel_reason` are readable by name like `deleted_at` (`cancelled_by` is not: who cancelled is read through `get_invoice_detail` and `get_invoice_data`, which answer `cancelled_by` and `cancelled_by_name` to administrators, supervisors and staff only; `get_invoice_data` also answers `cancelled_at` and `cancel_reason` in `data.header`). `get_customer_invoice_summary` lists a
cancelled invoice with `payment_status.status = 'cancelled'` (and `cancelled_at`, `cancel_reason`, balance 0) and leaves it out of every sum and
count (`summary.total_invoices`, `total_amount`, `paid_count`, `pending_count`, the months and the customers); `summary.cancelled_count` says how many
there are. `get_customer_activity_detail` does the same (`summary.cancelled_count`, `recent_invoices[].status = 'cancelled'`), and
`get_all_customer_activity_summary` leaves them out of `total_invoice_amount`. The invoice-history report PDF prints such a row as Cancelled with
no amount; the invoice PDF of a cancelled invoice has the line `CANCELLED <date> — <reason>` under the title.

**Audit.** `invoice`, `invoice_trl`, `payments` and `dispatch_trl` write `audit_log` rows (`public.audit_trigger_func()`): every insert and delete, and
every update that changes more than `updated_at`. `audit_log` is kept 8 years (2920 days, `warehouse_maintenance.retention_policy`; GST records
are kept 72 months), up from 730 days.

### Unbilled bags (D9)

`save_invoice(uuid,jsonb,jsonb[])` (through `save_invoice_internal`) and `update_invoice` (and the one-argument `save_invoice(jsonb)` until 123): before any write, any stock
in any lot of the GRN the request names is `GRN_HAS_STOCK`. An existing invoice of a GRN that now holds stock is refused on its next edit
too. `update_grn`: a line without `id` while the GRN is invoiced is `GRN_INVOICED`.

### Invoice date, discount and looked-up rates (migration 129)

`save_invoice(uuid,jsonb,jsonb[])` and `update_invoice`, checked before any write except the discount (after `recalculate_invoice_header`):

- **Dates** (India days): an invoice day after today is `INVOICE_DATE_FUTURE`; an invoice day before the latest dispatch day of its lines is
  `INVOICE_BEFORE_DISPATCH` (the same day is fine). `update_invoice` checks the future rule only when the invoice day changes, and the dispatch
  rule when the invoice day or the set of `disp_trl_id` lines changes, so a stored invoice that breaks either rule can still be edited for
  other reasons. Stored rows are never changed by these rules.
- **Discount**: when the recalculated total is exactly 0 although the lines charge something (subtotal plus tax above 0) and the discount is
  above 0, `DISCOUNT_TOTAL_ZERO`. A discount above the amount keeps its own refusal (`Discount exceeds the invoice amount`, no `reason`).
  The way to bill nothing is a charge of 0 with its reason. A discount that is not a number (`NaN`, infinity) or is outside -99999999 to
  99999999 is `{success:false, error:'Invalid invoice data', validation_errors:[{valid:false, field:'discount', error}]}` (no `error_code`, no
  `reason`) before anything is written, from `update_invoice` too (WH-727, migration 289; before, only the first save checked it). An empty
  text sent to `update_invoice` stays "no discount".
- **Looked-up rates**: a line of `p_invoice_items` may carry `looked_up` = `{charge, labour_rate, tax}` (the figures the form looked up when
  it opened) and `typed` = `true` (all three typed by hand) or a list of the names `charge`, `labour_rate`, `tax` typed by hand. Each
  figure not typed is compared (two decimals) with what the invoice form looks up now (`build_invoice_form_lines`: the GRN's own rate, else the item's);
  the lines that differ are refused together as `RATES_CHANGED`. No `looked_up` on any line (an older app): no check.

### Invoice total (D18)

`save_invoice(uuid,jsonb,jsonb[])` and `update_invoice` read an optional number `expected_total` (rupees) in the invoice data. After
`recalculate_invoice_header`, when `abs(invoice.total - expected_total) > 1.00` the save is rolled back and answered `TOTAL_CHANGED` with
`lines` = each line's `disp_trl_id`, `duration`, `no_of_days` as the server just recomputed them. Absent (older apps): no check; their
`total` key stays an estimate.

### `generate_invoice_data_for_grn_with_pricing(p_gr_id uuid, p_duration_mode text DEFAULT 'legacy')`: the invoice form's preview

A successful answer is `{success, header, items, totals, message}`, and since WH-511 (topic migration "invoice other customer
dispatches") `other_customer_dispatches` (integer): since WH-536 (migration 261) always 0, as the form leaves no line out (see "Invoicing goods as
they leave" above); kept for the apps that read it. `rows`, `data` and the 49 per-line second names
and unused figures were removed in migrations 100 and 101. Each of the `items` has 21 keys: `grn_items_id`,
`grn_items_item_id`, `grn_items_item_name`, `grn_items_original_qty`, `grn_items_package_mark`, `grn_items_rack`,
`grn_items_weight`, `grn_items_pricing_mode`, `dispatches_items_id`, `dispatches_items_disp_qty`, `dispatches_id`,
`dispatches_no`, `dispatches_date`, `items_catalog_name`, `grn_date`, `no_of_days`, `billable_days`, `duration`,
`unit_price`, `labour_rate`, `tax_percent`. Lines are ordered by item name, dispatch date, dispatch line id.

### `get_invoice_detail(p_invoice_id)`: lines (migrations 100 and 109)

`invoice.grn_pricing_mode` is returned (the value `get_invoice_data` returns as `header.grn.pricing_mode`). Each line
also carries `item_id` (the catalog item, `goodsreceived_trl.item_id`), `dispatch_id` and `rack`, and the lines come in
the order item name, dispatch date, dispatch line id (`disp_trl_id`). Naming trap: in `get_invoice_data` a line's `item_id` is `invoice_trl.id`;
in `get_invoice_detail` it is the catalog item.

## Images

History: migration 87 (the outside review fixes of 2026-10-15).

### Image upload cancellation

`cancel_grn_image_upload` and `cancel_dispatch_image_upload` answer, for an upload the caller may cancel:
`{success:true, storage_path, message}` (pending, removed), `{success:false, code:'ALREADY_CONFIRMED',
error:'Upload already confirmed', image_id, storage_path}` (confirmed; nothing is changed), or `{success:false,
code:'NOT_FOUND', error:'Pending upload not found'}` (no such row, or not the caller's to see). The app removes
the stored file only after `success:true`.

## Local-only facility: pairing and server alerts (WH-146)

Only in a facility set up with `--ingress local-only` (docs/OPERATOR_INSTALL.md, "Local-only facility"). `get-public-config` is unchanged; the origin it
returns is a placeholder (`https://wh-<12 hex>.local-only.invalid`), so identify the facility by `instanceId`. `operator-otp` `request` and `verify` answer
403 `{ success: false, code: "local_only" }` and `central-exchange` answers `central_unavailable`; `break-glass`, `status` and `signout` work as before.

**Making a code (administrators only).** `POST /rest/v1/rpc/make_pairing_code { "p_profile_id": "<user_profiles.id>" }` answers
`{ success: true, data: { pairing_id, code, secret, expires_at, user: { id, name, role } } }`. `code` is 8 characters from `23456789ABCDEFGHJKMNPQRSTVWXYZ`; `secret` is 64 hex
characters; `expires_at` is 10 minutes after the call. An earlier unused code of that person stops working. Refusals: 42501 for a person who is inactive, not approved, a service account
or not in this facility, and for a facility that is not local-only. Pairing is by QR only: the app shows `code` and `secret` only inside the QR, never as text to type, and has no manual entry. The QR text is JSON: `{"v":1,"addr":"http://<lan address>:<port>","instance_id":"<uuid>","code":"XXXXXXXX","secret":"<64 hex>"}`;
the app builds it from its own server address, `instanceId`, and this answer (`scripts/pairing-code.sh` builds the same text on the host).

**Redeeming (unsigned, no token).** `POST <lan>/functions/v1/pairing-redeem` with `{ "code": "XXXXXXXX", "nonce": "<64 hex, 32 fresh random bytes>" }` (at most 1024 bytes). Answers:
- 200 `{ success: true, data: { proof, iv, ciphertext } }`, all hex. Check `proof` **first**, in constant time:
  `proof = HMAC-SHA256(secret, "WH-PAIR-PROOF-1\n" + code + "\n" + nonce)`. A wrong proof means another device answered: stop, send nothing else.
  Then `key = HKDF-SHA256(ikm = secret, salt = the 32 nonce bytes, info = "WH-PAIR-KEY-1")` (32 bytes) and decrypt `ciphertext` (AES-256-GCM, 12-byte `iv`, the 16-byte tag at the end,
  additional data = `"WH-PAIR-1\n" + code + "\n" + nonce`). The plaintext is the JSON of a sign-in answer's session: `access_token`, `refresh_token`, `lan_key_id`, `lan_key` and the rest of `issue_session`;
  while the server encrypts the warehouse network also `lan_encryption: true`, `instance_id` and `lan_server_key` ([Encryption on the LAN path](#encryption-on-the-lan-path-wh-701-migration-323), item 7).
  Keep the key with that facility's tokens and sign every later request with it (WH-133).
- 409 `{ success: false, code: "PAIRING_CODE_INVALID" }`: unknown, used, replaced or expired. The app says "This code was used or has expired. Ask for a new one."
- 429 `rate_limited` (more than 10 tries from one address in 10 minutes), 400 for a malformed body, 404 when the facility is not local-only, 503 when the database cannot be reached.
A code works once: its first good redeem spends it, and the secret is erased. **The signer must let this one call through unsigned** (docker/lan-signer exempt list; see the hand-over note of WH-146).

**Server alerts (administrators only).** `POST /rest/v1/rpc/get_server_alerts {}` answers `{ success: true, data: [ { id, summary, detail, since } ] }`, oldest first: the alerts firing now
(`summary` is the banner line "Server alert: <summary>"; **Details** shows `since` and `detail`, which says what to do). Empty when nothing fires. Staff, customers and supervisors get 42501.
Poll it when Home opens and about every minute while it is open.

**The download page.** `GET <lan>/app` (HTML, English and Gujarati) and `GET <lan>/app/warehouse.apk` (`application/vnd.android.package-archive`, header `X-Apk-Sha256`): the warehouse network listener only,
no sign-in, 404 anywhere else. The app's "Update app" opens `<lan>/app`. A download may take 15 minutes, and one that broke off can go on: the file answers a single `Range`
(`206` with `Content-Range`, `416` outside the file) and has an `ETag` for `If-Range`.

## Sensors

History: migrations 74 and 111.

### Sensors (migrations 74 and 111)

The sensor bridge, not the app, writes readings (key minted with
`scripts/sensor-ingest-key.sql`, stored hashed; guide:
[SENSORS.md](SENSORS.md#the-ingest-contract)).

`POST /functions/v1/ingest-sensor-readings` (sensor bridge only, no anon key or user token): `Authorization: Bearer <64 lowercase hex ingest key>`; body `{bridge:{id,version}, hub:{id,host,online,firmware}, readings:[{external_id,name,model,temperature,humidity,measured_at,battery_low,battery_percent,signal_level,report_interval_s,kind}]}`, at most 256 KiB and 500 readings. Answers: 200 `{success:true, accepted, duplicates, rejected, devices}`; 401 `Unauthorized` (key missing, malformed or not accepted); 400 `Invalid request` (body shape, or hub or readings refused by `record_sensor_batch`); 405; 503 `Ingestion unavailable` (database not configured, erroring or timing out after 15 s), which the bridge retries. Every answer has `Cache-Control: no-store`.

What the app reads:

- `get_sensor_polling_data(p_since_timestamp)`: same signature and envelope
  (`success`, `poll_timestamp`, `devices[]`, `new_readings[]`, `dashboard`).
  `is_stale`, `connectivity_status` (OFFLINE when the hub is offline, STALE,
  ONLINE) and `battery_status` (LOW, OK, UNKNOWN) are now computed from
  `sensor_status`; each device also carries `measured_at`, `temperature_at`,
  `humidity_at`, `hub_online`, `battery_low`, `signal_level` and
  `last_seen_at`. A temperature or humidity that was never reported is null,
  not 0.
- `get_sensor_history`: same signature, buckets on `measured_at`, averages
  ignore nulls, a sample count per bucket, and period `1` (today, 5-minute
  buckets).
- `get_sensor_hourly(p_device_id uuid, p_from timestamptz, p_to timestamptz, p_bucket text DEFAULT 'hour')` (migration 136, `p_bucket` 304; administrator, supervisor and
  staff, a customer account gets PostgREST's 403 `42501` like the other sensor reads): the hourly minimum, maximum and average of
  one device from `sensor_hourly`, which keeps 24 months (raw readings keep 90 days). Hours are UTC hour starts; `p_from` is
  included, `p_to` excluded; rows are ordered by `hour`. Answer:
  `{success:true, data:{device_id, device_name, location, from, to, hours:[{hour, sample_count, temperature_min,
  temperature_max, temperature_avg, humidity_min, humidity_max, humidity_avg}]}, metadata:{row_count, bucket:'hour',
  timezone:'UTC'}}`; `hour` is always UTC, whatever the session time zone: `2026-10-02T03:00:00Z` (`from` and `to` echo the range as `2026-10-02T03:00:00.000Z`), the figures are numbers with two decimals, and a
  temperature or humidity that no reading of the hour carried is `null`. Hours without readings have no row. A 200
  `{success:false, error, error_code}` for `INVALID_RANGE` (a null bound, or `p_to` not after `p_from`), `RANGE_TOO_LARGE` (more
  than 400 days) and `DEVICE_NOT_FOUND`. With `p_bucket` `'day'` or `'week'` (UTC, counted from 1 January 1970) there is one row a
  day or week, `hour` is its start, the range may be 800 days, and each row also carries `temperature_count` and `humidity_count`, the
  readings behind each average; averages are weighted by them and have up to four decimals, and `metadata.bucket` names the bucket.
  Any other value is `INVALID_BUCKET`. A server before migration 304 refuses the parameter (PostgREST 404 `PGRST202`): ask without it.
- `get_temperature_report(p_device_id uuid, p_from date, p_to date)` (migration 187, WH-157; administrator, supervisor, staff and
  customer accounts, every sensor): everything the temperature report PDF prints, read by `generate-temperature-report-pdf` with the
  caller's token. India dates; the period is `p_from` 00:00 to `p_to` + 1 00:00 India time, cut at now when `p_to` is today. A 200
  `{success:false, error, error_code}` for `INVALID_PERIOD`, `PERIOD_TOO_LONG` (more than 12 months), `PERIOD_TOO_OLD` (starts more than
  2 years back), `DEVICE_NOT_FOUND` and `NO_READINGS`. The answer's shape is in the header of migration 187.
- `get_sensor_report_devices()` (migration 187; same four roles): `{success:true, data:[{id, name, location, active, first_reading_at,
  last_reading_at}]}`, the sensors with readings, by name. Nothing else of a sensor; customers stay refused on the other sensor reads.
- `submit_connection_notes(p_notes jsonb)` (migration 188, WH-177; any signed-in account, for its own device): a phone hands over its
  connection gap notes, an array of at most 500 `{id uuid, age_s, length_s, saves_tried, lost_answers}` (`age_s`: seconds since the
  stretch began by the phone's monotonic clock; `length_s` 0 is a save that ended offline with no gap open). Idempotent per `(caller, id)`:
  a note handed over again adds nothing. A note holds times, counts and the caller's session user agent, nothing of a customer, document,
  amount or place. `{success:true, data:{done:[ids]}}` lists every id the server holds or refused as malformed, so the phone drops them.
  A 200 `{success:false, error_code}` for `AUTH_REQUIRED` and `INVALID_INPUT` (not an array, or more than 500). Notes are kept 90 days.
- `get_connection_history()` (migration 188; administrators only): `{success:true, data:{days:[{day 'YYYY-MM-DD', gaps, longest_s, total_s,
  phones, saves_tried, lost_answers}]}}`, 30 rows, today (India day) first; a day without notes has zeros. A note's day is the server's
  India day at hand-over minus the note's age. `phones` counts distinct person-and-device pairs with a gap. Staff, supervisors and customer
  accounts are refused (42501).
- `get_sensor_device(p_device_id)` (new; administrator, supervisor and staff):
  one device's status, its first reading and its hub. `data` also carries the
  keys of a `devices[]` entry of `get_sensor_polling_data`, so the app reads it
  as the same device: `latest_temperature`, `latest_humidity`,
  `latest_reading_timestamp`, `is_stale` and `earliest_reading_at` repeat
  `temperature`, `humidity`, `measured_at`, `stale` and `first_reading_at`.
- `update_sensor_device(p_device_id, p_device_name, p_location,
  p_staleness_threshold_minutes, p_temperature_min, p_temperature_max,
  p_set_temperature_limits)` (administrator only). The limits (°C, stored in
  `alert_config`) are written only when `p_set_temperature_limits` is true, both as
  given (NULL clears one); the first four parameters work as before. `sensor_status`,
  `get_sensor_device` and `get_sensor_polling_data` carry `temperature_alert`
  (`HIGH`, `LOW` or null). A limit outside -100 to 100 °C, or a lowest not below the highest, is a 200
  `{success:false, error_code:'INVALID_TEMPERATURE_LIMIT', error}`; nothing is written.
- Table `sensor_latest` (one row per device), readable by administrator,
  supervisor and staff until migration 123, which removed the direct read of every sensor table (the app gets sensor data through the RPCs above; it re-read the table on a timer before). Customers and `anon` read no sensor table.
- `capabilities.sensors` in `get-public-config` (from the state's
  `instance.json`, set with `node scripts/set-capability.mjs`); the app shows
  the Sensors screen only when it is true.

A refusal by the guard is now an error, not an answer: migration 74 removed the
`EXCEPTION WHEN OTHERS` handler of `get_sensor_polling_data` and
`get_sensor_history`, so a caller without the role (a customer account) gets
PostgREST's 403 with code `42501` instead of a 200 `{success:false}`; the app's
`useReportQuery` treats `42501` as a refusal. `get_sensor_device` and
`update_sensor_device` answer the same way. An unknown device or period is
still a 200 `{success:false, error_code:'DEVICE_NOT_FOUND'|'INVALID_PERIOD'}`.

`record_sensor_reading` and `update_sensor` were dropped: they were granted to
the service role only and nothing called them.

### The accountant pack (migrations 203 and 204, WH-158)
- `get_accountant_ledgers()` and `set_accountant_ledgers(p_ledgers jsonb)` (administrators only): the 13 ledger names the Tally files use,
  `{success:true, data:{ledgers, defaults, saved}}` (set adds `changed`). Set takes exactly the 13 keys, each trimmed, 1-60 characters, no
  control characters; refusals `LEDGER_KEYS`, `LEDGER_NAME_REQUIRED`, `LEDGER_NAME_TOO_LONG`, `LEDGER_NAME_INVALID` (with `field`). A change
  writes one `audit_log` row (`accountant_export`).
- `get_accountant_pack(p_from date, p_to date)` (administrators and supervisors): every figure of the pack in one read, read by
  `generate-accountant-pack` with the caller's token; each answer is recorded in `warehouse_security.accountant_packs`. A 200
  `{success:false, error, error_code, reason}` for `INVALID_PERIOD`, `PERIOD_ACROSS_YEARS` and `NOTHING_IN_PERIOD`. The answer's shape is in
  the header of migration 204 and the WH-158 contract. Migration 313 (WH-746): `deleted_earlier` names the invoices dated before the period
  and deleted in it (`{number, date, customer_name, total, deleted_on, number_used_again}`, from the history log), and `missing_numbers`
  holds a single number as a text and two or more in a row as `{first, last, count}`.

### Payments: capability and integrity (migration 139)

- `capabilities.payments` in `get-public-config` (from the state's `instance.json`, set with
  `node scripts/set-capability.mjs payments on|off`): **false by default**, and false when an `instance.json` written before
  the key has none. The app (from app 0.7.0) shows the Paid and Pending figures only when it is true. The app has no payment entry screen;
  payments are not entered through the API.
- Constraints (the migration refuses, changing nothing, while a row breaks one; the refusal lists each rule with its count and the
  query to find the rows): `invoice.gr_id` references `goodsreceived(id)`, `invoice.customer_id` and `dispatch.customer_id` and
  `payments.customer_id` reference `customers(id)`, `invoice_trl.invoice_id` references `invoice(id)` (all `ON DELETE RESTRICT`),
  `payments.supervisor_id` references `user_profiles(id)` (`ON DELETE SET NULL`), and `payments_amount_positive` requires
  `amount > 0` (NULL stays allowed). A direct write that breaks one fails with SQLSTATE `23503` (missing parent), `23001`
  (parent still referenced) or `23514` (amount).
- `delete_grn_safe` answers `{success:false, error:'Cannot delete GRN <no>: it has an invoice. Delete the invoice first.'}`
  for a GRN that any invoice refers to, also when no dispatch line was invoiced. the way out is `delete_invoice` (migration 146), which removes the invoice and its lines; a direct `DELETE` of an invoice that still has lines fails with `23001`.

### Deleting an invoice (migration 146)

`delete_invoice(p_invoice_id uuid, p_expected_updated_at timestamptz DEFAULT NULL)` (administrators and supervisors; staff and customers are refused by
`authorize_rpc`) removes a live or a cancelled invoice and its lines for good: `{success:true, message:'Invoice deleted successfully', invoice_id,
invoice_number, inv_fin_year, gr_id}`. The audit triggers of migration 134 keep the deleted rows (the lines with their kept copies of migration 143) for 8 years.
- An unknown invoice: `{success:false, error:'Invoice not found'}`. An invoice that payments refer to: `{success:false, error:'Cannot delete an invoice that has payments'}`; nothing changes.
- `p_expected_updated_at` (the `updated_at` of `get_invoice_data`): a changed invoice is refused with `STALE_RECORD` (as for `cancel_invoice`).
- The GRN's `invoiced` flag is cleared unless another invoice that is neither deleted nor cancelled holds the GRN. With no invoice left on it, `delete_grn_safe` works under its existing rules.
- The number is free again: `get_next_invoice_number` and the "already used" check read the remaining rows, so deleting the highest number offers it again. A cancelled invoice keeps
  its number until it is deleted; `unique_inv_no_per_year` still refuses a second invoice with a number a live or cancelled invoice holds, and a row soft-deleted earlier keeps its number reserved.

### Order history counts (migration 133)

`get_order_change_log` (same arguments and shape). Since migration 128 an entry of a quantity change or of a dispatch reduction looks up the GRN
quantity, rack, weight and packaging by the entry's own GRN number, item name and package mark (before, any line of the GRN could be returned), and an
entry whose previous and new quantity are equal is left out (every order save writes the whole cart, so an unchanged line used to appear as "30 -> 30"); the
first appearance of a line stays, and the count and the paging follow the filter. Migration 133 adds:

- An entry with `change_details.action = 'dispatch_deleted'` now also carries `change_details.total_quantity_restored`: the bags given back
  to the line that entry is about (one entry per restored line; the same number as `restoration_details.quantity_restored`). The app reads
  this key, which was missing, so it showed 0.
- A dispatch take (`quantity_reduced_by_dispatch`) takes its "before" quantity from the `previous_quantity` its own revision stored, and the
  give-back of a dispatch delete counts in the line's chain, so the entries after a delete start from the right quantity.
- A line put back after it was removed (0 before) has `quantity_change.change_type = 'added'`, like a first add (`previous_quantity` stays 0).

`get_grn_prefixes_with_stock(p_customer_id uuid DEFAULT NULL)` (migration 133): unchanged arguments and shape (`data: [{prefix, grn_count}]`, ordered by prefix).
WH-580 (migration 272 `grn_prefixes_stock_quantity`): each entry also carries `stock_quantity`, a JSON number: the sum of `goodsreceived_trl.stock` over the same lines the count uses (stock above 0, same filters and prefix rule), whatever the packaging. Shape: `data: [{prefix, grn_count, stock_quantity}]`. Arguments, access and the other two keys are unchanged; an older server sends no `stock_quantity`.
`prefix` is now the whole run of non-digit characters at the start of the GRN number, trimmed and upper-cased: `DV0102` gives `DV`, `X0001` gives `X`, `T-12` gives `T-`,
`G 14` gives `G`, `dv01` joins `DV`, `GRN/26-27/0001` gives `GRN/`. A number that starts with a digit has no such run: its prefix is its first character (`0001` gives `0`,
`26-27/0001` gives `2`, as before 133), so no GRN with stock is left without a button. A prefix is a real leading part of the number, so the app's search for it (the anchored, case-insensitive pattern `<prefix>%<digits>%`, not a "contains" search) finds the GRNs. An older app that shows the prefix as given keeps working.

### Order history by lot (migration 291 `order_history_knows_lot`, WH-729)

`get_order_change_log`: same arguments and shape. Only the entries of the asked orders are read. Each `cart_items` line of a new `order_revisions` entry carries `grn_item_id`, the lot, and a line's quantity is followed per lot: two lots of one GRN with the same item and mark no longer give entries nobody made.

- `grn_details` (received quantity, rack, weight, packaging) comes from the entry's own lot, and only while its GRN belongs to the order's customer; otherwise 0 and empty.
- An entry written before migration 291 names no lot. A quantity change is left out when it is not certain which lot it was about, and so is the first change after it (after the upgrade: the first change of each look-alike lot already in an order). The same holds for the first change after a deleted dispatch whose reductions, written before migration 121, do not say the quantity before: how much came back is not known. `total_count` and the paging follow. The stored entry is not changed.
- An old `dispatch_deleted` entry without a lot is always shown. When several lots fit it, or a GRN of another customer with the same number, `grn_details` holds only what the entry itself says: received quantity and weight 0, rack and packaging empty.
- The entry of a deleted GRN (`grn_deleted`) is recorded and not shown.
- Entries of the same moment have a fixed order, so pages do not overlap.

### `get_items_without_rate(p_customer_id uuid, p_item_ids uuid[], p_on date DEFAULT today (India day), p_weights integer[] DEFAULT NULL, p_pricing_mode text DEFAULT 'monthly', p_grn_id uuid DEFAULT NULL)` (migration 133)

For the GRN Review step: which of the items being entered have no rate yet. Administrators, supervisors and staff; a customer is refused (`Staff access required`, SQLSTATE `42501`).
It uses `find_storage_price`, the lookup of the "every line has a rate" check (`RATE_MISSING`): the customer's own rate, else the item's default rate, including the item's first
rate for the days before it began. No figure is returned. `p_weights` (optional) is the weight of each line in the order of `p_item_ids` (0 where missing, as the check does);
`p_pricing_mode` is the GRN's mode (`ONE_TIME`, anything else is monthly). `p_on` defaults to today's date in India (the day the saves use).
`p_grn_id` (optional): the GRN being edited; its own GRN-only rates (`grn_rates`, the type of the mode, the line's weight inside the band) count as a rate, as in the save's check.
At most 200 items in one dimension, and no more weights than items (`{success:false, message:'At most 200 items at a time, and no more weights than items'}`).

`{success:true, data:{item_ids:[uuid,...], items:[{item_id, item_name},...]}, message:null}`, ordered by item name; both lists are empty when every item has a rate. An older backend answers PGRST202 (the app shows no notice).

### `get_recent_vehicles(p_customer_id uuid)` (topic "dispatch recent vehicles", WH-444)

For the Create dispatch form: a customer's last five different vehicle registrations from their own dispatches at this facility, most recent first (latest `disp_date`, else `created_at`). Deleted dispatches and blank registrations are left out; another customer's dispatches never count. Two registrations are the same after white space is collapsed to one space, trimmed and put in upper case (what the app saves), and each is answered in that form.

`{success:true, data:["GJ01AB1234", ...]}`, at most five, `[]` for a customer with no dispatch. A NULL `p_customer_id` answers `{success:false, message:'Customer is required'}`. Administrators, supervisors and staff; a customer account is refused (`Staff access required`). `get_vehicle_suggestions` is unchanged. A server without this function answers a missing-function error, so the app falls back to `get_vehicle_suggestions` with one suggestion.

### Dispatch lists: packaging of each line (migration 133)

`get_dispatch_list_with_items` (with `p_include_items`) and `get_recent_dispatched_orders` add `packaging` to each item object: the GRN item's current packaging text (`Bag`, `Box`, `Crate`, ...; `''` when none).
`order_effects[].packaging` is the value the order line captured when it was added, so the two differ after a GRN item's packaging is edited. Additive; nothing else changes.

## New GRN and new dispatch sent from the phone after the fact (WH-161)

An **offline send** is a `save_grn` or `create_dispatch_with_stock_check` that carries the recorded time or asks for its number. A save with neither behaves as before. The four topics below are assembled together.

**Number issued at save.** `save_grn` gains the trailing `p_issue_number boolean DEFAULT false`; the dispatch reads `issue_number` in `p_dispatch_data`. With it true the number sent must be blank (`NUMBER_NOT_EXPECTED` otherwise); the server gives the number the owner's numbering suggests for the day of the document, inside the document lock, so a burst gets consecutive numbers in arrival order and a refused or rolled-back save uses none. A store that types its numbers: `NUMBER_REQUIRED`; no number left: `SERIES_FULL`. The dispatch answer gains `disp_no` (every dispatch save); `save_grn` already answers `data.gr_no`.

**Recorded time.** `save_grn` gains the trailing `p_recorded_at timestamptz DEFAULT NULL` (after `p_issue_number`); the dispatch reads `recorded_at`. Stored beside `created_at` in the new column `recorded_at` of `goodsreceived` and `dispatch`. More than 5 minutes ahead of the server: `RECORDED_TIME_FUTURE`. The possible-duplicate window of an offline send runs between the recorded times (`COALESCE(recorded_at, created_at)` of the stored record within 30 minutes of this one's recorded time); a save without a recorded time is measured from its arrival as before.

**Permanent request ID.** An offline send must carry a request key (`REQUEST_KEY_REQUIRED` otherwise). The key and a digest of the request are stored on the document (`request_key`, `request_digest`). A repeat returns the first answer however late, with `idempotent: true`, and writes nothing (the saved answer while it is kept, else one rebuilt from the document: GRN `data.{grn_id, gr_no, item_mapping}`, dispatch `dispatch_id` and `disp_no`; a rebuilt dispatch answer has no `order_effects`). The same key with other contents, or from another person: `REQUEST_KEY_REUSED`. The document deleted meanwhile: `RECORD_DELETED` (the key of every deleted offline document is kept in `warehouse_security.deleted_request_keys`, never purged). `get_submission_result` finds an offline document by its key without the 7 days; `found: false` once it is deleted.

**Refusal codes.** `success: false` with a `reason`, today's text beside it, online and offline: GRN number taken `NUMBER_TAKEN` + `number`; stock short `STOCK_SHORT` + `lines: [{lot_id, item_name, available, requested}]` (only the short lots; `error` keeps "Insufficient stock: ..."); a deleted or deactivated customer on `save_grn` `CUSTOMER_INACTIVE` (it no longer raises); a lot removed meanwhile `LOT_NOT_FOUND` + `lot_ids`. The dispatch save keeps no customer check. The other codes are unchanged.

## A new GRN refused for its number is kept as a draft (WH-693, migration 287 `grn_number_clash_notice`)

An app that keeps a queued new GRN refused for its number as a draft on the phone says so with a marker; only then does the server
refuse such a GRN without holding it and write a **clash notice**. Without the marker every answer is the one of WH-161 above (the phone
hands the GRN to the holding list, and a server-issued number stays as it was). Spec: `grn-number-offline-clash-draft`.

**`save_grn` arguments.** Three trailing parameters after `p_recorded_at`; none is part of the request digest. The 20-argument function
is dropped, so a client that names its arguments is unaffected.
- `p_keeps_draft boolean DEFAULT false`: the marker. It counts only on an offline send that carries `p_recorded_at` (and so a request key)
  and the number the person saw (`p_issue_number` false).
- `p_device_name text DEFAULT NULL`: the phone's name for the notice (trimmed, at most 100 characters).
- `p_replaces_request_key text DEFAULT NULL`: the request key of this person's refused request, when the draft is sent again as a new
  request with its own key. A key that names no notice of this person changes nothing.

**Answers.**
- Number used, with the marker: `{success:false, reason:'NUMBER_TAKEN', error_code:'WH409', error, message, number, draft:true,
  notice_id, first_notice_id, refused_at, first_refused_at, holder:{grn_id, gr_no, date, customer_name}}`. Nothing of the GRN is
  written. `refused_at` is the server's time of this refusal; `first_refused_at` that of the draft's first refusal, where its 14 days
  start. `holder.customer_name` is null unless the caller may open that customer; `holder.grn_id` is null once the other GRN is deleted.
- The same request key sent again: the same answer with `idempotent:true`, and no second notice; this holds also after the other GRN was
  deleted (the draft, a new request, is the only way to save it). The key with other contents, or from another person:
  `REQUEST_KEY_REUSED`.
- A draft sent again and refused again: a new notice linked to the first (`first_notice_id` is the first's id, `first_refused_at`
  unchanged).
- A draft saved: the usual `save_grn` answer; the notice it names and that draft's first notice record the saved GRN's id, number and time.

**`hold_items`.** A `newGrn` item whose request key has a clash notice of the same person is answered `{request_key, reason:
'CLASH_KEPT_AS_DRAFT'}` and nothing is written for it; the holding list never gets a second copy. The key of another person's notice is
answered `REQUEST_KEY_REUSED`, as a held key of another person is. Other items of the call are held as before.

**`get_grn_number_clashes(p_limit integer DEFAULT 50, p_offset integer DEFAULT 0)`.** Administrators and supervisors, read only (staff
and customer accounts are refused, `Staff access required`). One row per draft whose first refusal is less than 14 days old, newest first;
`p_limit` is clamped to 1..200, `p_offset` to at least 0. `{success:true, rows:[{id, number, first_refused_at, refused_at,
holder:{grn_id, gr_no, date, customer_name}, recorded_by:{id, name}, customer_id, customer_name, recorded_at, device_name,
saved:{grn_id, gr_no, at} | null}], total}`: `id` is the first notice's; the number, holder, phone, customer and times are the latest
refusal's; `total` counts every row of the 14 days. A server without it answers PGRST202.

**The numbering rule on a staff phone.** The sync `settings` row `numbering` now gives staff the GRN rule that the next-number suggestion
reads: `scheme, prefix, width, start, first_letter, per_letter, check, fy_reset, server_issues` (not `updated_at` or `updated_by`). Of the
dispatch and invoice numbering staff still receive only `server_issues`; administrators and supervisors receive what they did, and no role
gains `get_document_numbering` or `set_document_numbering`. The migration logs one change of `numbering`, so a copy that exists receives
the new row as an upsert; the feed format stays 8 (no reload).

## Statement and Customer dues take unmatched payments off what is due (WH-578)

An unmatched payment is a payment with a customer and no invoice. With Record payments on, per customer: `unpaid` is the due on live invoices as before, `unmatched` the sum of the unmatched payments (below 0 counts as 0), `taken_off = min(unpaid, unmatched)`, `due = unpaid - taken_off`, `advance = unmatched - taken_off`.

`get_customer_statement` (`figures.invoices_amount`) and `get_customer_dues` / `get_customer_dues_for` (`invoices_amount` of each row, and `totals.invoices_amount`, the sum of the listed rows) now carry the due. New keys, at the top level of the statement and on each dues row, amounts with two decimals: `invoices_unpaid_amount` (unpaid), `unlinked_taken_off_amount` (taken off), `advance_paid_amount` (advance). With Record payments off the three are `null` and `invoices_amount` is this financial year's invoiced total. `unlinked_paid_amount` is unchanged (all unmatched money, the plain sum). A row is listed when the due, the left figure or the in-store figure is above 0; the order of `get_customer_dues` runs on the lowered due. `totals` gains no key. An invoice's `paid_amount`, `due_amount` and `payment_status` do not change.

## A GRN register page read from its photo (WH-706, migration 288 `register_photo_count`)

The app photographs one page of the paper GRN register and gets the values of a new GRN, with marks where the person should look. Nothing
is saved by it but the day's count: the GRN is saved with `save_grn` as always.

**When it is there.** `capabilities.registerPhoto` in `get-public-config` is true only when the state's `instance.json` has it on
(`node scripts/set-capability.mjs registerPhoto on`) **and** the server has an `ANTHROPIC_API_KEY`. False by default; missing on an older
server. The app offers the camera only when it is true.

**Request.** `POST /functions/v1/read-grn-page` with the caller's own token. The body is one JPEG (`Content-Type: image/jpeg`), at most
6 MB and 8000 pixels a side. Administrators, supervisors and staff. The answer comes within 55 seconds of the request, or `TOOK_TOO_LONG`.

**What happens to the photo.** Its metadata (place, time, phone, comments, a second picture) is removed, only a turned orientation stays;
then it goes to the Claude API (`claude-haiku-5-5`), once, without a second try. The customers, items and supervisors it is compared with,
and the two [rack lists](#rack-presets-migration-131), are read with the caller's own token after the answer has come, and are not sent
anywhere. If one of them cannot be read, the answer is `READ_FAILED`.

**Refusals.** `{success:false, code, error}`; `error` is English, for operators, and never Anthropic's text.

| `code` | HTTP | Meaning | Counted |
|---|---|---|---|
| `REGISTER_PHOTO_OFF` | 503 | The capability is off or the server has no key | no |
| `NOT_ALLOWED` | 403 | A customer account | no |
| `LIMIT_PERSON` | 429 | The person's readings of the day are used up | no |
| `PHOTO_REFUSED` | 400, 413 | Not a JPEG, damaged, or too large; or the Claude API refuses the picture | only when the Claude API refused it |
| `NOT_A_PAGE`, `UNREADABLE`, `SEVERAL_GRNS` | 422 | Not a register page; not readable; more than one GRN on the photo | yes |
| `LIMIT_FACILITY` | 503 | The credit or a spend limit of the facility's Anthropic account is used up | yes |
| `SERVER_NO_INTERNET` | 503 | The Claude API cannot be reached, or its address answers with a redirect, which is not followed | yes |
| `TOOK_TOO_LONG` | 504 | Not finished in 55 seconds | once the photo was sent |
| `READ_FAILED` | 502 | Anything else: an answer that is malformed or cut short, a refused key, a rate limit | once the photo was sent |

A missing or expired token answers 401, and an ended session or a deactivated account 403, without a `code`, as every function does.

**Answer.** `{success:true, reading}`:

```
reading = { grnNumber                         : Value & { onPage?: string },
            date, vehicle, remarks            : Value,           // date "YYYY-MM-DD"
            customer, sender, supervisor      : Named,
            hasThrough  : boolean,                               // false: nothing is written on "Through", so sender is empty (see below)
            headingItem : null | Named & { lines: number[] },    // an item written once for several lines, and those lines (from 0)
            lines       : [{ item: Named, quantity, weight, rack, floor, chamber, mark : Value, marks: Mark[] }],
            pageTotal   : null | { total, sum, matches } }       // the total written on the page, and the sum of the lines read
Value = { value: string | number | null, read: string | null, marks: Mark[] }
Named = Value with value = the id, and name: string | null, choices: [{ id, name, packing? }]  // at most 3
Mark  = { reason, readings?: [{ label: "From" | "Name", text }] }
```

- A box that is empty on the paper: `value` and `read` null, no mark. `read` is what stands on the page, given when it differs from what is
  filled in or when nothing could be filled in. For a name found exactly (only case, spaces and punctuation differ) it is null.
- `reason`: `hardToRead`, `cutOff`, `fromNotes` (stands only in the remarks), `struckOut` (a line that may be struck out; one that clearly
  is, is left out), `date` (not a date, or not today or yesterday), `vehicle` (not an Indian registration), `numberUsed`, `noWeight` (a weight on an
  item without one), `wholeKg` (a weight with decimals, such as 52.5: not filled in, `read` has it), `rackParts` (check rack, floor and
  chamber: see below, or one of them is hard to read; once, on `rack`, in place of `hardToRead` on the three), `notExact`, `severalMatches`, `notInList`,
  `twoNames` ("From" and "Name" name different customers; `readings` has both).
- With `hasThrough` false the sender is the customer. `sender` then has no mark, or the mark `cutOff` alone: nothing was read on "Through",
  and the box is cut off at the edge of the photo, so the hidden part may hold a name. With any other doubt about a box in which nothing was
  read (hard to read, struck out), also beside `cutOff`, `hasThrough` is true: something is written there, and the sender stays empty.
- `grnNumber` is the printed prefix and the written number joined, in capitals and without spaces, as read. Where the facility's rule has an
  [extra letter on the paper](#document-numbering-migration-127-2026-10-27) (`paper_letter`, scheme `letters`), `value` is the app's own number for it. With a
  mark on it, whichever it is, `read` has what the page says, also when that is the same as `value`. Without a mark `read` is null and the optional key `onPage`
  has it ("On the page: AA283"); `onPage` is there in this case only, never beside a mark, and an app that does not know it passes over it.
  `numberUsed` is about `value`. No `reason` is new: a number that does not fit has `hardToRead`. For the letter A, 4 digits and 1000 numbers per letter
  (a hyphen is left out for the rule and stays in what the page says; at most 7 digits):

  | On the page | `value` | Mark |
  |---|---|---|
  | `A`, the letter in use (or, when that one is full, the next), 1 to 1000: AA283, AA-283, AA1000; AB1 when A is full | A0283, A0283, A1000; B0001 | none, `onPage` |
  | the same with another second letter: AB283 while A is not full | B0283 | `hardToRead` |
  | the same with 0 or a number above 1000: AA0, AA4283 | A0000, A4283 | `hardToRead` |
  | one letter and digits, the extra letter is missing: A283, B283 | A0283, B0283 | `hardToRead` |
  | anything else: 283, BA283, AAB283 | as read | `hardToRead` |
- `rack`, `floor` and `chamber` are divided by the facility's own floors and chambers (`get_rack_presets`), whichever of the three parts of
  the paper's box they stand in, also when they are written together with the rack (`24CF1`). What is left is `rack`: joined, in capitals,
  without a hyphen at its end, not checked against any shape. A facility that has emptied both lists gets everything in `rack`, without a
  mark. For floors BASE and F1 to F4 and chambers
  C4, C7, C2 and Anti-Ch:

  | On the page | Filled in | Mark |
  |---|---|---|
  | a label, whatever its capitals, spaces and hyphens: `anti ch` | as the list has it: Anti-Ch | none |
  | a label with another number: `F5`, `C9` | F5, C9 | `rackParts`, with `read` |
  | a label with one wrong letter, when no other label is as near: `BASC` | BASE | `rackParts`, with `read` |
  | as near to two labels: `BASC` where the floors are BASE and BASS | neither; it stays in `rack` | `rackParts`, with `read` |
  | a label cut out of a word: two or more letters touch it, and no number stands before them in the same piece: `SHELF 3` | rack SHEL, floor F3 | `rackParts`, with `read` |
  | only a number left in the floor's or the chamber's own part: `31C`, `Base`, `4` | rack 31C4, floor BASE | `rackParts`, with `read` |
  | letters left there: `24`, `F1`, `A` | rack 24A, floor F1 | none |
  | two floors, or two chambers | nothing in the three | `rackParts`, with `read` |

  A label of one character, or of digits only, counts as a piece of its own only, never at the end of a longer one (`24A`) or alone in the
  rack's part. `read` is all that stands in the three parts; it is null when the only doubt is that one of them is hard to read.
- A name is filled in only when one entry of the list clearly leads: at least 0.80 alike and 0.10 ahead of the next
  (`NAME_MATCH_MIN` and `NAME_MATCH_LEAD`, `functions/read-grn-page/names.ts`). Otherwise `value` is null and `choices` has the nearest.
  An item is compared with its packing. Deactivated customers are left out. `notExact` stands only on a name that is filled in, never beside
  `severalMatches` or `notInList`.
- `headingItem` is the item of the first line when lines under it leave their own box blank. It reaches down to the first line that names a
  different item. Its lines have the item filled in; its marks and choices stand on `headingItem` only. A line in between that writes another
  packing has the item with that packing, and so have the lines right under it that write no packing: these are marked `notExact` when the
  item is found (with `read` null when it is found exactly), else `severalMatches` or `notInList`. None of them is in `headingItem.lines`.
  They take that packing also when `headingItem` is null because no blank line has the packing of the first line.
- A row of the page in which nothing was read is not in `lines`, unless one of its boxes (item, packing, place or amount) is cut off for that
  row by itself, not with its whole column. Then it is a line with `cutOff` on that box, on `item` for the packing. It has the item of the line
  above, as a blank line has, only where other lines with a blank box have it too, and only when its own item and packing are not cut off.
  Otherwise its item is empty.

**The count.** Two functions, for administrators, supervisors and staff; both count for the caller only, by the facility's day.
- `register_photo_check(p_gr_no text DEFAULT NULL)`: `{success:true, data:{limit, used, reached, number_used}}`. Changes nothing.
  `number_used` answers whether `save_grn` would refuse the number, so the number of a deleted GRN counts as used; null without `p_gr_no`.
  From migration 324, with a `p_gr_no` and a letter in effect, `data` also has `fill: {number, mark, number_used}`: the number to fill in for what was read,
  whether it gets `hardToRead`, and whether a GRN has **that** number (the outer `number_used` stays about `p_gr_no`). Which letter is in use and
  when it is full is what `suggest_document_number` goes by. A `read-grn-page` from before migration 324 passes over `fill`, and the new one fills
  in the number as read while a database does not answer it, so an upgrade may restart the functions before or after the migration.
- `register_photo_take()`: counts one reading in one step, `{success:true, data:{taken, limit, used}}`; `taken` is false, and nothing is
  counted, when the limit is reached. `read-grn-page` calls it before the photo is sent; the app does not call it.

The limit is 60 a day, or `register_photo_daily_limit` in `warehouse_security.auth_config`
([OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#reading-grn-register-pages-from-a-photo)). The daily retention pass removes counts older than 7 days.
