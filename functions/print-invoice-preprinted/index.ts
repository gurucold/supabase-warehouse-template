import { restClient } from '../_shared/supabase-rest.ts'
import { monitorPrintJobStatus } from '../_shared/print-status-monitor.ts'
import { submitRawJob, jobOutcome, printFailureBody, configuredPrinterName } from '../_shared/print-transport.ts'
import { readRequestId, readPrintRange, startPrintJob, finishPrintJob, duplicateResponse } from '../_shared/print-request.ts'
import { PRINT_READ_LIMIT, tooManyDocuments } from '../_shared/print-limit.ts'
import { groupInvoiceLines, paginateInvoiceRows } from '../_shared/invoice-print-layout.ts'
import type { InvoicePrintPage } from '../_shared/invoice-print-layout.ts'
import { lineStorageAmount, cumulativeStorageAmount, resolveInvoiceFinYear, printedMonths } from '../_shared/invoice-print-amounts.ts'
import { validatePrintAccess, createAuthErrorResponse, errorName, requestId as gatewayRequestId } from '../_shared/auth-helpers.ts'
import { sanitizeForPrinter, encodeLatin1 } from '../_shared/printer-text.ts'
import { headerFit, keepEnd, madeWithGstDetails, preprintedFit, preprintedRefusal, preprintedDiscount, preprintedState, preprintedTaxFields, wordsLetters, WORDS_WIDTHS, PrintFitError, IGST_PLAIN_PAPER } from '../_shared/invoice-print-fit.ts'

// ESC/P Control Codes for Epson LQ 1310
const ESC = '\x1B';
const LF = '\x0A';
const FF = '\x0C';
const CR = '\x0D';
const DC4 = '\x14';

const ESCP = {
  RESET: ESC + '@',
  // Font selection
  PICA_10CPI: ESC + 'P',           // 10 characters per inch (default)
  ELITE_12CPI: ESC + 'M',          // 12 characters per inch
  CONDENSED_17CPI: ESC + '\x0F',   // 17 characters per inch
  CONDENSED_OFF: '\x12',           // DC2: back to the width before

  // Line spacing
  LINE_SPACING_1_8: ESC + '0',     // 1/8 inch (8 lines per inch)
  LINE_SPACING_1_6: ESC + '2',     // 1/6 inch (6 lines per inch) - default
  LINE_SPACING_N_216: ESC + '3',   // n/216 inch (custom spacing)

  // Positioning
  ABSOLUTE_POSITION: ESC + '$',    // Absolute horizontal position
  RELATIVE_POSITION: ESC + '\\',   // Relative horizontal position

  // Text attributes
  BOLD_ON: ESC + 'E',
  BOLD_OFF: ESC + 'F',
  UNDERLINE_ON: ESC + '-1',
  UNDERLINE_OFF: ESC + '-0',
  DOUBLE_WIDTH_ON: ESC + '\x0E',      // SO - Double-width on
  DOUBLE_WIDTH_OFF: DC4,              // DC4 (bare, no ESC) - Double-width off
  DOUBLE_HEIGHT_ON: ESC + 'w1',       // Double-height on
  DOUBLE_HEIGHT_OFF: ESC + 'w0',      // Double-height off

  // Page control
  FORM_FEED: FF,
  LINE_FEED: LF,
  CARRIAGE_RETURN: CR,
};

// Plain text layout for invoice pre-printed form
// Form dimensions: 20cm height × 23.2cm width
// At 10 CPI and 6 LPI: 91 chars × 47 lines per invoice
// 23.2cm continuous paper @ 10 CPI = 91 characters width

