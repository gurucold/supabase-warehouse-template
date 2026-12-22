// Header columns each document function reads with the caller's token.
//
// `invoice` is granted to the app role column by column (migration 48): its
// discount record and zero-charge record are internal, and a customer account
// reads its own invoice rows. `select('*')` on it is refused, so the invoice
// header names what the document prints and nothing else. A field added to the
// invoice document is added here; tests/document-columns.test.mjs compares the
// list with the fields document-pdf.ts uses.
export const invoiceHeaderColumns = 'id,customer_name,inv_date,inv_fin_year,inv_prefix,labour,tax_amount,discount,total';

// The header of a GRN and of a dispatch: what their PDFs print. `dispatch` is granted by column too (migration 315); `goodsreceived` is not,
// but asking for the names keeps this function working when it is.
export const grnHeaderColumns = 'id,customer_name,date';
export const dispatchHeaderColumns = 'id,customer_name,disp_date';

// A cancelled invoice prints one more line (migration 134). Its two columns are read apart from the header, so the header list above stays
// the fields every invoice prints.
export const invoiceCancelColumns = 'cancelled_at,cancel_reason';

// The GST document type (migration 173), read apart from the header too: an invoice of type 'invoice' (every invoice saved before the
// facility's GST details) prints exactly as before; any other type prints the GST layout (gst-document-html.ts).
export const invoiceDocTypeColumns = 'doc_type';

// The lines of a GST document: the stored figures of migration 173 and what describes the line (a cancelled invoice's kept copy, migration 143).
export const invoiceGstLineColumns = 'duration,no_of_days,labour_rate,charge,tax,gst_treatment,taxable_value,line_tax,cgst_amount,sgst_amount,igst_amount,'
  + 'details_kept_at,kept_item_name,kept_disp_qty,kept_disp_no,dispatch_trl(disp_qty,dispatch(disp_no),goodsreceived_trl(item_name))';

// The lookup that finds the document before its header is read (migration 191, WH-180): its id, its number and whether it was imported.
// Kept apart from the header lists, so an invoice's header stays the fields every invoice prints.
export const documentLookupColumns = (kind: 'grn' | 'dispatch' | 'invoice') =>
  `id,import_batch_id,${kind === 'grn' ? 'gr_no' : kind === 'dispatch' ? 'disp_no' : 'inv_no'}`;

// The lines of an imported invoice (migration 191): the plain layout's fields and the amounts as issued (migration 189).
export const invoiceImportedLineColumns = 'duration,no_of_days,labour_rate,charge,tax,issued_storage_amount,taxable_value,line_tax,'
  + 'details_kept_at,kept_item_name,kept_disp_qty,dispatch_trl(disp_qty,goodsreceived_trl(item_name))';

export const headerColumns = (kind: 'grn' | 'dispatch' | 'invoice') =>
  kind === 'invoice' ? invoiceHeaderColumns : kind === 'grn' ? grnHeaderColumns : dispatchHeaderColumns;
