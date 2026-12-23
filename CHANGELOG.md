# Changelog

Older entries (every release and every dated section before the baseline reload) are in git: the full text is
`git show migrations-pre-baseline:CHANGELOG.md`. The full text of the entries written after that tag (the post-baseline history) is in
main at `5561868`: `git show 5561868:CHANGELOG.md`. Each section below is the short form. "Migration N", for N up to 110, names
a file in that tag; the baseline `migrations/00000000000000_baseline.sql` is their squash. The upgrade notes ("Operator actions") that this
file used to carry for earlier installations are in git: `git show b45ae0b:CHANGELOG.md`.

## Unreleased

**Printing works out of the box on an Epson LQ-1310 (Linux through CUPS, Windows through a print bridge). Migration 151.** Upgrade the app in the same window.

### Added

- **The published images carry their licences and say where their source is (WH-718, no migration).** Each of the 8 images holds `/usr/share/licenses/warehouse/NOTICE.txt` (what is in it, and where the source of each part is) with the licence texts its packages do not bring, and is labelled with its source and licences. The complete source of python-kasa (GPL-3.0) is kept here and in the `sensor-bridge` image. [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists what each image holds; the image scan stops a release when an image has a licence that is not on the list (`docker/image-licences.json`). Every recipe changed, so an upgrade that builds on the host builds all images. [CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md#licences-of-the-published-images).
- **A count of the photo files that nothing uses any more (WH-769, no migration).** `npm run storage:unused` says how many photo files belong to no GRN, no dispatch and no held item, and how large they are. It only reads, prints numbers only, and deletes nothing. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md).
- **A check of our main programs against their published security repairs (WH-758, no migration).** `node scripts/check-program-versions.mjs` compares Node.js, Python, Deno, Chrome and PostgREST in every image we ship with their security releases, which the image scan does not see; `docker/program-exceptions.json` holds what the owner accepts, with a reason and an end date. Nothing changes at an installation. [CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md#main-programs).
- **The LAN fallback is on by default on a Linux server, and follows a changed address.** **Operator action:** an upgrade turns it on unless it was turned off with `bash scripts/lan.sh off` (where that cannot be told it stays off). While a phone uses it, what it sends and receives can be read on the warehouse Wi-Fi (signed, not encrypted); `bash scripts/lan.sh off` refuses that. It is left off on Windows (WSL2) and on rented cloud or VPS hosts. With the monitoring units installed, the 5-minute check moves it to the router's new address (within about 7 minutes; the server pauses for a few seconds). See [docs/OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#lan-fallback-plain-http-on-the-warehouse-network).
- **A new GRN from a photo of the paper register page (WH-706, migration 288 `register_photo_count`; off by default).** A new function, `read-grn-page`, takes one photo of a page of the GRN register, has it read by Anthropic's Claude Haiku 5.5 with the facility's own key, checks and matches what was read on the server, and answers the values of a new GRN with marks where the person should look; the person checks and saves it as always. The photo loses its place, time and phone details first; neither the photo nor what was read is kept or logged, and the facility's customer, item and staff lists are not sent. A person may have 60 pages read a day (`register_photo_daily_limit`). The Anthropic SDK 1.22.0 is added as a vendored file. **Operator action, only to use it:** name Anthropic in the facility's privacy notice, set `ANTHROPIC_API_KEY` in `config/compose.env`, then `node scripts/set-capability.mjs registerPhoto on`. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#reading-grn-register-pages-from-a-photo), [PRIVACY_FOR_OPERATORS.md](docs/PRIVACY_FOR_OPERATORS.md), [API_CONTRACT.md](docs/API_CONTRACT.md).
- **A new GRN refused for its number is kept as a draft on the phone, with a clash notice for administrators and supervisors (WH-693, migration 287 `grn_number_clash_notice`).** `save_grn` takes three trailing parameters (`p_keeps_draft`, `p_device_name`, `p_replaces_request_key`; the 20-argument function is dropped). With `p_keeps_draft` on an offline send, a used number is answered `NUMBER_TAKEN` with `draft: true` and the notice's fields, and a notice is stored (`grn_number_clash_notices`: never the GRN's lines or photos); the same request sent again gets the same answer, also after the other GRN is deleted. `hold_items` answers `CLASH_KEPT_AS_DRAFT` for such a request and holds nothing. A new read, `get_grn_number_clashes` (administrators and supervisors), lists the drafts refused in the last 14 days. Staff phones receive the GRN numbering rule in their copy's `numbering` setting (not dispatch or invoice numbering, and no right to change a rule), so a GRN made with no connection can show the next number; copies that exist receive it without a reload (feed format stays 8). Without `p_keeps_draft` every answer is as before, so an older app is unaffected. [API_CONTRACT.md](docs/API_CONTRACT.md), [STAFF_GRN_POLICY.md](docs/STAFF_GRN_POLICY.md).
- **The name searches read the customers an account may see once per call (WH-675, migration 286 `accessible_customers_once`).** `search_similar_customers` and `search_grn_names` (for a customer account) read `user_accessible_customers()` once instead of once per customer row, so a facility with many customers no longer pays for it on every row. No answer, caller, argument or grant changes. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **The smart search can give customer names only (WH-671, migration 285 `search_names_by_kind`).** `search_grn_names` takes a new last parameter `p_kind`: `'customer'` leaves items out altogether, for the Invoices search; without it the answer is as before, so an older app is unaffected. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Similar customer names: the caller and the text's length are checked before anything is worked out from the text (WH-652, migration 284 `similar_names_limit_first`).** `search_similar_customers` prepared the searched text before both checks, so a very long text cost database time first. No answer changes.
- **The GRN list's smart search: close names and a dropdown (WH-652, migration 283 `smart_search`).** A new read, `search_grn_names`, gives the customer and item names the GRN list offers: in `correct` mode the name a misspelled search was meant to be (one, several or none, with the corrected search text), in `suggest` mode up to 5 names while typing. Words with a digit are never corrected. Each account gets only names it may see; a customer account only its own customers and the items of its own GRNs. The exact GRN searches do not change. The similar-name rule changes for 3- and 4-letter words: the first letter may be missing or extra (4 letters; 3 letters only a leading h missing from what was typed), never different, which also serves the customer pickers; two typed words read as one allow the differences of the shorter word. Both reads, `search_similar_customers` included, answer no name for a text over 120 characters or 8 words, before any comparison. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Similar customer names when the customer search finds nothing (WH-647, migration 281 `similar_customer_names`).** A new read, `search_similar_customers`, gives up to 5 customers whose names are close to the searched text (a missing, extra, wrong or swapped letter; English letters also by sound; words in any order; joined or split words), only when `search_customers` would find none, and never for a number. Same callers and customers as `search_customers`, which does not change. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Similar customer names: the first letter must be the same for typed words of 3 and 4 letters (WH-647, migration 282 `similar_names_first_letter`).** Before, only for 3 letters, so "Hari" found "Ari". Only `utils.similar_name_query` changes. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Staff may add a customer (WH-643, migration 280 `staff_add_customer`).** `create_customer` is open to staff (`authorize_rpc`, `migrations/definitions/00_authorize_rpc.sql`) with the same name, mobile and duplicate checks as for an administrator or supervisor; editing, deactivating, deleting and assigning a customer stay refused to staff, and customer accounts stay refused. The function and its arguments are unchanged.
- **The GRN prefixes with stock carry the stock quantity (WH-580, migration 272 `grn_prefixes_stock_quantity`).** `get_grn_prefixes_with_stock` returns `stock_quantity` (a number: the sum of the stock of that series' lots) next to `prefix` and `grn_count`, which stay as they were; arguments and access are unchanged. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Dispatch numbers say whether this person may open them (WH-545, migration 265 `dispatch_answers_say_can_open`).** `get_grn_item_dispatches`, `get_invoice_data` and `get_invoice_items_detailed` add `can_open` to each dispatch: false for a customer account on a dispatch made for a customer it does not hold, so the app no longer offers a link that is refused. Nobody can open more than before. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **The GRN's customer sees the vehicle and note of a dispatch made for another customer (WH-544, migration 264 `grn_customer_sees_other_dispatch_vehicle_note`).** `get_grn_item_dispatches` sends that dispatch's own `registration` and `note` to the GRN customer's account again, as it does to staff. Nothing else changes: that account still cannot open the other customer's dispatch, and everything else a customer account is not sent about another customer stays left out. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **GRN details names who received another customer's dispatch (WH-541, migration 263 `grn_details_names_dispatch_receiver`).** A dispatch entry of `get_grn_item_dispatches` whose customer is not the GRN's customer carries `dispatch_customer_name`, for every caller who may read the lot; other entries do not have the key. Nothing else is added. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **A dispatch may take goods from another customer's GRN (WH-537, migration 262 `dispatch_takes_other_customer_lots`).** `create_dispatch_with_stock_check` and `update_dispatch_smart` no longer refuse such a line (`Item belongs to another customer`), and an edit may change the dispatch's customer with its lines kept; the lot stays its GRN customer's, whose stock falls and who is billed for it (WH-536, migration 261). The history import takes such dispatch lines (before, one error per line and nothing saved). `get_dispatch_details` (`grn_details.customer_id`), `get_dispatch_list_with_items` and `get_customer_dispatch_list` (`grn_customer_id`, `grn_customer_name` on each item) name the GRN's customer. `update_grn` still refuses a customer change on a GRN with dispatch lines. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **The Orders list says how long an order has waited and how many items are short (WH-440, migration 249 `orders_list_waiting_and_live_stock`).** `get_orders_list` returns `waiting_since` (when the oldest still-pending line was first added; a quantity change does not restart it) and `short_items` (pending lines whose quantity is more than the stock on hand now, read as `get_order_with_items` reads it). Administrator, supervisor and staff get the longest-waiting order first; a customer account keeps the latest change first and gets both fields null. Details: `docs/API_CONTRACT.md`, `get_orders_list`.
- **A customer's recent vehicles for the Create dispatch form (WH-444, migration 250 `dispatch_recent_vehicles`).** `get_recent_vehicles(p_customer_id)` answers `{success:true, data:[text, ...]}`: that customer's last five different vehicle registrations from their own dispatches (deleted ones and blanks left out), most recent first, `[]` when there is none; another customer's vehicles never appear. Two registrations are the same after white space is collapsed and upper case is taken, as the app saves them. Administrators, supervisors and staff; a customer account is refused. A partial index serves it. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Every signed-in person can list their own devices (`list_own_sessions()`, WH-432, migration 251 `own_sessions_list`).** New RPC `public.list_own_sessions()` (granted to `authenticated` and `service_role`, admitted in `migrations/definitions/00_authorize_rpc.sql` for every active role: `admin`, `supervisor`, `staff`, `customer`): takes no user ID parameter, reads `auth.uid()` and `auth.jwt()->>'session_id'`, and returns up to 10 newest unexpired sessions in the same shape as `list_user_sessions` (`id`, `user_agent`, `device_name`, masked `created_ip` `/24` or `/48`, `created_at`, `last_refreshed_at`, `expires_at`, `is_current`). `service_role` without a `sub` claim returns an empty `sessions` list. `list_user_sessions` (administrators and supervisors only) and `revoke_session` are unchanged. Tests: `tests/own_sessions_list_432.sql`. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **A new GRN needs a sender name and a supervisor (WH-231, no migration).** `save_grn` refuses a new GRN whose sender name is empty (`SENDER_REQUIRED`, "Sender name is required") or whose supervisor id or name is empty (`SUPERVISOR_REQUIRED`, "Supervisor is required"), as the app's form already does; empty is NULL or blank after trimming white space. Nothing is saved. This is the rule for a new GRN; an edit has its own (WH-233, under Fixed), and the history import is not held to either. A GRN that `fas-sync` creates with no sender is saved with the customer's name as its sender name (WH-248, under Fixed); fas-sync is recognised by the connection's login (`supabase_admin`) together with the `fas.session` mark fas-sync sets for each push, so no call through the API is exempt, and the supervisor is still required. The change is in `migrations/definitions/save_grn.sql`, so it reaches a facility with its next setup. Any other client that creates GRNs through `save_grn` must send both; the two codes are in the refusal table of [API_CONTRACT.md](docs/API_CONTRACT.md). The app's own form already requires both, so the app does not meet the refusal in normal use; an app build that does not know the codes shows the server's English text when it runs in English, and its general "GRN could not be created" message in Gujarati.
- **Statement and temperature report PDFs are removed once they expire (WH-195, migration 205).** `npm run retention:apply` (and `retention:preview`) now also covers the PDFs of `generate-statement-pdf` and `generate-temperature-report-pdf` in the `documents` bucket, with the same age as every other generated PDF (the `generated_documents` policy, 7 days by default); before, they stayed on disk for good. Nothing else changes: no other file in the bucket is listed, and a removed PDF is made again on the next request. [PDF_GENERATION.md](docs/PDF_GENERATION.md).
- **Legal settings for the app's terms and privacy pages (WH-140, migration 199).** Six facility values (legal name, city, state, grievance officer's name, email and phone) in one `system_settings` row (`facility_legal`, audited), set with `setup.sh --legal-name --legal-city --legal-state --grievance-name --grievance-email --grievance-phone` or by an administrator (`set_facility_legal`), and served as `legal` in the public configuration; `doctor` warns when one is empty. [PRIVACY_FOR_OPERATORS.md](docs/PRIVACY_FOR_OPERATORS.md) is the operator note. The app's template legal text is not lawyer-reviewed: do not ship a public app build before that review.
- A payment now says whether it was imported (WH-180, migration 195): every payment object the app reads (`payments[]` of `get_invoice_detail`, and `payment`, `previous` and `deleted` of `record_payment`, `update_payment` and `delete_payment`) carries `imported` (true for a payment of the past-years import, which is read-only; false for one recorded in the app, also on an imported invoice), so the app can show the tag and hide Edit and Delete. No amount, filter or grant changes.
- Added the alert `rest_down` (WH-18): the 5-minute checker probes REST (PostgREST) through the gateway with an anonymous `get_public_config` call, since the REST image cannot carry a health check of its own; a refusal, a timeout or a 5xx raises it after two failing runs, a 4xx such as 429 does not.
- Added the import of past years (`bash scripts/import.sh --folder`): an old system's GRNs, dispatches, invoices and payments from seven CSV files, checked in a dry run with sign-off totals, saved all or nothing as read-only Imported documents with their numbers and amounts as issued; `--apply` now needs a backup made and verified today; an imported dispatch that an imported invoice naming no dispatch on any line (or with no lines) covers by date is taken as billed and listed in the sign-off totals (WH-180, migrations 189-192 and 196).
- Added `npm run storage:check`, a read-only check that every catalogued photo and document file is on disk, shown in the upgrade preflight (WH-55).
- **Signed requests and answers on the LAN fallback (WH-133). Migration 163.** Each session has its own warehouse network key (delivered at sign-in and by `get-config` over https only, ended with the session). A new `lan-signer` service (profile `lan`, the function runtime's image) sits behind `gateway-lan` and refuses with 403 every request that is not signed, is more than 5 minutes off, or repeats a request id of the last 10 minutes, and signs every answer; a phone proves the listener with a challenge before it sends a token. Traffic can still be read. `lan.sh` and `rotate-keys.sh` handle the new service; the operator does nothing new. Phones need the app release that signs: older apps and phones without a key stay on the internet. [API_CONTRACT.md](docs/API_CONTRACT.md) ("Signing on the LAN path"), [CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md#lan-fallback-gateway-lan).
- **Record payments (migration 172, WH-143).** A facility setting, off by default (`set_record_payments`, administrators; served as `capabilities.payments`, now from the database instead of instance.json): administrators and supervisors record, edit and delete payments against an invoice (`record_payment`, `update_payment`, `delete_payment`), never more than is due, never dated in the future or before the invoice, each change audited, resends answered once (`p_request_id`). Invoices answer `paid_amount`, `due_amount` and `payment_status` (list filter `p_payment_status`); an invoice with payments can not be cancelled or deleted, nor edited to a total below what was paid (`TOTAL_BELOW_PAID`); a payment written while an invoice is cancelled can no longer land on it (WH-99); `payments.invoice_id` is `ON DELETE RESTRICT`. Payments that name no invoice now count in the customer activity report's paid total and as `unlinked_paid_amount` in the invoice summary. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Customer statement and customer dues (migration 176, WH-155).** `get_customer_statement(p_customer_id)` (administrators, supervisors, and a customer account for its own customers; staff refused) and `get_customer_dues()` (administrators and supervisors) answer three figures per customer, never added together: due on invoices (`due_amount` of WH-143; with Record payments off, the live invoices of this financial year), not yet invoiced for goods that have left (the review step's total for each GRN's dispatch lines on no live invoice), and not yet invoiced for goods in store (an estimate: the same total if every lot with stock left today). Both come from the invoice form's own pricing (`build_invoice_form_lines` prices lots in store as one dispatch today when `warehouse.form_in_store_date` is set; `preview_invoice_documents` answers as before, its maths now `form_document_lines` and `form_documents`), so they follow the rate, the charging rule, labour, tax and the GST documents. Lots with no rate are counted, not priced; a lot's amount is its line before the total's rounding, so a GRN's lots never add up to more than its total under rounding up. Payments that name no invoice are answered as `unlinked_paid_amount` (statement and each dues row), added to nothing. `generate-statement-pdf` (`{ "customer_id": "<uuid>" }`) prints the statement in English. Nothing is stored. Upgrade the app in the same window to see the screens. [PDF_GENERATION.md](docs/PDF_GENERATION.md).
- **GST documents (migration 173, WH-151).** Facility GST details (`get_gst_details`, `set_gst_details`, administrators; keys of the legal settings row; audited) and GST on storage per item (`set_item_gst_treatment`); once the details are saved, each invoice is made as a tax invoice, bill of supply, invoice-cum-bill of supply or bill (two linked documents from one save for mixed lines and a registered customer, all or nothing), exempt lines charge no tax, and the server splits the tax into CGST + SGST or IGST by the place of supply (`customers.state_code`, generated from the state). Reads carry `doc_type` (list filter `p_doc_type`) and a `gst` object; `preview_invoice_documents` tells the review step. The PDF prints each type's layout; the pre-printed form prints the stored CGST and SGST, leaves tax blank on a bill, refuses IGST invoices, and refuses (never cuts) a value longer than its field. With no details saved nothing changes. [INVOICE_RULES.md](docs/INVOICE_RULES.md).
- **Record payments (migration 172, WH-143).** A facility setting, off by default (`set_record_payments`, administrators; served as `capabilities.payments`, now from the database instead of instance.json; `scripts/migrate.sh` carries an installation's instance.json payments flag over once, and `set-capability.mjs` refuses `payments`): administrators and supervisors record, edit and delete payments against an invoice (`record_payment`, `update_payment`, `delete_payment`), never more than is due, never dated in the future or before the invoice, each change audited, resends answered once (`p_request_id`). Invoices answer `paid_amount`, `due_amount` and `payment_status` (list filter `p_payment_status`); an invoice with payments can not be cancelled or deleted, nor edited to a total below what was paid (`TOTAL_BELOW_PAID`); a payment written while an invoice is cancelled can no longer land on it (WH-99); `payments.invoice_id` is `ON DELETE RESTRICT`. Payments that name no invoice now count in the customer activity report's paid total and as `unlinked_paid_amount` in the invoice summary. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Invoice goods as they leave is on by default; GRN details say when an invoice can be made (migration 174, WH-162).** The upgrade turns the setting on where no administrator changed it (read from the audit trail) and keeps it where one did; no saved invoice changes, and GRNs with a live invoice and stock left or an uninvoiced dispatch line read `partly_invoiced`. `get_grn_details` answers `can_create_invoice` by the rule `get_invoiceable_grns` lists by. [INVOICE_RULES.md](docs/INVOICE_RULES.md). **Operator note before upgrading:** on every installation where no administrator ever changed the setting (every installation coming from v0.8.0 or earlier), the upgrade turns on invoicing goods as they leave for all users who make invoices: a GRN may then have several invoices, and a GRN with a live invoice that still has stock, or has a dispatch line on no live invoice (for example after an edit removed a line), reads `partly_invoiced` and can be invoiced again for those lines. The migration prints only a count; list those GRNs first with the read-only query in [INVOICE_RULES.md](docs/INVOICE_RULES.md#before-the-upgrade-to-migration-174-the-grns-that-will-read-partly_invoiced) (WH-173).
- **Invoice goods as they leave (migration 165, WH-138).** A facility setting, off by default, on the charging rule (`invoice_as_goods_leave`): with it on, dispatched lines are invoiced while other lots of the GRN stay in store, a GRN may have several invoices (one live invoice per dispatch line), and a GRN is `not_invoiced`, `partly_invoiced` or `invoiced` (`invoice_state` on the GRN list and details; list filter `invoiced: 'partly_invoiced'`). Turning it off is refused while a GRN with stock has a live invoice (`PARTIAL_INVOICES_OPEN`). With it off nothing changes. [INVOICE_RULES.md](docs/INVOICE_RULES.md).
- **Charging rule per facility (migration 164, WH-137).** Administrators set the step storage is charged in (half a month, a month, a day), the minimum charge, the days counted and the rounding of the invoice total (`get_charging_rule`, `set_charging_rule`); the default is the rule every invoice used so far, so nothing changes until it is set. Each invoice stores its rule and keeps it for edits, readers and prints; a save whose rule changed since the form opened is refused (`CHARGING_CHANGED`). The pre-printed invoice prints months of a day-step rule with two decimals when they fit its 4-character column (1.33; 10.33 prints 10.3); whole and half months print as before. [INVOICE_RULES.md](docs/INVOICE_RULES.md).
- **Central sign-in trust question for administrators, and the facility's own SMS stays (WH-148, migration 168).** `setup.sh --central-issuer` now asks (or takes `--central-admin-trust yes|no`; default yes, today's rule; no terminal and no flag uses yes and says so) whether a central sign-in alone may open an existing administrator's profile; with **no**, an administrator's central sign-in also needs this facility's SMS code every time and linking waits for it, other roles unchanged. Setup with a central issuer now requires `--provider-env` (a facility on central sign-in keeps its own SMS provider, so customers can sign in when the central service can't send codes); `doctor` warns on an existing installation with a central issuer and none. [CENTRAL_LOGIN.md](docs/CENTRAL_LOGIN.md#a-facilitys-own-code).
- **A facility with no domain and no internet (WH-146, migration 170).** `setup.sh --ingress cloudflare-tunnel|trusted-proxy|local-only` (default and every existing install: `cloudflare-tunnel`, unchanged). `trusted-proxy` (`--proxy-address`, `--proxy-header`) trusts one named header from one named address only. `local-only` has no public listener, tunnel, SMS provider, central sign-in or Slack; the warehouse network listener is its only address (always on, `lan.sh off` refused) and it refuses to install without WH-133's signed requests. Offline install and upgrade: `scripts/offline-bundle.sh` (`make`, `open`, `load`), `setup.sh --from-bundle FILE` and `upgrade.sh --from-bundle FILE` (signature, checksums, pre-upgrade backup, no downgrade). Sign-in by pairing codes (`make_pairing_code`, `scripts/pairing-code.sh`, `functions/pairing-redeem`), a download page for the neutral app at `/app` on the warehouse network, administrators' server alerts instead of Slack (`get_server_alerts`), and a clock warning when no time source sets the host clock. Needs migration 163 (WH-133). [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md), "Local-only facility".
- **`bash scripts/import.sh` imports customers, items and rates from CSV (WH-142, migration 171).** A dry run first (nothing saved), then `--apply` in one transaction, all or nothing; duplicates are skipped or reported as conflicts and nothing existing is changed; every problem is named by file, line and column. Templates in `scripts/import-templates/`, steps in [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md) "Import customers, items and rates". Service accounts (among them the "Import" actor) are no longer listed in Settings → Users. No app change.
- **Optional encrypted off-site backup copy to a bucket the facility owns (WH-145).** `bash scripts/offsite.sh on --endpoint ... --bucket ... --credentials-file ...` (S3-compatible: AWS S3, R2, B2, Wasabi, MinIO; needs `rclone` on the host; off by default) sends each night's verified backup, encrypted with the backup key before it leaves the host, only new files each night, checked after the upload, kept as the last 14 backups plus the first of each of the last 12 months. The bucket credentials are kept in `config/offsite.credentials` (0600), never in a backup or a log. A failure raises `offsite_upload_failed` and never stops the local backup; where no USB drive is set up, a checked upload from the last 2 days satisfies `offhost_copy_missing` (the backup key copy rule still applies; with a USB drive set up, its own checks are unchanged). `restore-host.sh --from-offsite` restores from the bucket. No migration. Not run against a real bucket yet. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#off-site-copy-optional).
- **A short standard install guide and a "Before you start" list (WH-136).** `docs/STANDARD_INSTALL.md` takes one facility from a clean Ubuntu 24.04 to the administrator signed in, with what to type, what to see and what to do when a step fails; the README starts with the list of what to arrange (domain, MSG91 and DLT, Slack, machine, USB drive, phones). `OPERATOR_INSTALL.md` gains "Registering SMS with DLT". `.env.example` names the MSG91 Flow variable `OTP`, as the code sends it (it said `VAR1`). Documentation only; the guide has not yet been run on a fresh machine.
- **Windows print bridge (`scripts/windows/print-bridge.ps1`, `register-tasks.ps1 -PrintOnly -Printer ... -SetTokenFromWsl ...`).** A Windows host sends raw printer bytes to the Windows spooler with no CUPS: token-checked, one queue, 2 MB limit, daily log. `PRINT_TRANSPORT`, `PRINTER_NAME`, `PRINTBRIDGE_TOKEN` and the bridge address (default port 6632) are set up by `setup.sh`. Not run on a Windows host yet. [PRINTING.md](docs/PRINTING.md).
- **`cancel-print-job` and `sweep-print-jobs`.** Cancel stops the CUPS job before the row says `cancelled`; a job that cannot be stopped answers 409 `CANNOT_CANCEL`. The 5-minute checker settles jobs stuck `queued` or `printing` as `unknown`.
- **Print bridge review fixes.** The functions recreate on a changed bridge address; a connection that cannot be made is a plain failure and a reset after sending is "unconfirmed" (no double print); `/` is allowed in `PRINTER_NAME`; clearer 403, 413 and 5xx messages. On Windows the task runs a locked-down copy of the script, a re-run restarts the bridge, startup failures and the log are bounded and written. Re-run `register-tasks.ps1 -Force` after the upgrade. [PRINTING.md](docs/PRINTING.md).
- **Print review fixes (second round).** CUPS cancel is sent under the job's own user name (it was always refused); `ipp.mjs` imports `Buffer` itself (the edge runtime has no global one, so every CUPS print, status check and cancel failed); the bridge address is corrected after a reboot by the boot unit and the self-heal restart as well as `start.sh` (`scripts/print-bridge-sync.sh`); `PRINTER_NAME` accepts `, & + :` and `get-printer-status` reports an invalid name instead of using the default queue, with its message; the CUPS healthcheck fails on a disabled queue; a failed print re-queued by a retry restarts its age for the sweep, and a retry that finds the job still `queued` is answered `PRINT_UNCONFIRMED`, not "already handled"; `cancel-print-job` and `sweep-print-jobs` reach the database directly; `configure.mjs` and `set-capability.mjs` messages corrected.
- **One print, one job (migration 151).** `print_jobs.request_id` with a unique index on `(user_id, request_id)`; the print functions take an optional `request_id` and answer a repeat with `duplicate: true` without printing. Older apps and a database without the column keep the old order.
- **Temperature report readable by staff and customer accounts, for every sensor (WH-157, migrations 185-187).** The owner decided on 2026-11-11 that any signed-in staff or customer account may make the report (a PDF in English, one sensor and one period); administrators and supervisors already could. The upgrade starts keeping the record the report prints: limit changes, out-of-range and no-reading stretches (a "stretch" is one unbroken period), and when each alert was posted. **Operator action:** none to set, but the first run of the checker (`scripts/watch.mjs`) after the upgrade works out the stretches from every stored reading, which can take up to the 300 s database statement timeout (the checker waits at most 330 s). A failure is written to the checker's error output and the check carries on; later runs only add what is new.
- **Setup asks about a support link (WH-159).** The support link is an optional, outward-only health report (online, last backup, versions, kinds of open alerts; no business data) that the checker sends after each run to an address you choose. **Operator action:** on a terminal, `setup.sh` asks once when no answer is recorded; Enter means no, and nothing is switched on without your answer. Without a terminal it stays off. To answer without being asked, pass `--support-link-file FILE` (the file holds the address, with an optional second line for the failure address), `--support-link-file off`, or `--support-link-file ask`. A local-only installation (`--ingress local-only`) has no way out and refuses an address. `node scripts/watch.mjs support-report` prints exactly what is sent; see [MONITORING.md](docs/MONITORING.md) ("The support link").
- **`service_role` can no longer empty or add triggers to the sensor tables (WH-157, migration 185).** `TRUNCATE` and `TRIGGER` are taken away from the database role the functions use (`service_role`) on `sensor_readings` and `sensor_hourly`, so the services cannot wipe stored readings. **Operator action:** none, unless you run your own maintenance as `service_role` on those two tables; use `supabase_admin` for that.

### Fixed

- **The off-site copy stands in nobody's way, packs only what changed, and comes back faster (WH-760, no migration).** Only where the off-site copy is on. A first upload of many hours no longer holds up the night's backup, an upgrade or the checker's repairs, and its backup is not pruned meanwhile. A photo that has not changed is known from a signed record (`config/offsite.index`) and the backup's signed list, and is not packed again; an existing copy stays usable without a new upload, and the first night makes the record. A run that is stopped, by its time limit or by hand, writes down first what it has sent and read back, and the next one goes on from there. Old files are read back for at most 30 minutes a night, each once in 30 days; `offsite_upload_failed` says when that falls behind. A restore from the bucket fetches many files at a time and, after a break, only what is missing. **Operator action:** read "If somebody takes over the server" in the guide: a bucket that does not keep deleted files can be emptied for good by whoever takes the server. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#off-site-copy-optional).
- **The item search finds an item by its name together with its packing, and keeps to its limit when it is asked to (WH-765, migration 321 `item_search_keeps_limit`).** "egg trey" and "trey egg" now find "Egg" packed in "Trey"; before, a text was looked for in the name or in the packing, never in both. What was found before comes first, in the same order. `search_items_autocomplete` takes a new last parameter, `p_keep_limit`: with it an app gets at most the number of items it asks for and the number of all that were found; an older app gets every item, as before. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **A customer's lists no longer need the whole history (WH-766, migration 320 `customer_lists_by_page`).** Three calls for the next app: `get_own_dispatch_list` searches, filters, sorts and pages a customer account's own dispatches on the server, `get_customer_invoice_summary` gives the invoices without their lines when asked (`p_with_lines` false), and `get_grn_dispatches` gives the dispatches of all lots of a GRN in one answer. An older app asks as before and gets the same answers. In `get_customer_dispatch_list` the access is worked out once for each question, not for each line. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **The search on the order screen takes a number of any length (WH-765, migration 319 `searches_long_numbers_and_own_customers`).** Ten or more digits, for example a phone number used as a mark, ended with an error and the screen stayed empty; now marks, GRN numbers and item names are searched. The same migration works out once for each question, not once for each customer, which customers a customer account and a search may see. Who sees which customer is unchanged.
- **Answers of the database say "do not store" (WH-768, setting of the gateway).** Lists that the app reads directly (customers, people, items, GRNs) came without a word on storing, so the network part of a phone was free to keep names, phone numbers and GST details outside the app's locked copy. Every answer of `/rest/v1/` and `/functions/v1/` and every error of the gateway now carries `Cache-Control: no-store`, on the public address and on the warehouse network. Photos and PDFs opened with a link are as before. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **The limits for each internet address hold for IPv6 (WH-767, migration 318 `ipv6_line_counts_as_one`).** One IPv6 line has very many addresses, so a stranger could take a new one for each request, and a phone whose address changed was not known on its own Wi-Fi. The first 64 bits now count as one source, at the gateway and in every sign-in limit of the database; IPv4 is as before, and sessions and records keep the full address. Counts that are running at the upgrade go on. The limits for each phone and for the whole facility always held. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#authentication-and-otp-limits).
- **The nightly backup keeps the app closed for a shorter time, its proof leaves memory to the live services, and a USB copy reads less (WH-761, no migration).** The database is packed with zstd instead of gzip (earlier releases restore such a backup, and older backups still restore), and the services stop together. The proof takes memory only when 2 GiB stay free, else the disk. A USB run reads the archive it wrote and one older one in full, the others count by signature, size and their last full reading; the first run after the upgrade still reads all of them. The copy has low priority. `data-fingerprint.sh` works on tables of any size; its numbers for the tables differ from those of earlier releases. **Operator action:** none; the closed time grows with the data, and the guide now says how. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#backup-and-restore).
- **A restore signs everybody out and says whom to switch off again; a change of keys also ends open pairing codes (WH-759, no migration).** The users of a restored database are those of the backup, so a person who was switched off, lowered or taken off a customer since then could get in again, and nobody was told. `db:restore` and `db:restore-host` now end with that step and the time of the backup, `db:restore` names the people who differ from the replaced database when it can read a copy of it (the replaced database itself is never started or changed), and every sign-in from before the restore is ended (each person signs in once more). `rotate-keys.sh` ends open pairing codes too. A name shown by `pairing-code.sh`, `break-glass-admin.sh` or a restore is cleaned of signs that a terminal would obey; Gujarati names stay as they are. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#in-place-restore-of-the-same-instance).
- **The pre-printed invoice shows a discount or surcharge, and its amount in words names the paise (WH-756, migration 317 `print_words_with_paise`).** "Discount 500.00" or "Surcharge 500.00" prints above the total, in a place where the form has no text; one too long for it (a discount from 1000000.00, a surcharge from 100000.00) keeps the invoice off the form, named in `skipped` with the field `discount`. 9884.50 is written "Nine Thousand Eight Hundred Eighty Four and Fifty Paise only"; before, it was rounded to "Eighty Five". Words longer than the line are printed in narrower letters instead of being cut or refused. An invoice without a discount and without paise prints as before. **Operator action:** if your form is not the standard one, print one invoice with a discount and check the place (`DISCOUNT_OFFSET` in `functions/print-invoice-preprinted/index.ts`). [INVOICE_RULES.md](docs/INVOICE_RULES.md), [PRINTING.md](docs/PRINTING.md).
- **A supervisor gets no mobile number of an administrator (WH-764, migration 316 `admin_mobile_from_supervisors`).** As the rule for the user list has always said: not from the table `user_profiles`, the supervisor picker, the details of a GRN or dispatch, or the phone's copy; name and role stay, and so does the contact in Help and under "No customer linked". After the upgrade each supervisor's phone reads its copy anew once. The written contract now says what the reports have always done: staff read paid and pending figures there. [STAFF_GRN_POLICY.md](docs/STAFF_GRN_POLICY.md), [API_CONTRACT.md](docs/API_CONTRACT.md).
- **A customer account reads less from the tables, and a changed name follows the rule of the sign-up (WH-764, migration 315 `customer_reads_and_new_names`).** `dispatch` and `invoice` no longer show the internal numbers of the staff who made, changed, accepted or deleted the document; `dispatch` is granted by column now, so a program of your own that asks it for `*` must name its columns. A customer account reads no row of `grn_images` and `dispatch_images` (its photos come with `get_grn_details` and `get_dispatch_details`, as before) and still opens the photo files. `goodsreceived` and `customers` wait for an app that names its columns. A new name or display name is cleaned as at sign-up, and an empty or not allowed one is refused; names stored earlier stay. [STAFF_GRN_POLICY.md](docs/STAFF_GRN_POLICY.md).
- **One login can no longer keep the server busy or fill the disk (WH-752, migration 314 `requests_have_limits`).** An administrator, supervisor or staff member may make 300 PDFs in an hour, every other login (a customer account) 60 (`functions/_shared/pdf-limit.ts`); a PDF that failed is not counted, nor is the accountant pack. Above the number the answer is HTTP 429 with the code `PDF_LIMIT_REACHED`, for every PDF. The eight reports with a first and a last day refuse a range that is empty, runs backwards or is longer than 50 years, lists give at most 5,000 rows, and at most 2,000 connection notes of one login are stored in 24 hours. The app reaches none of these limits by itself. [API_CONTRACT.md](docs/API_CONTRACT.md), [PDF_GENERATION.md](docs/PDF_GENERATION.md).
- **The accountant pack names deleted invoices, gives missing numbers as ranges, and half a year fits (WH-746, migration 313 `pack_names_deleted_invoices`).** An invoice that was in an earlier period's pack and is deleted now stands in the `README.txt` of the pack of the period in which it was deleted, with number, date, customer, amount and day, and with a word when its number was used again; the accountant removes it from the books, the Tally files do not. One mistyped number, or numbers that begin with the year, no longer make the pack fail: missing numbers are given as "first to last" with how many, in `README.txt` and in a small table in `gstr1-working.csv`. The files are compressed while they are made, one after the other (one month: about 0.2 MB instead of 5.7 MB), and a pack that is too large is always answered as such; `generate-accountant-pack` may use 300 MB of memory instead of 150, one pack at a time. The app needs no change. [API_CONTRACT.md](docs/API_CONTRACT.md), [PDF_GENERATION.md](docs/PDF_GENERATION.md).
- **The accountant pack of a whole year no longer runs into the time limit, and a slow server is not answered with advice that cannot help (WH-745, migration 312 `accountant_pack_speed`).** The pack reads only the lots that have stock, were received in the period or were dispatched since it began, not every lot ever received, and shares each tax figure of an invoice once instead of about 12 times. India's date (`business_date`), which reports work out for every row, is no longer a slow function; no figure changes. When the database's time limit is reached all the same, `generate-accountant-pack` answers `503 PACK_TOO_SLOW` ("Try again later") and no longer `PACK_TOO_LONG` ("Choose a shorter period"). An older app shows its general message for the new code. [PDF_GENERATION.md](docs/PDF_GENERATION.md).
- **The app download at a facility without internet arrives on a slow line, and each server program has time limits that fit it (WH-753, no migration).** The download was cut after 30 to 60 seconds and began again from zero; it may now take 15 minutes, and one that broke off goes on where it stopped. A second print of the same kind within 30 seconds is followed to its end, as the first is. The computing limit of 2 seconds is written down with its reason; the accountant pack and the download have 20. "Are you there" is answered without starting a program, and the health check proves at most every 5 minutes, and again after a failure, that one can start. The longer limits and their reasons: `functions/main/worker-limits.ts`.
- **Sensor hub: the planned weekly restart comes every week, and a setting without effect is gone (WH-763, no migration).** The bridge restarted the hub only when a poll fell into the planned minute, about one week in five. It now restarts it once with the first poll after that minute, or up to 6 hours later when the hub could not be reached (`SENSOR_BRIDGE_REBOOT_CRON`, off by default). `SENSOR_BRIDGE_POST_SECONDS` only delayed the alarm: readings are sent as soon as they are taken, as before. The line can stay in `compose.env` or the bridge's own env file; it is ignored. [SENSORS.md](docs/SENSORS.md).
- **The alerts keep their own rhythm, and a night that is cut short keeps its proved backup (WH-762, WH-776, WH-777, no migration).** An alert that repeats once a week, or is posted once, no longer comes again every night during the backup. `db_cache_hit_low` looks at about the last hour instead of the whole time since the counters began, and is not judged during the backup or after a restart of the database. A nightly pass that is cut short after its backup was made and verified counts that backup: no second backup is made and the app is not closed again; only the step that was running is reported as failed. The off-site copy gets the time that is left of the pass. The 5-minute check asks Docker once for all containers and the database once whether it is ready. The support link's log is cut about once a month instead of at every report. `WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS` in `config/compose.env` now holds for `npm run doctor` and for the alerts alike; **who set it in a shell moves it there**. No timer has to be installed again. [MONITORING.md](docs/MONITORING.md).
- **Long report PDFs no longer fail each other, and the page estimate fits GST invoices (WH-755, no migration).** A report PDF of more than 50 estimated pages is now made alone, as the other PDFs are; one above 120 is refused with "Document is too long to print", and a failing renderer is answered 503 "PDF renderer unavailable". A GST invoice's pages were estimated 40% too low (48 for 78), so a long one was made beside others: with CGST and SGST the limit of 120 pages is now reached at about 1,500 lines. The temperature report and the sorting of reports prepare their date and text rules once. [PDF_GENERATION.md](docs/PDF_GENERATION.md).
- **A print job stuck at the printer can be cancelled, and no paper is printed without a true record (WH-754, no migration).** A job of a printer that is off or has no paper became `unknown` after about 40 seconds and could no longer be cancelled, while CUPS kept it and printed it later; `cancel-print-job` now stops it, and the row becomes `cancelled` only when CUPS confirmed it. A print that cannot be recorded is not sent (`502 PRINTER_FAILED`), a start or end number is checked for length and form first (`400 INVALID_RANGE`), and a `request_id` can use only the record of the same kind and range (`409 REQUEST_ID_REUSED`). The log of the print functions no longer holds the person's name or numbers as they were sent. The printer status question ends after 5 seconds. Update the app too: it offers Cancel for such a job. [PRINTING.md](docs/PRINTING.md).
- **The GRN picker of a new invoice, the payment filter of the invoices and the dispatch search work out less for a page (WH-743, migration 311 `lists_checked_once`).** `get_invoiceable_grns` checked every GRN twice, once for a total; the GRNs with a free dispatch line are now found once, and GRNs of the same date keep a fixed order. `get_invoices_list` with a payment filter adds up the payments once. A dispatch search with many hits sorted by number reads the page along the list's index, and a word of one or two letters beside a longer one is tested only on what the longer one finds. The same rows are found as before; a search of one or two letters alone is not faster.
- **Deleting a GRN or a dispatch no longer holds up the other saves (WH-742, migration 310 `saved_answers_by_document`).** Tapping Delete on a GRN that left in many dispatches multiplied its dispatch lines with its stock movements, photos and order lines, only to say that dispatches exist; its dispatch lines and invoice lines are now counted by themselves. Deleting a dispatch or a GRN finds the saved answer of its create or edit through an index instead of reading every kept answer, among them those of all rack changes, which stay kept. Every refusal and its text is as before.
- **A dispatch from an order writes the order once, and a preview that cannot touch an order no longer holds up other saves (WH-750, migration 309 `order_written_once`).** Every changed order line stored two full copies of its order in the history log, also when only the time stamp moved. Now an order gets a history entry only when something other than its time stamp changed; who changed which line stays in the order's own history, as before. A dispatch lowers all its order lines together and writes the order once; adding, changing or removing a line and deleting a dispatch write it once too. The preview of a dispatch whose lots are on no open order answers at once with no effects instead of trying the whole save; too little stock or a number in use is then refused by the save, with the same text. No answer of a save changes; an older app works as before. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Accepting a held GRN no longer saves rates that staff put into it (WH-751, migration 308 `held_grn_rates_of_managers`).** Staff may not set a rate, but a request made by hand could put one into a GRN on the Held item page, which does not show it, and the manager's Accept saved it, even for all customers. Such rates are now dropped, also for GRNs that wait already; the GRN is accepted as before and the history log says which rates were dropped. Rates that an administrator or a supervisor recorded are saved, whoever accepts. The size limit of a held item (64 KB) also counts the refusal and the request key. [STAFF_GRN_POLICY.md](docs/STAFF_GRN_POLICY.md).
- **An invoice takes the customer's name and the GRN number from the store's records, and one save writes one history entry for each document and line (WH-749, migrations 306 `invoice_names_from_records` and 307 `invoice_history_once`).** Both came from the phone, so a request made by hand could print another name beside the customer's GSTIN; what a phone sends in the two fields is now ignored. An edit keeps the name saved with the invoice while the customer stays. A new invoice of 5 lines left about 20 entries in the history log (each step of the save, with zeros first) and now leaves 6 with the final amounts; an edit writes only what changed, so the accountant pack no longer lists an earlier invoice that was saved again without a change. No amount changes. The prefix of the year is read from one invoice instead of counting all of them. [INVOICE_RULES.md](docs/INVOICE_RULES.md).
- **An upgrade no longer stops half way over a slow photo store or a Docker that does not answer (WH-757, no migration).** The photo store (Storage) now really has the 180 seconds that setup waits, to update its own tables; a normal start is not slower. `maintenance.sh on` said that the app was closed when Docker had not answered; it now says that nothing was closed, and the upgrade (and a backup) stops before it changes anything. The same holds for keeping and putting back the images of the way back. `--db-memory 1` writes the default values (`shared_buffers` 128 MB, before 256 MB); an installation that was given 1 earlier keeps 256 MB until setup is run with the option again.
- **An upgrade no longer fills the disk with old images, and no longer needs the internet while the facility is closed (WH-757, no migration).** After an upgrade that succeeded only the images of the running release and of the one kept for the way back remain; each older one is removed by its exact name or digest, never one that a container uses or that is not certainly this project's. Setup uses the list and the signature checks that were made before the closing, so a line that drops meanwhile no longer leads to a build on the host. Only images that changed and are used here are downloaded, and the copies for a lost host are written after the API is open again; when one cannot be written or signed (a full disk), the upgrade goes on, says so again at its end, and the next setup or upgrade tries again. The first upgrade to this release still writes those copies while it is closed, because the installed `upgrade.sh` runs it.
- **The history log also says who gave or took away a login's customers, changed a GRN's rate or deleted a photo (WH-748, migration 305 `who_changed_what`).** Each writes one small entry with the old and the new value, the person and the time; a rate saved again unchanged writes none, and a deleted photo leaves its file name, not the picture. New entries for GST details, an item's tax mark, the legal details and the ledger names hold the same kind of person number as all others; how to find the name for old ones is in [CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md#audit_log-retention). Changes from before the upgrade are not in the log.
- **The temperature record keeps a silent or too-warm time that lasts longer than 90 days (WH-747, migration 304 `sensor_record_goes_on`).** When the raw readings were
  deleted, a longer gap disappeared from the temperature report (it said 100 % covered) and a longer too-warm or too-cold time started
  later each day. The true start now stays. The upgrade puts gaps that were lost back from the hourly rows, in whole hours; it does not
  repair the start of a too-warm or too-cold time that was already shortened. The 5-minute sensor check reads about the last hour again,
  not the whole time a stretch is open, and a report with many short stretches is made faster. `get_sensor_hourly` can answer one row
  a day or a week (`p_bucket`).
- **Everyday reads use an index, and the database no longer compiles queries (WH-741, migration 303 `indexes_for_everyday_reads`).** The next number of a GRN or dispatch series, the removal of a photo by staff, "Recently dispatched", the newest activity of the dashboard, each sign-out and the question whether a save arrived read a whole table; each now reads a few rows. Answers and suggested numbers do not change. Nine indexes that repeat another or that no query uses are gone; the pair of dispatch and lot stays unique. `jit` is off for the whole database (`docker/docker-compose.yml`): for short queries it cost more time than it saved. The upgrade builds six small indexes while the app is closed.
- **A GRN print range prints the numbers a person reads in it (WH-744, migration 302 `print_range_numbers_and_index`).** Numbers were compared as text, so once they have different lengths 9998 to 10002 found nothing, and 1200 to 1210 also printed 12000 to 12099. They are now compared as numbers, as dispatches are since migration 151, also behind a prefix with "/" and a year. A single number and the standard rule (a letter and four digits) print as before. One dispatch or a dispatch range is found through an index instead of reading every dispatch. The database function `cancel_print_job`, which marked a job as cancelled while it printed, now changes nothing and always refuses; the app stops jobs with the function `cancel-print-job`. An app of the oldest version still allowed calls the old function and shows that the job could not be cancelled; the function goes when the minimum app version rises. Released together with WH-732. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **A facility without internet can be set up and upgraded from the offline bundle (WH-739, no migration).** Setup and upgrade refused the bundle's own images because the online signature check (`cosign`) cannot run there, and then tried to build them. The bundle's own signature now takes its place, only for the images it lists and only when a release key that the checkout lists made it; with a bundle nothing is downloaded and nothing is built. The bundle also carries the official postgres image in which every backup is proved, so the nightly proof and the proof before an upgrade work without internet (the file grows by about 25 kB: the layers were in it already); a bundle without it is refused. An upgrade removes the unpacked bundle however it ends, and folders that earlier ones left. The guide has a new step: compare `source.bundle` with the signed list before you clone it. `upgrade.sh --unsigned` no longer downloads `cosign` while the facility is closed. A bundle of an earlier release cannot set up such a facility: take the first release with this change; `upgrade.sh --from-bundle` of v0.8.0-rc.3 or later moves to it. The bundle is made on demand by the maintainer who holds the release key, not with every release. Not tried yet on a machine without internet. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#local-only-facility-no-domain-no-internet).
- **One changed rate no longer makes every phone load all lots again (WH-737, migration 300 `sync_item_rate_in_parts`).** A new rate for an item with more than about 2,000 lots told every phone with an offline copy to load all lots of the facility again, once for each rate saved. `get_sync_changes` now sends only the lots whose rate can still change (on no invoice, no rate of their own GRN), in parts when they are more than a page, and a rate changed several times once. The rates of a page of lots and the "photos missing" marks of a page of GRNs are worked out in one query. The feed format stays 8 and the rows are the same; a position may lie inside one transaction, so an older app works unchanged. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **A refused offline edit of a GRN no longer holds up other saves while the field at fault is looked for (WH-737, migration 301 `grn_edit_fewer_tries`).** `apply_grn_changes` tries the first 10 changes alone and lists the rest under the refusal of the whole edit; opening a held edit tries none. Whether a GRN was imported is answered by an index.
- **The import of past years takes minutes, a dry run no longer stops saving, and an import always says how it ended (WH-736, migration 299 `import_speed_and_conflicts`).** The import finds its lines through indexes and counts its tables as it fills them; what it saves is unchanged, and an invoice's lines are now saved in the order of the file. A customer that exists with other details is a skipped conflict naming the field (it was a database error that stopped the import). The answer of `import_batch` no longer has the key `rows`. A new index serves the check for a mobile number in use. `scripts/import.sh` gives the reason and exit status 1 when the database program ends early; when only the statistics could not be refreshed, the import counts as done and it says so. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md).
- **A payment is recorded only for the customer the form showed (WH-775, migration 297 `payment_for_the_customer_shown`).** A payment form that stayed open while somebody moved the unpaid invoice to another customer's GRN put the payment on the other customer's invoice, and nobody was told. `record_payment` takes a last, optional parameter `p_expected_customer_id`; when the invoice has another customer by now, nothing is recorded and the answer is `INVOICE_OTHER_CUSTOMER`. An app that does not send it works as before. Upgrade the app in the same window: only an app that sends the customer is protected. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **The activity of one customer reads only that customer's payments and dispatches (WH-782, migration 296 `customer_activity_own_payments_and_dispatches`).** `get_customer_activity_detail` read all payments and invoices of the facility for one customer, and for a customer with many GRNs the dispatches again for every month, so it became slower every month. No figure changes, and who sees what stays as it is.
- **The statement, the dues and the stock aging of one customer read only that customer's rows (WH-740, migration 295 `one_customer_dues_and_aging`).** `get_customer_statement`, `get_customer_dues_for` and `get_stock_aging_report` with a customer read the invoices, dispatches and payments of the whole facility first. No figure changes. `get_customer_dues`, the list of all customers, no longer becomes several times slower from the sixth call on one database connection, where it could stop at the time limit.
- **GRN activity of one customer opens fast with years of history (WH-731, migration 294 `customer_grn_activity_own_grns_only`).** `get_customer_grn_activity` worked out lots, invoices, dispatches and photos for every GRN of the facility before it looked at the customer; now only for that customer's GRNs in the dates asked. No figure changes. GRNs of one day may come in another order in the answer and on the PDF (no order was promised), and the lines of a GRN are now always in item name order.
- **An invoice printed again on the pre-printed form shows the GSTIN and address it was made with (WH-733, migration 292 `preprinted_invoice_keeps_saved_customer`).** The form took both from the customer's record of today, so after a change of the customer the paper differed from the first print, the PDF and the accountant pack. A document made with the GST details now prints the GSTIN and address saved with it, still without the PIN code; the mobile number is today's. An invoice made before the GST details prints the customer's record, as before. A GSTIN that is not valid stays off the paper: the field was filled with it until now and is empty from this release, as in the PDF. [INVOICE_RULES.md](docs/INVOICE_RULES.md).
- **A print range of more than 100 papers prints nothing and says so (WH-732, no migration).** The three print functions printed the first 100 of a longer range and answered "sent", so the rest was missed. Such a range is now refused before anything is printed (`422`, code `TOO_MANY_DOCUMENTS`, `max` 100): "Nothing was printed. At most 100 invoices can be printed at a time. Choose a smaller range." Exactly 100 print as before; cancelled invoices and numbers that do not exist do not count, and a request can no longer ask for more. An older app shows that sentence or its own "could not print", never "sent". [API_CONTRACT.md](docs/API_CONTRACT.md), [PRINTING.md](docs/PRINTING.md).
- **The order history is fast for every customer, and follows each lot (WH-729, migration 291 `order_history_knows_lot`).** `get_order_change_log` reads only the asked customer's entries, no longer shows quantity changes nobody made when an order holds two lots of one GRN with the same item and mark, and never takes figures from another customer's GRN. Three things are missing from the list on purpose, because they cannot be told for sure: an older quantity change that fits several lots of the order; after the upgrade, the first change of each such look-alike lot that was already in an order; and the first change of a line after an old dispatch was deleted, when its entry does not say how much it had taken. An older deleted dispatch that fits several lots is shown, with rack and weight blank. The stored history itself is unchanged. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **The monitor says when unknown numbers have used up their share of the sign-in SMS (WH-771, no migration).** Two new alerts, `sms_unknown_share_hour` and `sms_unknown_share_day`, posted at most once a day while they last: people the facility knows can still sign in, new people get no code. Before, only the whole ceiling was reported (`sms_ceiling_reached`), which strangers no longer reach alone since WH-728. [MONITORING.md](docs/MONITORING.md#sms-delivery-and-the-clock).
- **A stranger can no longer use up the sign-in SMS of a facility (WH-728; no migration, `migrations/definitions/operator_prepare_otp.sql`).** Numbers the facility does not know get at most half of the hourly and of the daily SMS ceiling, rounded up; the rest stays for known phones, at existing facilities too. A new facility set up without a terminal gets 60 SMS an hour (it kept 300), and a facility that sent no code for a week is no longer taken for a new one. A stored `otp_unknown_hourly_cap` below the hourly ceiling stays. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#authentication-and-otp-limits).
- **A paid invoice stays with its customer, and one of two GST documents stays on its GRN (WH-726, migration 290 `paid_invoice_keeps_customer`).** An edit could move a paid invoice to another customer's GRN: the payment then counted for that customer, and the first customer's goods could be billed again. `update_invoice` now refuses it (`INVOICE_HAS_PAYMENTS`, with the saved GRN and customer); another GRN of the same customer is allowed as before, and the payment stays. One of the two live documents of a GST pair can no longer be moved to another GRN alone, paid or not (`INVOICE_PAIR_OTHER_GRN`, new). Unpaid invoices and every other edit work as before. An invoice moved by mistake before this release is not changed: delete the payment, move the invoice, record the payment again. **Operator action:** upgrade the app in the same window; an older app shows the refusal in English or as a general message. [INVOICE_RULES.md](docs/INVOICE_RULES.md), [API_CONTRACT.md](docs/API_CONTRACT.md).
- **An edited invoice refuses a discount that is not a number (WH-727, migration 289 `invoice_amounts_are_numbers`).** `update_invoice` stored `NaN` as a discount when a request was written by hand (the app never sends it): the invoice's total and every sum that holds it (Customer dues, reports) became unreadable, and a payment of any amount was taken. An edit now checks the discount as the first save does (`Invalid invoice data` with `validation_errors`; also a number outside -99999999 to 99999999), and the table refuses a discount, total, tax or labour that is not a number. **Operator note:** an upgrade stops, changing nothing, when an invoice already holds such a value, and names it: open that invoice in the app, enter the right discount and save it (delete a cancelled one), then make and verify a new backup and run the upgrade again. [INVOICE_RULES.md](docs/INVOICE_RULES.md).
- **The USB drive that stays plugged in gets every night's backup by default, without a second backup (WH-712, no migration).** The daily copy had to be asked for with `--daily`, so a facility that did not know the option had a copy only when somebody plugged the drive in, and was told after 7 days. `backup-usb.sh setup` now switches it on. The copy no longer runs at midnight with a backup of its own: once an hour the host looks whether the nightly pass has made and proved a backup the drive was not given yet, and copies that one. So there is no second full backup, the app is not closed a second time, and the 7 backups on the host are 7 different nights. A night whose backup was proved is copied also when its clean-up or off-site copy failed; a night whose backup failed copies nothing. While the daily copy is on, `offhost_copy_missing` and `npm run doctor` warn once the last good copy is 2 days old (7 days with it off; `WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS` still sets your own number). Cold-room alerts go on during a copy to the drive, and the lock it holds counts as stuck after 6 hours instead of 2. **Operator action:** if you use a USB backup drive, run `sudo bash scripts/backup-usb.sh setup --state <state>` once after the upgrade and leave the drive plugged in; to keep the daily copy off, add `--no-daily` (an earlier release did not record whether "off" was your choice, so type it once more). Until setup has run, nothing changes there: an installation without `--daily` copies only when the drive is attached, one with `--daily` keeps its midnight run and its second backup (and is already warned after 2 days), and `root_copy_stale` reminds you weekly. The daily copy needs the nightly backup: without its timer, run `sudo bash scripts/watch-timer.sh install --state <state>` as well. [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#usb-backup-drive).
- **The times in the cold room and silent sensor alerts are India time (WH-723, no migration).** They were in UTC, so an alarm of 02:40 at night read 21:10 of the day before, and did not agree with the temperature report. The alert, the silent sensor alert and the post for an excursion that is over now say "23-12-2026 02:40 India time", as the report does and with the same minute, whatever time zone the host is set to. Only the text changes: an alert that stands during the upgrade is not posted again. [MONITORING.md](docs/MONITORING.md#what-it-checks).
- **Cold-room alerts go on during the nightly backup, and an excursion that was over before a check could see it is posted afterwards (WH-713, no migration).** While the daily pass held the operator lock (hours, with the backup's check, the clean-up and the off-site copy) the checker judged no sensor, so a room outside its limits was posted only when the run was over, and one that had come back by then never. `sensor_range`, `sensor_silent` and `sensors_stale` now run through the whole pass. While the backup has the services stopped that take the readings in, and until the bridge has sent what it kept, a quiet sensor or hub is not reported as silent and a standing sensor alert is not cleared for want of a reading. An excursion that began and ended while no check could run (a setup, a restore, an upgrade, a stop, a checker that was off) is found in the stretches of the temperature report and posted once under `[CLEARED]` as a "Past temperature alarm", with its highest or lowest reading and its times. The first run after the upgrade looks back to the last check before it, a day at most, so older ones are not posted. **Operator action:** none. [MONITORING.md](docs/MONITORING.md#what-it-checks).
- **A customer account's dispatch list carries each item's GRN id (WH-563, migration 271 `customer_dispatch_list_items_carry_grn_id`).** `get_customer_dispatch_list` adds `dispatches[].items[].grn_id`, so the app can link to a GRN the account may open (`can_open_grn`). Nobody can open more than before. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Customer reports and dispatch views say whether this person may open each dispatch or GRN (WH-551, migration 270 `customer_answers_say_can_open_grn_and_dispatch`).** `get_customer_activity_detail` (`recent_dispatches[].can_open` via `warehouse_security.can_open_dispatch`), `get_dispatch_details` (`items[].grn_details.can_open`), `get_customer_dispatch_list` (`dispatches[].items[].can_open_grn`) and `get_customer_dispatch_activity` (`dispatches[].items[].can_open_grn` via new helper `warehouse_security.can_open_grn`) return false for a customer account on a deleted document or one of a customer it does not hold, so the app no longer offers a link that is refused. Nobody can open more than before. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Changing a dispatch of another customer's goods marks the GRN customer's kept money figures as out of date (WH-548, migration 269 `money_marks_for_dispatch_grn_customer`).** `warehouse_sync.log_change()` now emits a `'money'` stale mark for the customer of each line's GRN in addition to the dispatch's customer on every `dispatch` or `dispatch_trl` change, so when a dispatch made for customer Y carrying customer X's lot changes (such as `disp_date` or `deleted_at`), X's phone and administrators' kept rows for X refresh rent-not-yet-billed figures. Feed format stays `8` and no stored data changes. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Cross-customer direct-dispatch order bookkeeping always targets the lot's GRN customer (WH-555, migration 268 `cross_customer_dispatch_order_bookkeeping`).** Deleting or editing down a direct dispatch made for customer Y from customer X's GRN after full consumption (`ON DELETE SET NULL` on `dispatch_trl.source_order_item_id`) or when X's order was no longer `OPEN` previously restored X's lot into Y's `OPEN` order (or created one for Y), and editing up/adding a line on Y's direct dispatch queried Y's `OPEN` order instead of X's. `warehouse_security.restore_to_order` now restricts order lookup, creation and fallback GRN customer name to the lot's GRN customer, `delete_dispatch_with_order_cleanup` passes `gr.customer_id` instead of the dispatch customer, and `update_dispatch_smart` restores and takes from the lot's GRN customer's `OPEN` order and guards source-order reopening by GRN customer ownership. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **`public.dispatch_trl` no longer exposes `source_order_item_id` or `cart_quantity_consumed` to direct `authenticated` reads (WH-549, migration 267 `dispatch_trl_hide_order_columns`).** A direct dispatch made for customer Y from customer X's GRN (WH-537) consumes X's open order and records those two columns on Y's `dispatch_trl` line, so Y's customer account could read X's order line id and consumed quantity directly. Table-wide `SELECT` on `public.dispatch_trl` for `authenticated` is replaced with column-level `SELECT (id, gr_id, gr_trl_id, disp_id, disp_qty, source_type)`; `service_role` and `supabase_admin` (`SECURITY DEFINER` RPCs) keep full access so staff answers and order bookkeeping are unchanged. No stored data changes. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **The customer reports count a dispatch for the customer whose goods it took (WH-547, migration 266 `reports_count_dispatches_by_grn_customer`).** A dispatch made for customer Y from customer X's GRN (WH-537) lowered Y's figures in the customer activity report, not X's: X's month-end stock stayed too high for good and Y's fell, even below zero. Now `get_customer_activity_detail` (dispatch totals, monthly dispatch figures and month-end stock, recent dispatches), `get_all_customer_activity_summary` (dispatch count, last activity) and `get_customer_stock_summary` (last dispatch) count each dispatch line for its GRN's customer, and Y's figures do not count it at all. No stored data changes. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Atomic GRN delivery in `get_sync_changes` across overlapping server saves (WH-418, topic migration `sync_grn_atomic_closure`).** When an older unrelated transaction holds the sync safe mark open or `p_limit` splits catch-up pages, a GRN touched on both sides of the boundary could previously materialize header/lines from the newer transaction without its sibling deletes, adds, photos, rates, or replacement entries. `warehouse_sync.log_change()` now tags `grn_id` across all GRN-family tables (`grn_images`, `grn_rates`, `grn_replacements`, and `lot_rate` for `'grn:'`/`'lot:'`, with backfill and partial index `warehouse_sync.change_log_grn_xid`), `warehouse_sync.expand()` restricts `grn_lock` fan-out to `goodsreceived`, `goodsreceived_trl`, and `grn_lock`, and `public.get_sync_changes(p_position, p_copy, p_limit DEFAULT 2000, p_after_reload DEFAULT false)` closes over all committed GRN-family changes visible in the snapshot for any GRN in the page (and for all committed GRN-family changes at or after `position` when `p_after_reload` is true at the safe mark) without advancing `position` or `as_of` past the safe mark or leaking premature `money` marks. Feed format remains `8` (existing 2- and 3-argument callers continue working unchanged). [API_CONTRACT.md](docs/API_CONTRACT.md).
- **`scripts/install-cosign.sh` no longer gives up on a slow download, and a retry carries on (WH-289, no migration).** The 146 MB cosign download was cut after a fixed 300 s, so a line under about 490 KB/s could never finish, and each retry started from zero (the CI run of PR #230 met this at 311-343 KB/s). Now an attempt is given up only when it stalls (`--speed-limit 50000 --speed-time 60`, ceiling 3600 s per attempt), and the retries (a loop, up to 30 attempts, 4 without any new bytes, 2 hours in all, with a pause of 3 s growing to 15 s; they cover dropped connections and HTTP 408, 429 and 5xx, never 404 or 403) resume the same temporary file with `--continue-at -`; a server that ignores the range is started again from zero, and a stale partial file from an older run is removed. The pinned SHA-256 check is unchanged. When the download still fails, the message of the script and the warning of `setup.sh` now say that the release images will NOT be signature-checked and how to check them later (the install command again, as the upgrade printed it, or `bash scripts/install-cosign.sh` from the checkout; WH-290: the message names the HTTP code or curl error that failed, and a write error points at the disk or permissions). [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md), "Check the image signatures".
- **The pooler can be switched off after it has been used (WH-284, no migration).** Supavisor creates its own five tables in `_supabase` (`_supavisor.tenants`, `users`, `clusters`, `cluster_tenants`, `schema_migrations`) at its first start, in 2.9.13 as in 2.10.1, and `bash scripts/pooler.sh off` refused to remove a `_supabase` that held any table, so a pooler that had run could not be switched off. Plain `off` now changes nothing in that case and names `bash scripts/pooler.sh off --drop-metadata`, which first saves a copy of `compose.env` and a dump of `_supabase` in `config/`, then removes them with the database. Anything else in `_supabase` still makes off refuse (`scripts/drop-pooler.sql`). See [Pooler (optional)](docs/OPERATOR_INSTALL.md#pooler-optional).
- **A refused pooler switch-off no longer leaves the pooler down (WH-285, no migration).** `bash scripts/pooler.sh off` (and `off --drop-metadata`) stopped and removed the supavisor container before `scripts/drop-pooler.sql` refused, so a refusal (another relation or schema in `_supabase`, or an open connection) left the pooler down while `compose.env` still said `POOLER_ENABLED=true`. Off now runs the script's refusal checks first, read-only, before it saves, dumps or stops anything (while supavisor runs healthy, only its own connections are left out, named by user and `application_name`), and a refusal there changes nothing. If the removal still refuses after the stop, supavisor is started again if its container was there (healthy or still starting), and the message says whether the pooler is on, down (switch it on again with `bash scripts/pooler.sh on`, also when the removal stopped part way) or was already stopped, and names the compose.env copy and dump it left in `config/`. See [Pooler (optional)](docs/OPERATOR_INSTALL.md#pooler-optional).
- **The stored-files report of the upgrade preflight reports again (WH-241, no migration).** Run from the preflight's temporary copy, the check was refused by the compose guard ("belongs to another checkout") and printed "FAILED to read" on every upgrade, by tag, `--ref` or bundle. The preflight now has the check reach the database through the installed checkout's own `scripts/compose.sh` (found as the checkout `upgrade.sh` ran from, and used only when it is at the commit being upgraded from); the guard in `scripts/compose.sh` is unchanged and still refuses a project that belongs to another checkout. The check's own query also had an ordering the database refuses (`ORDER BY 1 COLLATE`), which this fix brings to light; it is corrected.

- **An edit of a GRN must leave it with a sender name and a supervisor; fas-sync and the history import fill a missing sender with the customer's name (WH-248, migration 208).** `update_grn` refuses an edit whose result has a blank sender name (`SENDER_REQUIRED`) or a supervisor without an id or a name (`SUPERVISOR_REQUIRED`), whatever the GRN held before; this replaces WH-233's "an edit may leave them as stored". Two saves may still leave an empty or half-filled value as it is: `fas-sync`'s updates (recognised as `save_grn` recognises fas-sync), and a save that changes only the rates (`p_rates` sent, and nothing `update_grn` would write on the GRN, its lines or its photos differs from what is stored, by `warehouse_security.grn_save_keeps_stored`; values the server stores or reads alike count as the same, such as names differing only by white space at their ends, '' and nothing, another time on the same India day, an empty pricing mode as Monthly and an empty Leon as false; an empty line weight is a change, as are another India day, spaces at an end of an item name, packaging or rack, and a package mark sent only as `packageMark`; an imported GRN's rates save keeps the comparison of migration 190; WH-250, WH-251). WH-233's rules still apply to both. A GRN that `fas-sync` creates with no sender gets the customer's name as its sender name instead of an empty one, and the history import does the same for a GRN whose sender is blank in `grns.csv` (its supervisor stays empty); a file imported again still finds those GRNs already there. Rows already stored are not changed. The edit rule and fas-sync's default are in `migrations/definitions/update_grn.sql` and `save_grn.sql`; the import's default and the shared comparison are in the migration. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **A GRN's sender name and supervisor name are stored trimmed, and an empty one as NULL (WH-237, no migration).** `save_grn` and `update_grn` remove white space at either end of these two names (the same characters the WH-231 and WH-233 refusals count as blank); white space inside is kept, and an empty or blank name is stored as NULL instead of `''` or white space. On an edit, a name left out (NULL) still keeps the stored one. The WH-231 and WH-233 checks judge the trimmed name, so an edit of a GRN with a supervisor name but no id that sends that same name with white space added or removed at its ends counts as leaving it as stored; on fas-sync's path, or in a save that changes only rates, that saves; any other edit WH-248 refuses (`SUPERVISOR_REQUIRED`, the supervisor has no id). Rows already stored are not converted. The change is in `migrations/definitions/save_grn.sql` and `update_grn.sql`. [API_CONTRACT.md](docs/API_CONTRACT.md).
- **An edit no longer empties a GRN's sender name or supervisor (WH-233, no migration).** `update_grn` judges only what an edit changes, on the value it would store (an argument left NULL keeps the stored one). An edit may leave the sender name and the supervisor as stored, whatever is stored: empty, half-filled or whole (replaced by WH-248, above: an edit must now leave both filled). A changed sender name must not end blank (`SENDER_REQUIRED`, "Sender name is required"); a changed supervisor (id or name) must end with both an id and a name (`SUPERVISOR_REQUIRED`, "Supervisor is required"), so blanking a supervisor's name is refused and completing a half-filled one saves. Nothing is saved after a refusal. The exemptions of WH-248 (`fas-sync`'s updates and a save that changes only the rates) leave an empty or half-filled value as stored, not a blanking one. The change is in `migrations/definitions/update_grn.sql`, so it reaches a facility with its next setup. The app's Edit GRN form already refuses both, and shows the same texts for these codes.
- **The GRN list and the GRN item list filtered by invoice state answer in about half the time (WH-198, migration 207).** The state of every GRN with a live invoice is worked out once per read (`warehouse_security.invoiced_grn_states`) instead of once per row; the rows, counts, totals and order are the same, with "Invoice goods as they leave" on or off.
- **A deleted GRN is no longer printed on the preprinted form (WH-186, migration 194).** The GRN range print did not skip a deleted GRN; it now does, and a range of only deleted GRNs prints nothing, as an empty range always did.
- **Customer dues and the customer statement open fast with years of history (WH-187, migration 193).** The figures of every GRN not yet invoiced are worked out in one pass (`warehouse_security.not_invoiced_grns`) instead of one invoice form per GRN; every figure, the estimate at today's rates included, is the same as before, and nothing is stored. On a test set of 32,000 GRNs and 3,200 customers `get_customer_dues` went from about 9 s to 0.7 s.
- **A new `functions` container boots with no internet (WH-130).** The functions image now carries the edge runtime's module cache (the `@types/node` typings a `node:` import needs), filled at image build, so printing, sign-in codes and the central exchange work after a container is re-created while the internet is down. Installs must rebuild or pull the functions image (`bash scripts/build-images.sh`); an older image still needs the internet the first time.

- **A backup killed while the API was closed no longer leaves the facility closed to phones (WH-97).** `backup.sh` adds the kernel's boot id to `config/maintenance-owner`, and `maintenance.sh on` removes that file. The checker runs `bash scripts/maintenance.sh off` itself, once, when the owner file names a backup that is gone (another boot, or no `backup.sh` with that pid), no upgrade is recorded, nothing holds the operator lock, the host has been up 15 minutes and the database and services are up; it posts one `[REOPENED]` message. Otherwise `upgrade_interrupted` stays and names the command. [MONITORING.md](docs/MONITORING.md), "Self-healing".
- **The stock aging PDF shows the packaging word beside the item (WH-125).** Each line of the customer's stock aging PDF reads "Egg · Box" or "Egg · Trey", so two items with one name are told apart. No migration.

- **A GRN weight is at most 9999 on the server too (WH-56).** `save_grn` refuses a line over 9999; `update_grn` refuses a new line, or a saved line whose weight is being changed, over 9999 ("Weight must be at most 9999 for item ..."). A saved line with an older, larger weight is accepted unchanged until its weight is edited. Definition files `save_grn.sql` and `update_grn.sql`, no migration (152 is not used).

- **The audit log is insert-only, and a failed audit write is reported (WH-115, migration 155).** A save still goes through when its audit row cannot be written, but the failure (table, row id, action, error) is now recorded in `warehouse_security.audit_write_failures` and the monitor posts `audit_write_failed` once a day while it keeps happening. `audit_log` and its partitions can no longer be updated or deleted by the service role or any other role (it keeps SELECT and INSERT); only the retention job removes rows, after 8 years. Partitions it creates get SELECT and INSERT only. `docs/OPERATOR_INSTALL.md` said 24 months for the audit log; it is 8 years (2,920 days). Not applied anywhere yet.

- **Deleting a dispatch gives back only what it served on its source order (WH-129, migration 156).** The delete trigger no longer sets every line of the source order to fulfilled 0 / pending; a line served by another dispatch of the same order keeps its quantity and status, and the lines this dispatch served get back what it took (as `restore_to_order` already did). The order is still reopened; a direct dispatch is unchanged; the order's `dispatch_deleted` entry is as before. A source-order dispatch line from before migration 67 has no record of what it took and is now left as it is (it was reset before). Not applied anywhere yet.

- **A GRN edit without lines no longer deletes the lines (WH-111).** `update_grn` refuses a missing, NULL or empty `p_items` with `{success:false, error_code:'WH409', reason:'GRN_LINES_REQUIRED'}` and the message "A GRN needs at least one line. Delete the GRN instead."; nothing is written. An edit that sends at least one line behaves as before. The app already sends its lines. Definition file `update_grn.sql`, no migration (the number reserved for it is not used).

- **Sign-in access gaps (WH-114, migration 154).** (1) With the facility's own code on, a central sign-in no longer links an unlinked profile found by phone number until a correct facility code is given (`link_required` first; with the setting off nothing changes). (2) A correct SMS code is marked used only when a session or an access-request answer is given: a pending-limited, rejected, disabled or deactivated person is refused as before, and the code stays usable until it expires or its attempts run out. (3) `operator_finish_otp`, `operator_sms_config`, `operator_enrollment_status`, `operator_enrollment_signout`, `operator_break_glass_open` and `operator_review_enrollment` answer `unavailable` (the break-glass check answers false) when `auth_mode` is not `operator`. (4) The service role can call `clear_user_central_identity` (its body let only a signed-in administrator through); `authenticated` keeps its grant. Not applied anywhere yet.

- **A GRN counts as invoiced only when it has a live invoice (WH-112, migration 160).** A live invoice is one that is not deleted and not cancelled: the GRN list filter, the rates step and the invoice move now agree, and migration 160 corrects the stored flags.

- **The first order of a business whose order row was soft-deleted no longer fails (WH-113, migration 161).** It restarts empty; adding a line by order id refuses a deleted business.


- **Print range with a prefix that ends in a digit (WH-173, migration 181).** With prefix `GJ24`, typing `GJ245` printed invoice 245; it now prints invoice 5. Digits alone are still the number (`245` is invoice 245), and the allowed prefix characters do not change. Operator action: none.
- **Two new refusals when an invoice date is edited (WH-174 migration 182, WH-178 migration 184). Upgrade the app in the same window.** `INVOICE_PAIR_OTHER_YEAR`: a GST bill has two documents (tax invoice and bill of supply, with consecutive numbers). Changing the date of one now gives the other the same date, and a date in another financial year is refused for a paired document (delete both and make the bill again). A pair whose two documents were already in different financial years (possible before this release) is treated as two single invoices: no date is copied and nothing is refused. `INVOICE_AFTER_PAYMENT`: an edit that moves an invoice date to a day later than the date of a payment recorded against that document is refused, and so is an edit whose date copy would move the other document of a pair to a day later than its own payment; an edit that leaves the day of a document unchanged is not checked against that document's payments; payments with no date never block an edit. Nothing is written when either refuses. Operator action: none.
### Added

- **SMS spending ceilings are set at setup (WH-119).** `setup.sh` offers 60 SMS sends an hour and 300 SMS sends a day for the whole facility on a terminal (Enter accepts), or takes `--sms-hourly-ceiling N` and `--sms-daily-ceiling N`; a new install without either gets 60 and 300 (`otp_global_hourly_cap`, `otp_daily_provider_attempt_cap`, stored by `scripts/configure-sms-ceiling.sql`). Both count sends as MSG91 requests (a code costs one, two when repeated). The monitor posts `sms_ceiling_reached` once a day while a ceiling is reached. No migration (the number reserved for it is not used). **Operator action on upgrade:** an installation that already sent codes keeps its stored figures and has no daily ceiling until it sets one: `bash setup.sh --operator <your usual options> --sms-daily-ceiling 300` (and `--sms-hourly-ceiling 60` to lower the hourly one from its default of 300). [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md), "SMS spending ceiling".

- **Monitoring: per-sensor alerts (WH-118).** Temperature outside limits for 15 minutes, or silent for 30 minutes (settings `WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES` and `WAREHOUSE_SENSOR_SILENT_MINUTES`), and a daily alert when the sensor bridge dropped readings.

- **Release images are signed (WH-116).** Keyless cosign, GitHub OIDC. `setup.sh` installs a pinned, checksum-verified cosign into the state; an upgrade to a signed release refuses on a host without it (the message says how to install, or pass `--unsigned`, which is logged), a bad signature is always refused, and older unsigned releases are unchanged. The operator guide states what a backup contains and the ten-year key lifetime with the rotation steps.

### Changed

- **The picture of a saved photo can no longer be replaced (WH-774, migration 298 `saved_photo_file_stays`).** An administrator or supervisor could overwrite, move or rename the file of a saved GRN, dispatch or held-item photo through the storage service, with no record. Now nobody signed in can, nor put a file where a saved photo's file is missing, nor ask for a signed upload address; any way of sending a file other than the plain upload the app uses is refused. A photo still being sent, and deleting a photo and adding a new one, work as before. No app change. The rule arrives with `setup.sh`, so with the upgrade. [STAFF_GRN_POLICY.md](docs/STAFF_GRN_POLICY.md).
- **The GRN list opens quickly however many GRNs there are (WH-730, migration 293 `grn_items_page_first`).** `get_all_grn_items` finds the GRNs of the page first and reads only their lines, and its search uses the word indexes. On 30,000 invented GRNs the first page went from 1.1 s to about 0.01 s. No answer, order, filter or grant changes. One new index, built during the upgrade.
- **The Statement and Customer dues take payments that name no invoice off what is due (WH-578, migration 273 `dues_subtract_unmatched_payments`).** With Record payments on, `figures.invoices_amount` of `get_customer_statement` and `invoices_amount` of a `get_customer_dues` / `get_customer_dues_for` row (and so the dues `totals`, the order and who is listed) are the due on live invoices less the customer's unmatched payments, never below 0; the new `invoices_unpaid_amount`, `unlinked_taken_off_amount` and `advance_paid_amount` carry the rest (null with Record payments off, where nothing is taken off); `unlinked_paid_amount` keeps its meaning. A customer fully covered with no goods leaves the Customer dues list. An invoice's own paid, due and status do not change. The Statement PDF prints "Already taken off" and "Paid in advance" lines instead of "Paid, not matched to an invoice". New `warehouse_security.due_after_unmatched` holds the rule (not an RPC); `get_customer_dues` and `get_customer_dues_for` are not redefined.

- **Storage image v1.95.0 to v1.98.5 (WH-291, Dependabot #236). Storage migration 81.** Fixes in the notes: verified results in the JWT cache, a deadlock in concurrent upload permission checks, an upload that is cut off now stops and removes its half-written file, and pubsub reconnects. Storage applies one new migration of its own at start, `s3-multipart-uploads-parts-index` (a concurrent index on a table this install does not use, so empty and quick); `docker/storage/migrations-head.txt` and `DB_MIGRATIONS_FREEZE_AT` move to it. **A backup taken after this upgrade (Storage migration 81) will not restore on an older image; restore it with this release or later.** Keep the backup taken before the upgrade as the way back.

- **No new bill until the GST details are saved with a GSTIN (WH-205, migration 206). Upgrade the app in the same window.** Until an administrator saves Settings, Warehouse tools, GST details with a GSTIN, every new bill is refused with `GST_DETAILS_REQUIRED` (the invoice form, the GRN's create-invoice button and goods invoiced as they leave); nothing is saved and no number is used. A dispatch still saves; only its bill waits. A facility that saved its details as not registered is refused too until it saves a GSTIN. Bills already made are unaffected: they can still be edited, cancelled, deleted and printed, and imported bills are outside the rule. The Registered for GST choice is gone: `set_gst_details` always needs a GSTIN and refuses `registered: false` (22023). New `can_make_bills()` (administrators, supervisors, staff) and `get_gst_details` `data.bills_allowed` tell the app. Operator action: after upgrading, an administrator saves the GSTIN (Settings, Warehouse tools, GST details) before bills can be made. [INVOICE_RULES.md](docs/INVOICE_RULES.md).

- **Optional invoice number prefix, up to 8 characters (migration 175, WH-139).** An administrator can set a prefix (for example `SRT/`) in the invoice numbering rule; the number stays whole underneath, so counting, the suggestion and uniqueness are unchanged, and a facility that sets none keeps plain numbers. The prefix cannot change while the current financial year has an invoice (`NUMBERING_PREFIX_MID_YEAR`). Each invoice stores its prefix (`invoice.inv_prefix`); reads (invoices, both documents of a GST save, payments, GRN, dispatch, customer reads and reports) add `inv_prefix` and `invoice_label`; the PDF and the pre-printed form print the full number (at most 16 characters). Upgrade the app in the same window. [INVOICE_RULES.md](docs/INVOICE_RULES.md).

- **Staff may print** (owner decision, 2026-11-07), and print refusals carry a `code` (`PRINTING_OFF`, `PRINT_FORBIDDEN`, `PRINTER_FAILED`, `PRINT_UNCONFIRMED`). A printer failure now answers 502 `PRINTER_FAILED` (it was 500).
- **The print routes are served** and answer 503 `PRINTING_OFF` only while the `printing` capability is off.
- **CUPS container** creates the right raw queue or fails with a reason, and accepts jobs from the compose networks only.
- **ESC/P2 output fixes** for the GRN, dispatch and invoice forms: bare DC4, page length, one form feed per slip, non-ASCII text printed as ASCII or `?`.
- **Migration 151 also** reads the dispatch print range in natural order.

- Release images: the db and pdf-renderer base digests move to the current builds of the same tags (postgres 18.6-trixie, node 24-trixie-slim) so the images carry apt and libapt-pkg7.0 3.0.4 (CVE-2026-109518, WH-128).
- **Docs match the code (WH-117, WH-47).** Pooler off, alert retry, break-glass for all workers, 8-year audit retention, and `get_items` access corrected.
- **PostgREST v16.6 and jose 6.2.18 (WH-291).** PostgREST now answers an internal server error with a JSON body instead of none. jose (the root test pin and the vendored edge copy `functions/vendor/jose.mjs`) moves to 6.2.18; the functions' calls are unchanged.

### Security

- **Node.js, Python and Chrome with their published security repairs (WH-794, no migration). Every installation should update.** The PDF renderer moves from Node.js 24.22.2 to 24.24.0 and from chrome-headless-shell 155.0.8059.84 to 159.0.8154.112, with puppeteer-core 26.1.0, the version its makers name for Chrome 159; the sensor bridge from Python 3.15.0 to 3.15.3. All are pinned by the digest or checksum of the maker. Deno, inside the edge runtime, stays at 2.1.4: no published version of the edge runtime holds a newer one. Its 19 published advisories were compared with our functions and none is reachable, so `docker/program-exceptions.json` accepts it until 2027-03-23. The database image takes Debian's repair of `login.defs` and `passwd` (CVE-2026-150246). **Operator action:** none beyond the upgrade.

- **The unused print route `print-via-ipp` is removed (WH-734, no migration).** It sent any bytes a signed-in member of staff gave it to the printer, without a record of who sent them. It answers 404 like any unknown function; the app never needed it. The three form prints, the printer status and cancel are unchanged. [API_CONTRACT.md](docs/API_CONTRACT.md).

- **Node.js 26.15.1 in the storage image: CVE-2026-143945 (WH-708, no migration). Every installation should update.** Node.js 26 before 26.15.1 has a critical fault: a malformed JSON body damages the memory of the process, which can crash the service and may run foreign code. The Storage service reads JSON bodies before it checks the sign-in, so the fault can be reached without signing in. The image's final stage moves from node 26.13.1 to 26.15.1, which also brings the Node security release of 2026-12-09 (http2, tls, crypto and fs fixes). Storage itself stays on v1.98.5. **Operator action:** run the upgrade; it rebuilds the storage image and restarts the service. [CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md).

- **nginx 1.30.7 and node 26.13.1 in the storage image (WH-291).** The gateway image moves to nginx 1.30.7, which fixes several HTTP/2 and TLS 1.3 vulnerabilities (among them a flow-control overflow and a request-body loop) and others in modules the gateway does not use. The Storage image's final stage moves to node 26.13.1, the Node security release of 2026-11-11 (http2 and tls fixes). The Storage service speaks plain HTTP behind the gateway, so its exposure was small. Run the upgrade to apply both.

- **PostgreSQL 18.6 to 18.7 (WH-291, no migration).** The `db` image moves to `postgres:18.7-trixie` (PostgreSQL's security release of 2026-11-12, about 40 CVEs fixed, among them CVE-2026-6460, CVE-2026-16237, CVE-2026-116310 and CVE-2026-116322). A minor release: no dump, restore or `pg_upgrade`; the new image starts on the same data directory with the next `upgrade.sh`. Security: the recipe also upgrades only the Kerberos libraries (`libgssapi-krb5-2`, `libkrb5-3`, `libk5crypto3`, `libkrb5support0`) and `zlib1g`, whose Debian fixes came after the base image was built, so the image scan has no HIGH/CRITICAL row with a fix; no libc package changes. [CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md).

## v0.8.0 (2026-11-07)

**Migrations 128 to 149: invoice cancel and delete, each item's own packaging word, items added by staff, signed-in devices, and a safer
upgrade (signed release tags, images pulled before the downtime, a drilled way back).** Upgrade the app in the same window: the app that
pairs with this release is 0.8.0.

### Changed

- **`docs/SENSORS.md` says what each sensor period and "Export CSV" show (WH-35).** Documentation only: the source of every chip (7 days to 2 years), the size of a chart point, that older days come from hourly rows, what the CSV holds, the lag of the newest hours, and that the long chips depend on the oldest raw reading.
- **`get-config` no longer returns the seeded `support@example.com` (WH-34).** `support.email` and `support.phone` read as an empty string when the stored value is an `example.com` address (the baseline seed); a real value is returned as it is. No PDF or document reads either key (they read `app_name` only), and the app has no screen that shows them. `scripts/configure-operator.sql` already blanks the seed at setup. No migration.
- **`maintenanceMode` is a fixed `false` (WH-28).** `get-config` (`features.maintenanceMode`) and `get-public-config` (`maintenanceMode`) no longer read `api_configurations.maintenance_mode`; the gateway's "upgrading" 503 is the only upgrade signal. The key still answers `false` because apps before this change reject a configuration without it. The upgrade freeze, `maintenance.sh` and `upgrade.sh` are unchanged. No migration.

### Added

- **Staff list deactivated customers on the dispatch and order pickers (migration 147, WH-26).** `search_customers(..., p_include_inactive => true)` is now honoured for staff as well as administrators and supervisors (customers still get active customers of their own business only; soft-deleted customers are never listed). A deactivated customer's stock can still go out on orders and dispatches (W16); only a new GRN is refused (`save_grn`, unchanged). Dispatch and order saves have no deactivated-customer check, and staff already pass the order functions through `is_admin_or_supervisor()` (see migration 148 below).
- **No change in effect for staff in the order and dispatch lists (migration 148, WH-26).** It patches one access line in `search_customer_items_for_order` and `get_orders_list` so that staff reach deactivated customers there, but staff already skip that line: both functions treat `is_admin_or_supervisor()` (true for administrators, supervisors and staff) as access to every customer and read `user_accessible_customers()` only for other roles. What staff see in the item list of an order or dispatch and in the Orders list is unchanged, and `user_accessible_customers()` is unchanged.
- **"Delete invoice" comes back beside "Cancel invoice" (migration 146, WH-43; owner decision of 2026-11-02, replacing cancel-only).** `delete_invoice(p_invoice_id, p_expected_updated_at)` works again for administrators and supervisors on a live or a cancelled invoice: the invoice and its lines are removed for good and the audit triggers of migration 134 keep the rows (8 years); it is refused with payments ("Cannot delete an invoice that has payments") and for an unknown invoice, and a changed invoice is refused with `STALE_RECORD`. It no longer answers `INVOICE_CANCEL_ONLY`. The GRN's `invoiced` flag is cleared unless another live (not deleted, not cancelled) invoice holds it. The number is free once the invoice is deleted (`get_next_invoice_number` and the "already used" check read the remaining rows; `unique_inv_no_per_year` still refuses a second invoice while a live or cancelled one holds it; a cancelled invoice keeps its number until deleted; rows soft-deleted earlier stay reserved). `delete_grn_safe` now says "it has an invoice. Delete the invoice first." (definition file). Tests: `tests/invoice_delete_146.sql` covers the delete; `tests/invoice_cancel_134.sql` (`STALE_RECORD`) and `tests/payments_integrity_139.sql` (the payments refusal) were updated to the new refusals. **Operator note:** the app release with the Delete button pairs with this migration; applying the migration needs no data action. A 0.6.0 app build still has a Delete button and sends no `p_expected_updated_at`, so it deletes without the changed-invoice check; a 0.7.0 build released before this change has no Delete button. Open for the accountant: reused invoice numbers and tax. **Correction to the earlier entries of this section:** the migration 134 entry "`delete_invoice` refused (`INVOICE_CANCEL_ONLY`)" and the upgrade note "invoice delete fails" no longer hold once migration 146 is applied: `delete_invoice` deletes as described here and `INVOICE_CANCEL_ONLY` is no longer returned. Neither was ever in a release (v0.7.0 ends at migration 127). API: [API_CONTRACT.md](docs/API_CONTRACT.md), "Deleting an invoice".
- **Staff add an item from the GRN "Items" step (migration 145, WH-42).** `create_item` is open to staff (`authorize_rpc`, `migrations/definitions/00_authorize_rpc.sql`) for a name and a packaging word only:
  the item is active and has no rate even when a standard rate is saved, and a staff call with `p_rate_from_item` or `p_active` false is refused (`PERMISSION_DENIED`), decided by role in the function.
  Administrators and supervisors are unchanged (standard rate if one is saved). Staff still cannot open the Items screens, edit or delete an item, or see rates.
- **Each item's own packaging word, as entered (migration 144, WH-41 with WH-1, WH-24, WH-9).** The word comes from the item: Bag, Box and Crate keep their text, any other word
  (Katta, Trey, Unit ...) is shown as typed. `warehouse_security.shared_packaging` follows the app's rule, and outer spaces and the invisible characters U+00A0, U+2007, U+202F
  and U+FEFF no longer change a word (WH-9). Packaging is required in `create_item` and `update_item` (`INVALID_INPUT`, "Packaging is required"; an item with no word can still be
  switched on and off, any other save asks for one). An item is its name and its word: `items_name_key UNIQUE (name)` is replaced by `items_name_packaging_key` on (name, word),
  "Egg" + "Box" and "Egg" + "Trey" are two items, the same name and word (ignoring case and outer spaces; no word is Bag) is `DUPLICATE_NAME`. Matching and grouping by item name
  alone moved to the item id: `get_customer_activity_detail.top_stock_items`, the missing-price list of `build_invoice_recalculation_rows`, the lookups of `get_order_change_log`
  (`delete_dispatch_with_order_cleanup` now stores `grn_item_id` on each restored item; older history still matches by name). `get_item_wise_stock_list.packaging` is the lots' shared
  word (`null` when they differ); `get_stock_aging_report` lines carry `item_id`. `get_item_storage_prices` and `get_item_price_history` rows carry `item_packaging` (`''` for an item with no word; null in the history once the item is deleted); `get_customer_stock_analysis_v2`'s name search also finds the packaging word. The all-customers report PDF header "Bags dispatched" reads "Units dispatched" (Gujarati unchanged). No blank word is rewritten. Operator action: none beyond applying the migration; an older app shows typed words as "bag".
- **A cancelled invoice keeps its line details (migration 143, WH-13).** Deleting a dispatch after a cancel emptied the item, quantity and numbers of the cancelled
  invoice's lines (and `get_invoice_detail` dropped them). `cancel_invoice` now copies, in the same transaction, item name, packaging, weight, rack, package mark,
  dispatched quantity, dispatch number and date, GRN number and date onto each line (`invoice_trl.kept_*`, `details_kept_at`); the migration fills the copy for invoices
  already cancelled whose dispatch line still exists. Cancelled invoices read the copy in `get_invoice_detail`, `get_invoice_data` and the invoice PDF; live invoices
  read as before. New additive keys: `details_available` (both reads), `grn_no` (`get_invoice_detail` lines), `grn_item.gr_no` and `grn_item.gr_date` (`get_invoice_data`).
  `get_invoice_items_detailed` lists every line of a cancelled invoice and reads the copy too (WH-39). A line emptied before the migration is listed with its amounts and no details (PDF: "Details not available"). Operator action: none beyond applying the migration.
  Migration 149 (WH-96) makes the kept dispatch and GRN numbers 20 characters wide, like the numbers they copy, so an invoice whose GRN or dispatch number is longer
  than 8 characters (the year numbering scheme gives `26-27/0001`) can be cancelled. Test: `tests/invoice_kept_long_numbers_149.sql`.
- **The packaging word of stock and preview rows follows one rule (migration 142, review follow-up to migration 141).** `get_customer_activity_detail`:
  `top_stock_items[].packaging` was `null` ("lots differ") also when every lot had no packaging, and "Bag" next to "bags" counted as different, so such items read
  "units", and Box next to a lot with no packaging read boxes. Now the word is read as the app reads it: Box/Boxes is Box, Crate/Crates is Crate, everything else
  (Bag, Unit, Sack, `NULL`, blank) is Bag, compared after trim and case folding, and the answer is that one word, or `null` when the lots truly differ. New additive keys:
  `packaging` on `recent_grns[]` and `recent_dispatches[]` (the rows of the app's GRN and dispatch previews), and `summary.current_stock_packaging` (the rule over every
  lot the customer still holds, so the head of the report no longer depends on the five rows of `top_stock_items`; `Bag` at zero stock). No app change is needed
  for the top stock rows. New internal function `warehouse_security.shared_packaging(text[])` (no app role may call it). Test: `tests/packaging_rule_142.sql`. Operator action: none.
- **An invoice is cancelled, not deleted; the invoice records are audited and the audit trail is kept 8 years (migration 134, review finding H5).**
  New `cancel_invoice(p_invoice_id, p_reason, p_expected_updated_at)` (administrators and supervisors): the invoice keeps its number and its lines,
  gets `cancelled_at`, `cancelled_by` and `cancel_reason`, frees its GRN for a new invoice, and is refused with `INVOICE_HAS_PAYMENTS`,
  `INVOICE_CANCELLED`, `STALE_RECORD` or `CANCEL_REASON_INVALID`. `delete_invoice` refused (`INVOICE_CANCEL_ONLY`) and deleted nothing (replaced by migration 146);
  `update_invoice` and `save_invoice` refuse a cancelled invoice (`INVOICE_CANCELLED`). A cancelled invoice is not live for the GRN and dispatch edit
  rules, is listed marked cancelled (customers still see it), and is left out of every sum and count of the customer invoice summary, the customer
  activity and the invoice-history report (`cancelled_count`; status Cancelled); its PDF has a CANCELLED line. `invoice`, `invoice_trl`, `payments`
  and `dispatch_trl` write `audit_log`, and `audit_log` is kept 2920 days (was 730). **Operator note:** the app needs the matching app release to
  show and call it; `delete_invoice` did not work for any caller until migration 146. No payment can be recorded for a cancelled invoice; the preprinted print range skips
  cancelled invoices and reports them as `skipped`; `get_invoice_data` and `get_grn_details` know the cancellation; customers read `cancelled_at` and
  `cancel_reason` but not `cancelled_by`. Tests: `tests/invoice_cancel_134.sql` (new), `tests/invoice-cancel.test.mjs` (new),
  and the suites that deleted invoices for set-up now cancel them. API: [API_CONTRACT.md](docs/API_CONTRACT.md), "Cancelling an invoice".
- **Payments: foreign keys, positive amounts and a `payments` capability (migration 139).** Six foreign keys the schema never declared now exist:
  `invoice.gr_id`, `invoice.customer_id`, `invoice_trl.invoice_id`, `dispatch.customer_id` and `payments.customer_id` (all `ON DELETE
  RESTRICT`) and `payments.supervisor_id` (`ON DELETE SET NULL`), and `payments.amount` must be greater than zero. A guard refuses the
  migration, changing nothing, while a row breaks a rule, and lists each rule with its count and the query to find the rows. The constraints are
  added `NOT VALID` and validated; the file is one transaction, so writes to these tables wait until it commits (short on a facility's data). Every child
  column already had an index. `delete_grn_safe` now refuses, with a clear answer, a GRN that any invoice refers to (cancelled ones included), and locks the GRN row first. New capability `payments` (`node scripts/set-capability.mjs payments on|off`; new manifests write
  `payments: false`, and `get-public-config` serves false for a manifest without the key); the app (from app 0.7.0) shows Paid and Pending only when it is on.
  Turning it on: [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md). Contract: [API_CONTRACT.md](docs/API_CONTRACT.md). Tests:
  `tests/payments_integrity_139.sql` (new), the guard checks in `tests/migrations.sh`, `tests/configure.test.mjs`, `tests/release-info.test.mjs`.

- **Hourly sensor summary kept 24 months (migration 136).** New table `sensor_hourly` (per device and UTC hour: reading count and
  minimum, maximum and average of temperature and humidity). The daily retention job rolls completed hours up before it deletes the raw
  `sensor_readings` (still kept 90 days; at most 2,000 hours per run, the last 31 days of a rolled device are rolled again so late readings are folded in, and raw rows are removed only once summarized), and deletes summary
  rows older than the new policy row `sensor_hourly` (730 days). `retention:preview` and `retention:apply` report `sensor_hourly_rolled`
  (device-hours) and `sensor_hourly`. New RPC `get_sensor_hourly(p_device_id, p_from, p_to)` for administrators, supervisors and staff (range up to
  400 days; `INVALID_RANGE`, `RANGE_TOO_LARGE`, `DEVICE_NOT_FOUND`); shape in [API_CONTRACT.md](docs/API_CONTRACT.md). Tests:
  `tests/sensor_hourly_136.sql` (new), `tests/role_allowlist.sql`, `tests/audit_log_retention.sql`.
- **Signed-in devices: list and sign out one device (migration 140, review finding M10).** Each session now records the sign-in's source address,
  its user agent (300 characters) and when it was last refreshed, and a person keeps at most their **newest 10 sessions** (an 11th sign-in
  deletes the oldest session and its recorded tokens). New RPCs `list_user_sessions(p_user_id)` (administrators; supervisors except for
  administrators' sessions; address masked to /24 or /48) and `revoke_session(p_session_id)` (the owner, an administrator, or a supervisor
  except for administrators' sessions). `operator_verify_otp`, `operator_central_exchange` and `operator_break_glass_sign_in` take a last
  `p_user_agent`; the old signatures stay as wrappers, so an edge function that is not updated keeps working. The edge functions send
  `CF-Connecting-IP` (now checked as one real IPv4 or IPv6 address) and the user agent. Needs the app batch that shows the list. Shapes:
  [API_CONTRACT.md](docs/API_CONTRACT.md), "Signed-in devices"; privacy: [TELEMETRY_AND_PRIVACY.md](docs/TELEMETRY_AND_PRIVACY.md), section 4.
  Tests: `tests/session_devices_140.sql` (new), `tests/operator-otp-handler.test.mjs`, `tests/central-exchange.test.mjs`.
- **Lock-wait alert.** The checker's database query gains a sixth column, the sessions waiting for advisory lock 71040 (the stock lock), and the new alert `db_lock_waiters` fires at 5 or more (two failing runs, repeating every 4 hours); see MONITORING.md.
- **Internet line guidance.** "Host prerequisites" and "Ingress and the LAN" recommend a dual-WAN or 4G/5G-failover router so that an ISP outage does not stop GRN and dispatch, and the acceptance list gains a "WAN pulled" step.
- **Windows 11 host, Windows Update and a restart note.** Windows 11 (Pro or Home) is the supported host and Windows 10 is at your own risk; a new "Windows Update" section (active hours, no auto-restart with logged on users, deferred feature updates, monthly `wsl --version`); `register-tasks.ps1 -Checkout -State` registers the best-effort "Warehouse WSL stop" task (System event 1074, 90 s) that runs `stop.sh --on-host-shutdown` (stops the stack without the stopped-by-operator hold); the checker remembers the kernel boot id and the daily "Monitoring is alive" message says "Host restarted at HH:MM" once after a restart (not an alert).
- **Retiring or losing a host.** A new section "Retire or lose a host" lists what to do in order (rotate the signing keys, delete the tunnel, replace the MSG91 key, revoke the Slack and heartbeat URLs, rotate the database passwords with `--superuser`, re-enrol USB drives, keep the backup key copy), "Rotate signing keys" says when rotation is required, and "Secrets that rotate-keys does not change" gains the MSG91 key, backup key, tunnel credential and heartbeat URL. Key rotation now also deletes unused break-glass codes.
- **Disk-encryption warning.** `doctor` warns when the root filesystem has no `crypt` (LUKS) device under it (not under WSL, silent when `findmnt` or `lsblk` fail); the host prerequisites recommend full-disk encryption, and the Windows ones give the `manage-bde -status` check.
- **`setup.sh --db-memory <GiB>`** (1 to 256) sets the database container's memory limit and, from it, `shared_buffers` (a quarter) and `effective_cache_size` (half) through `DB_MEMORY_LIMIT`, `DB_SHARED_BUFFERS` and `DB_EFFECTIVE_CACHE_SIZE` in `config/compose.env`; refused while the containers run. Without it the values are the old fixed ones (1G, 128MB, 512MB).
- **Host minimum checked.** `doctor --host-preflight` warns (never refuses) below 4 vCPU, 7.5 GiB of memory and 55 GiB of disk in total on the state's filesystem; "Host prerequisites" states 4 vCPU / 8 GiB / SSD / 60 GB.
- **A request id on every API answer, and logs saved before restarts.** The gateway makes a random `$request_id` (32 hex characters, no user
  data) for each request: the last field of its access line, an `X-Request-Id` header passed to PostgREST, Storage and the functions (a
  client-sent one is replaced) and returned on every answer, error answers included. The function helpers write `request_id=` on their
  server-side error lines (only an id of exactly that form is repeated). `scripts/watch.mjs` still reads old lines. Before an upgrade, `setup.sh`
  on an existing state, `rotate-keys.sh` and `scripts/rotate-db-passwords.sh` recreate containers, they save the last 48 hours of each
  service log, redacted, in `<state>/diagnostics/pre-<label>-<utc>/` (`node scripts/service-diagnostics.mjs save <label>`, the newest 5 kept, best
  effort). The saves run before each script's first change and the printed way back of an interrupted upgrade starts with one; copies are redacted of query strings and keep the newest `pre-upgrade-*`. Storage logs the request id (`REQUEST_ID_HEADER`). The gateway services keep 10 log files instead of 3. See [MONITORING.md](docs/MONITORING.md#finding-one-request). Operator action: none.
  Tests: `tests/gateway-config.test.mjs`, `tests/gateway-nginx.test.mjs`, `tests/watch.test.mjs`, `tests/access.test.mjs`,
  `tests/pdf-renderer-footer.test.mjs`, `tests/service-diagnostics.test.mjs`, `tests/compose-networks.test.mjs`, `tests/diagnostics-wiring.test.mjs`.

- **Outside observer and release notice.** `setup.sh --operator --heartbeat-url-file ABSOLUTE|off` stores the ping URL of an external
  dead-man switch as `config/heartbeat-url` (mode 0600; kept when the option is left out); `npm run doctor` warns while there is none, unless
  the facility records `config/heartbeat-declined` ("We have decided not to use an external heartbeat."). The restore-host "Next" steps
  say to give it again (it is not in a backup) and, on WSL, to register the Windows tasks. [MONITORING.md](docs/MONITORING.md) describes an association-owned
  healthchecks project with one check per facility as a fleet "who is down" board (nothing but the ping is sent). `doctor --local` and the
  daily "Monitoring is alive" message now say "vX.Y.Z is available (this facility runs vA.B.C)", with a Security marker and the support-end
  date of the running line when they can be told; it is information, never an alert. Tests: `tests/release-check.test.mjs` (new),
  `tests/alert-webhook.test.mjs`, `tests/configure.test.mjs`, `tests/doctor.test.mjs`, `tests/watch.test.mjs`, `tests/restore-host.test.mjs`.

- **A repeatable 5-year scale check.** `tests/seed/make-seed.mjs --years N` writes a scale fixture (per year 12,000 receipts, 9,000 dispatches, 2,400 invoices, 3 lines per document, 200 customers of which 20% hold 80%, 1,500 items, 90 days of sensor readings; the default seed is unchanged), and the new `scale-check` CI job (weekly and on demand, not a required check) loads five years of it into a fictional installation and runs `tests/scale-check.mjs`: 20 workers for 60 seconds as an administrator, a staff member and a customer, calling the list and polled RPCs as the app does. It uploads `scale-check.json` (p50, p95, max per RPC) and warns when a p95 is above `SCALE_P95_MS` (300); `SCALE_ENFORCE=1` makes that a failure. Operator action: none.
- **A release needs green end-to-end CI on its commit.** `operator-install` and `operator-upgrade` are not required checks on `main`, so a tag
  could land on a commit where they failed or never ran. `release.yml` now runs `scripts/check-release-ci.mjs` first: it asks the GitHub API for the
  check runs of the tagged commit and fails, naming the missing or failed one, unless the newest run of each is a completed success. It does not
  wait or poll, and adds one job permission, `checks: read` (it reads the public endpoint anonymously when the token is refused, and only counts check runs made by GitHub Actions on the commit the tag names). Operator action: none.
- **Release tags are SSH-signed, and `upgrade.sh` verifies them.** `.github/allowed_signers` lists the keys that may sign a release tag; the maintainer's
  key now ships there (fingerprint `SHA256:JfbT0+bW7PmoB/HA7HsW+K150PQgTMimV2pPijMC8vM`, also in the README under "Security"), so a checkout that has this release verifies every later tag. A checkout that lists a key makes `upgrade.sh vX.Y.Z` run
  `git verify-tag` against ITS OWN list and refuse, before anything is changed, a tag that is unsigned, lightweight, signed by another key or
  published under another name; git 2.34 or newer and `ssh-keygen` are then needed. A checkout that lists no key (older releases) warns and
  goes on, so the first signed release can be reached; `--ref` is not verified. Only an SSH signature counts (PGP and X.509 are refused whatever the host keyring holds), a release that drops the key list is refused, the warning of a checkout without a key shows the fingerprints the release lists, and the upgrade record keeps `signature=checked|unchecked|ref`. `release.yml` checks the pushed tag against the previous release's
  list (`scripts/check-release-signature.sh`). Operator action: git 2.34 or newer and `ssh-keygen` must be on the host (see Operator actions).
- **The way back from an upgrade is drilled in CI, kept after success, and the images are pulled before the freeze.** (1) The `operator-upgrade` job makes an
  upgrade fail inside setup (a throwaway commit with a migration that raises only on the facility's database) and runs the lines that
  `node scripts/upgrade-record.mjs rollback` prints, exactly as printed; the previous release must be running again, healthy, with the same
  rows. (2) A successful `upgrade.sh` keeps its record as `config/upgrade-last`; `node scripts/upgrade-record.mjs rollback --last` prints the way
  back from a finished upgrade, headed with what it loses (everything recorded since the backup) and that the next patch release is preferred, and
  starting with `bash scripts/maintenance.sh on`. It only prints. `doctor`, `start.sh` and the checker do not report `upgrade-last`.
  The upgrade to this release is run by the `upgrade.sh` of the release the installation has now, which keeps no such record: after it,
  `rollback --last` answers "No finished upgrade is recorded", and it works from the next upgrade on (`docs/OPERATOR_INSTALL.md`, "Rerun and upgrade").
  (3) The release's preflight (`scripts/upgrade-prepull.sh`) pulls the release's images by digest, and the Docker Hub images its compose file
  names, before the API is closed; `scripts/build-images.sh` does not pull an image of the released digest that is already on the host. A
  download (other than a 404: a release with no `release-images.json` is skipped with a warning) or pull that fails refuses the upgrade with "Nothing was changed". `rollback --last` first copies `upgrade-last` back to `upgrade-in-progress`, so that doctor and the checker report an interrupted upgrade until the list has been run, and leaves out the image lines when the saved images are gone; the setup summary now reads "Taken from the release: N (M already on this host)". Operator actions: none. Tests: `tests/upgrade-prepull.test.mjs`
  (new), `tests/upgrade-preflight.test.mjs`, `tests/upgrade.test.mjs`, `tests/upgrade-record.test.mjs`, `tests/build-images.test.mjs`,
  `tests/workflows.test.mjs`.
- **Break-glass codes for every facility worker, with their own sign-in (migration 132).** `scripts/break-glass-admin.sh` now makes a one-time code
  (10 minutes, once, five wrong tries) for an active, approved administrator, **supervisor or staff member** (never a customer) and prints the
  role. The app signs in with it through `POST /functions/v1/operator-otp/break-glass` `{phone_number, code}` (service-role RPC
  `operator_break_glass_sign_in`): the answer has the shape of `verify` (`{success, data:{action:'login', user, session}}`), or a refusal with
  a `code`: `invalid_code` (wrong code, unknown number or a customer's number, all alike), `code_used`, `code_expired`, `code_locked` (400, only to someone who presents the issued code), `rate_limited` (429, the
  per-source failure limit of the SMS verify path), `invalid_request`. The session ends **24 hours** after that sign-in
  (`refresh_sessions.hard_expires_at`; `session.session_ends_at` in the answer; a refresh never moves it later), and the older code screen
  (`operator_verify_otp`) takes a worker's code too with the same 24 hour session. One function, `warehouse_security.redeem_break_glass`,
  checks and uses a code; the comparison is made on keyed hashes of both hashes. Works over the LAN fallback as before. Tests:
  `tests/break_glass_workers.sql` (new), `tests/break_glass.sql`, `tests/break-glass-admin.test.mjs`, `tests/operator-otp-handler.test.mjs`.
  Operator procedure: [CENTRAL_LOGIN.md](docs/CENTRAL_LOGIN.md), "When the association's SMS is down".

### Added (Windows hosts)

- **WSL2: the Windows drive that holds the virtual disk is watched (`disk_vhdx_drive_low`).** Inside Ubuntu `/` shows the virtual size of
  `ext4.vhdx` (about 1 TB), so a filling `C:` stopped PostgreSQL with no warning. On a WSL2 host (kernel release contains "microsoft") the
  monitoring checker now alerts when the drive that holds the file (`/mnt/c`, or `VHDX_DRIVE` in `config/compose.env`, or `WAREHOUSE_VHDX_DRIVE` for one run) has under 20 GiB or under 10 % free,
  and `restore_space_low` also fails when an in-place restore would leave it under 20 GiB; `npm run doctor` refuses a new installation under 20 GiB
  (`--host-preflight`) and warns otherwise; `scripts/backup.sh` refuses a backup that would leave the drive under 20 GiB, before anything stops
  (a drive that is not a Windows mount, or that `df` cannot read within 10 seconds, is a warning). A drive the checker cannot read raises the same alert, saying so. Hosts that are not WSL are unchanged. Operator procedure: [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md),
  "Watch the Windows drive". New file `scripts/wsl-host.mjs`. Tests: `tests/wsl-host.test.mjs`, `tests/watch.test.mjs`, `tests/doctor.test.mjs`,
  `tests/backup-storage.test.mjs`.

### Changed

- **The packaging word on invoice and report lines (migration 141, owner decision D18).** `build_invoice_form_lines` (so `generate_invoice_data_for_grn_with_pricing`) answers `grn_items_packaging`, `get_invoice_detail` and `get_customer_dispatch_activity` answer `packaging` on each line, and `get_customer_activity_detail` on each top-stock row (`null` when the lots of an item differ). Additive: no existing key changes. Test: `tests/packaging_lines_141.sql`; table in [API_CONTRACT.md](docs/API_CONTRACT.md).
- **Fixed: clearing the vehicle of a GRN stores nothing again (`update_grn`, `update_dispatch_smart`; definition files, no migration).** Since
  migration 130 a blank vehicle sent on an edit turned into NULL and then kept the old value; a blank now clears it, and an edit that leaves the
  vehicle out still keeps it. Runs of white space inside a vehicle number (spaces, tabs, non-breaking spaces) collapse to one space in all four
  writers (`save_grn`, `update_grn`, `create_dispatch_with_stock_check`, `update_dispatch_smart`); stored rows are not changed. A vehicle sent to `update_dispatch_smart` as a JSON number is stored as text (only `null` or leaving the key out keeps the vehicle), as a new dispatch does; a JSON object, array or boolean vehicle is refused with `registration_invalid`. Tests:
  `tests/rules_130.sql`. No operator action.

- **Document PDFs page their lines instead of refusing over 1,000 (review finding M12).** The GRN, dispatch, invoice and customer stock PDFs read
  their lines 1,000 at a time by key (`id > last id`, ordered by `id`; a document that changed while it was read is answered 503 "The document
  changed while printing. Try again.") and list them in the order of the screens (GRN by line id; dispatch and invoice by the time in the id,
  then the id). A document of more than 3,500 lines is refused with 400 "Document exceeds the limit of 3,500 lines" (was "Document exceeds the
  starter limit of 1000 rows" above 1,000), and one of more than about 120 printed pages (estimated from the length of the cells) with 400
  "Document is too long to print"; the limits are below the 5,000 lines first planned because the renderer's memory fails a job of about 130 pages
  or more (measurements: [PDF_GENERATION.md](docs/PDF_GENERATION.md), "Long documents"). A document of more than 50 estimated pages is
  rendered alone: **Operator note:** the renderer image takes the new request header `X-Render-Solo: true` (without it, two long documents
  rendered together fail), so the renderer image and the functions move together in one upgrade. A renderer failure is 503 "PDF renderer
  unavailable". New golden case `invoice-paged` (4 pages); the ten existing goldens are unchanged. Tests: `tests/document-lines.test.mjs` (new),
  `tests/pdf-renderer-footer.test.mjs`, `docker/pdf-renderer/test/supervisor.test.mjs`.
- **The order list reads the page first (migration 135, `get_orders_list`).** The function used to read the view `v_orders_list`, which
  aggregated the lines of every order and picked the latest dispatch of every order, twice per call (count and page), so every phone on an
  order screen paid for the whole queue every refresh. The matching orders are now found from `orders` (filters, search, count), the page is cut
  with the same sort, and the item list, the pending totals and the dispatch fields are built only for the orders on the page. The answer is
  the same (same keys, same order, same count and `has_more`). New rules: `p_limit` is held to 1..200 (the answer's `pagination.limit` says
  which), `p_offset` to 0 or more (a huge offset answers an empty page), `p_limit => NULL` means 50 (it used to mean every row), the latest dispatch of an order is now picked by creation time and then by id, so two dispatches with equal times always give the same one, and `p_user_id` counts only for `service_role` (any other caller is checked as the session user). New index
  `idx_dispatch_source_order_latest` on `dispatch (source_order_id, created_at DESC)`. The view is unchanged. Test: `tests/orders_list_135.sql`.

- **Row policies evaluate their helpers once; customers no longer see deleted documents; direct reads and list pages are capped (migrations 137 and 138, review findings M5 and M8).**
  Every policy on the 12 app-readable tables, and the `storage.objects` policies of `scripts/configure-storage.sql`, now calls
  `active_role()`, `owns_customer(...)`, `get_current_user_profile_id()` and (the `user_profiles` policies) `auth.uid()` inside a scalar subquery, so a role check is evaluated once per
  statement instead of once per row; `owns_customer()` asks `active_role()` once instead of three times. A customer's
  `select * from dispatch_trl` over 50,000 lines ran in about 2.5 s and now runs in about 0.19 s. **Owner decision:** the customer policies
  (receipts, dispatches, invoices and their lines and photos) also require `deleted_at IS NULL` on the document, so a customer no longer
  reads a deleted document (nor the file of its photo in Storage: `starter_customer_grn_images`, `starter_customer_dispatch_images`); staff, supervisors and administrators are unchanged, and a cancelled invoice stays visible. `get_dispatch_list_with_items`
  and `get_invoices_list` clamp `p_limit` to 1..200 (page and offset to at least 1 and 0). PostgREST returns at most 2,000 rows
  of a direct table read (`PGRST_DB_MAX_ROWS`, `docker/docker-compose.yml`). Tests: `tests/rls_wrapped_137.sql`, `tests/customer_rpc_deleted_137.sql`, `tests/list_clamps_138.sql`
  (new), `tests/database-settings.test.mjs`, `tests/grn_heavy_dispatch.sql` (pages in 200s). Docs: [API_CONTRACT.md](docs/API_CONTRACT.md), [STAFF_GRN_POLICY.md](docs/STAFF_GRN_POLICY.md).
- **Off-host copy alert (`offhost_copy_missing`, replaces `usb_backup`).** An installation whose backups and backup key sit only on the host's one disk (USB backup never
  set up) now gets a weekly, never-muted alert, and `npm run doctor` says the same at once. **Installations without a USB copy start
  getting this alert 7 days after the checker's first run**; a failed or stale USB copy and an unconfirmed backup-key copy are raised at once, as `usb_backup` did.
  Fix it by setting up the drive ([OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md), "USB backup drive"), or record the decision in `config/offhost-copy-declined` (exact sentence, mode 0600,
  see "Recovery point and recovery time"; the key-copy check stays on). `offhost_copy_missing` is in the never-muted list with `backup_missing`, `backup_failed`,
  `daily_timer_legacy` and `upgrade_interrupted`; a stored `usb_backup` alert is carried over to the new name. `backup-usb.sh uninstall` renames
  `config/usb-backup.last` to `usb-backup.last.uninstalled`. Also: on Mondays the daily status adds a note when only one USB drive wrote in the last 30 days
  (`config/usb-backup.history`, kept by `backup-usb.sh`; **a drive set up before this release records nothing there until `bash scripts/backup-usb.sh setup` is run again**); `restore.sh` and `restore-host.sh` append per-phase seconds to `<state>/restores.log`.
  Tests: `tests/declined-marker.test.mjs`, `tests/backup-usb.test.mjs`, `tests/backup-usb-drive.test.mjs`, `tests/watch.test.mjs`, `tests/restore.test.mjs`, `tests/restore-host.test.mjs`.
- **The oldest supported app is a window, not a pin.** `minimumClientVersion` in `app-compat.json` was still `0.1.0` although migration 123 had
  dropped functions that older builds call. It is now `0.6.0`, the first build with the update screen. CI checks every app build handed out
  with that version (`MOBILE_MIN_REF` in `ci.yml`, a list of commits) with the contract scanner and the `rpc-callers` test, and
  `scripts/check-app-compat.mjs` (run by the `contract` job and, with the previous final tag required, by `release.yml`) refuses a minimum that
  does not match a listed app or falls below the previous release, and a function, table or edge function such an app calls that was dropped
  since the previous release unless the minimum rose. Operator note: staff on app v0.5.0 or older (those builds report version 0.1.0) must
  install a 0.6.0 or newer build; they are told to update when they open this facility. No operator action on the server.
- **Saving a GRN no longer deletes other people's photo uploads in progress (`update_grn`, no new migration).** When the photo list is sent, an
  unfinished (`pending`) photo that is not in the list used to be removed for an administrator or supervisor, whoever uploaded it. Now it is
  removed only if the saver uploaded it or it is older than 15 minutes; another person's recent pending upload survives and can still be
  confirmed. The daily 24 hour cleanup (migration 130) is unchanged. Dispatch saves never touched photos. Tests:
  `tests/pending_photos_save.sql` (new), `tests/grn_image_visibility.sql`.

- **A member that signs in through the association needs no MSG91 file.** `setup.sh --central-issuer ...` without `--provider-env` stores no SMS
  provider (the five provider lines of `config/compose.env` stay empty; the compose file no longer requires them; `configure-sms.sql` stores
  nothing), `node scripts/doctor.mjs` accepts that when `CENTRAL_ISSUER` is set, and `operator-otp/request` answers 503 with
  `code: "sms_not_configured"`. Refused so nobody is left without a sign-in: `--central-local-code on` with no provider, `--central-issuer off`
  on an installation with no provider, and a first install with neither a provider file nor `--central-issuer`.
  [OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md), "MSG91 provider file". Tests: `tests/configure.test.mjs`, `tests/operator-otp-handler.test.mjs`.

- Migration 128: the order history and the order effect of a save. `get_order_change_log` looks up the GRN quantity, rack, weight and packaging
  of a quantity entry by the entry's own GRN number, item name and package mark, and leaves out entries whose previous and new quantity are
  equal (count and paging follow). The dispatch and GRN writers answer with `order_effects` (the order lines a save changed), and new preview
  RPCs (`preview_create_dispatch`, `preview_update_dispatch`, `preview_update_grn`, `preview_delete_grn`) tell it before the save.
  No order is empty: `get_orders_list` leaves out an order with no line, `get_customer_order` reads an order without making one, and
  `add_item_to_order` takes `p_customer_id` and makes the order with its first line. Details: `docs/API_CONTRACT.md`.
- Migration 130: GRN and dispatch input rules. The last confirmed photo of a GRN cannot be deleted (`GRN_PHOTO_REQUIRED`); `dispatch.registration`
  holds 20 characters (`registration_too_long`); a number with white space is refused (`DISPATCH_NUMBER_SPACES`, `GRN_NUMBER_SPACES`); the
  vehicle number is trimmed and a blank one is NULL; an all-digit search of `search_customer_items_for_order` also finds item names, package
  marks and GRN numbers that contain the digits; only `delete_dispatch_with_order_cleanup` deletes a dispatch; the daily job removes photo
  uploads left `pending` for 24 hours. Details: `docs/API_CONTRACT.md`.
- Migration 133: `get_order_change_log` tells the right counts around a deleted dispatch (`change_details.total_quantity_restored`, the chain of
  a line's quantities, a line put back after removal is `added`); `get_grn_prefixes_with_stock` returns the whole leading non-digit run of a
  GRN number as the prefix; new `get_items_without_rate` (staff and above) names the items that have no rate yet for the GRN Review step.
- Migration 129: `replace_item_rates` and `set_standard_rate` take an optional `p_request_key` (a resend returns the first answer);
  a rate change from an earlier date is refused (`LATER_RATES_EXIST`) when a later rate has already begun, unless `p_replace_later`;
  an item's first default rate also covers earlier days (`find_storage_price`); `apply_grn_rates` refuses customer and everyone
  entries for an invoiced GRN (`GRN_INVOICED`); `save_invoice` and `update_invoice` refuse an invoice dated in the future
  (`INVOICE_DATE_FUTURE`) or before the latest dispatch of its lines (`INVOICE_BEFORE_DISPATCH`), a discount that takes a charged
  invoice to zero (`DISCOUNT_TOTAL_ZERO`) and lines whose looked-up rate changed since the form opened (`RATES_CHANGED`). Details:
  `docs/API_CONTRACT.md`.
- Migration 131: `get_dispatch_list_with_items` (with items) and `get_recent_dispatched_orders` name the GRN of each dispatch line
  (`grn_id`; the recent list also `grn_qty`).
- Migration 131: rack presets, the Floor and Chamber buttons of the GRN item form kept in the database. `get_rack_presets()` (staff and above)
  and `set_rack_presets(p_floor, p_chamber, p_version)` (administrators and supervisors; a save from an older version is refused with
  `PRESETS_CHANGED`; labels of at most 12 characters, no `/`). The lists start as the buttons the app had built in. Details: `docs/API_CONTRACT.md`.
- `scripts/backup.sh` keeps the gateways up in maintenance mode while it holds the services stopped, so the API answers 503 `upgrading` (with
  `Retry-After`) instead of refusing connections; it turns maintenance mode off again afterwards, also after a failure, and leaves it alone when it
  was on already. A gateway that was not running is still not started.
- Docs: the operator guide installs the current `docker-compose-plugin` (5.6.0 and 5.6.1 listed as tested), says that deleting a state directory
  needs `sudo` and that the installation user needs `sudo`; the README Quickstart checks out the newest release tag and installs the monitoring
  timer, and the agent instructions read the guide from a local clone at the release tag; the release checklist covers a new image package and
  runs the live contract check from the stack's own checkout; the seed is described as a drill fixture. A pulled release image is reported as
  "not on this host".

### Operator actions

- **Before upgrading to the release with migration 139 (foreign keys and positive payments): count the rows that break the new rules.** The migration
  refuses, changing nothing, while any of these counts is not zero. The upgrade rehearsal (`scripts/upgrade-rehearse.sh`, run by the preflight on a restored
  copy of the newest verified backup) applies the migration plan, so it runs this guard too, but only on that backup: with no verified backup on record it prints a
  warning and exits 0 without rehearsing, and rows entered after the newest backup are not on the copy. In those cases the manual count below is the only
  check before the upgrade, and the guard first fires during the real upgrade. To
  count first, run in `psql` as the database owner (all zeros means the migration applies):

  ```sql
  SELECT (SELECT count(*) FROM public.invoice t WHERE t.gr_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.goodsreceived p WHERE p.id = t.gr_id)) AS invoice_without_grn,
         (SELECT count(*) FROM public.invoice t WHERE t.customer_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers p WHERE p.id = t.customer_id)) AS invoice_without_customer,
         (SELECT count(*) FROM public.invoice_trl t WHERE NOT EXISTS (SELECT 1 FROM public.invoice p WHERE p.id = t.invoice_id)) AS invoice_line_without_invoice,
         (SELECT count(*) FROM public.dispatch t WHERE t.customer_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers p WHERE p.id = t.customer_id)) AS dispatch_without_customer,
         (SELECT count(*) FROM public.payments t WHERE t.customer_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers p WHERE p.id = t.customer_id)) AS payment_without_customer,
         (SELECT count(*) FROM public.payments t WHERE t.supervisor_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_profiles p WHERE p.id = t.supervisor_id)) AS payment_without_profile,
         (SELECT count(*) FROM public.payments t WHERE t.amount <= 0) AS payment_amount_not_positive;
  ```

- **Upgrade the app in the same window as this release.** An older app build keeps working and is not told to update (`minimumClientVersion` stays 0.6.0). On every
  older build, adding an item with no packaging word, or saving an edit of an item that has none without adding a word, is refused (switching such an item on or off still works), because the word is now required (migration 144). On a 0.6.0 build,
  invoice delete works without the changed-invoice check (migration 146), and Cancel invoice, the `payments` capability switch and the devices list (migration 140) are
  missing. A 0.7.0 build from before this release has Cancel invoice but no Delete invoice; the app that pairs with this release has both.
- **git 2.34 or newer and `ssh-keygen` are needed on the host from now on**: `upgrade.sh` verifies the SSH signature of every release tag against the key
  list this release ships.
- **If a USB backup drive is set up: run `sudo bash scripts/backup-usb.sh setup --state <state>` once after the upgrade.** `scripts/backup-usb.sh` changed, and
  the copy that root runs is the one installed by `setup`. Until it is installed again, a drive records nothing in `config/usb-backup.history`, and the
  checker reminds weekly (`root_copy_stale`).

- **Before upgrading to the release with migrations 137 and 138: count the deleted documents.** From this release a customer account no
  longer sees a soft-deleted receipt, dispatch or invoice (nor its lines, photos or photo files), and the customer-callable RPCs
  `get_grn_details`, `get_dispatch_details`, `get_grn_item_dispatches`, `get_customer_dispatch_items` and `get_customer_stock_analysis_v2` answer
  "not found" for a deleted receipt or dispatch and leave its lines out. Staff, supervisors and administrators are unchanged. A cancelled
  invoice stays visible. Run these in `psql` as the database owner; all zeros means nothing changes for any customer:

  ```sql
  -- deleted documents
  SELECT (SELECT count(*) FROM public.goodsreceived WHERE deleted_at IS NOT NULL) AS deleted_grns,
         (SELECT count(*) FROM public.dispatch      WHERE deleted_at IS NOT NULL) AS deleted_dispatches,
         (SELECT count(*) FROM public.invoice       WHERE deleted_at IS NOT NULL) AS deleted_invoices;
  -- live dispatch lines of a deleted receipt
  SELECT count(*) AS live_dispatch_lines_of_deleted_grns
    FROM public.dispatch_trl dt
    JOIN public.goodsreceived_trl t ON t.id = dt.gr_trl_id JOIN public.goodsreceived g ON g.id = t.gr_id
    JOIN public.dispatch d ON d.id = dt.disp_id
   WHERE g.deleted_at IS NOT NULL AND d.deleted_at IS NULL;
  -- live invoice lines of a deleted dispatch
  SELECT count(*) AS live_invoice_lines_of_deleted_dispatches
    FROM public.invoice_trl it
    JOIN public.invoice i ON i.id = it.invoice_id
    JOIN public.dispatch_trl dt ON dt.id = it.disp_trl_id JOIN public.dispatch d ON d.id = dt.disp_id
   WHERE d.deleted_at IS NOT NULL AND i.deleted_at IS NULL;
  ```

  Where a count is not zero, customers of those documents stop seeing them (and a customer's dispatch list and stock figures lose the lines
  of a deleted receipt or dispatch). That is the intended rule; check that none of them is a document a customer still needs.

## v0.7.0 (2026-10-30)

**PostgreSQL 15 to 18, and one baseline migration.**
v0.6.1 ran `supabase/postgres:15.8.1.135` with migrations 0 to 98; this release runs `postgres:18.6-trixie`, and
`migrations/00000000000000_baseline.sql` replaces `00000000000000_initial_schema.sql` to `00000000000110_invoice_form_materialized.sql`
(110 files, no 50; 99 to 110 were never released; every name: `git ls-tree --name-only migrations-pre-baseline migrations/`).
v0.6.1 has no `upgrade.sh`, and this release's would refuse it anyway (the PostgreSQL major differs and the migration ledger does not match): see "Operator actions".

### Added

- `scripts/notify.mjs`: alerts leave the checker through one channel-neutral delivery layer (adapters, targets with stable ids, per-target state `delivery` in `config/watch-state.json`; the old `lastPostError` and `lastHeartbeat` keys move into `delivery`; sensor failures are tracked in `delivery` per channel). Slack is still the only channel; the options and files are the same, and some wording changed: `watch.mjs status` shows the alert channels (the line "Slack webhook: ..." is replaced by channel lines), `test-message` and its help say "alert channel" instead of "Slack webhook" (including the "nothing was sent" message when none is configured); the alert, heartbeat and failed-post texts are otherwise as before. For one release the state file also still writes all the mirrored old keys (`lastPostError`, `lastHeartbeat`, and `lastSensorPostError` / `lastSensorHeartbeat` when set; and the old `via` values) from `delivery`, and reads state written by a pre-release build, as pre-release and rollback compatibility, so a rollback to such a build or an older daily pass keeps working; the mirror can go in a later release. Every delivery attempt is also kept in `logs/alerts.jsonl` (mode 0600, 12 months, no URLs), read with `node scripts/watch.mjs history [--days N]`.
- A separate Slack webhook for sensor alerts: `setup.sh --sensor-webhook-file ABSOLUTE|off` stores it at `config/sensor-webhook-url` (mode 0600; required when Slack alerts and sensors are on). `sensors_stale`, `check_error:sensors_stale` and the `sensor-bridge` service, restart, out-of-memory and memory alerts go there, and an alert's repeat and clear follow its start (fallback: the facility webhook); the daily heartbeat is posted to both, a sensor post failure is tracked separately in `delivery["sensors-slack"]` (shown by `watch.mjs status`); `watch.mjs test-message sensors` tests it; the doctor warns when it is missing, invalid, equals the facility webhook or recently failed, and `set-capability.mjs sensors on` and `setup.sh` print a notice when it is missing. The sensor webhook is an addition to the facility one: `configure.mjs` refuses `--sensor-webhook-file` when no facility webhook is stored or given in the same run, and `--alert-webhook-file off` while a sensor webhook is stored (unless `--sensor-webhook-file off` is given too); facility alerts never go to the sensor channel. `docs/MONITORING.md`, `docs/SENSORS.md`, `docs/OPERATOR_INSTALL.md`.
- Sensor bridge: a hub whose IP address changed (power cut, router reboot) is found again by itself. While a hub is offline the bridge sweeps `SENSOR_BRIDGE_SCAN` (default the /24 of each hub address; private networks of /22 or smaller, or `off`) at most every `SENSOR_BRIDGE_RELOCATE_SECONDS` (600) with unicast TCP connects and a login, matches the hub by its own id, switches to the new address (`event=hub_moved`), keeps the queued readings and stores the move across restarts. Two hubs that swapped addresses work; a never-reached hub is claimed only by an H100/H200 hub that logs in, reports a temperature or humidity sensor and that no other entry follows (logged as a warning; undo with `--forget-hub <address>`). The sweep runs in the background (other hubs and delivery are not held), refuses python-kasa's "less secure" MD5 login, skips an address whose login was refused for 6 sweeps, covers at most 1024 addresses, and with the sweep on an unknown hub at an address is a failed poll, not a replacement, until a sweep misses the old hub. Per-hub state is keyed by the hub id (older state keyed by address is still read). `docker/sensor-bridge`, `docs/SENSORS.md` ("Keep the hub addresses fixed"), `docs/TROUBLESHOOTING.md`; new variables `SENSOR_BRIDGE_SCAN`, `SENSOR_BRIDGE_RELOCATE_SECONDS`.
- `node scripts/doctor.mjs` warns, while the `sensors` capability is on, when readings do not reach the database: no hub row, a hub offline (for how long) or not reported for the limit, no reading newer than the limit (3 x the larger of `SENSOR_BRIDGE_HEARTBEAT_SECONDS` and `_POLL_SECONDS`, plus `_POST_SECONDS`: 16 minutes by default), or `SENSOR_BRIDGE_HUBS` set with no `sensor-bridge` container. A warning only; `scripts/sensors-check.mjs`, `docs/SENSORS.md`. The 5-minute checker judges the same things and sends the alert `sensors_stale` (two failing runs in a row; not judged for the first 16 minutes after the database or the bridge started); `docs/MONITORING.md`.
- `scripts/windows/register-tasks.ps1`: registers the Windows (WSL2) tasks "Warehouse WSL" and, with `-BusId`, "Warehouse USB" from an elevated PowerShell, replacing the two paste-in blocks of `docs/OPERATOR_INSTALL.md`; verified on Windows (see `docs/OPERATOR_INSTALL.md`).
- `bash scripts/tunnel.sh create [--name NAME]`: one guided step for a locally managed tunnel. It runs `cloudflared tunnel login`
  (a link to open on any machine), refuses a tunnel name that already exists, creates the tunnel, routes the installation's hostname
  to it without `--overwrite-dns`, writes and validates the config and adopts the credential into the state. The account
  certificate is held in a private temporary directory and shredded on every exit path. `adopt` and `install-service` are unchanged;
  the manual sequence and the dashboard route stay in `docs/OPERATOR_INSTALL.md`.

### Fixed

- Security: Storage's locked `systeminformation` 5.33.0 is raised to 5.33.19 (GHSA-3f7j-7jwc-fxfj, GHSA-7648-jmwf-vw7j, GHSA-4vjg-vx72-qq4g); only the lock changed, and `npm audit --omit=dev` for `docker/storage` reports 0 vulnerabilities. It is pulled in by the OpenTelemetry host-metrics packages and `@platformatic/runtime`.
- `scripts/watch.mjs`: the disk check skips read-only mounts (the stack cannot fill them), which removes the false
  `disk_low` alert for the full read-only image WSL2 mounts under `/usr/src`. A read-only mount does not hide a read-write mount of the same device.
- `scripts/watch.mjs`: no false `service_down` or `container_restarts` alerts after a host or distro restart. The 5-minute checker tolerates a health state of "starting" for 4 minutes after the container's start (not for a container that restarted in the last hour; `health`, `doctor --local` and the daily gate are unchanged), and a restart of the whole stack (every running container started again within 5 minutes; usually that is one start of the stack, also from `start.sh`) is not counted per container. One new alert, `stack_restarts`, fires when the whole stack restarted more than 3 times in an hour; one container or a subset restarting still counts as before.

### Documentation

- `docs/SENSORS.md`, `docs/OPERATOR_INSTALL.md`: sensors are optional; when configured, verifying ingest in the database (SQL, timing, `sensor_status`, capability check, exit code 1 with a failed hub, backup while the bridge runs, key into `compose.env` without printing it) is a required step of the install.
- `docs/OPERATOR_INSTALL.md`, Windows (WSL2) section: the results of a second round on Windows 10 22H2 (what is verified and what is
  not), the keep-alive task registered before `tunnel.sh create`, a wait for systemd after a cold start, the planned-work and
  `wsl --update` notes, the USB drive through `usbipd-win` (works; without the Warehouse USB task below the attach does not survive a restart).
  Setting `otp_daily_provider_attempt_cap` is now a required go-live step for an installation reachable from the
  internet. `docs/RELEASE_CHECKLIST.md` has a manual Windows acceptance section.
- `docs/OPERATOR_INSTALL.md`, Windows (WSL2) section: a "Warehouse USB" scheduled task (`usbipd attach --wsl Ubuntu-24.04 --auto-attach --unplugged`,
  boot plus every 2 minutes) that attaches the USB backup drive to the distro again after a restart, with `backup-usb.sh setup --daily`;
  verified (see `docs/OPERATOR_INSTALL.md`). `docs/RELEASE_CHECKLIST.md` checks it after a reboot and after `wsl --shutdown`.
- `docs/OPERATOR_INSTALL.md`, `docs/SENSORS.md`: the operator guide and the sensors guide are trimmed to the current release: notes for installations made before a release or migration are removed; "Baseline reload" and "Major PostgreSQL upgrade" are short stubs (the full procedures are in the git history of the file), and the matching `docs/TROUBLESHOOTING.md` entries are shortened.

### Operator actions

1. PostgreSQL 15 to 18 and a new baseline: an installation of v0.6.1 or earlier cannot be upgraded (v0.6.1 has no `upgrade.sh`, and
   this release refuses its database and its backups; see [Major PostgreSQL upgrade](docs/OPERATOR_INSTALL.md#major-postgresql-upgrade)).
   Install afresh in a new state directory, following [docs/OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md) from the top; the old
   installation's data does not come along.
2. `scripts/watch-timer.sh` is new and `scripts/backup-usb.sh` was rewritten since v0.6.1: `sudo bash scripts/watch-timer.sh install --state "$WAREHOUSE_STATE_DIR"`
   and, for a USB backup drive, `sudo bash scripts/backup-usb.sh setup --state "$WAREHOUSE_STATE_DIR" --enroll /dev/sdX1` (after the guide's backup-key steps)
   ([USB backup drive](docs/OPERATOR_INSTALL.md#usb-backup-drive)). An installation made from `main` after the baseline that moves with
   `bash upgrade.sh v0.7.0` runs the same two commands without `--enroll`.

### Changed

- **Windows hosts: the operator guide describes Ubuntu 24.04 in WSL2 and no longer a Linux virtual machine.** The new section
  [Windows host (Ubuntu in WSL2)](docs/OPERATOR_INSTALL.md#windows-host-ubuntu-in-wsl2) replaces "Windows host with Linux VM": prerequisites,
  Docker Engine inside Ubuntu, a keep-alive scheduled task that starts the distro at boot and after `wsl --shutdown`, the tunnel as the only
  ingress (no LAN fallback on WSL2's NAT), planned work, where the data lives and an acceptance list, with each step marked verified or not
  yet verified. The USB backup path through `usbipd-win` and the "Warehouse USB" task is verified (the acceptance list marks what is not). A Linux operator need not act. The Linux guide gains: the tunnel service in the steps for taking an installation out of
  service, a pointer from the tunnel section to the SMS cap (`otp_daily_provider_attempt_cap`) and the test-installation rule, `health-check.sh`
  in "Ordinary operation", a note to decide the hostname before the first setup (`--api-url` cannot change later) with a link to the DNS
  negative-cache note, and the instruction to delete the account `cert.pem` (which `cloudflared tunnel login` always writes to
  `~/.cloudflared/`) once the tunnel exists. No script, workflow or migration changed.
- **GRN, dispatch and invoice numbers follow a per-facility numbering rule (migration 127).** `warehouse_security.document_numbering` holds one
  rule per document type (letters, financial year, sequence or free text; invoices: restart each financial year or keep counting) and
  `document_numbering_history` records every change, never pruned. New RPCs: `suggest_document_number(p_document_type, p_date)` (the next number, its
  pattern and, where there is none, the reason `TYPE_IT` or `SERIES_FULL`), `get_document_numbering()` (administrators and supervisors) and
  `set_document_numbering(p_document_type, p_rule)` (administrators). `get_next_grn_number`, `get_next_dispatch_number` and `get_next_invoice_number`
  keep their signatures and answer with the same suggestion (they raise the reason where there is no number). `save_grn`, the dispatch create and a
  dispatch edit that changes the number (their bodies are definition files; `update_dispatch_smart` has one now) refuse a number outside the rule with `NUMBER_FORMAT` and the pattern; the letter rule accepts any letter and
  at least `digits` digits, so FAS's series is saved whatever the first letter. The GRN suggestion no longer returns a taken number at a facility whose
  series runs W, X, Y, Z, A, B (the earlier generator stopped at A1000), and it always starts the order of the letters after the longest run of unused letters,
  so W0818-W1000 followed by X, Y, Z and A0257 gives A0258 under `first=W`, `X` and `A`, and one mistyped letter far from the series does not take the
  suggestion over (in a series that runs W to A, a stray from B to K can, and one at L does under `first=W` only, where two runs of unused letters are equally long and the one nearer the first letter wins); `doctor` names GRN letters in use outside the main series (the one that holds the most numbers) and a highest letter that follows a letter that is not full. Each rule has a **check** (`check=on|off` in the setup option, `check` in
  `set_document_numbering`): off, a number outside the rule is saved (a taken number is still refused) and the rule still suggests the next one; a
  document type whose existing numbers do not follow the rule it starts with starts with the check off, and `doctor` warns until it is switched on. `setup.sh --operator --grn-numbering`,
  `--dispatch-numbering` and `--invoice-numbering` choose the rules; `doctor` prints them. `goodsreceived.gr_no`, `invoice.gr_no` and
  `dispatch.disp_no` hold 20 characters (`v_orders_list` is made again). See [Document numbers](docs/OPERATOR_INSTALL.md#document-numbers).

- **A fix to an RPC body or to `authorize_rpc` no longer needs a migration: those functions are definition files that setup applies again when they change.**
  `migrations/definitions/` holds the current text of `warehouse_security.authorize_rpc` and of the eleven RPCs that migrations 111 to 126 had patched
  (`save_grn`, `update_grn`, `delete_grn_safe`, `create_dispatch_with_stock_check_internal`, `get_invoice_data`, `get_invoice_detail`,
  `get_sensor_polling_data`, `refresh_jwt_token`, `operator_prepare_otp`, `operator_verify_otp`, `apply_grn_rates`), each with its grants. After the numbered migrations,
  `setup.sh` applies each file whose checksum differs from the row in the new table `warehouse_migrations.definitions` (the first run after this
  release applies all twelve, which changes no function: the bodies equal what the migrations leave, and `tests/migrations.sh` compares the two
  catalogs), and tells the API to reload. A file may hold only function statements about its one function; the plan refuses anything else before it touches the database,
  stops at a file whose function a migration dropped, and applies every file again after a run that applied a numbered migration.
  So an SQL security fix to one of these functions can now ship as a patch of the current line and as a backport to the previous line
  (`ci.yml` lets a pull request into `release/*` change an existing definition file, and still refuses a numbered migration). Tables, data and
  signature changes stay in numbered migrations. No operator action.
- **Storage's schema version is recorded, frozen on purpose and rehearsed on a populated catalog.** `docker/storage/migrations-head.txt` names the newest
  migration of the Storage image (73, `revoke-grants-to-unused-operations` for v1.80.2); `DB_MIGRATIONS_FREEZE_AT` on the `storage` service holds the
  same name, so an image that moves by accident (a merged Dependabot bump, a rebuilt tag) applies no migration beyond the release's own. Every backup
  records `storage_image=` and `storage_schema_head=` in `metadata.txt`, and `storage_migrations_count=` and `storage_migrations_head=` in
  `integrity.txt`; `db:verify-restore`, `db:restore` and `db:restore-host` refuse, before anything is changed, a backup whose Storage schema is newer than
  the checkout's image knows (an older one, or a backup made before these lines, restores as before: Storage migrates it forward at its next start).
  `pg-boss` in the Storage recipe is pinned to a commit (the one the lock already resolved) instead of a branch. The new `tests/storage-drill.sh`
  (CI job `storage-drill`, weekly and on a change to `docker/storage`; not a required check) seeds thousands of objects, reads every one and a signed URL
  through the API, and rehearses the move to the next tag of the same major, with the freeze still set (the new code must still serve the old schema) and then
  set to that tag's own newest migration, printing how long Storage's migrations took. Dependabot may propose Storage minor updates again (majors stay ignored); each is a notice, because the tests fail until the tag,
  `ENV VERSION`, `migrations-head.txt` and the freeze move together. The quarterly procedure is in `docker/storage/README.md`. Nothing for the
  operator to do: the next `setup.sh` rebuilds the Storage image and recreates the container with the freeze.
- **An upgrade is a planned downtime: the API is closed to phones from before the backup to the end of setup, and the checker follows it.**
  After its preflight, before the backup, `upgrade.sh` runs `bash scripts/maintenance.sh on`: both gateways (`gateway`, and `gateway-lan` when it
  runs) answer every request for `/rest/v1/`, `/storage/v1/` and `/functions/v1/` with HTTP 503, `Retry-After: 120` and the body
  `{"code":"upgrading","message":"The facility's server is being updated. Try again in a few minutes."}`, before the key check and the path check;
  the CORS preflight, `/health` and the `X-Warehouse-Path` header are as before. After the setup of the new release it runs that release's
  `maintenance.sh off`, which recreates the gateways and ends with the health check. The state is the marker `config/maintenance` (not a line of
  `compose.env`): `scripts/compose.sh` hands Compose `WAREHOUSE_MAINTENANCE=upgrading` for every command while it exists, so nothing that
  recreates a gateway meanwhile (the setup of the new release, `start.sh`, a restore) can open the API half way; the gateway reads the word
  `off` or `upgrading` and refuses any other at start. **When a step fails after the checkout has moved, the API stays closed** (the facility may be
  half upgraded): the printed way forward says so, and the way back gains the line `bash scripts/maintenance.sh off` before its health check;
  when nothing was changed yet (a refused check, a failed backup or proof, a checkout that did not move) it is opened again at once. `bash scripts/maintenance.sh on|off|status` is also
  for a planned stop of the API by hand: `on` removes a gateway container that is not running or cannot be recreated (so none can start again open), and `off` creates the gateway again if it has no container; `off` exits 2 when the API is open but the health check failed, and the record then says `maintenance=opened`. The record gains `maintenance=on`, and the way back says that phones recorded nothing after the backup.
  `backup.sh` now stops `gateway-lan` with the gateway (the nightly dump is consistent for phones on the warehouse network too) and starts it
  again apart, as a warning when it will not start; it never lifts maintenance mode. Checker: while an upgrade is recorded the operator lock is
  called stuck after the longer of 2 hours and twice the last backup plus the last verify (at most a day; the verify time is the third field
  of `config/backups-verified.list` that `upgrade.sh` records, the backup's own time stands in for a nightly one that has none); the new alert
  `upgrade_interrupted` fires at once when the record exists and the lock is free, and is never muted; self-healing starts and restarts nothing
  while the record exists; `node scripts/watch.mjs status` says "Maintenance mode: upgrading". `doctor --local` and the health check cannot probe the
  API through a gateway that is closed on purpose and say so as a warning (the LAN probe is skipped the same way); `maintenance.sh off` runs the
  health check again. `scripts/check-release-contents.sh` requires `scripts/maintenance.sh`, because the `upgrade.sh` of the release an
  installation runs now opens the API with the one of the release it moved to.
- **Migrations: a lock timeout, the schema reload per file, and a rule that keeps the order.** Each file runs in its own transaction with a
  10 s `lock_timeout`; one that cannot get its lock (a session of the API holds the table) rolls back whole, and `scripts/migrate.sh` runs the
  plan again, three attempts five seconds apart, before it stops with a message that says what to do. PostgREST is told to reload its schema
  after every file's `COMMIT`, not only at the end. `scripts/check-migration-order.mjs` (CI job `migration-order`) fails a change that
  removes, renames or edits a file of `migrations/` or adds one that sorts before an existing one (`CONTRIBUTING.md`); a later squash of
  the chain is a snapshot kept outside `migrations/` for fresh installs only. `tests/storage_policy_deps.sql` fails when a migration drops a
  column that the storage policies of `scripts/configure-storage.sql` read, and `tests/migrations.sh` applies the newest migration to a
  database that already has those policies, as an upgrade does. A weekly `seeded-upgrade` CI job upgrades a facility with data
  (`tests/seed/`, 300 receipts, 200 dispatches, 40 invoices, photos) and, in a second variant, proves that clashing customer names refuse the
  upgrade before the checkout with migration 117 named.
- **The backend tells the app which release it is, and the minimum app build comes from the release.** `setup.sh` writes
  `<state>/public/release.json` (the tag or `git describe`, the commit, the newest applied migration, the time) and
  `<state>/public/app-compat.json` (copied from `app-compat.json` of the checkout) on every run, after the migrations. `get-public-config`
  answers `backendRelease` and `schemaHead` from the first (`null` while it is absent) and `minimumClientVersion` from the second; it no
  longer reads the minimum from `instance.json`, which keeps the field for older readers, and it answers 503 until `setup.sh` has written
  `app-compat.json`. `get-config` reports the same `backendRelease`. A backend
  release supports the newest app release; an older build is told to update ([docs/API_CONTRACT.md](docs/API_CONTRACT.md)). Nothing to do
  beyond `setup.sh`/`upgrade.sh`; the two files appear under `public/` and are not part of a backup. `setup.sh` and `scripts/restore.sh` write them
  again for the checkout they run from (`scripts/release-info.sh`, after the migrations), so they are right after a rollback with an older checkout too.
  A missing or invalid `app-compat.json` makes `get-public-config` answer 503 saying so, and `doctor` names the file.
- **A restore compares the identity of the instance, not the bytes of `instance.json`.** `scripts/restore.sh` refuses a backup of another
  facility (different `instanceId`, `canonicalOrigin` or `companyName`, and names the field) but no longer refuses one whose
  `instance.json` differs only in the capabilities, the supported API versions, the display name or the minimum app version.
- **The contract checker reads `DROP`.** `scripts/check-mobile-contract.mjs` follows the migrations in order, so a function, table or view
  that the app calls and a later migration drops is reported missing (it passed before); `tests/rpc_callers_exist.sql` also fails when
  a parameter without a default is added to a function fas-sync calls.
- **The REST contract is tested against the real service.** `tests/migrations.sh` starts the pinned PostgREST image on its test database
  and `tests/postgrest-contract.test.mjs` asserts the status, code and message of every refusal the app keys on; the table is in
  [docs/API_CONTRACT.md](docs/API_CONTRACT.md), "What the app may match: codes, not texts".
- **jose 6.2.12 (was 5.10.0)** in `functions/vendor` and the unit tests; Dependabot proposes jose updates again.
- **`upgrade.sh` runs the release's own preflight before the backup, enforces an oldest release to upgrade from, and keeps the old images for the
  way back.** `upgrade.sh` is the script of the release you run now and cannot know what the release you move to needs, so every release now
  carries `scripts/upgrade-preflight.sh` and `scripts/upgrade-floor.txt`; `upgrade.sh` reads them out of the release (`git archive`, as it reads the
  PostgreSQL major) and runs the preflight first, in `--dry-run` too. It prints the operator actions of `CHANGELOG.md` for the whole span **before
  anything is changed** (they are still printed at the end): **run `bash upgrade.sh --dry-run vX.Y.Z` first** and do what it lists under "before";
  the real run, at a terminal and when the list has operator actions, then waits ("Press Enter to continue, Ctrl-C to stop"), and the new option
  `--yes` skips that pause (a run without a terminal on standard input, such as cron, CI or `</dev/null`, never pauses). It checks the host against
  what that release needs (Node.js, Docker and Compose, `rsync` and `tar` with extended attributes, free space: the checks of the release's own
  `setup.sh`, which used to stop an upgrade only after the checkout), refuses an installation older than the release's floor and names the release
  to upgrade to first (no floor yet), and refuses when the free space is below the stored files of the newest verified backup, plus the size of its
  database dump, plus 1 GiB, because the way back is an in-place restore that needs that room (a minimum: the photos added since and new images
  come on top). A refusal says "Nothing was changed". Only an installation that already runs this release (or a later one) reads a release's
  preflight: the move **to** this release is still made by the `upgrade.sh` you have now, which does not, so the preflight works from the next
  release on; a release without one is moved to as before, with a line saying so. The upgrade record gains `preflight=` and `pre_images=`. The backup
  the upgrade takes and proves is put on `config/backups-verified.list`, so the 60-day keep below applies to it, not only to the nightly one before it.
  Before the checkout, `upgrade.sh` tags the images the containers use (running ones, and stopped optional services) as
  `<project>-<service>:pre-<old release>` (`scripts/pre-images.sh`) and keeps a copy of the build record; the printed way back puts them back
  (`bash scripts/pre-images.sh restore <old release>`) so that the old release's setup normally builds nothing and needs no network, and then runs
  `bash scripts/build-images.sh --save` (builds nothing) so that `<state>/images`, the signed copy a lost-host restore loads, holds the old images
  again; after a successful upgrade only the newest set is kept (older tags are removed one by exact name, never with an image prune). A rerun of
  an interrupted upgrade never tags the images again. `restore.sh` now checks, before it moves anything, that the
  checkout contains every migration the backup applied (the check `db:restore-host` already made), so a way back from the wrong checkout stops while the data is
  intact. The checker raises `restore_space_low` when the free space in `data/` is below that same size (it repeats once a day), and the nightly pruning keeps,
  for 60 days, the newest verified backup of each migration state besides the newest 7 (the copy from before a schema change). The install guide has a
  disk-sizing rule, "at least 3 × the photos + 3 × the database + the images + 20 %" ("Disk space"), and the Major PostgreSQL upgrade's disk check now counts
  the photo copy. Every run of `setup.sh` now renames a `KONG_HTTP_PORT` line of `compose.env` to `GATEWAY_HTTP_PORT` (same port; it used to happen only
  with `--gateway-port`), which is what lets a later release drop the old name; the compatibility shims name the release that may drop them. Nothing to do.
- **The USB drive: encrypted by default, pruned, self-contained archives, verified without unpacking the photos** (see [USB backup drive](docs/OPERATOR_INSTALL.md#usb-backup-drive)).
  `scripts/backup-usb.sh` writes one pax tar per run of the newest verified backup (`scripts/backup-archive.sh`: small files first, the
  `storage/` tree last, hard links written out, `user.*` attributes kept), `warehouse-<utc>.tar.enc` unless `--no-encrypt` was typed, with
  the checksum and signature files; the restore check unpacks only the small files (`verify-restore.sh --no-storage-tree`) after
  checking that the state directory has room (the archive is hashed before it is listed or opened); the drive keeps the newest three
  valid archives and never deletes the newest, a damaged, unsigned or foreign one, and deletes nothing to make room when deleting could
  not make enough or when the free space cannot be read (the run is then refused); `scripts/backup-key-escrow.sh` records that the whole
  backup key was given back from a copy kept elsewhere (`show` asks for the whole key, `confirm --key-file FILE` compares a file;
  `config/backup-key.escrow` holds a fingerprint), which enrolment and encrypted runs require; the `usb_backup` alert and `npm run
  doctor` warn when it is missing, and when an installation still writes readable archives because it never reran the USB setup. A
  step of the copy that fails (the rename, the checksum file) fails the run, and checksum or signature files left without an archive
  by an interrupted copy are removed. Readable archives are never deleted on a run with restore verification switched off. The
  lost-host restore accepts stored files whose names have spaces. CI's lost-host drill rebuilds a host from an encrypted USB archive and
  the key copy alone.
- **LAN fallback (`gateway-lan`, `scripts/lan.sh`).** A second, optional nginx container (Compose profile `lan`) that serves the
  gateway's routes over plain http on the host's own private address, for phones on the warehouse network while the internet is down:
  the same key check, body limits and rate limits, no trust in a client-supplied address (the per-phone limits and the per-source OTP
  limits see each phone's own address), `allow <warehouse network>; deny all;`, a pinned `Host` (the server's own address, with or
  without the port, or 404), and `X-Warehouse-Path: lan` on every answer (the public server sends `public`). It is **the gateway's own
  image** (the LAN server and a copy of the http template are kept in it under `/etc/nginx/templates-lan`; no second build, no mount from
  the checkout), so an upgrade that rebuilds the gateway rebuilds the fallback with it. `get-config` offers the address to signed-in
  phones as `urls.lan` while it is on; `get-public-config` never does. `doctor` (`--lan`, and `--local` as a warning) and the checker
  (`lan_http_down`, `lan_ip_changed`, and the `gateway-lan` log in the gateway rates) look after it, including a REST request with the
  installation's anon key, which catches a container that holds the keys from before a rotation. `doctor --lan` also warns about a range
  with fewer than 4 addresses, rootless Docker, Docker Desktop, `"iptables": false` and a `LAN_CIDR` that overlaps a Docker network. A
  caller's `COMPOSE_PROFILES` no longer reaches Compose through `scripts/compose.sh` (compose.env alone decides). See
  [LAN fallback](docs/OPERATOR_INSTALL.md#lan-fallback-plain-http-on-the-warehouse-network).
- **The gateway is plain nginx from the official image; Kong is gone.** `docker/nginx` replaces `docker/kong.yml` and the
  `eval` entrypoint: nginx 1.30 (alpine-slim variant, pinned by tag and digest, no HIGH or CRITICAL finding at the time of the
  change), the routes, key check, CORS, body limits and the redacted access log as before, 128 MB instead of 512 MB, a read-only
  root file system, no capability and a non-root user. The configuration is plain nginx files plus two templates in which
  the image's own envsubst puts the origin and the two API keys (only those three variables, and the container refuses to start
  on a value that could change the configuration); the old `eval` of a shell string over `kong.yml` is gone, which closes the open item
  in `docs/CONTAINER_SECURITY.md`. Real-IP trust is in the public server block only, in front of a routes file shared with the
  LAN server of the optional `gateway-lan` service. Upstream names are looked up again every 5 seconds without a reload. The Compose service
  is `gateway`, the in-network name `http://gateway:8000`, and the variable `GATEWAY_HTTP_PORT` (`KONG_HTTP_PORT` still works).
- **Rate limits are a leaky bucket, not a counter per clock minute.** REST: 30 requests a second per client address with a burst
  of 1800 (`rate=30r/s burst=1800 nodelay`), which is the same 1800 a minute on average and 18 a minute for each of 100 phones,
  but 1800 may now come at once and the next is refused until the bucket drains at 30 a second (HTTP 429 with the same JSON
  body and a `Retry-After: 1`). Functions: 100 a minute with a burst of 100; the hourly cap of 6000 is gone, since 100 a minute
  adds up to 6000 an hour. Storage still has no limit. The gateway no longer sends the `X-RateLimit-*` headers.
  `tests/gateway-smoke.mjs` checks the new behaviour per client address.
- **Differences from Kong that a client can see.** A preflight is answered 204 (Kong: 200); a request whose `Content-Length` is
  over the body limit is answered 413 before the key is looked at (Kong: 401 first); the API key is read from the `apikey` header
  only, not also from a query parameter, and its letter case is ignored (nginx matches the keys of a map that way; the anon key
  is public and PostgREST checks the user's token itself); `Retry-After` on a 429 is always `1` (Kong sent the seconds until its
  window reset, up to 60, and the app counts down from it on a 429 from a function); Storage no longer receives `X-Real-IP` and
  `X-Forwarded-For` (Kong could not remove them); the upstreams receive no `X-Forwarded-Proto`, `-Host`, `-Port`, `-Path` or
  `-Prefix` (checked: no function, SQL or app path uses them); every route sets `CF-Connecting-IP` from the address the
  gateway settled on; the `Server` header reads `nginx` without a version; no `X-Kong-*` or `Via` headers.
- **New at the gateway.** A path with a dot segment (`/./`, `/../`, also written `%2e` or with the slash as `%2F`) is answered
  404 on every route, so a `..` that an upstream might resolve never reaches it (the app creates no such names). A request body
  that arrives slowly is cut off after 20 seconds between two reads on REST and functions. `/health` answers the container's
  own check only; through the tunnel it is a 404. Response buffers are 0.5 MB a request (Kong: up to 10 MB) so that slow readers fit
  the 128 MB of the container; a larger answer is passed on as the client takes it (`docs/CONTAINER_SECURITY.md`, Memory).
- **Request bodies are streamed to the upstream** instead of being written to a file first, and a Storage download is passed on as it
  arrives, because the gateway's only writable place is a small memory-backed `/tmp`.
- **Built images are saved, and signed.** After a successful build `scripts/build-images.sh` writes the images it built to
  `<state>/images/<service>.tar` (`docker save`, about 2.5 GiB in all; skipped with a warning if under 5 GiB, or the size of the newest
  backup when larger, would stay free) with a copy of the build record, and `db:restore-host` loads them (`--images DIR`, or an `images`
  folder next to the backup) before the restore, so a lost-host rebuild does not need Debian, npm and Chrome for Testing (Docker Hub is still needed for the postgres and PostgREST images).
  The folder is signed like a backup (`SHA256SUMS` over every file, `SHA256SUMS.hmac` with the backup key) and `db:restore-host` loads
  nothing that does not authenticate with the key it is given: a folder named with `--images` is refused, one found next to the backup is
  ignored, and `--allow-unsigned` never uses saved images. A tarball whose save was skipped or failed, or that the record no longer
  names, is removed. The folder is not in a backup, but the USB backup copies it to the drive beside the archives (below);
  `bash scripts/build-images.sh --save` writes it for an installation that is already built
  ([docs/OPERATOR_INSTALL.md](docs/OPERATOR_INSTALL.md#backup-and-restore)).
- **Release images: built and scanned once by the release workflow, pulled by digest at a facility; the USB drive carries the saved
  images.** The `v*` tag workflow has a second job, `publish-images`: it builds every image with `--no-cache`, scans each with the
  repository's scan and exception ledger (a HIGH or CRITICAL row no valid exception covers fails the run before anything is pushed),
  pushes them to `ghcr.io/abhiguru/supabase-warehouse-template/<service>` and attaches `release-images.json` (each image by digest, with the
  fingerprint of its recipe) to a draft GitHub Release. `setup.sh` now runs `scripts/build-images.sh --from-release`: a checkout exactly at
  a release tag downloads that file and, for each image it would build whose recipe fingerprint is the released one, pulls the image by
  digest, checks the digest and records it as a build would; it prints which services were pulled and which built. The facility's
  build stays the fallback and is what runs for `main`, a branch or a changed recipe, when the file or `ghcr.io` cannot be reached, or when
  a digest does not match, each with one line that says why. What is scanned is what runs for a pulled image
  ([docs/CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md), "Release images"). `scripts/backup-usb.sh` copies the saved images
  (`<state>/images`, signed with the backup key) to `warehouse-backups/<state name>/images` on the drive, once and again after a change,
  unencrypted (they hold nothing of the installation) and outside the archives; `db:restore-host` finds them next to the archive it is given.
  The enrolment output says how much room they add (twice that while the images change). The copy is the last step of a run: when it fails
  the archive copy still counts, pruning has already happened, and the run says "saved images NOT copied" (shown by `npm run doctor`).
  The release checklist gains the publication steps (public packages after the first push, the asset check, publishing the draft).
- **Release images carry their commit; a final release re-tags its candidate's images; the owner switches on immutable releases.** Every
  published image has the labels `org.opencontainers.image.revision` (the commit) and `org.opencontainers.image.version` (the tag);
  `build-images.sh --from-release` refuses a pulled image whose revision is not the checkout's commit (or has none) and builds it instead. A
  `vX.Y.Z` tag on the commit of its newest `vX.Y.Z-rc.N` builds and scans nothing: it re-tags the candidate's images by digest and lists
  the same digests, so what ships is what was scanned and rehearsed (the release checklist says what that means for a vulnerability
  published between the two). The checklist makes GitHub's immutable releases a step before the first candidate, and
  [docs/CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md) states the trust honestly: the account, TLS, the digest, the immutable release and
  the revision label; there is no cryptographic signature of the images. A pull is stopped after 20 minutes
  (`WAREHOUSE_IMAGE_PULL_TIMEOUT`, seconds) and the image is built here; a host that is not x86-64 builds instead of pulling.
  `db:restore-host`, at a checkout exactly at a release tag, runs `build-images.sh --from-release` before the restore, so images the
  saved ones do not cover are pulled rather than built (`scripts/restore.sh` is unchanged). A pre-release is now recognised from the tag
  without its `+build` part.
- **`stop.sh` survives a reboot.** It writes `<state>/config/stopped-by-operator`; `start.sh`, `setup.sh` and `restore.sh` remove it.
  While it exists the boot unit does nothing, the checker does not self-heal, and `status`, `doctor` and the `start.sh` hint say
  "stopped by the operator; run start.sh". A reboot in the middle of a manual procedure (Baseline reload, Major PostgreSQL upgrade,
  restore) no longer starts the stack on an empty data directory.
- **Self-healing is narrower.** It starts `exited` and `created` services with `up -d --no-build --no-recreate --no-deps --pull never`
  (it can neither build, pull, recreate nor start dependencies) and does so at most 6 times per service in 24 hours; after that
  `service_healed` says the service needs a person.
- **The 5-minute checks go on during the daily pass.** The host, disk, database and backup-file checks keep running while the pass
  holds the operator lock, and `operator_lock_stuck` fires after 4 hours for the pass (its own limit), not 2. A pass cut off by a power
  cut is recognised at the next trigger and made again at once (it used to wait 4 hours). The checker's and the pass's writes to
  `config/watch-state.json` are serialised with a lock file. The pass also waits for a running pooler that is unhealthy (`supavisor`).
- **New and changed alerts.** `sms_delivery` is checked every hour (it was once a day), with a second rule for the last hour;
  `break_glass_used` fires at once when `public.audit_log` holds a break-glass row (`CODE_ISSUED` or `SIGN_IN`) from the last 24 hours;
  `clock_unsynced` compares with Cloudflare's own clock (`/cdn-cgi/trace`) and falls back to the `Date` header;
  `daily_timer_legacy`. The gateway-log checks (`api_error_rate_high`, `api_latency_p95_high`, `api_429_rate_high`) read
  `docker logs -t --tail 5000` and cut to 5 minutes by the time stamps: `docker logs --since` returned nothing for any window up to
  an hour on a Docker 29.9.1 host, which would have kept them at "too few requests" for good (`tests/gateway-smoke.mjs` likewise).
- **Release channel, support window and `upgrade.sh`.** `upgrade.sh` ([Rerun and upgrade](docs/OPERATOR_INSTALL.md#rerun-and-upgrade)) with its upgrade record
  (`scripts/upgrade-record.mjs`), `scripts/pg-major.sh` (the PostgreSQL major of a tree or a tag, which `upgrade.sh` and CI compare),
  `SECURITY.md` (the current line gets a patch from `main` when `main` holds nothing unreleased beyond the fix, else the next minor; the
  previous minor gets a backport of a code-only fix for 6 months after the next minor; a fix that needs SQL is never backported; a fix is
  announced in a GitHub release note with "Security" in its title), `SUPPORT.md`, `CONTRIBUTING.md` (release flow, how a security fix ships,
  what belongs in `setup.sh`) and `docs/RELEASE_CHECKLIST.md` (the release note template, the `upgrade.sh` rehearsal on a release candidate
  `vX.Y.Z-rc.N` before the same commit is tagged `vX.Y.Z`). A new baseline must list the migration names it replaces (`CONTRIBUTING.md`),
  because `upgrade.sh` refuses a release whose migrations lack a name the database recorded. `release.yml` also runs
  `scripts/check-release-contents.sh` (the `CHANGELOG.md` section, `upgrade.sh`, `scripts/pg-major.sh`, the inherited lock and the
  functions recreate in `setup.sh`).
- **`setup.sh` recreates the `functions` container** after its full start (`up -d --force-recreate --no-deps --wait`), so the code on disk
  is the code that runs, whether the move was made by `upgrade.sh` or by hand. `upgrade.sh` no longer recreates it or runs the doctor
  itself: after the checkout it is the old release's script, so everything that depends on the release moved to is a step of that release's
  `setup.sh`.
- **CI.** A new `operator-upgrade` job installs the newest release tag before the change (its own `upgrade.sh`, unchanged), or, when no
  tag on the same PostgreSQL major exists, the merge base with the target branch (with this change's `upgrade.sh` added), and moves it to
  the commit with `upgrade.sh --ref`; it checks the record is gone, the doctor, the identity, the administrator and that no table lost
  rows. `ci.yml` runs for `release/**` branches and fails a pull request into one that changes `migrations/`.
  `.github/workflows/keep-alive.yml` commits a timestamp once a month to the orphan branch `keep-alive` and calls the documented endpoint
  that enables the scheduled workflows (`actions: write`, this workflow only). That this keeps GitHub from disabling them after 60 days is
  unverified; the owner checks the Actions tab after a long absence (`docs/PRODUCTION_DEPENDENCIES.md`).
- **Backup format v6: the stored files as a hard-linked tree with a signed manifest, and a short stop.** `db:backup` copies
  `data/storage` with `rsync -rptX --link-dest=<previous backup>/storage` into `storage/` (first pass with the API up, then the
  services stop for `pg_dump`, the catalog queries and a last `--delete` pass, then restart), instead of a gzip tar of every
  photo each night; `storage.manifest` (sha256 of every file) replaces `storage.tar.gz` in the signed `SHA256SUMS`, and
  `metadata.txt` records `link_base=`, `storage_files=`, `storage_bytes=`, `storage_new_bytes=`, `stop_seconds=` and
  `duration_seconds=`. The backup it links from must pass its own signature check (else the next older one is used, with a
  warning); a shared file whose bytes no longer match that backup's manifest, or cannot be read, is not linked: it is copied
  again from the live storage, the night ends ok with `WARNING: N files re-copied: backup <name> has a damaged copy` (daily status
  line, `rot_repaired=` in `metadata.txt`), and only a live file that does not match the recorded checksum either fails the night.
  The last pass of the copy goes into a new directory, so a change of extended attributes or mode made while the services are stopped
  never reaches a file that earlier backups share. `db:verify-restore`, `db:restore` and `db:restore-host` accept v5 and v6 (`backup_check_format`); the label must
  agree with the signed list; `db:verify-restore --no-storage-tree` checks everything except the hashing of the tree. `db:restore`
  copies a v6 tree with `rsync -rptX` and checks free space first; a v5 restore keeps `tar` (now with `--xattrs`). After either restore,
  once the services run, it looks at up to 20 restored files and, when any has no content type, runs the new `scripts/storage-retag.sh`
  (`npm run storage:retag`, `scripts/retag-storage-metadata.cjs` inside the storage container; `-- --if-missing` is the look at a
  sample first). `db:restore-host` checks the disk for an archive or a backup folder before copying it, and unpacks with
  `tar -p --xattrs` (modes kept). `doctor` checks for
  `rsync` (built with extended-attribute support) and GNU tar `--xattrs`: a refusal for `setup.sh` and `db:restore-host`, a warning
  for `start.sh`. The USB copy archives the whole backup folder as one self-contained archive, see [USB backup drive](docs/OPERATOR_INSTALL.md#usb-backup-drive).
- **A backup checks the free space first, and old backups are pruned whatever the verify says.** `db:backup` now refuses, before it
  stops any service or writes anything, when the disk of the backup folder has less free than it needs plus a reserve
  (`WAREHOUSE_BACKUP_RESERVE_MB`, 2048 by default). Linking from an earlier backup it needs twice the new stored files (and their
  folders) plus the database dump plus 256 MiB; with nothing to link from (the first v6 backup) it needs the whole photo tree once plus
  10%, plus the dump, plus 256 MiB. The free space is read with `df`, else with `stat -f`; if neither answers the backup is refused
  (the check is never silently off), and when `stat -f` had to stand in, the daily status line carries a warning. The numbers are the
  last line on standard error and in Slack `backup_failed`, and a backup that goes ahead records `preflight_need_mb=` and
  `preflight_avail_mb=` in `metadata.txt`. Until now `watch-daily.sh` skipped pruning and retention whenever the day's backup or its
  verify failed, which is when a full disk needed them most, and each failed attempt left another backup behind. The daily pass now
  prunes and applies retention after every attempt (only a database that is not running or not healthy ends it before them). A backup
  whose verify passed is written to `config/backups-verified.list`; pruning keeps the newest 7 backups **and the newest verified one**,
  however old, **and the backup that an interrupted `upgrade.sh` recorded as its way back**, so nights of failing verifies cannot push
  the last good backup out. The next backup links from the newest backup verified within the last two days, else from the newest one
  that passes its signature check, so failing verifies do not make every night copy the same new photos again. The failed-verify
  message in the daily status names the verified backup that is kept. The local restore points stay at 7. The first v6 backup needs room on the backup disk; otherwise nothing to do (the list fills at the first night that
  verifies; until then the newest 7 are kept, as before). TROUBLESHOOTING has an entry "backup refused: not enough free space".
- **Setup asks for the PDF letterhead.** A first `setup.sh --operator` without `--letterhead-file` asks on a terminal for the path of a
  JPEG or PNG (Enter means plain PDFs) and, with no terminal (a script or an agent running setup), refuses with "choose the PDF
  letterhead" until `--letterhead-file PATH` or `--letterhead-file off` is given, as for the Slack webhook. A rerun without the option
  asks nothing and keeps the letterhead; `--letterhead-file ask` asks on a rerun. CI passes `--letterhead-file off`.
- **Pooler on/off.** The pooler is only on when turned on (`bash scripts/pooler.sh on|off|status`); a new install has no pgbouncer
  objects, no `_supabase` database and no pooler secrets, and backups no longer contain `_supabase.dump` (old backups still restore;
  the file is skipped with a note).
- **View jobs** works for administrator, supervisor and staff (`get_print_jobs`, `cancel_print_job`).
- **Direct table reads removed on 18 tables** (migration 123); 12 stay readable (list in `CLAUDE.md`, `tests/role_allowlist.sql`).
- **`audit_log` keeps 2 years (730 days)**; monthly partitions are created 3 months ahead and older ones are dropped by the daily retention.
- **Three RPCs dropped** in migration 123: `restore_customer`, `safe_delete_customer`, `get_open_invoices_for_customer`.
- **Edge CORS removed.** Only Kong answers CORS; the edge functions no longer add `*` headers.
- **Renderer image fonts trimmed** (941 to 826 MB); the golden PDFs are unchanged at fuzz 0.
- **`scripts/migrate.sh --through <file>`** applies pending migrations up to the named file (an unknown name is refused); the Baseline reload uses it.
- **Slimming round 2, database (migration 123).** About 110 functions that nothing calls (90 in `public`, 2 in `auth`, 19 that only
  tests called, among them the second invoice-save path `save_invoice(jsonb)` and the `*_item_storage_price` helpers the app never
  uses), 8 views, 16 tables, 12 columns and 13 duplicate indexes are dropped; five live functions lose a dead reference
  (`delete_grn_safe` and `save_invoice_internal` still answer `auto_invoice_errors` and `resolved_errors_count`, now as 0;
  `run_database_retention` no longer lists four counts). New anon-callable `get_public_config(text)` returns
  `{app_version, maintenance_mode, feature_flags}`, so `get-public-config` no longer holds the service-role key. The 17 ordinary
  `uuid_generate_v1()` defaults become `gen_random_uuid()`; `dispatch_trl`, `goodsreceived_trl` and `invoice_trl` keep v1 ids and
  the `uuid-ossp` extension stays (the app's `string().uuid()` accepts versions 1 to 5 only). The OTP cleanup trigger is gone; the
  7-day `ephemeral_auth` retention rule is the only OTP clean-up. `trg_restore_stock_on_dispatch_delete` stays. The contract
  docs ([API_CONTRACT](docs/API_CONTRACT.md), [STAFF_GRN_POLICY](docs/STAFF_GRN_POLICY.md), [INVOICE_RULES](docs/INVOICE_RULES.md)) mark the dropped entries.
- **Edge functions call PostgREST and Storage directly** (`rest:3000`, `storage:5000`) for reports, PDFs and config, not through Kong;
  `operator-otp`, `central-exchange`, `ingest-sensor-readings` and the profile read of `_shared/auth-helpers.ts` do too (only
  `apikey` and `Authorization` are sent). Only the client to Kong path remains under Kong's limits.
- **Images.** Storage is a two-stage build on a clean pinned `node:24.21.0-alpine3.23` (no compiler); the db image replaces the
  base image's Go `gosu` with a `setpriv` shell shim (no Go build, no Go CVE rows); the `pdf-renderer` `GIT_SHA` and label moved
  to the end of the Dockerfile so a commit no longer rebuilds the `apt-get` layer.
- **Health.** `health-check.sh` is a thin wrapper over `node scripts/watch.mjs health`, also used by `doctor --local` and
  `tests/recovery-check.sh`. Only the default services can fail it; optional ones (sensors, printing, pooler) show `warn`.
  `--wait 0` makes one attempt; the gateway probe reads a `feature_flags` row through Kong, not `/rest/v1/`.
- **Scripts.** `scripts/check-readiness.sh` is folded into `doctor --host-preflight` (run by `setup.sh`); one `operator-lock.sh`
  replaces three inline `flock` copies; `setup.sh` and `restore-host.sh` check for `node` before the first `node` call
  (`scripts/require-node.sh`); the CI-only drivers (`gateway-smoke`, `gateway-dns-check`, `load-smoke`, `recovery-check`,
  `cups-check`, `sensor-bridge-check`, `pooler-check`) live in `tests/`; the npm script `keys:rotate` is gone.
- **Tests, docs and CI.** About 1,000 lines of tests went: the three hand-run HTTP drivers and their refusal tests, tests that pinned exact doc sentences, gates that were always true, text checks of the frozen baseline (its hash
  pin stays), CI step-order checks, the pre-migration-61 report code and its tests. One table (`tests/removed-components.test.mjs`)
  guards every removed component; one test checks that every `tests/*.sql` is registered once in `tests/migrations.sh`; the report
  HTML hashes were re-taken. `THIRD_PARTY_NOTICES.md` is the only place that names pinned versions and holds the ownership
  review (`docs/ATTRIBUTION_REVIEW.md` is merged into it). CI: the `pdf-renderer` and golden-page jobs are one job that runs only when `docker/pdf-renderer/`, `tests/golden-pdf/`, `functions/_shared/` or `ci.yml` changed (a `changes` job decides; none is a required check); no npm cache in `validate`, one `CI_RUNNER` comment, no duplicate
  verify in `operator-install`, and the `contract` job runs `tests/rpc-callers.test.mjs` against the pinned app. The alert-webhook
  terminal test skips on a runner without a usable pty. `tests/sensor-bridge-check.sh` fails, not "Skipped", without its Dockerfile.
- **Images: supabase/edge-runtime 1.77.8 and PostgREST 16.5.** Bug-fix releases of both (v1.77.4 and v16.4 before), pinned by digest as
  before; edge-runtime also updates its TLS library (rustls) and root certificates, which the functions use for outbound HTTPS. Nothing to do beyond the normal upgrade: `setup.sh` rebuilds the `functions` image (its recipe changed) and pulls the new `rest`
  image. The image-scan exception `rest-no-package-inventory` now names the v16.5 digest, and `THIRD_PARTY_NOTICES.md` the new versions.
- **Release and CI gates: the Chrome pin warns, the npm audit leaves the required check, base images are watched.** (1) A Chrome for
  Testing pin more than 14 days behind Stable no longer blocks a release tag, security backports included: `release.yml` runs
  `scripts/check-cft-freshness.mjs --mode warn` (a warning with the pinned and Stable versions and the age, always exit 0); the weekly
  `cft-freshness.yml` (`--mode fail`) keeps opening its issue, and that issue is the only signal (`docs/CONTAINER_SECURITY.md`, "PDF
  renderer", now states the renderer's threat model). (2) The live `npm audit` of `docker/storage` and `docker/pdf-renderer` is no longer in
  the required `validate` check: a pull request fails only for a HIGH or CRITICAL advisory it adds itself (`scripts/audit-compare.mjs`
  compares the change's audit with the base commit's, only for a tree whose manifests it touches), unless
  `docker/npm-audit-exceptions.json` covers it (reviewed, owner named, at most 90 days, an expired entry covers nothing; the ledger starts
  empty). The new weekly `dependency-audit.yml` runs the live audit and opens or closes one issue. (3) The new weekly `base-images.yml`
  (`scripts/check-base-images.mjs`) opens one issue when a pinned official base image (node, nginx, python, postgres, debian, ubuntu) is no
  longer published in its variant (node dropping `alpine3.23`, which Storage pins, is the first; nginx stopping 1.30; python dropping
  `slim-bookworm`) or its tag was last pushed more than 120 days ago. A Docker Hub rate limit (429) or outage is neutral; any other
  Docker Hub answer the check cannot use fails the run, so the age check cannot stop unseen. When one of these two issues is already open
  and a finding is new in it, the run adds one comment with only the new lines (an edit alone notifies nobody). The keep-alive
  workflow enables the two new schedules too. (4) The nginx pin test accepts any even minor from 1.30 in the `-alpine-slim` variant, so the
  yearly stable move needs no test edit. (5) The `functions` image runs `edge-runtime --version` once at build, so a base that no longer
  matches the binary's libc fails the build and not the start of every edge function; `setup.sh` rebuilds that image once (it already
  rebuilds for this release), and nothing else changes for an operator.

- **A maintenance calendar, host warnings and a collation check.** [docs/MAINTENANCE_CALENDAR.md](docs/MAINTENANCE_CALENDAR.md) lists every dated
  obligation of the next four years (renewals, end-of-life dates, the PostgreSQL move planned for 2029 H1), where each is checked and what
  happens if it is missed; forecasts are marked as such. The monitoring checker raises three weekly warnings that call no network:
  `cloudflared_old` (the installed version is 11 months old, or the tunnel still runs a replaced binary), `host_node_eol` (the host's Node.js
  major is within 60 days of its end) and `root_copy_stale` (a file installed with `sudo` was written by an earlier release; the USB-backup rule and
  unit and the checker, daily and boot units now carry a `# Recipe: sha256:` line, so `watch-timer.sh install` and `backup-usb.sh setup` are
  the commands the alert names after an upgrade). `node scripts/doctor.mjs` fails when the `postgres` database's recorded collation version
  differs from its C library's (`rotate-keys.sh` and `db:rotate-passwords` run that check first and refuse before changing anything), pointing at the new "Collation changes" section of `docs/OPERATOR_INSTALL.md`, which also records the rule that
  the database image's Debian base is never changed in place. See [docs/MONITORING.md](docs/MONITORING.md).

### Removed

- `docker/docker-compose.override.yml` (merged), `scripts/drop-logical-slots.sh` (the cluster is built with `wal_level=replica`),
  `scripts/check-readiness.sh`, the Go build of `gosu` and `LICENSES/gosu/`, `BIND_ADDRESS`, `PGRST_DB_USE_LEGACY_GUCS` and Storage's
  `POSTGREST_URL` and its `rest` dependency, `docs/ATTRIBUTION_REVIEW.md`.
- Earlier in this release (all in the tag `migrations-pre-baseline`): Supabase Realtime (the app re-reads on a timer), the list-refresh
  machinery and `pg_cron`, GoTrue (the `DB_PASSWORD_AUTH` line), Studio and postgres-meta, imgproxy and the `customer-images` bucket,
  Grafana, the Prometheus stack and the wal-g binary, `pgjwt`, `pg_net`, `pg_graphql`, `supabase_vault` and `http`, the GraphQL route,
  supabase-js in the functions image, the Gotenberg upgrade path, the second-disk backup helper and backup formats before v5.

### Possible duplicate warning (migration 124)

New migration (`duplicate_warning`), the server half of the owner decision of 2026-10-21: a **warning**, never a block, when a GRN or a
direct dispatch looks like one that was just saved. It is **opt-in**: only a call that asks for it, and sends a request key, is checked, so an
older app build and `fas-sync`'s bulk push (named arguments, no flag) behave exactly as before. Details and every field of the answer:
[docs/API_CONTRACT.md](docs/API_CONTRACT.md), "Possible duplicate (migration 124, 2026-10-21)". No data is changed and no index is added.

- **GRN.** `save_grn` gains the trailing parameter `p_warn_duplicate boolean DEFAULT false` (after `p_rates`; every existing argument keeps
  its name). With `true` and a request key, a live GRN of the same customer, the same GRN day (Asia/Kolkata) and the same SET of (item,
  packaging) lines, created in the last 30 minutes by anyone, is answered `POSSIBLE_DUPLICATE` (`success:false, error_code:'WH409'`, the
  `NUMBER_TAKEN` shape) and nothing is written. Quantity, weight, line order and repeated lines are ignored; packaging is compared trimmed, in one
  case, with white space runs as one space. The old 17-argument function is dropped and the new one made with the same owner, security,
  `search_path`, `jit` and grants, so PostgREST sees one `save_grn`.
- **Direct dispatch.** `p_dispatch_data.warn_duplicate = true` with a request key (no signature change; both `create_dispatch_with_stock_check`
  signatures): a live dispatch of the same customer with the same SET of lots and the same vehicle (upper-cased, spaces and hyphens removed),
  created in the last 30 minutes, is answered `POSSIBLE_DUPLICATE`. A dispatch from an order (`source_order_id`) is never checked.
- **Order of checks.** After the saved-answer lookup (a resend of a saved request still returns its stored answer) and after every other
  validation and refusal: the check is the **last step of the write block** (for `save_grn` after the lines, images and rates; for the dispatch
  after the lines, stock, movements and cart handling). A match raises `dup_warn`, the existing handler returns the answer, and the rollback leaves
  nothing written, so a quantity, rate (`RATE_MISSING`, `RATE_PLANNED`...) or image refusal is answered instead of the warning, never after
  "Save anyway". The answer is never stored under the request key. The newest match is reported, with `existing_id`, `existing_number`,
  `existing_created_at`, `existing_created_by` (a name, or null), `customer_name`, `items`, `vehicle` (dispatch) and `window_minutes: 30`.
- **Helpers.** `warehouse_security.possible_duplicate_grn` and `possible_duplicate_dispatch` (not granted to any API role; they skip the record
  being written; an error inside one is logged as a `WARNING` and means no warning, so the save then answers as before). The GRN lookup is
  bounded by customer and by the business day as a range of `date`. Both functions are patched from their latest definition with the
  marker-count pattern.
- Tests: `tests/duplicate_warning_124.sql` (new, registered in `tests/migrations.sh`); case 12 of `tests/concurrent_rules.sh` (two sessions: the
  second of two creates is warned and names the first; an overlapping resend gets the stored answer); `tests/grn_rates.sql` names the new last parameter.


### Sliding sessions, per-source limits and break-glass sign-in (migration 126)

New migration (`sessions_and_source_limits`), the owner decisions of 2026-10-25 for review items 2 and 20 of the production-readiness review.
The app needs no change (it never reads the refresh token's lifetime; the one answer it treats as definitive, `Session expired`, is kept).

- **Sliding sessions.** `warehouse_security.issue_session`: for an active, approved profile each refresh moves the session's end to
  `now() + session_idle_seconds` (default 2592000, 30 days; kept between 1 hour and 365 days) but never past `refresh_sessions.created_at +
  session_max_seconds` (default 7776000, 90 days; never below the idle time, at most 1095 days). A new sign-in ends after the idle time (was
  a fixed 7 days). Another active profile keeps 7 days and is not extended. A session already past the absolute limit is not renewed
  (`Session expired`, `P0001`). `update_user_status(false)` still deletes sessions. `refresh_jwt_token` keeps its reuse rule but is patched
  (marker): the record of a replaced token now lasts until `created_at + session_max_seconds` at the latest (never less than the end the
  session had), where it used to end with the session's end at the time of the refresh. Sessions used to end within 7 days, so the two
  coincided; a sliding session would have outlived its records and a stolen, replaced token would have been refused without ending the
  session. Cost: the small rows of replaced tokens stay up to 90 days instead of 7, and go with the session. The two clamps are read by
  new helpers `session_idle_seconds()` and `session_max_seconds()`. The keys are seeded once by the migration and
  `scripts/configure-auth.sql` (`ON CONFLICT DO NOTHING`: a rerun of setup keeps an operator's value, unlike `access_seconds`, which is
  rewritten from `JWT_EXP`).
- **Per-source OTP limits are `auth_config` keys.** `otp_source_hourly_sends` (30; was the literal in `operator_prepare_otp`) and
  `otp_source_hourly_failures` (20; was the literal in `operator_verify_otp`), same defaults. New optional `otp_trusted_source_list`
  (comma separated addresses and CIDR ranges; the facility's Wi-Fi address; named apart from the table `warehouse_security.otp_trusted_sources`,
  which holds a phone's own trusted networks) gets `otp_trusted_source_hourly_sends` (default 120; the larger of the two limits applies).
  A range wider than /8 (IPv4) or /32 (IPv6) is an error where the list is read (`22023`, the entry named), and a trigger on `auth_config`
  refuses to store such a list, so a typo like `0.0.0.0/0` cannot make the whole internet a trusted source. `reset_otp_limits` is unchanged
  (per-phone counts only). New helpers `warehouse_security.address_in_list`, `otp_source_send_cap`, `otp_source_failure_cap`,
  `check_trusted_source_list` (trigger function), `session_idle_seconds`, `session_max_seconds` (not granted to any API role).
- **Break-glass administrator sign-in.** `warehouse_security.break_glass_code(phone)` (`supabase_admin` only) makes a one-time six-digit code,
  valid 10 minutes, for an existing active, approved administrator; `operator_verify_otp` accepts it after looking for an SMS code, once,
  until five wrong tries, without marking the number verified or the address trusted, and writes `audit_log` rows (`break_glass`,
  `CODE_ISSUED` and `SIGN_IN`). `scripts/break-glass-admin.sh <number>` runs it under the operator lock and prints the code once with a
  warning. New table `warehouse_security.break_glass_codes` (keyed hash, RLS on, no API grants). The `operator-otp` edge function answers a
  request as sent while a code is open for the number and the SMS provider refuses it (new service-role function
  `operator_break_glass_open`), so the app reaches its code screen; a request the SMS provider accepted never asks. Making a code also clears
  that number's own per-phone request counters (the two statements of `reset_otp_limits`), because they fill while the provider refuses
  requests and would refuse the administrator's request for the code screen; per-address and warehouse-wide counts stay (use mobile
  data if the Wi-Fi's address is at its limit, `docs/OPERATOR_INSTALL.md`). A code is issued, and accepted, only for a person (not a service
  account, not a deleted profile). The script prints the code only to a terminal (`--to-stdout` overrides it on purpose). It does not help a
  build that signs in through the association when the association's SMS is down (`docs/OPERATOR_INSTALL.md`, `docs/CENTRAL_LOGIN.md`).
  The three `operator_*` and `refresh_jwt_token` bodies are patched from their latest definition with the marker-count pattern;
  `issue_session` is replaced as a whole.
- Tests: `tests/sessions_sliding.sql`, `tests/break_glass.sql`, `tests/otp_source_limits.sql` (new, registered in `tests/migrations.sh`, which
  also checks that a rerun of `configure-auth.sql` keeps an operator's values); `tests/break-glass-admin.test.mjs` and a new case in
  `tests/operator-lock.test.mjs` for the script; new cases in `tests/operator-otp-handler.test.mjs`; classification assertions in
  `tests/role_allowlist.sql` and `tests/security_baseline.sql`. The cases cover reuse of a replaced token 40 days after a slide, the cleared
  per-phone counters (open and trusted lane) with per-address and warehouse counts kept, a source at its failure limit before a correct
  break-glass code is read, a live SMS code with an open break-glass code, service accounts and deleted profiles, and the refusal of
  ranges wider than /8 or /32.

### Earlier in this release

- **PostgreSQL 18.** `postgres:18.6-trixie` by index digest (was 17.11); no migration changes. A PostgreSQL 17 data directory does
  not open in 18: use the Major PostgreSQL upgrade. `PGDATA` is set to `/var/lib/postgresql/data`; the version guards read the
  major from the pin; `restore.sh` rebuilds a stale db image first; `scripts/data-fingerprint.sh --counts` is the row-count query
  of the upgrade; `restore.sh` runs `vacuumdb --all --analyze-in-stages`. Data checksums are on for new clusters.
- **PostgreSQL 17 on the official image and one baseline migration.** `migrations/00000000000000_baseline.sql` (sha256
  `fcd627d11323af7ef35f101dd0827dff55adee3970cb420355e33a6b007b6ed8`) is an exact squash of migrations 0 to 110; the next
  migration was 111 (the next is 128). One superuser, `supabase_admin`; the agreed roles are
  `anon`, `authenticated`, `service_role`, `authenticator`, `supabase_storage_admin` and (optional pooler) `pgbouncer`. Version
  preflight and ledger guard refuse older installations before anything changes; backups record `database_image=` and a
  pre-baseline backup restores only with the tag.
- **Kong 3.9.4** and the sensor bridge on **Python 3.15-slim-bookworm** (by digest).
- **Migrations 111 to 122** (server side of the app reviews; details and every `reason` code in
  [docs/API_CONTRACT.md](docs/API_CONTRACT.md)). New optional arguments and answer fields only, except where noted:
  - 111 sensor temperature limits (`update_sensor_device` takes the limits; the old four-argument form is dropped);
  - 112 customers: `DUPLICATE_MOBILE`, `DUPLICATE_NAME`, `STALE_CUSTOMER`, `search_customers(p_include_inactive)`; the old
    signatures are dropped, so **deploy the backend before a new app** (PGRST202 otherwise);
  - 113 and the users review: `user_profiles.deleted_at`, access-request tags, `review_enrollment_again`;
  - 114 items: `update_item` keeps `p_active` when omitted, `get_item_usage`; 115 pricing: `set_standard_rate` stale check and dry run,
    `undo_rate_change(p_seen_rows)`;
  - 116 activate refuses a shared mobile, assignments only for the Customer role; 117 one customer name per case-and-space key
    (the clash query is in the git copy of the file, above); 118 customer names of only blanks refused, `delete_user_account` sets `disabled`;
  - 119 dead GoTrue-era functions dropped; 120 review fixes: a lost answer can be read back (`request_key`,
    `get_submission_result`, answers kept 7 days), cancelled invoices keep their lines, `NUMBER_TAKEN`, financial-year checks;
  - 121 owner decisions D1 to D24: stale edits (`STALE_RECORD`, `invoice.updated_at`, `get_grn_edit_state`), locks after invoicing,
    date rules, orders kept in step with dispatch edits, no invoice while stock remains, GRN history in `audit_log`;
  - 122 push review: lower-after-raise gives back what the order lent, a save of lines alone moves the version token.

### Fixed (earlier in this release)

- **Setup waits for the Docker daemon before refusing.** Right after a cold start of the host or of a WSL distro (or a Linux reboot),
  `setup.sh` and `doctor` stopped with "Missing or unavailable prerequisite: docker" because the daemon was not answering yet. When the
  docker CLI is there, `doctor` now retries the daemon check every 2 s for up to 60 s, prints one line while it waits, and then refuses
  with "Docker did not answer within 60 s; check `systemctl status docker`". A missing CLI or Compose plugin is still refused at once.
  The manual wait loop is gone from the Windows host section of `docs/OPERATOR_INSTALL.md`. A Linux operator need not act.
- **Optional letterhead image on the document PDFs.** `setup.sh --operator --letterhead-file ABSOLUTE|off` (also `scripts/configure.mjs`)
  adds a JPEG or PNG banner (at most 2 MiB, checked by its first bytes) at the top of the GRN, dispatch, invoice and customer stock
  PDFs; report PDFs and QR images are unchanged and plain PDFs stay the default. The image is copied to `public/letterhead.jpg` or
  `.png` and recorded as `LETTERHEAD_FILE` in `config/compose.env` (a rerun without the flag keeps it, `off` removes it); the functions
  router reads it and `documentHtml` prints it only for an exact `data:image/(jpeg|png);base64` address, with `img-src data:` added to that
  document's content policy only then. A missing or unusable file never fails a PDF: it is logged and the PDF is plain. Backups carry the
  image, `db:verify-restore` checks it, `db:restore-host` puts it back (an older backup restores to plain PDFs), and doctor and the checker
  warn when `LETTERHEAD_FILE` names a file that cannot be used. See `docs/OPERATOR_INSTALL.md`, "Letterhead image".
- **Operator install fixes.** `setup.sh` tries `--central-jwks-url` once from the host (10 seconds) and prints a warning, without
  stopping, when the keys cannot be fetched; `npm run doctor` prints the cause of an external fetch failure (`ENETUNREACH`,
  `ENOTFOUND`) instead of "fetch failed". `docs/OPERATOR_INSTALL.md` has a list of the inputs to gather (state directory, API
  address, company, tunnel, MSG91 file, administrator, Slack webhook, central sign-in), notes on host prerequisites, central
  sign-in and the storage permission, and says that notes from an older deployment do not apply;
  `docs/TROUBLESHOOTING.md` explains the "checker has never run" warning right after install and `ENETUNREACH` from the external doctor.
- `tests/rpc-callers.test.mjs` imported a script that no longer existed and skipped silently; it runs the contract scanner now.
- The v0.6.1 release gate failed on a hosted runner at the alert-webhook terminal test (see Changed).
- Report PDFs print each invoice once, from its total: no code for a database without migrations 59, 61, 62 or 63 remains.

## v0.6.1 (2026-10-19)

Grafana removed; alerts go to the facility's Slack (`config/slack-webhook-url`, asked by `setup.sh`).

## v0.6.0 (2026-10-18)

pdf-renderer (own headless-Chromium renderer) replaces Gotenberg; GRN lists page by receipt and gain a low-stock filter
(migration 98); the last wave of the ops review (hashed Python requirements, storage lockfile guard, build-date drift).

## v0.5.0 (2026-10-18)

The ops review (migrations 91 to 97, in four waves): lists refresh after the commit, one database password per login, a signing
secret and unsigned-backup refusal, image advisories and the exception ledger, PostgREST pinned. One association sign-in for
every facility (migration 81); deactivated businesses (82 to 84); every item always has a rate (85, 86, 88 to 90); report PDFs
(`generate-report-pdf`) with the screen's choices and India-day dates; Paid and Pending follow the money; Tapo sensors through
the template (5-minute samples kept 90 days); central login token exchange; Settings UX batch (item rate changes, approving staff,
service accounts); Storage v1.80.2, Realtime v2.143.x, Studio 2026.10.05, Prometheus 3.15.0, Go 1.27.2 builders; the
operator-install CI job can run on a self-hosted runner. Release candidates `v0.5.0-rc.1` to `rc.6` led up to it.

## v0.5.0-rc.6 (2026-10-18)

Ops review wave 4: hashed Python requirements, storage lockfile guard, build-date drift.

## v0.5.0-rc.5 (2026-10-18)

Ops review wave 3: receipts, sign-in refusals, OTP provider answers, monitoring, operations (migrations 95 to 97).

## v0.5.0-rc.4 (2026-10-18)

Ops review: image advisories, the exception ledger, PostgREST pinned.

## v0.5.0-rc.3 (2026-10-18)

Ops review wave 2, part 2: one database password per login (migration 94).

## v0.5.0-rc.2 (2026-10-18)

Ops review wave 2, part 1: signing secret, pg_net, key cache, gateway log, unsigned backups (migrations 92, 93).

## v0.5.0-rc.1 (2026-10-18)

Ops review wave 1: lists refresh after the commit (migration 91), the key file in backups; staff lose item pricing (migration 90).

## v0.4.0 (2026-10-11)

Owner decisions of 2026-10-11 and the infrastructure review: signed backups and a restore verifier that does not flake; the last
administrator cannot be removed; OTP limits a stranger cannot turn against a user; a replayed refresh token ends the session;
the server admits only what the app offers each role; business tables are written only through the guarded RPCs; an image is
confirmed only for a file in its own document's folder; generated PDFs expire; invoice line rules (rate ranges, one invoice per
dispatch line, India dates, discount history); one lock order for document writes; container networks and pinned dependencies.

## v0.3.0 (2026-10-08)

The first public template with a fresh repository history: second-pass review fixes, the gateway merge, setup failure
diagnostics and HTTP readiness, image remediation and the production-dependency list, Studio and metadata security, the
orders/cart companion and maintained image recipes, iOS acceptance handoff. Earlier prereleases: `0.2.2-demo` (2026-09-18) and
`0.1.0` (2026-03-10, the first import).

## Older history

Every entry before the baseline reload is in the tag `migrations-pre-baseline` (`git show migrations-pre-baseline:CHANGELOG.md`).
Statements in it that are superseded by this release:

- "Operator action: rerun `setup.sh`; it applies migration 10x" was step 1 of the Baseline reload (run with the tag checked out).
- The restore filters for `pg_net`, `pg_cron` and GraphQL, "an older backup restores cleanly", the repair of `warehouse_monitoring`
  and `supabase_auth_admin` (NOLOGIN) by `configure-db-roles.sql`, and the role `supabase_realtime_admin` that "belongs to the
  database image and is kept": none of these exists any more. A backup from before the baseline restores only with the tag.
- `wal-g.conf`, the `db-config` volume, the list-refresh lock 71046 and the pg_cron preload are gone with the old image.
- "Delete a leftover `DB_PASSWORD_*` or `REALTIME_DB_ENC_KEY` line by hand": `setup.sh` removes `DB_PASSWORD_AUTH` and
  `DB_PASSWORD_MONITORING` itself. The other leftover lines are in the git copy of the upgrade notes (`git show b45ae0b:CHANGELOG.md`).