// Default layout profile: calibrated for the standard pre-printed invoice form (fanfold stationery,
// 23 cm tall x 23.2 cm wide) on an Epson LQ-1310 at 10 CPI / 6 LPI. Adjust these values to suit a
// different form. Columns are character positions; *_180 values are fine vertical moves in 1/180 inch
// (30/180 = one line), taken from a line and given back after it so later lines do not move.
const LAYOUT = {
  // Page dimensions
  PAGE_WIDTH: 91,            // 23.2cm @ 10 CPI = 91.3 chars
  FORM_HEIGHT: 47,           // 20cm @ 6 LPI = 47.2 lines
  ITEMS_PER_PAGE: 20,        // Item ROWS per invoice page: group headers count (invoice-print-layout.ts)

  // Header section (positions scaled for 10 CPI)
  HEADER_START_LINE: 0,      // No empty lines at start

  // Paper: fanfold continuous stationery on the push tractor. Each page feeds from top-of-form
  // (where the printer parks the paper, and returns it after tear-off) down to the first print
  // line, and ends with FF to the next form's top-of-form, so no manual positioning is needed.
  HEADER_DROP_180: 6,        // Invoice-no + name lines dropped 6/180" (20% of a line)
  TAX_DROP_180: 15,          // SGST/CGST amounts dropped 15/180" (50% of a line)
  TOP_OFFSET_MM: 34,         // First print line below the form's top perforation
  LOAD_POSITION_MM: 10.5,    // Top-of-form below the perforation
  FORM_LENGTH_MM: 203.2,     // Perforation-to-perforation pitch = 8", sent as page length in 1/360" units
  INVOICE_NO_OFFSET: 8,      // Invoice number (2cm from left @ 10 CPI = 7.87 chars)
  GSTIN_OFFSET: 21,          // GSTIN field offset (5.3cm from left @ 10 CPI = 20.9 chars)
  STATE_OFFSET: 51,          // State field offset (13cm from left @ 10 CPI = 51.2 chars)
  DATE_OFFSET: 78,           // Date field offset (19.8cm from left @ 10 CPI = 78 chars)

  // Customer details
  ADDRESS_OFFSET: 5,         // Left margin for customer address

  // Items table
  ITEMS_START_LINE: 12,      // Items start at line 12

  // Column widths (measurements in cm: 2.2, 2.1, 1.2, 2.15, 1.2, 2.2, 1.3, 1.9, 1.6, 2.7, 2.5)
  // At 10 CPI: 1 cm = 3.94 chars (23.2cm / 10 CPI = 91.3 chars / 23.2cm = 3.94)
  COL_WIDTHS: {
    ITEM_NAME: 9,         // 2.2cm @ 10 CPI = 8.67 chars
    SPACE1: 1,
    PACKAGING: 6,         // Reduced from 8 to 6 - truncates 2 more chars
    SPACE2: 0,            // Reduced from 1 to 0 - moves INW_QTY left by 1 more char (total 3 left)
    INW_QTY: 5,           // 1.2cm @ 10 CPI = 4.73 chars - moved 3 chars left
    SPACE3: 1,            // Reduced from 2 to 1 - moves DEPOSIT_DATE 1 char left
    DEPOSIT_DATE: 8,      // Increased from 7 to 8 - fix truncation
    SPACE4: 0,            // Reduced from 1 to 0 - moves OUT_QTY 2 chars left (with DEPOSIT_DATE reduction)
    OUT_QTY: 5,           // 1.2cm @ 10 CPI = 4.73 chars - moved 2 chars left
    SPACE5: 2,            // Reduced from 3 to 2 - moves DELIVERY_DATE 1 char left
    DELIVERY_DATE: 9,     // 2.2cm @ 10 CPI = 8.67 chars - moved 1 char left
    SPACE6: 0,            // Stays at 0
    DURATION: 4,          // Back to 4 - moves WEIGHT 1 char right
    SPACE7: 1,            // 1 char before WEIGHT: weight moved 1 char right...
    WEIGHT: 6,            // Weight column with 2 decimal precision (e.g., 5.00)
    SPACE8: 1,            // ...taken from this gap, so RATE onward stays put
    RATE: 6,              // 1.6cm @ 10 CPI = 6.30 chars
    SPACE9: 0,            // Reduced from 1 to 0 - moves AMOUNT 1 char left
    AMOUNT: 10,           // Reduced from 11 to 10 - moves AMOUNT 1 more char left (total 2 left)
    SPACE10: 3,           // Increased from 2 to 3 - moves GRN_NO 1 more char right (total 2 right)
    GRN_NO: 10,           // 2.5cm @ 10 CPI = 9.85 chars - moved 2 chars right
  },

  // Footer section
  TOTALS_LINE: 28,          // Total row after 14 items + spacing
  INW_TOTAL_COL: 22,        // Column for total inward qty
  OUT_TOTAL_COL: 44,        // Column for total outward qty
  AMOUNT_TOTAL_COL: 78,     // Column for total amount
  CONTINUATION_COL: 95,     // "Continued..." message column

  // Tax and grand total
  TAX_SECTION_LINE: 32,     // Tax breakdown section
  TAX_LABEL_OFFSET: 10,     // Left margin for tax labels
  TAX_VALUE_OFFSET: 40,     // Tax amount values column
  LABOUR_LABEL_OFFSET: 55,  // Labour label offset
  LABOUR_VALUE_OFFSET: 75,  // Labour amount column

  GRAND_TOTAL_LINE: 38,     // Grand total line
  GRAND_TOTAL_LABEL_OFFSET: 55,
  GRAND_TOTAL_VALUE_OFFSET: 75,

  // Discount or surcharge (WH-756): half a line above the grand total, left of the amounts, where the form has no text and no line.
  // 18 characters at 12 per inch take 15 columns, so the text ends one column before the amounts.
  DISCOUNT_OFFSET: 48,
  DISCOUNT_WIDTH: 18,

  TOTAL_WORDS_LINE: 42,     // Total in words line
  TOTAL_WORDS_OFFSET: 10,   // Left margin for amount in words
};

// Helper functions for plain text layout
function padRight(text: any, width: number): string {
  const str = String(text || '').substring(0, width);
  return str + ' '.repeat(Math.max(0, width - str.length));
}

function padLeft(text: any, width: number): string {
  const str = String(text || '').substring(0, width);
  return ' '.repeat(Math.max(0, width - str.length)) + str;
}

function padCenter(text: any, width: number): string {
  const str = String(text || '').substring(0, width);
  const totalPadding = Math.max(0, width - str.length);
  const leftPadding = Math.floor(totalPadding / 2);
  const rightPadding = totalPadding - leftPadding;
  return ' '.repeat(leftPadding) + str + ' '.repeat(rightPadding);
}

function createLine(content: string, offset: number): string {
  return ' '.repeat(offset) + content + '\n';
}

