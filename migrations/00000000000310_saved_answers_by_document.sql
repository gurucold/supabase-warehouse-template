-- Migration 310 (topic "saved_answers_by_document", WH-742): the delete of a dispatch or a GRN finds the saved answers that point at it
-- through an index. Fault L5 of the review.
--
-- delete_dispatch_with_order_cleanup and delete_grn_safe remove the saved answer of the create (and of the GRN edit), so that the same
-- paper can be entered again (migration 120). They looked for it by the document's id inside the answer, for which there was no index, so
-- they read all of idempotency_keys while every other save waited (advisory lock 71040). That table also holds the answers of the rack and
-- mark changes, which are kept for good on purpose and stay as they are.
--
-- Each index holds only the answers of its own function. Those expire after 7 days, so the indexes stay small. The condition and the
-- expression are the ones the two functions use; no function changes here. The counts of delete_grn_safe (fault M1) change in
-- migrations/definitions/delete_grn_safe.sql.

CREATE INDEX IF NOT EXISTS idx_idempotency_dispatch_created ON public.idempotency_keys ((response ->> 'dispatch_id'))
  WHERE rpc_function = 'create_dispatch_with_stock_check';
CREATE INDEX IF NOT EXISTS idx_idempotency_grn_created ON public.idempotency_keys ((response #>> '{data,grn_id}'))
  WHERE rpc_function = 'save_grn';
CREATE INDEX IF NOT EXISTS idx_idempotency_grn_edited ON public.idempotency_keys ((response #>> '{grn,id}'))
  WHERE rpc_function = 'update_grn';
