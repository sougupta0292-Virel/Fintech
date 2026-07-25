# Gmail Scan Fixes — Fintech app

Patched file: `lib/services/gmail_service.dart`
Diff: `gmail_service_fixes.patch` (7 targeted edits, ~50 lines net change on a 5.4k-line file)

## What was broken and why

### 1. "Doesn't read all cards"
- **Root cause**: A per-scan set `_bankFullyResolved` locked out an entire **bank** after the first successful PDF decrypt. So if you have HDFC Millennia + HDFC Regalia + HDFC Infinia, only the first one processed was captured — the other two were silently skipped.
- **Fix**: Changed `_bankFullyResolved` to a composite `bank|lastFour` key. Every distinct card now gets scanned; only re-scans of the *same* card are skipped.
- **Also**: `maxBillingGeminiCalls` raised from 8 → 20. With ≥ 9 cards, the old cap meant later cards never got AI extraction for reward points / due dates.
- **Also**: primary Gmail query widened from `newer_than:4m` → `newer_than:6m` (still gated by the 12-month hard cutoff further down), so latest statements aren't missed when a card only sends monthly emails and you sync less frequently.

### 2. "Pulls old statements instead of latest"
- **Root cause A**: Recency comparison in `_upsertStatementList` preferred `billingYear` first. But `billingYear` can be corrupted by body regex picking up a "Previous Statement" year — which then made an older email look "newer".
- **Fix**: Prefer `emailDate.year` (Gmail's authoritative timestamp) first; fall back to `billingYear` etc.
- **Root cause B**: Recency logic hardcoded `>= 2026` in two places (`_upsertStatementList` and `_statementEmailRank`). This works for now, but the "2026 bonus" + "May 2026 bonus" branches don't scale, and the whole "newer year wins" only fires when both years are 2026+.
- **Fix**: Replaced hardcoded 2026 with `DateTime.now().year` and a rolling `year - 1` cutoff. The bonus now applies to *current year* emails, plus an extra bump for anything received in the last 90 days.
- Also updated the Gemini prompt to interpolate the current year instead of literally saying "Current year is 2026".

### 3. "Misses due date / wrong reward points"
- **Root cause A**: When the extracted `dueDate` looked stale (older than 180 days), the code wiped `dueDate` **and** `totalDue` + `minimumDue` + `statementDate`. So a single misfiring dueDate regex nuked every field of the statement.
- **Fix**: Only null out the offending `dueDate` — keep the rest.
- **Root cause B**: The body-regex fallback for reward points *only* ran when `pdfData == null && totalDue == null`. If the PDF succeeded but its reward-points regex missed (very common — rewards often sit at the bottom of HTML that PDF-text extraction butchers), reward points stayed null forever.
- **Fix**: Added an independent post-parse reward-points fallback that runs whenever `rewardPoints == null`, using both forward (`Reward Points … 3,539`) and reverse (`1,989 Cashbacks`) patterns.
- **Root cause C**: Similar issue for due date. Added an independent post-parse due-date fallback (only for non-HSBC banks where body text is reliable, and only accepts dates newer than the 180-day cutoff to avoid picking up historical references).

## How to apply

**Option A — copy the file** (simplest):
```bash
# from the repo root
cp /path/to/fintech_fix/lib/services/gmail_service.dart lib/services/gmail_service.dart
```

**Option B — apply the patch**:
```bash
# from the repo root
patch -p3 < /path/to/fintech_fix/gmail_service_fixes.patch
# ^-- -p3 because paths are /tmp/Fintech_orig/lib/... vs your lib/...
# if that fails, try -p2 or -p1, or manually apply
```

## Testing suggestions

1. **Multi-card same bank**: Verify HDFC (or any bank with 2+ cards) now returns every card, not just one.
2. **Old vs new statement**: For a card that has statements every month, make sure the newest emailDate wins even when its `billingYear` matches an older stored record.
3. **Rewards populated after PDF parse**: In the app, verify cards where PDF parsing succeeded but rewards previously showed blank now display the reward-points value.
4. **Due date preserved**: Trigger a scan on a bank whose email body contains a "Previous Statement Due Date"; confirm `totalDue` and `minimumDue` are no longer wiped.

## Files NOT changed

- `lib/services/statement_pdf_service.dart` — PDF regex is fine; the real gap was the missing body fallback in `gmail_service.dart`.
- `lib/utils/statement_match.dart`, `lib/models/statement_record.dart` — no changes needed.

## Deferred / next steps (not in this fix)

- **HSBC body regex disabled**: `_bodyReliable = false` for HSBC means the new dueDate/rewards body fallbacks are skipped for HSBC. If HSBC is problematic we can add HSBC-specific patterns instead of blanket-skipping.
- **`maxBillingGeminiCalls = 20`**: Costs more Gemini API calls per scan. If you'd rather cap costs, we can add a settings toggle.
- **Ensure-banks scoped to known cards**: `banksToEnsure` only covers banks the user has already added. On a fresh install, first-time scans still rely on the primary query catching everything. A future improvement: use detected banks from `detectCards` too.