function emptyLines(count: number): string {
  return '\n'.repeat(count);
}

function formatDate(dateStr: string): string {
  if (!dateStr) return '';
  const date = new Date(dateStr);
  const day = String(date.getDate()).padStart(2, '0');
  const month = String(date.getMonth() + 1).padStart(2, '0');
  const year = String(date.getFullYear()).slice(-2);
  return `${day}/${month}/${year}`;
}

function truncateString(str: string, maxLength: number): string {
  if (!str) return '';
  return str.length > maxLength ? str.substring(0, maxLength) : str;
}

function formatCurrency(amount: number): string {
  if (!amount && amount !== 0) return '';
  return amount.toFixed(2);
}

// Marks a group header repeated at the top of a page, inside the item-name width.
const CONTINUED = ' contd.';

// Generate a single invoice page: the rows paginateInvoiceRows gave it
function generateInvoicePage(
  invoice: any,
  page: InvoicePrintPage<any>,
  allItems: any[],  // Every line of the invoice (for the Invoice total row)
  pageNum: number,
  totalPages: number,
  isLastPage: boolean
): string {
  let output = '';
  // WH-151/WH-172: with GST details saved a value longer than its field refuses the invoice; an invoice made before them is cut as before.
  const fitted = preprintedFit(invoice);

  // === TOP OFFSET ===
  // Feed from top-of-form down to TOP_OFFSET_MM (ESC J n = n/180", at most 255 per command).
  // HEADER_DROP_180 is added: the invoice-no and name lines sit that much lower, and it is
  // taken back after the name line so the item table does not move.
  let topFeed = Math.max(0, Math.round((LAYOUT.TOP_OFFSET_MM - LAYOUT.LOAD_POSITION_MM) / 25.4 * 180)) + LAYOUT.HEADER_DROP_180;
  while (topFeed > 0) {
    const n = Math.min(255, topFeed);
    output += ESC + 'J' + String.fromCharCode(n);
    topFeed -= n;
  }

  // === HEADER SECTION ===

  // Line 1: Invoice No, GSTIN, State (GUJARAT), and Date ALL on same line
  // Build header using absolute positioning to avoid overlaps
  let headerLine = '';

  // Invoice Number at position 9 (2cm)
  headerLine = padRight('', LAYOUT.INVOICE_NO_OFFSET);  // Start with spaces to position 9
  // WH-139: the full number (prefix + digits, at most 16 characters). The field up to the GSTIN holds 12; a longer number is never cut:
  // the GSTIN starts one space after it instead. headerFit (invoice-print-fit.ts) applies the same rule and refuses the invoice when the
  // GSTIN would then run into the state, so the state below is never cut either.
  headerLine += invoice.invoice_label ?? invoice.inv_no;

  // GSTIN at position 25 (5.3cm) - use absolute positioning
  const currentLength = headerLine.length;
  if (currentLength < LAYOUT.GSTIN_OFFSET) {
    headerLine += ' '.repeat(LAYOUT.GSTIN_OFFSET - currentLength);
  } else {
    // Number past the field: keep all of it and one space separator
    headerLine += ' ';
  }
  headerLine += truncateString(invoice.gstin || '', 25);

  // STATE at position 61 (13cm) - use absolute positioning
  const lengthAfterGSTIN = headerLine.length;
  if (lengthAfterGSTIN < LAYOUT.STATE_OFFSET) {
    headerLine += ' '.repeat(LAYOUT.STATE_OFFSET - lengthAfterGSTIN);
  } else {
    // Truncate if too long
    headerLine = headerLine.substring(0, LAYOUT.STATE_OFFSET);
  }
  // WH-151: the facility's state from the GST details the invoice was made with (GUJARAT until they are saved), never cut.
  headerLine += fitted(preprintedState(invoice), LAYOUT.DATE_OFFSET - LAYOUT.STATE_OFFSET, 'state');

  // DATE at position 93 (19.8cm) - use absolute positioning
  const lengthAfterState = headerLine.length;
  if (lengthAfterState < LAYOUT.DATE_OFFSET) {
    headerLine += ' '.repeat(LAYOUT.DATE_OFFSET - lengthAfterState);
  } else {
    // Truncate if too long
    headerLine = headerLine.substring(0, LAYOUT.DATE_OFFSET);
  }
  headerLine += formatDate(invoice.inv_date);

  output += headerLine + '\n';

  // Line 2: Customer full address (Name, Address, City, Mobile) - immediately on next line
  const addressParts = [
    invoice.customer_name,
    invoice.address,
    invoice.city,
    invoice.mobile
  ].filter(part => part).join(', ');
  // WH-151: with GST details saved, an address longer than its field refuses the invoice; before them it is cut, as it always was.
  const fullAddress = fitted(addressParts, LAYOUT.PAGE_WIDTH - LAYOUT.ADDRESS_OFFSET - 5, 'address');
  // End the name line with CR + only the rest of a line, giving back HEADER_DROP_180
  output += ' '.repeat(LAYOUT.ADDRESS_OFFSET) + fullAddress + CR;
  output += ESC + 'J' + String.fromCharCode(30 - LAYOUT.HEADER_DROP_180);

  // === ITEMS TABLE ===
  // Add 2 more blank lines after customer address (3 total before items)
  output += '\n\n\n';

  // Print each row - a GRN group header row, or a dispatch detail row
  page.rows.forEach((row) => {
    const w = LAYOUT.COL_WIDTHS;
    const item: any = row.line;

    if (row.kind === 'group') {
      let headerLine = '';

      // GRN Header: Item Name, Packaging, Inward Qty, GRN Date, (empty dispatch cols), GRN No
      const itemName = row.continued
        ? truncateString(item.grn_items_item_name || '', w.ITEM_NAME - CONTINUED.length) + CONTINUED
        : truncateString(item.grn_items_item_name || '', w.ITEM_NAME);
      headerLine += padRight(itemName, w.ITEM_NAME);
      headerLine += ' '.repeat(w.SPACE1);

      const packingDetails = item.grn_items_packaging || item.grn_items_package_mark || '';
      headerLine += padCenter(truncateString(packingDetails, w.PACKAGING), w.PACKAGING);
      headerLine += ' '.repeat(w.SPACE2);

      headerLine += padLeft(fitted(String(item.grn_items_quantity || 0), w.INW_QTY, 'inward quantity'), w.INW_QTY);
      headerLine += ' '.repeat(w.SPACE3);

      // Date of deposit, 1 char right. Only header rows print it, and their Out Qty cell is
      // always blank, so the extra char comes out of that blank cell: dispatch rows and the
      // totals row (which share these widths) do not move.
      headerLine += ' ' + padCenter(formatDate(item.grns_date), w.DEPOSIT_DATE);
      headerLine += ' '.repeat(w.SPACE4);

      // Empty dispatch columns on header row (Out Qty 1 narrower: see the date above)
      headerLine += ' '.repeat(w.OUT_QTY - 1);
      headerLine += ' '.repeat(w.SPACE5);
      headerLine += ' '.repeat(w.DELIVERY_DATE);
      headerLine += ' '.repeat(w.SPACE6);
      headerLine += ' '.repeat(w.DURATION);
      headerLine += ' '.repeat(w.SPACE7);
      headerLine += ' '.repeat(w.WEIGHT);
      headerLine += ' '.repeat(w.SPACE8);
      headerLine += ' '.repeat(w.RATE);
      headerLine += ' '.repeat(w.SPACE9);
      headerLine += ' '.repeat(w.AMOUNT);
      headerLine += ' '.repeat(w.SPACE10);

      // GRN No at the end
      const grnRef = `${item.grns_gr_no}/${item.grn_items_quantity || 0}`;
      // WH-151: with GST details saved, a long reference keeps its end (GRN number and quantity), cut at the front with "...". An invoice
      // made before them cuts the end, as before (WH-172).
      headerLine += padRight(madeWithGstDetails(invoice) ? keepEnd(grnRef, w.GRN_NO) : truncateString(grnRef, w.GRN_NO), w.GRN_NO);

      output += headerLine + '\n';
      return;
    }

    // Dispatch detail row: (empty GRN cols), Out Qty, Dispatch Date, Duration, Weight, Rate, Amount
    let detailLine = '';

    // Empty GRN columns
    detailLine += ' '.repeat(w.ITEM_NAME);
    detailLine += ' '.repeat(w.SPACE1);
    detailLine += ' '.repeat(w.PACKAGING);
    detailLine += ' '.repeat(w.SPACE2);
    detailLine += ' '.repeat(w.INW_QTY);
    detailLine += ' '.repeat(w.SPACE3);
    detailLine += ' '.repeat(w.DEPOSIT_DATE);
    detailLine += ' '.repeat(w.SPACE4);

    // Dispatch details
    detailLine += padLeft(fitted(String(item.dispatches_items_disp_qty || 0), w.OUT_QTY, 'outward quantity'), w.OUT_QTY);
    detailLine += ' '.repeat(w.SPACE5);

    detailLine += padCenter(formatDate(item.dispatches_date), w.DELIVERY_DATE);
    detailLine += ' '.repeat(w.SPACE6);

    // Months charged in the 4-character column: 1 decimal for whole and half months (1.0, 2.5, 12.0, as always),
    // 2 for steps of a day when they fit (1.33; 10.33 prints 10.3)
    const months = parseFloat(item.duration);
    detailLine += padLeft(fitted(printedMonths(months, w.DURATION), w.DURATION, 'months'), w.DURATION);
    detailLine += ' '.repeat(w.SPACE7);

    // Weight - show on every dispatch row
    const weight = item.grn_items_weight ? parseFloat(item.grn_items_weight).toFixed(2) : '';
    detailLine += padLeft(fitted(weight, w.WEIGHT, 'weight'), w.WEIGHT);
    detailLine += ' '.repeat(w.SPACE8);

    detailLine += padLeft(fitted(formatCurrency(item.charge || 0), w.RATE, 'rate'), w.RATE);
    detailLine += ' '.repeat(w.SPACE9);

    // The storage amount the database computed (migration 72): a ONE_TIME line is charged once.
    detailLine += padLeft(fitted(formatCurrency(lineStorageAmount(item)), w.AMOUNT, 'amount'), w.AMOUNT);
    detailLine += ' '.repeat(w.SPACE10);

    // Empty GRN No column
    detailLine += ' '.repeat(w.GRN_NO);

    output += detailLine + '\n';
  });

  // === FILL EMPTY ITEM ROWS ===
  // The page never holds more rows than the form (header rows included).
  const emptyRowCount = Math.max(0, LAYOUT.ITEMS_PER_PAGE - page.rows.length);
  output += emptyLines(emptyRowCount);

  // === TOTALS: this page's rows only, then the whole invoice ===
  // Inward qty counts each GRN group once per page (a group continued onto the next page counts
  // on both pages); out qty and amount sum the page's dispatch rows. A multi-page invoice labels
  // the row "Page N:" and adds an "Invoice total" row (all pages) below it on every page.
  const sumRows = (rows: any[]) => {
    let inw = 0, out = 0;
    rows.forEach((item: any, index: number) => {
      if (index === 0 || item.grn_items_id !== rows[index - 1].grn_items_id) {
        inw += item.grn_items_quantity || 0;
      }
      out += item.dispatches_items_disp_qty || 0;
    });
    // The storage amounts the database computed, added in paise
    return { inw, out, amt: cumulativeStorageAmount(rows) };
  };
  const pageSums = sumRows(page.lines);

  // Column positions: INW_QTY, OUT_QTY and the right edge of AMOUNT
  const W = LAYOUT.COL_WIDTHS;
  const inwQtyColStart = W.ITEM_NAME + W.SPACE1 + W.PACKAGING + W.SPACE2;
  const outQtyColStart = inwQtyColStart + W.INW_QTY + W.SPACE3 + W.DEPOSIT_DATE + W.SPACE4;
  const amountColEnd = outQtyColStart + W.OUT_QTY + W.SPACE5 + W.DELIVERY_DATE + W.SPACE6 +
                       W.DURATION + W.SPACE7 + W.WEIGHT + W.SPACE8 + W.RATE + W.SPACE9 + W.AMOUNT;

  // A totals row: label, inward qty, outward qty, amount (right aligned in the amount column)
  const totalsRow = (label: string, sums: { inw: number; out: number; amt: number }) => {
    let row = padRight(label, inwQtyColStart);
    row += padLeft(fitted(String(sums.inw), W.INW_QTY, 'inward total'), W.INW_QTY);
    row += ' '.repeat(Math.max(0, outQtyColStart - row.length));
    row += padLeft(fitted(String(sums.out), W.OUT_QTY, 'outward total'), W.OUT_QTY);
    row += ' '.repeat(Math.max(0, amountColEnd - W.AMOUNT - row.length));
    row += padLeft(fitted(formatCurrency(sums.amt), W.AMOUNT, 'amount total'), W.AMOUNT);
    return row;
  };

  let totalsLine = totalsRow(totalPages > 1 ? `Page ${pageNum}:` : '', pageSums);
  if (!isLastPage) totalsLine += '   Continued...';
  output += totalsLine + '\n';

  // Invoice total (whole invoice) under the page total on EVERY page of a multi-page invoice.
  // On the last page it takes the first of the 2 spacing lines before the tax block, so the
  // tax and grand-total lines do not move.
  const printInvoiceTotal = totalPages > 1;
  if (printInvoiceTotal) {
    output += totalsRow('Invoice total', sumRows(allItems)) + '\n';
  }

  // === FOOTER SECTION (last page only; every page ends with FF) ===
  if (isLastPage) {
    // Spacing before tax section - 2 lines (1 if the Invoice total row used one)
    output += printInvoiceTotal ? '\n' : '\n\n';

    // Tax breakdown (SGST and CGST). WH-151: half the tax each for an invoice saved before the GST details (as always), the stored
    // CGST and SGST for a tax invoice, blank for a bill or bill of supply (invoice-print-fit.ts). An IGST invoice never gets here.
    const tax = preprintedTaxFields(invoice, formatCurrency, 10);
    const taxLeftOffset = 12; // 3cm from left @ 10 CPI

    // SGST/CGST amounts (left, at 3cm) sit TAX_DROP_180/180" below their lines; Labour and
    // Tax Total (amount column) stay on the lines. The printer cannot feed backwards, so each
    // line prints in two passes, top to bottom:
    //   Y      : Labour            Y+drop    : SGST
    //   Y+30   : Tax total         Y+30+drop : CGST, and the discount or surcharge
    //   Y+60   : Grand total (unchanged)
    const labourPos = amountColEnd - 10; // Right align in amount column
    const drop = LAYOUT.TAX_DROP_180;
    output += ' '.repeat(labourPos) + padLeft(fitted(formatCurrency(invoice.labour || 0), 10, 'labour'), 10) + CR;
    output += ESC + 'J' + String.fromCharCode(drop);
    output += ' '.repeat(taxLeftOffset) + padLeft(tax.sgst, 10) + CR;
    output += ESC + 'J' + String.fromCharCode(30 - drop);
    output += ' '.repeat(labourPos) + padLeft(tax.taxTotal, 10) + CR;
    output += ESC + 'J' + String.fromCharCode(drop);
    output += ' '.repeat(taxLeftOffset) + padLeft(tax.cgst, 10);
    const discount = preprintedDiscount(invoice, formatCurrency, LAYOUT.DISCOUNT_WIDTH);
    if (discount) {
      output += ' '.repeat(LAYOUT.DISCOUNT_OFFSET - taxLeftOffset - 10);
      output += ESCP.ELITE_12CPI + padLeft(discount, LAYOUT.DISCOUNT_WIDTH) + ESCP.PICA_10CPI;
    }
    output += CR;
    output += ESC + 'J' + String.fromCharCode(30 - drop);

    // Grand total line - just value, no label or "Rs.", aligned under amount column
    let grandTotalLine = ' '.repeat(labourPos);
    grandTotalLine += padLeft(fitted(formatCurrency(invoice.total || 0), 10, 'grand total'), 10);
    output += grandTotalLine + '\n';

    // Total in words, one line below the grand total - 12 chars from left margin
    const totalWordsOffset = 12;
    let amountInWords = invoice.inwords || '';
    // Remove "Rupees " if it exists at the start, ensure "only" at end
    amountInWords = amountInWords.replace(/^Rupees\s+/i, '');
    if (!amountInWords.toLowerCase().endsWith('only')) {
      amountInWords = amountInWords + ' only';
    }
    // WH-756: words too long for the line at 10 characters per inch print in narrower letters, so that they are neither cut nor a reason
    // to refuse the invoice. Longer than the narrowest line (no amount is): refused, or cut on an invoice made before the GST details.
    const letters = wordsLetters(amountInWords);
    const words = fitted(amountInWords, WORDS_WIDTHS[letters], 'amount in words');
    const [narrow, wide] = letters === 'pica' ? ['', '']
      : letters === 'elite' ? [ESCP.ELITE_12CPI, ESCP.PICA_10CPI] : [ESCP.CONDENSED_17CPI, ESCP.CONDENSED_OFF];
    output += '\n';
    output += createLine(narrow + words + wide, totalWordsOffset);
  }

  // End of page: FF to the next form's top-of-form (the page length is set in the job header)
  output += ESCP.FORM_FEED;

  return output;
}

