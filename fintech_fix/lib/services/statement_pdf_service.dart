import 'dart:io';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:syncfusion_flutter_pdf/pdf.dart';
import 'bank_decryptors.dart';

/// Credit card statement PDF downloader and comprehensive data extractor.
class StatementPdfService {

  // ── Decryption ──────────────────────────────────────────────────────────────

  /// Try to decrypt [bytes] with each candidate in order. Returns the first
  /// successful plaintext, or null if all fail. Null entries = try no-password.
  static String? tryDecrypt(List<int> bytes, List<String?> passwordCandidates) {
    final toTry = [...passwordCandidates, null];
    for (final pw in toTry) {
      try {
        final doc = (pw != null && pw.isNotEmpty)
            ? PdfDocument(inputBytes: bytes, password: pw)
            : PdfDocument(inputBytes: bytes);
        final text = PdfTextExtractor(doc).extractText();
        doc.dispose();
        if (text.isNotEmpty) return text;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// Like [tryDecrypt] but also returns which password succeeded (for caching).
  static ({String text, String? usedPassword})? tryDecryptWithResult(
      List<int> bytes, List<String?> passwordCandidates) {
    final toTry = [...passwordCandidates, null];
    for (final pw in toTry) {
      try {
        final doc = (pw != null && pw.isNotEmpty)
            ? PdfDocument(inputBytes: bytes, password: pw)
            : PdfDocument(inputBytes: bytes);
        final text = PdfTextExtractor(doc).extractText();
        doc.dispose();
        if (text.isNotEmpty) return (text: text, usedPassword: pw);
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// Like [tryDecryptWithResult] but also returns the unencrypted PDF bytes via
  /// [PdfDocument.save] so callers can forward the decrypted PDF to cloud
  /// processors (e.g. Google Document AI) without re-opening the file.
  static Future<({String text, List<int> decryptedBytes, String? usedPassword})?> tryDecryptFull(
      List<int> bytes, List<String?> passwordCandidates) async {
    final toTry = [...passwordCandidates, null];
    for (final pw in toTry) {
      try {
        final doc = (pw != null && pw.isNotEmpty)
            ? PdfDocument(inputBytes: bytes, password: pw)
            : PdfDocument(inputBytes: bytes);
        final text = PdfTextExtractor(doc).extractText();
        if (text.isEmpty) { doc.dispose(); continue; }
        final savedBytes = await doc.save();
        doc.dispose();
        return (
          text: text,
          decryptedBytes: List<int>.from(savedBytes),
          usedPassword: pw,
        );
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  // ── Attachment download ─────────────────────────────────────────────────────

  /// Downloads the first PDF attachment from a Gmail message payload.
  static Future<List<int>?> downloadPdfBytes({
    required Map<String, dynamic> messagePayload,
    required String accessToken,
    required String userId,
  }) async {
    final all = await downloadAllPdfBytes(
        messagePayload: messagePayload, accessToken: accessToken, userId: userId);
    return all.isEmpty ? null : all.first;
  }

  /// Downloads ALL PDF attachments from a Gmail message (some banks attach
  /// both a T&C document and the actual statement — return all so caller
  /// can try each until one yields real statement data).
  static Future<List<List<int>>> downloadAllPdfBytes({
    required Map<String, dynamic> messagePayload,
    required String accessToken,
    required String userId,
  }) async {
    final parts = _findParts(messagePayload);
    final pdfParts = parts.where((p) {
      final mime = (p['mimeType'] as String? ?? '').toLowerCase();
      final name = ((p['filename'] as String?) ?? '').toLowerCase();
      return mime.contains('pdf') || name.endsWith('.pdf');
    }).toList();

    // Sort so date-named files (e.g. "20260521.pdf" = YYYYMMDD) come first.
    // Banks like HSBC attach a T&C doc before the actual statement — sorting
    // by filename ensures the real statement is tried first.
    pdfParts.sort((a, b) {
      final aName = (a['filename'] as String? ?? '');
      final bName = (b['filename'] as String? ?? '');
      final aIsDate = RegExp(r'^\d{8}').hasMatch(aName);
      final bIsDate = RegExp(r'^\d{8}').hasMatch(bName);
      if (aIsDate && !bIsDate) return -1;
      if (!aIsDate && bIsDate) return 1;
      return 0;
    });

    // ignore: avoid_print
    print('[PdfDL] found ${parts.length} total parts, ${pdfParts.length} pdf parts');
    for (final p in pdfParts) {
      // ignore: avoid_print
      print('[PdfDL] pdf part: mime=${p['mimeType']} filename=${p['filename']} attachId=${(p['body']?['attachmentId'] as String?)?.substring(0, 20) ?? 'NONE'} msgId=${p['messageId']}');
    }

    final result = <List<int>>[];
    for (final pdfPart in pdfParts) {
      final bytes = await _downloadOnePart(pdfPart, accessToken, userId);
      if (bytes != null) result.add(bytes);
    }
    // ignore: avoid_print
    print('[PdfDL] downloaded ${result.length} pdf(s)');
    return result;
  }

  static Future<List<int>?> _downloadOnePart(
      Map<String, dynamic> pdfPart, String accessToken, String userId) async {
    final attachmentId = pdfPart['body']?['attachmentId'] as String?;
    if (attachmentId == null || attachmentId.isEmpty) {
      final data = pdfPart['body']?['data'] as String?;
      if (data == null) {
        // ignore: avoid_print
        print('[PdfDL] part has no attachmentId and no inline data');
        return null;
      }
      try { return base64.decode(base64.normalize(data)); } catch (_) { return null; }
    }

    final msgId = pdfPart['messageId'] as String? ?? '';
    final url =
        'https://www.googleapis.com/gmail/v1/users/$userId/messages/$msgId/attachments/$attachmentId';
    // ignore: avoid_print
    print('[PdfDL] downloading msgId=$msgId attachId=${attachmentId.substring(0, 20)}');
    try {
      final resp = await http
          .get(Uri.parse(url), headers: {'Authorization': 'Bearer $accessToken'})
          .timeout(const Duration(seconds: 20));
      // ignore: avoid_print
      print('[PdfDL] download status=${resp.statusCode} bodyLen=${resp.body.length}');
      if (resp.statusCode != 200) return null;
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      final data = body['data'] as String?;
      if (data == null) return null;
      return base64.decode(base64.normalize(data));
    } catch (e) {
      // ignore: avoid_print
      print('[PdfDL] download exception: $e');
      return null;
    }
  }

  // ── Statement vs T&C document gate ─────────────────────────────────────────

  /// Returns true only when the decrypted PDF text looks like an actual billing
  /// statement (not a T&C document, welcome letter, or informational brochure).
  /// Banks like HSBC attach T&C as attachment #1 and the statement as #2 — this
  /// gate forces the caller to skip non-statement PDFs and try the next one.
  static bool looksLikeStatementPdf(String text) {
    // Hard-reject T&C / Key Fact Statement documents — HSBC attaches these
    // alongside the real statement and they contain billing-like keywords
    // (e.g. "minimum payment due", "reward points") as product descriptions,
    // causing false positives.
    final first400 = text.substring(0, text.length.clamp(0, 400)).toLowerCase();
    if (first400.contains('key fact statement')) return false;
    if (first400.contains('most important terms')) return false;
    if (first400.contains('general information') &&
        !first400.contains('payment due') &&
        !first400.contains('total amount due')) return false;
    if (first400.contains('important information') &&
        !first400.contains('payment due') &&
        !first400.contains('total amount due')) return false;
    if (first400.contains('cardmember agreement')) return false;
    if (first400.contains('credit card agreement')) return false;
    if (first400.contains('schedule of charges')) return false;
    if (first400.contains('terms and conditions') &&
        !first400.contains('payment due') &&
        !first400.contains('total amount')) return false;

    final lo = text.toLowerCase();
    // Check for keyword near an amount (within 80 chars, may span newlines because
    // Syncfusion PDF extractor puts labels and values on separate lines).
    // [\s\S]{0,80}? = any char incl. newline, lazy
    // [\d,]{3,}     = 3+ consecutive digits/commas (e.g. 1,180)
    // \d{1,3}\.\d{2} = decimal amount (e.g. 0.00) — needed for zero-due statements
    final keywordWithAmount = RegExp(
      r'(?:payment due|total amount due|total payment due|minimum (?:amount )?due|'
      r'net outstanding|outstanding balance|new balance)'
      r'[\s\S]{0,80}?(?:[\d,]{3,}|\d{1,3}\.\d{2})',
      caseSensitive: false,
    );
    if (keywordWithAmount.hasMatch(lo)) return true;

    // Due date with actual date value (keyword and date may be on separate lines)
    final dueDateWithValue = RegExp(
      r'(?:payment due date|due date|due by)'
      r'[\s\S]{0,80}?\d{1,2}[\/\-\s]\w{2,9}[\/\-\s]\d{2,4}',
      caseSensitive: false,
    );
    if (dueDateWithValue.hasMatch(lo)) return true;

    // Masked card number — spaced format "48XX XXXX XXXX 6650"
    if (RegExp(r'\d{2}[xX]{2}\s+[xX]{4}').hasMatch(text)) return true;

    // Compact masked format used by HDFC: "00361135XXXX7952" (8 digits + 4 X's + 4 digits)
    if (RegExp(r'\d{8}[xX]{4}\d{4}').hasMatch(text)) return true;

    return false;
  }

  // ── Full statement data extraction ─────────────────────────────────────────

  static const _monthMap = {
    'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
    'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
    'january': 1, 'february': 2, 'march': 3, 'april': 4, 'june': 6,
    'july': 7, 'august': 8, 'september': 9, 'october': 10,
    'november': 11, 'december': 12,
  };

  /// Extract every billing field from decrypted PDF text.
  ///
  /// PDF text extractors produce labels and values on separate lines.
  /// Real HSBC payment slip format (confirmed from actual PDF):
  ///   "Payment due date\n08 JUN 2026"
  ///   "Minimum payment due (₹)\n100.00"
  ///   "Statement period\n22 APR 2026  To  21 MAY 2026"
  ///   "Total payment due (₹)\n1,499.00"
  ///   "Primary card number\n48XX XXXX XXXX 6650"
  ///
  /// Returned keys: lastFour, creditLimit, totalDue, minimumDue,
  ///   dueDate (DateTime), statementDate (DateTime),
  ///   billingMonth (int), billingYear (int), rewardPoints (int).
  static Map<String, dynamic> extractAllStatementData(String text, String bankName) {
    final r = <String, dynamic>{};

    // Normalise: replace Unicode space variants and special chars, then collapse runs.
    // PDFs commonly use non-breaking spaces (U+00A0) between date parts and in amounts —
    // these break \s+ in Dart's regex which does NOT match U+00A0.
    final t = text
        .replaceAll(' ', ' ') // non-breaking space
        .replaceAll(' ', ' ') // thin space
        .replaceAll(' ', ' ') // narrow no-break space
        .replaceAll('’', ',') // right single quote used as thousands sep in some PDFs
        .replaceAll(RegExp(r'[ \t]{2,}'), ' ')
        .trim();


    // ignore: avoid_print
    print('[PdfRaw] $bankName len=${t.length} hasDue=${t.toLowerCase().contains("payment due date")} hasReward=${t.toLowerCase().contains("reward point")} first300=${t.substring(0, t.length.clamp(0, 300)).replaceAll(String.fromCharCode(10), "|")}');
    try { File('/sdcard/Download/pdf_debug_$bankName.txt').writeAsStringSync(t); } catch (_) {}

    // ── Card last four ─────────────────────────────────────────────────────
    final l4 = _extractLastFourFromPdfText(t);
    if (l4 != null) r['lastFour'] = l4;

    // Amount helper — keyword then [\s\S]{0,80}? (handles newlines between label
    // and value in PDF) then optional currency prefix then the amount.
    // amtPat requires Indian comma format OR 4+ digits OR X.XX decimal —
    // this prevents matching 2-digit dates like "22" from "22 APR 2026".
    const amtPat =
        r'(\d{1,3}(?:,\d{2,3})+(?:\.\d{1,2})?'  // 1,499.00 / 1,23,456
        r'|\d{4,}(?:\.\d{1,2})?'                  // 1499 / 12345.67
        r'|\d{1,3}\.\d{2})';                       // 100.00 / 0.00

    double? _amt(String prefix) {
      final m = RegExp(prefix + amtPat, caseSensitive: false).firstMatch(t);
      if (m == null) return null;
      return double.tryParse(m.group(1)!.replaceAll(',', '').trim());
    }

    // For minimum due we also allow 3-digit round amounts (e.g. ₹250) that
    // amtPat would miss; 2-digit numbers (dates) are still excluded.
    double? _minAmt(String prefix) {
      const extPat =
          r'(\d{1,3}(?:,\d{2,3})+(?:\.\d{1,2})?'   // 1,499.00 / 1,23,456
          r'|\d{4,}(?:\.\d{1,2})?'                    // 1499 / 12345.67
          r'|\d{1,3}\.\d{2}'                           // 100.00 / 0.00
          r'|\d{3})';                                  // 250 / 500 (3-digit round)
      final m = RegExp(prefix + extPat, caseSensitive: false).firstMatch(t);
      if (m == null) return null;
      final val = double.tryParse(m.group(1)!.replaceAll(',', '').trim());
      if (val == null || val <= 0 || val > 50000) return null;
      // Reject years (1990–2099 without decimal)
      if (val >= 1990 && val <= 2099 && val == val.truncateToDouble()) return null;
      return val;
    }

    // ── Credit limit ───────────────────────────────────────────────────────
    final cl = _amt(
      r'(?:credit\s+limit|total\s+(?:credit\s+)?limit|sanctioned\s+limit|card\s+limit)'
      r'[\s\S]{0,80}?(?:rs\.?\s*|inr\s*|₹\s*)?',
    );
    if (cl != null) r['creditLimit'] = cl;

    // ── Total payment due ──────────────────────────────────────────────────
    // HSBC: "Total payment due (₹)\n1,499.00" / "Net outstanding balance (₹)\n1,499.00"
    // HDFC: "Total Amount Due\nRs. 12,345.67"
    final td = _amt(
      r'(?:total\s+payment\s+due|total\s+(?:amount\s+)?due|net\s+outstanding\s+balance|'
      r'total\s+outstanding(?:\s+balance)?|outstanding\s+(?:amount|balance)|'
      r'total\s+dues?|new\s+balance|statement\s+balance|amount\s+payable|total\s+payable)'
      r'[\s\S]{0,80}?(?:rs\.?\s*|inr\s*|₹\s*)?',
    );
    if (td != null) r['totalDue'] = td;

    // ── Minimum payment due ────────────────────────────────────────────────
    // HSBC PDF has TWO "Minimum Payment Due" occurrences:
    //   1. Payment summary box: "Minimum payment due (₹)\n100.00"  ← CORRECT
    //   2. T&C footnote: "Minimum Payment Due (MPD) subject to minimum fees of
    //      ₹250 and maximum fees of ₹1,200"                        ← WRONG (matches 1200)
    // The (?!\s*\(MPD\)) lookahead rejects the footnote variant.
    // Uses _minAmt (not _amt) so 3-digit round amounts like ₹250 are also captured.
    final md = _minAmt(
      r'(?:minimum\s+payment\s+due|minimum\s+(?:amount\s+)?due|'
      r'min(?:imum)?\s+(?:payment|amount)\s+(?:due|payable)|min\.\s+(?:amount\s+)?due|'
      r'mad\b|minimum\s+outstanding\s+(?:amount|balance)|'
      r'min\s+amt\.?\s+due|minimum\s+(?:repayment|instalment))'
      r'(?!\s*\(MPD\))'
      r'[\s\S]{0,120}?(?:rs\.?\s*|inr\s*|₹\s*)?',
    );
    if (md != null) r['minimumDue'] = md;
    // ignore: avoid_print
    final _minIdx = t.toLowerCase().indexOf('minimum');
    print('[PDF minDue] $bankName: md=$md minTextAt=${_minIdx >= 0 ? t.substring(_minIdx, (_minIdx + 150).clamp(0, t.length)).replaceAll('\n', '|') : 'not found'}');

    // ── Due date ───────────────────────────────────────────────────────────
    // HSBC: "Payment due date\n08 JUN 2026"
    // HDFC: "Payment Due Date: 15/06/2026"  or  "DUE DATENil" (zero-due statement)
    // Axis: "Payment Due Date\n15-JUN-2026"
    //
    // Guard: if "Nil" follows the due-date keyword (zero-due statements), skip all
    // date extraction — otherwise the lazy [\s\S]{0,120}? crawls past "Nil" and
    // latches onto the next transaction date in the body (e.g. "10-11-2025").
    final nilDueDate = RegExp(
      r'(?:payment\s+due\s+date|due\s+(?:date|by|on))[\s\S]{0,15}?nil',
      caseSensitive: false,
    ).hasMatch(t);

    if (!nilDueDate) {
      final dueDate = _parseDateFromText(t, [
        // "DD MON YYYY" after keyword
        RegExp(
          r'(?:payment\s+due\s+date|payment\s+due\s+by|due\s+(?:date|by|on)|pay\s+by)'
          r'[\s\S]{0,120}?(\d{1,2}\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+20\d{2})',
          caseSensitive: false,
        ),
        // DD/MM/YYYY after keyword
        RegExp(
          r'(?:payment\s+due\s+date|payment\s+due\s+by|due\s+(?:date|by|on))'
          r'[\s\S]{0,120}?(\d{1,2}[\/\-\.]\d{1,2}[\/\-\.](?:20)?\d{2})\b',
          caseSensitive: false,
        ),
        // "DD-MON-YYYY" (Axis format like "15-JUN-2026")
        RegExp(
          r'(?:payment\s+due|due\s+date)'
          r'[\s\S]{0,120}?(\d{1,2}-(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)-20\d{2})',
          caseSensitive: false,
        ),
      ]);
      if (dueDate != null) r['dueDate'] = dueDate;

      // Fallback: find all "DD MON YYYY" dates and pick an upcoming one.
      if (!r.containsKey('dueDate')) {
        final now = DateTime.now();
        final allDates = _findAllMonthDates(t);
        // Prefer a future due date; fall back to a recently-passed one (up to 45 days ago)
        // so statements scanned after their due date still show the correct date.
        final future = allDates.where((d) =>
            d.isAfter(now) &&
            d.isBefore(now.add(const Duration(days: 75)))).toList();
        if (future.isNotEmpty) {
          future.sort();
          r['dueDate'] = future.first;
        } else {
          final recent = allDates.where((d) =>
              d.isAfter(now.subtract(const Duration(days: 45))) &&
              !d.isAfter(now)).toList();
          if (recent.isNotEmpty) {
            recent.sort((a, b) => b.compareTo(a)); // most recent first
            r['dueDate'] = recent.first;
          }
        }
      }
    }

    // ── Statement period / closing date ────────────────────────────────────
    // HSBC: "Statement period\n22 APR 2026  To  21 MAY 2026"
    // Extract both start and end dates; use end date as statementDate.
    final _periodRe = RegExp(
      r'statement\s+period[\s\S]{0,80}?'
      r'(\d{1,2}\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+20\d{2})'
      r'\s*(?:to|–|-)\s*'
      r'(\d{1,2}\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+20\d{2})',
      caseSensitive: false,
    );
    final _periodMatch = _periodRe.firstMatch(t);
    if (_periodMatch != null) {
      // Use _parseDateFromText with a passthrough pattern to reuse the existing parser
      final fromDate = _parseDateFromText(_periodMatch.group(1)!.trim(), [RegExp(r'^(.+)$')]);
      final toDate   = _parseDateFromText(_periodMatch.group(2)!.trim(), [RegExp(r'^(.+)$')]);
      if (fromDate != null) r['statementPeriodFrom'] = fromDate;
      if (toDate   != null) r['statementPeriodTo']   = toDate;
    }

    final stmtDate = _parseDateFromText(t, [
      // "Statement period\nDD MON YYYY  To  DD MON YYYY" — capture end date
      RegExp(
        r'statement\s+period[\s\S]{0,80}?'
        r'\d{1,2}\s+\w{3,9}\s+20\d{2}\s+(?:to|–|-)\s+'
        r'(\d{1,2}\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+20\d{2})',
        caseSensitive: false,
      ),
      RegExp(
        r'(?:statement\s+(?:closing\s+)?date|closing\s+date|as\s+of\s+date)'
        r'[\s\S]{0,30}?(\d{1,2}[\/\-\.]\d{1,2}[\/\-\.](?:20)?\d{2})\b',
        caseSensitive: false,
      ),
      RegExp(
        r'statement\s+date[\s\S]{0,30}?'
        r'(\d{1,2}\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+20\d{2})',
        caseSensitive: false,
      ),
    ]);
    // Use period end date as statementDate if available
    if (r['statementPeriodTo'] != null) {
      r['statementDate'] = r['statementPeriodTo'];
    } else if (stmtDate != null) {
      r['statementDate'] = stmtDate;
    }

    // ── Billing month — from statement period end date or any month in text ─
    // HSBC: "22 APR 2026  To  21 MAY 2026" → month = May
    String? monthStr;
    // Primary: "Statement Period DD MMM YYYY To/- DD MMM YYYY" (spaces between parts)
    final periodEndM = RegExp(
      r'statement\s+period[\s\S]{0,80}?'
      r'\d{1,2}\s+\w{3,9}\s+20\d{2}\s+(?:to|–|-)\s+'
      r'\d{1,2}\s+(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|'
      r'jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s+20\d{2}',
      caseSensitive: false,
    ).firstMatch(t);
    monthStr = periodEndM?.group(1)?.toLowerCase().substring(0, 3);

    // HSBC PDFs often have dates without spaces after Syncfusion extraction:
    // "22APR2026To21MAY2026" or "22 APR2026To21 MAY2026"
    monthStr ??= RegExp(
      r'statement\s*period[\s\S]{0,80}?'
      r'\d{1,2}\s*(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s*20\d{2}\s*'
      r'(?:to|–|-)\s*'
      r'\d{1,2}\s*(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|'
      r'jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)',
      caseSensitive: false,
    ).firstMatch(t)?.group(1)?.toLowerCase().substring(0, 3);

    // HSBC: "Statement Date 21 May 2026" → billing month = May
    monthStr ??= RegExp(
      r'statement\s+date[\s\S]{0,30}?\b\d{1,2}\s*'
      r'(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|'
      r'jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)',
      caseSensitive: false,
    ).firstMatch(t)?.group(1)?.toLowerCase().substring(0, 3);

    monthStr ??= RegExp(
      r'(?:statement\s+(?:for|period)|billing\s+(?:period|cycle|month))'
      r'[\s\S]{0,40}?(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|'
      r'jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)',
      caseSensitive: false,
    ).firstMatch(t)?.group(1)?.toLowerCase().substring(0, 3);

    // Last resort: first month name in PDF — reliable only when earlier patterns all fail.
    // NOTE: gmail_service applies a sanity check against emailDate to reject historical months.
    monthStr ??= RegExp(
      r'\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|'
      r'jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\b',
      caseSensitive: false,
    ).firstMatch(t)?.group(1)?.toLowerCase().substring(0, 3);

    if (monthStr != null && _monthMap.containsKey(monthStr)) {
      r['billingMonth'] = _monthMap[monthStr];
    }

    // ── Billing year — max to avoid footer years like "© 2021" ────────────
    final allYrs = RegExp(r'\b(202\d)\b').allMatches(t)
        .map((m) => int.tryParse(m.group(1)!)).whereType<int>().toList();
    if (allYrs.isNotEmpty) r['billingYear'] = allYrs.reduce((a, b) => a > b ? a : b);

    // ── Reward / cashback points ───────────────────────────────────────────
    final rp = _extractPoints(t, bankName);
    if (rp != null) r['rewardPoints'] = rp;

    // Card network (Visa / Mastercard / RuPay / Amex / Diners)
    r['cardNetwork'] = extractCardNetwork(t);

    // ignore: avoid_print
    print('[StatementPdf] $bankName extracted: ${r.keys.join(',')} dueDate=${r['dueDate']} rewardPts=${r['rewardPoints']} network=${r['cardNetwork']}');

    return r;
  }

  /// Detect Visa / Mastercard / RuPay / Amex / Diners from PDF text.
  static String? extractCardNetwork(String text) {
    final t = text.toLowerCase();
    // Check most specific first to avoid "visa" matching inside longer words
    if (t.contains('american express') || t.contains(' amex ')) return 'Amex';
    if (t.contains('diners')) return 'Diners';
    if (t.contains('mastercard') || t.contains('master card')) return 'Mastercard';
    if (t.contains('rupay') || t.contains('ru pay')) return 'RuPay';
    if (t.contains('visa')) return 'Visa';
    return null;
  }

  // ── All "DD MON YYYY" dates in text ────────────────────────────────────────

  static List<DateTime> _findAllMonthDates(String text) {
    final results = <DateTime>[];
    final re = RegExp(
      r'\b(\d{1,2})\s+(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+(20\d{2})\b',
      caseSensitive: false,
    );
    for (final m in re.allMatches(text)) {
      final d  = int.tryParse(m.group(1)!);
      final mo = _monthMap[m.group(2)!.toLowerCase().substring(0, 3)];
      final yr = int.tryParse(m.group(3)!);
      if (d != null && mo != null && yr != null) {
        try { results.add(DateTime(yr, mo, d)); } catch (_) {}
      }
    }
    return results;
  }

  // ── Last-four from PDF text (high-confidence only) ──────────────────────────

  static String? _extractLastFourFromPdfText(String text) {
    final patterns = [
      // HSBC: "Primary card number\n48XX XXXX XXXX 6650" or "A/c 48XX XXXX XXXX 6650"
      // Format: DD XX XXXX XXXX NNNN where D=digit, X=masked, N=last4
      RegExp(r'\d{2}[xX]{2}\s+[xX]{4}\s+[xX]{4}\s+(\d{4})\b'),
      // "Account No. XXXX XXXX XXXX 6650" / "Card Number: **** **** **** 6650"
      RegExp(r'(?:account|card)\s+(?:number|no\.?)[:\s]*(?:[xX*\s]{8,}|(?:[xX*]{4}[\s\-]){2,})(\d{4})\b', caseSensitive: false),
      // "ending with XX6650" / "ending 6650"
      RegExp(r'ending\s+(?:with\s+)?(?:XX)?(\d{4})\b', caseSensitive: false),
      // "XX6650"
      RegExp(r'\bXX(\d{4})\b'),
      // "XXXX XXXX XXXX 6650"
      RegExp(r'(?:[xX*]{4}[\s\-]){3}(\d{4})\b'),
      // "XXXX-XXXX-XXXX-6650"
      RegExp(r'[xX*]{4}-[xX*]{4}-[xX*]{4}-(\d{4})\b'),
      // Partial: "1234 XXXX XXXX 6650"
      RegExp(r'\d{4}[\s\-][xX*]{4}[\s\-][xX*]{4}[\s\-](\d{4})\b'),
      // "XX6650"
      RegExp(r'\bXX(\d{4})\b'),
      // HDFC compact format: "00361135XXXX7952" (8 visible digits + 4 X's + last4)
      RegExp(r'\d{8}[xX]{4}(\d{4})\b'),
    ];
    for (final p in patterns) {
      final m = p.firstMatch(text);
      if (m != null) {
        final d = m.group(1)!.replaceAll(RegExp(r'\D'), '');
        if (d.length == 4 && d != '0000') return d;
      }
    }
    return null;
  }

  // ── Date parser ─────────────────────────────────────────────────────────────

  static DateTime? _parseDateFromText(String text, List<RegExp> patterns) {
    for (final p in patterns) {
      final m = p.firstMatch(text);
      if (m != null) {
        final ds = m.group(1)!.trim();
        // DD/MM/YYYY or DD-MM-YYYY or DD.MM.YYYY
        final numParts = ds.split(RegExp(r'[\/\-\.]'));
        if (numParts.length == 3) {
          final d  = int.tryParse(numParts[0]);
          final mo = int.tryParse(numParts[1]);
          final yr = int.tryParse(numParts[2]);
          if (d != null && mo != null && yr != null && mo >= 1 && mo <= 12 && d >= 1 && d <= 31) {
            return DateTime(yr < 100 ? 2000 + yr : yr, mo, d);
          }
        }
        // "DD MON YYYY" or "DD MONTH YYYY"
        final words = ds.split(RegExp(r'\s+'));
        if (words.length >= 3) {
          final d     = int.tryParse(words[0]);
          final moRaw = words[1].toLowerCase();
          final moStr = moRaw.length >= 3 ? moRaw.substring(0, 3) : moRaw;
          final yr    = int.tryParse(words[words.length - 1]);
          final mo    = _monthMap[moStr];
          if (d != null && mo != null && yr != null) {
            return DateTime(yr, mo, d);
          }
        }
      }
    }
    return null;
  }

  // ── Reward points ───────────────────────────────────────────────────────────

  static int? _extractPoints(String text, String bankName) {
    // HSBC "REWARD POINT SUMMARY" table has 4 columns: Opening | Earned | Redeemed | Closing.
    // Syncfusion may emit all 4 headers first, then all 4 values — so "Closing balance"
    // header and its value can be separated by up to 3 other values (~30 chars).
    // We use a two-pass approach for HSBC: find the reward section, then extract last number
    // in the section (which is the closing balance regardless of column order).

    if (bankName.toLowerCase().contains('hsbc')) {
      // 1. Try to find cashback in the header block near the page marker
      final pageMarkerMatch = RegExp(r'(\d[\d,]+\.\d{2})\r?\n\d+ of \d').firstMatch(text);
      if (pageMarkerMatch != null) {
        final raw = pageMarkerMatch.group(1)!;
        final val = double.tryParse(raw.replaceAll(',', ''))?.round();
        if (val != null && val > 0) return val;
      }
      
      // 2. Try specific "Cashback Summary" patterns
      final cbSummary = RegExp(
        r'(?:cashback|cash\s*points?)\s+summary[\s\S]{0,500}?'
        r'(?:closing|current|available|total)\s+(?:balance|points?|cashback|cash\s*back)[^\d]{0,50}(\d[\d,]+(?:\.\d{2})?)',
        caseSensitive: false,
      ).firstMatch(text);
      if (cbSummary != null) {
        final val = double.tryParse(cbSummary.group(1)!.replaceAll(',', ''))?.round();
        if (val != null && val > 0) return val;
      }

      // 3. Fallback: find all labels and values in the reward section
      final lo = text.toLowerCase();
      final sectionIdx = lo.indexOf('reward point') >= 0 ? lo.indexOf('reward point') : lo.indexOf('cashback');
      if (sectionIdx >= 0) {
        final window = text.substring(sectionIdx, (sectionIdx + 2000).clamp(0, text.length));
        final nums = RegExp(r'(\d[\d,]+(?:\.\d{2})?)').allMatches(window)
            .map((m) {
              final raw = m.group(1)!;
              final val = double.tryParse(raw.replaceAll(',', ''))?.round();
              if (val == null || val <= 0 || val >= 1000000) return null;
              // Ignore years
              if (!raw.contains('.') && !raw.contains(',') && val >= 1990 && val <= 2099) return null;
              return val;
            })
            .whereType<int>()
            .toList();
        if (nums.isNotEmpty) return nums.last;
      }
    }

    final patterns = [
      // HDFC: "Reward Points Balance\n3,539" / "Reward Points  3,539" / "Reward Points3,539"
      // (Syncfusion may omit spaces between label and value in compacted PDF text)
      RegExp(r'reward\s+points?[\s\S]{0,15}?(\d[\d,]{2,})', caseSensitive: false),
      // Axis: "eDGE REWARD POINTS BALANCE AS ON DATE...\n2604  18-01-2026"
      RegExp(
        r'e[Dd][Gg][Ee]\s+reward\s+points?[\s\S]{0,300}?(\b\d{2,6})\b(?:\s+\d{2}[-/]\d{2}[-/]\d{4})?',
        caseSensitive: false,
      ),
      // Generic closing balance in any reward/points section
      RegExp(
        r'reward[\s\S]{0,800}?closing\s+balance[^0-9]{0,20}(\d[\d,]+)',
        caseSensitive: false,
      ),
      // Generic: "Cashback Balance\n1,989" or "Cashback Earned\n500"
      RegExp(r'cashback[\s\S]{0,40}?(\b[\d,]{2,})\b', caseSensitive: false),
      // Generic: "Points Balance  X" or "Available Points\nX"
      RegExp(r'(?:points?\s+balance|available\s+points?)[\s\S]{0,30}?(\b[\d,]{2,})\b', caseSensitive: false),
      // HDFC CashPoints: "CashPoints  3,539"
      RegExp(r'cash\s*points?[\s\S]{0,30}?(\b[\d,]{2,})\b', caseSensitive: false),
    ];
    for (final re in patterns) {
      final m = re.firstMatch(text);
      if (m != null) {
        final val = int.tryParse(m.group(1)!.replaceAll(',', ''));
        if (val != null && val > 0 && val < 10000000) return val;
      }
    }
    return null;
  }

  // ── Legacy compatibility wrappers ───────────────────────────────────────────

  static Future<int?> extractRewardPoints({
    required Map<String, dynamic> messagePayload,
    required String bankName,
    required String? cardLast4,
    required String accessToken,
    required String userId,
  }) async {
    final bytes = await downloadPdfBytes(
      messagePayload: messagePayload, accessToken: accessToken, userId: userId,
    );
    if (bytes == null) return null;
    final decryptor = BankDecryptorFactory.getDecryptor(bankName);
    final pw = await decryptor.computePassword(cardLast4, null);
    final text = tryDecrypt(bytes, [pw]);
    if (text == null) return null;
    return _extractPoints(text, bankName);
  }

  static Future<String?> extractLastFour({
    required Map<String, dynamic> messagePayload,
    required String bankName,
    required String? cardLast4,
    required String accessToken,
    required String userId,
    required String? Function(String text) parseLastFour,
  }) async {
    final bytes = await downloadPdfBytes(
      messagePayload: messagePayload, accessToken: accessToken, userId: userId,
    );
    if (bytes == null) return null;
    final decryptor = BankDecryptorFactory.getDecryptor(bankName);
    final pw = await decryptor.computePassword(cardLast4, null);
    final text = tryDecrypt(bytes, [pw]);
    if (text == null) return null;
    return parseLastFour(text);
  }

  /// Recursively find all MIME parts (public so caller can tag messageId).
  static List<Map<String, dynamic>> findParts(Map<String, dynamic> payload) =>
      _findParts(payload);

  static List<Map<String, dynamic>> _findParts(Map<String, dynamic> payload) {
    final result = <Map<String, dynamic>>[];
    // Include the payload itself in the parts list — some messages are simple
    // single-part PDFs or HTML messages without a nested parts list.
    result.add(payload);
    
    final parts = payload['parts'] as List?;
    if (parts != null) {
      for (final p in parts) {
        final part = p as Map<String, dynamic>;
        result.addAll(_findParts(part));
      }
    }
    return result;
  }
}
