-- Migration 290: an invoice with a payment stays with its customer, and one of two GST documents stays on its GRN (topic
-- "paid_invoice_keeps_customer", WH-726).
--
-- update_invoice let an edit move an invoice to any invoiceable GRN. With a payment on it, customer A's payment then counted for customer B
-- and A's goods could be billed again; of a GST pair (migration 173) only the edited document moved. Cancel and Delete refuse a paid invoice.
-- Owner, 2026-12-22: a paid invoice is not moved to another customer. Checked only when the edit changes the GRN:
--
--  1. A live document of a GST pair: INVOICE_PAIR_OTHER_GRN, paid or not, whoever the customer is. The pair is the one migration 182 looks
--     up for the date: a cancelled partner, or one in another financial year (split before 182), is no pair here.
--  2. An invoice with a payment, and a GRN of another customer: INVOICE_HAS_PAYMENTS. Another GRN of the same customer is allowed. Every
--     payment counts, also one of the old accounting link (paid_on NULL), as for Cancel and Delete. The answer does not say how many or how
--     much: staff may edit an invoice and do not read payments.
--
-- Both are WH409 answers of warehouse_security.refuse. They come after the stale check and before GRN_HAS_STOCK (nobody should dispatch
-- goods for a move that is refused anyway), so the pair is now looked up before that check; its own text does not change. Lock 71040 and
-- the invoice's row lock are held, so a payment recorded while the form was open is seen.
--
-- An invoice that was moved to another customer before this migration stays where it is, and the rule holds for it too: to put it right,
-- delete the payment, move the invoice and record the payment again.
--
-- Written against update_invoice as migration 289 left it; it does not depend on it. No role, grant, table or signature changes.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    IF position(p_old[i] IN p_new[i]) > 0 THEN
      RAISE EXCEPTION '%: the replacement of marker % contains the marker', p_function, i;
    END IF;
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

SELECT pg_temp.patch_function('public.update_invoice(uuid, jsonb, jsonb[])'::regprocedure, ARRAY[
$m$    v_pair_second text;
    v_new_inv_date timestamptz;$m$,
-- The pair lookup leaves its old place (it moves up, below).
$m$    -- Migration 182 (WH-174): the other, live document of a GST pair (migration 173; a cancelled partner is not a pair here), locked (lock 71040 is held, so this order is safe).
    -- A paired document's date may not leave its financial year; nothing is written before this.
    SELECT l.id,
           CASE WHEN own.inv_no <= l.inv_no THEN warehouse_security.invoice_label(own.inv_prefix, own.inv_no)
                ELSE warehouse_security.invoice_label(l.inv_prefix, l.inv_no) END,
           CASE WHEN own.inv_no <= l.inv_no THEN warehouse_security.invoice_label(l.inv_prefix, l.inv_no)
                ELSE warehouse_security.invoice_label(own.inv_prefix, own.inv_no) END
      INTO v_pair_id, v_pair_first, v_pair_second
      FROM invoice own JOIN invoice l ON l.id = own.linked_invoice_id AND l.deleted_at IS NULL AND l.cancelled_at IS NULL
                                     -- WH-183: a partner in another year was split before 182; refusing would block every later edit (the app always sends inv_date), so skip.
                                     AND l.inv_fin_year = own.inv_fin_year
     WHERE own.id = p_invoice_id
       FOR UPDATE OF l;
$m$,
$m$                                   'expected_updated_at', v_expected_at, 'current_updated_at', v_stored_updated_at));
        END IF;
    END IF;

    -- D9 (migration 121)$m$
], ARRAY[
$m$    v_pair_second text;
    v_saved_gr_no text;
    v_saved_customer text;
    v_paid_move boolean;
    v_new_inv_date timestamptz;$m$,
$m$    -- Migration 182 (WH-174): a paired document's date may not leave its financial year (the pair was looked up above); nothing is written before this.
$m$,
$m$                                   'expected_updated_at', v_expected_at, 'current_updated_at', v_stored_updated_at));
        END IF;
    END IF;

    -- Migration 182 (WH-174): the other, live document of a GST pair (migration 173; a cancelled partner is not a pair here), locked (lock 71040 is held, so this order is safe).
    SELECT l.id,
           CASE WHEN own.inv_no <= l.inv_no THEN warehouse_security.invoice_label(own.inv_prefix, own.inv_no)
                ELSE warehouse_security.invoice_label(l.inv_prefix, l.inv_no) END,
           CASE WHEN own.inv_no <= l.inv_no THEN warehouse_security.invoice_label(l.inv_prefix, l.inv_no)
                ELSE warehouse_security.invoice_label(own.inv_prefix, own.inv_no) END
      INTO v_pair_id, v_pair_first, v_pair_second
      FROM invoice own JOIN invoice l ON l.id = own.linked_invoice_id AND l.deleted_at IS NULL AND l.cancelled_at IS NULL
                                     -- WH-183: a partner in another year was split before 182; refusing would block every later edit (the app always sends inv_date), so skip.
                                     AND l.inv_fin_year = own.inv_fin_year
     WHERE own.id = p_invoice_id
       FOR UPDATE OF l;

    -- WH-726: an edit that moves the invoice to another GRN. One of two documents does not move alone (the two keep one GRN, as they keep one
    -- date); an invoice with a payment does not go to another customer. Nothing is written before this. A GRN that is not found is refused below.
    IF v_new_gr_id <> v_old_gr_id THEN
        SELECT g.gr_no, COALESCE(c.name, i.customer_name),
               n.customer_id <> i.customer_id AND EXISTS (SELECT 1 FROM payments p WHERE p.invoice_id = i.id)
          INTO v_saved_gr_no, v_saved_customer, v_paid_move
          FROM invoice i
          JOIN goodsreceived g ON g.id = i.gr_id
          LEFT JOIN customers c ON c.id = i.customer_id
          LEFT JOIN goodsreceived n ON n.id = v_new_gr_id
         WHERE i.id = p_invoice_id;
        IF v_pair_id IS NOT NULL THEN
            RETURN warehouse_security.refuse('INVOICE_PAIR_OTHER_GRN',
                format('This invoice has two documents, %s and %s, so its GRN can''t be changed. Choose GRN %s again.',
                       v_pair_first, v_pair_second, v_saved_gr_no),
                jsonb_build_object('first', v_pair_first, 'second', v_pair_second, 'invoice_id', p_invoice_id,
                                   'linked_invoice_id', v_pair_id, 'saved_gr_no', v_saved_gr_no));
        END IF;
        IF v_paid_move THEN
            RETURN warehouse_security.refuse('INVOICE_HAS_PAYMENTS',
                format('This invoice has payments recorded, so it can''t be moved to another customer. Choose GRN %s again, or another GRN of %s.',
                       v_saved_gr_no, v_saved_customer),
                (SELECT jsonb_build_object('invoice_id', i.id, 'inv_no', i.inv_no, 'inv_fin_year', i.inv_fin_year,
                                           'invoice_label', warehouse_security.invoice_label(i.inv_prefix, i.inv_no),
                                           'saved_gr_no', v_saved_gr_no, 'saved_customer_name', v_saved_customer)
                   FROM invoice i WHERE i.id = p_invoice_id));
        END IF;
    END IF;

    -- D9 (migration 121)$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