// Generate complete invoice document for pre-printed form
function generatePrePrintedInvoice(invoiceData: any): string {
  const invoice = invoiceData;
  const rawItems = invoice.trl || []; // trl array contains denormalized items
  // WH-151: with GST details saved, the customer's GSTIN must fit between the number and the state (truncateString(gstin, 25) below never
  // cuts then). An invoice made before them cuts it as before (WH-172).
  if (madeWithGstDetails(invoice)) headerFit(invoice, LAYOUT, 25);

  // Lines of the same GRN item together (the groups in the order first seen)
  const items: any[] = groupInvoiceLines(rawItems);

  let output = '';

  // Initialize printer: 10 CPI (larger font), 6 LPI for 23.2cm paper (RAW mode)
  output += ESCP.RESET;              // Reset printer to defaults
  output += ESCP.PICA_10CPI;         // 10 characters per inch (91 chars @ 23.2cm) - LARGER FONT
  output += ESCP.LINE_SPACING_1_6;   // 6 lines per inch (standard)
  output += ESC + '\x6C' + '\x00';   // Left margin = 0 (no margin)
  output += ESC + '\x51' + String.fromCharCode(110); // Right margin = 110 chars for 10 CPI
  // Page length = one invoice form, so FF lands exactly on the next form's top-of-form.
  // 8" is not a whole number of lines at the default units, so use ESC/P2 fine units:
  //   ESC ( U 01 00 10      -> unit = 10/3600" = 1/360"
  //   ESC ( C 02 00 mL mH   -> page length = (mH*256 + mL) units
  const formUnits = Math.round(LAYOUT.FORM_LENGTH_MM / 25.4 * 360);   // 203.2mm -> 2880
  output += ESC + '(U' + '\x01\x00' + String.fromCharCode(10);
  output += ESC + '(C' + '\x02\x00' + String.fromCharCode(formUnits & 0xFF) + String.fromCharCode(formUnits >> 8);

  // Pages by printed rows: a group header takes a row, is repeated (contd.) when
  // its group goes on to the next page, and never ends a page on its own.
  const pages = paginateInvoiceRows(items, LAYOUT.ITEMS_PER_PAGE);
  const totalPages = pages.length;

  // Generate each page - simply concatenate like GRN/Dispatch (continuous form handles positioning)
  for (let pageNum = 1; pageNum <= totalPages; pageNum++) {
    const page = pages[pageNum - 1];
    const isLastPage = (pageNum === totalPages);

    // Simply concatenate each page's output - continuous form handles positioning
    const pageContent = generateInvoicePage(invoice, page, items, pageNum, totalPages, isLastPage);
    output += pageContent;
  }

  return output;
}

Deno.serve(async (req) => {
  try {
    // 🔐 AUTHENTICATION & AUTHORIZATION: Validate JWT token and role-based access
    const authHeader = req.headers.get('Authorization');
    const supabaseUrl = Deno.env.get('SUPABASE_URL') ?? '';
    const supabaseServiceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
    const supabase = restClient(supabaseUrl, supabaseServiceKey);

    // Validate user has print access (admin/supervisor only)
    const userProfile = await validatePrintAccess(req, supabase);
    const userName = userProfile.name;
    const userId = userProfile.auth_user_id;

    const { start_inv_no_str: start_asked, end_inv_no_str: end_asked, inv_fin_year, debug, request_id } = await req.json();
    // Optional: one uuid per user print action, reused for its retries; a repeat is answered without printing (print-request.ts).
    const requestIdRead = readRequestId(request_id);
    if (!requestIdRead.ok) return requestIdRead.response;
    const requestId = requestIdRead.requestId;

    if (!start_asked || !end_asked) {
      throw new Error('Missing required parameters: start_inv_no_str and end_inv_no_str');
    }
    // WH-754: nothing is read, logged or recorded from a start or end that is not a document number by its length and form.
    const range = readPrintRange(start_asked, end_asked);
    if (!range.ok) return range.response;
    const start_inv_no_str = range.start;
    const end_inv_no_str = range.end;
    // The financial year asked for, or India's current one (1 April to 31 March); used for the query and both answers.
    const finYear = resolveInvoiceFinYear(inv_fin_year, new Date());

    // Call get_invoice_range_for_print RPC
    const { data: printData, error: rpcError } = await supabase
      .rpc('get_invoice_range_for_print', {
        start_inv_no_str: start_inv_no_str,
        end_inv_no_str: end_inv_no_str,
        inv_fin_year: finYear,
        limit_count: PRINT_READ_LIMIT
      });

    if (rpcError || !printData) {
      console.error('print-invoice-preprinted: RPC error:', rpcError?.code);
      throw new Error(`Failed to fetch Invoice range: ${rpcError?.message || 'No data'}`);
    }

    // RPC returns {data: [...], success: true, message: null} - extract the data array
    const rpcResponse = printData as any;
    const invoiceArray = rpcResponse.data || rpcResponse;
    const results = Array.isArray(invoiceArray) ? invoiceArray : [invoiceArray];

    // Cancelled invoices (migration 134) are not printed: the RPC leaves them out and names them here as skipped with the reason 'cancelled'.
    const skipped = Array.isArray(rpcResponse.skipped) ? rpcResponse.skipped : [];

    // WH-732: a range with more than the limit prints nothing. Cancelled invoices (skipped) and numbers that do
    // not exist do not count.
    const tooMany = tooManyDocuments(results.length, 'invoices');
    if (tooMany) return tooMany;

    // WH-151: an IGST invoice (no field on the form) and an invoice with a value longer than its field are not printed; each is named
    // in skipped with the reason, as a cancelled one is. The others print.
    const printed: any[] = [];
    let printContent = '';
    results.forEach((invoice: any) => {
      const label = invoice.invoice_label ?? invoice.inv_no;
      const base = { inv_no: invoice.inv_no, invoice_label: String(label), inv_fin_year: invoice.inv_fin_year, invoice_id: invoice.id };
      if (preprintedRefusal(invoice) === 'igst') {
        skipped.push({ ...base, reason: 'igst', message: `Invoice ${label}: ${IGST_PLAIN_PAPER}` });
        return;
      }
      try {
        // Simply concatenate each invoice's output - continuous form handles positioning
        printContent += generatePrePrintedInvoice(sanitizeForPrinter(invoice));
        printed.push(invoice);
      } catch (error) {
        if (!(error instanceof PrintFitError)) throw error;
        skipped.push({ ...base, reason: 'does_not_fit', field: error.field, width: error.width,
          message: `Invoice ${label}: ${error.message}. Print it on plain paper.` });
      }
    });

    // WH-151: when every invoice of the range is skipped (cancelled, IGST, or a value that does not fit), the answer is a refusal the app
    // can tell by its code: 422 ALL_SKIPPED with the skipped list and their reasons, and the same message as before.
    const allSkipped = (message: string) => new Response(
      JSON.stringify({ success: false, code: 'ALL_SKIPPED', error: message, skipped, timestamp: new Date().toISOString() }, null, 2),
      { headers: { 'Content-Type': 'application/json' }, status: 422 });
    if (results.length === 0 && skipped.length > 0) {
      return allSkipped(`All ${skipped.length} Invoices in the range are cancelled and were skipped (${skipped.map((item: any) => item.invoice_label ?? item.inv_no).join(', ')})`);
    }

    if (results.length === 0) {
      throw new Error(skipped.length > 0
        ? `All ${skipped.length} Invoices in the range are cancelled and were skipped (${skipped.map((item: any) => item.invoice_label ?? item.inv_no).join(', ')})`
        : 'No Invoices found in specified range');
    }

    if (printed.length === 0) {
      return allSkipped(`No invoice in the range can be printed on the form: ${skipped.filter((item: any) => item.message).map((item: any) => item.message).join(' ')}`);
    }

    // Kind, role, number of papers and request number only: no name, and nothing as it came from outside (docs/CONTAINER_SECURITY.md, Logs).
    console.log(`print-invoice-preprinted: kind=Invoice role=${userProfile.role} documents=${printed.length} request_id=${gatewayRequestId(req)}`);

    console.log('print-invoice-preprinted: Generated content, length:', printContent.length, 'bytes');

    // If debug mode, return the text preview
    if (debug) {
      // Remove control characters for display
      const preview = printContent
        .replace(/\x1B@/g, '[RESET]')
        .replace(/\x1B2/g, '[6LPI]')
        .replace(/\x1BP/g, '[10CPI]')
        .replace(/\x1BM/g, '[12CPI]')
        .replace(/\x1B\x0F/g, '[17CPI]')
        .replace(/\x12/g, '[17CPI_OFF]')
        .replace(/\x0C/g, '[FORM_FEED]\n')
        .replace(/\x1BE/g, '[BOLD_ON]')
        .replace(/\x1BF/g, '[BOLD_OFF]')
        .replace(/\x1B\x0E/g, '[DOUBLE_WIDTH_ON]')
        .replace(/\x14/g, '[DOUBLE_WIDTH_OFF]')
        .replace(/\x1Bw1/g, '[DOUBLE_HEIGHT_ON]')
        .replace(/\x1Bw0/g, '[DOUBLE_HEIGHT_OFF]');

      return new Response(
        JSON.stringify({
          success: true,
          message: 'Debug mode - content preview',
          preview: preview,
          content_length: printContent.length,
          range: {
            start: start_inv_no_str,
            end: end_inv_no_str,
            fin_year: finYear,
            count: printed.length
          },
          skipped,
          timestamp: new Date().toISOString()
        }, null, 2),
        {
          headers: { 'Content-Type': 'application/json' },
          status: 200
        }
      );
    }

    // Hand the finished printer bytes to the transport (CUPS or the Windows print bridge, PRINT_TRANSPORT).
    // The bytes are the encoded document and nothing else: the layout and the character encoding above this
    // line are the document's own; the transport neither changes nor translates them.
    const contentBuffer = encodeLatin1(printContent);

    console.log('print-invoice-preprinted: Sending to printer...');

    // Duplicate guard: a request already handled is answered, a new one gets its queued row before anything is sent.
    const jobMeta = {
      job_type: 'Invoice' as const,
      document_range_start: start_inv_no_str,
      document_range_end: end_inv_no_str,
      document_count: printed.length,
      user_id: userId,
      user_name: userName,
      content_size: contentBuffer.length,
      printer_name: configuredPrinterName()
    };
    const started = await startPrintJob(supabase, jobMeta, requestId);
    if (started.kind === 'refused') return started.response;
    if (started.kind === 'duplicate') {
      console.log('print-invoice-preprinted: repeated request_id, nothing printed');
      return duplicateResponse(started.row, { start: String(start_inv_no_str), end: String(end_inv_no_str) });
    }

    const result = await submitRawJob({ bytes: contentBuffer, docName: `Invoice-${start_inv_no_str}-to-${end_inv_no_str}`, jobType: 'Invoice' });
    const outcome = jobOutcome(result);
    if (outcome.kind === 'failed') {
      console.error('print-invoice-preprinted: print failed on the', result.transport, 'transport');
      await finishPrintJob(supabase, started, jobMeta, outcome);
      return new Response(
        JSON.stringify(printFailureBody(outcome, null), null, 2),
        { headers: { 'Content-Type': 'application/json' }, status: 502 }
      );
    }
    const jobId = result.jobId;
    const jobUri = result.jobUri ?? '';

    // Record the outcome on the queued row (or insert the row now when the database has no request_id column yet)
    const printJobRecord = { id: await finishPrintJob(supabase, started, jobMeta, outcome) };

    if (outcome.kind === 'unconfirmed') {
      return new Response(
        JSON.stringify(printFailureBody(outcome, printJobRecord?.id || null), null, 2),
        {
          headers: { 'Content-Type': 'application/json' },
          status: 502
        }
      );
    }

    // Start background status monitoring (non-blocking)
    if (outcome.kind === 'tracked' && printJobRecord?.id) {
      EdgeRuntime.waitUntil(
        monitorPrintJobStatus(
          printJobRecord.id,
          outcome.row.cups_job_id,
          Deno.env.get('SUPABASE_URL') ?? '',
          Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? ''
        )
      );
      console.log(`print-invoice-preprinted: Background status monitoring started for job ${printJobRecord.id}`);
    }

    return new Response(
      JSON.stringify({
        success: true,
        message: 'Invoice range print job submitted',
        range: {
          start: start_inv_no_str,
          end: end_inv_no_str,
          fin_year: finYear,
          count: printed.length
        },
        skipped,
        print_job: {
          print_job_id: printJobRecord?.id || null,
          cups_job_id: jobId,
          job_uri: jobUri,
          transport: result.transport,
          printer: 'LQ1310_RAW (12 CPI, 103 chars width)',
          content_size: contentBuffer.length
        },
        timestamp: new Date().toISOString()
      }, null, 2),
      {
        headers: { 'Content-Type': 'application/json' },
        status: 200
      }
    )
  } catch (error) {
    console.error(`print-invoice-preprinted ERROR: error=${errorName(error)} request_id=${gatewayRequestId(req)}`);

    // Handle auth errors and a refused request (400) with proper status codes
    if (error.status && (error.status === 400 || error.status === 401 || error.status === 403)) {
      return createAuthErrorResponse(error, {}, req);
    }

    return new Response(
      JSON.stringify({
        success: false,
        error: error.message || 'Internal server error',
        timestamp: new Date().toISOString()
      }, null, 2),
      {
        headers: { 'Content-Type': 'application/json' },
        status: 500
      }
    )
  }
})
