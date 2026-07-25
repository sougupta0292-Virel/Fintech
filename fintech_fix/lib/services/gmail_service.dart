import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;
import 'package:path_provider/path_provider.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../data/card_benefits_db.dart';
import '../models/statement_record.dart';
import 'document_ai_service.dart';
import 'gemini_service.dart';
import 'statement_pdf_service.dart';
import 'storage_service.dart';
import '../utils/bank_name_utils.dart';

/// Saved card last-4 used to decrypt statement PDFs when email body has no digits.
typedef CardLastFourHint = ({String bankName, String lastFour});

// -- New feature models -----------------------------------------------------

/// Banks excluded from Gmail statement sync (e.g. US-only issuers).
const _gmailSyncExcludedBanks = {'American Express'};

class MedRefill {
  final String name;
  final int qty;
  final DateTime purchaseDate;
  final String pharmacy;
  const MedRefill({required this.name, required this.qty, required this.purchaseDate, required this.pharmacy});

  Map<String, dynamic> toJson() => {
    'name': name, 'qty': qty,
    'purchaseDate': purchaseDate.toIso8601String(), 'pharmacy': pharmacy,
  };
  factory MedRefill.fromJson(Map<String, dynamic> j) => MedRefill(
    name: j['name'] as String,
    qty: j['qty'] as int? ?? 30,
    purchaseDate: DateTime.parse(j['purchaseDate'] as String),
    pharmacy: j['pharmacy'] as String? ?? '',
  );

  DateTime get refillDate => purchaseDate.add(Duration(days: qty));
  int get daysLeft => refillDate.difference(DateTime.now()).inDays;
}

class FlightBooking {
  final String pnr;
  final String airline;
  final String flightNo;
  final DateTime date;
  final String from;
  final String to;
  final String status; // 'on_time' | 'delayed' | 'unknown'
  FlightBooking({required this.pnr, required this.airline, required this.flightNo,
    required this.date, required this.from, required this.to, this.status = 'unknown'});

  Map<String, dynamic> toJson() => {
    'pnr': pnr, 'airline': airline, 'flightNo': flightNo,
    'date': date.toIso8601String(), 'from': from, 'to': to, 'status': status,
  };
  factory FlightBooking.fromJson(Map<String, dynamic> j) => FlightBooking(
    pnr: j['pnr'] as String? ?? '',
    airline: j['airline'] as String? ?? '',
    flightNo: j['flightNo'] as String? ?? '',
    date: DateTime.tryParse(j['date'] as String? ?? '') ?? DateTime.now(),
    from: j['from'] as String? ?? '',
    to: j['to'] as String? ?? '',
    status: j['status'] as String? ?? 'unknown',
  );
}

class InsurancePolicy {
  final String insurer;
  final String policyNumber;
  final String coverage;
  final double premium;
  final DateTime renewalDate;
  final String tpaName;
  const InsurancePolicy({required this.insurer, required this.policyNumber,
    required this.coverage, required this.premium,
    required this.renewalDate, required this.tpaName});

  Map<String, dynamic> toJson() => {
    'insurer': insurer, 'policyNumber': policyNumber, 'coverage': coverage,
    'premium': premium, 'renewalDate': renewalDate.toIso8601String(), 'tpaName': tpaName,
  };
  factory InsurancePolicy.fromJson(Map<String, dynamic> j) => InsurancePolicy(
    insurer: j['insurer'] as String? ?? '',
    policyNumber: j['policyNumber'] as String? ?? '',
    coverage: j['coverage'] as String? ?? '',
    premium: (j['premium'] as num?)?.toDouble() ?? 0,
    renewalDate: DateTime.tryParse(j['renewalDate'] as String? ?? '') ?? DateTime.now().add(const Duration(days: 365)),
    tpaName: j['tpaName'] as String? ?? '',
  );
}

class SubscriptionInvoice {
  final String service;
  final double amount;
  final DateTime date;
  const SubscriptionInvoice({required this.service, required this.amount, required this.date});

  Map<String, dynamic> toJson() => {'service': service, 'amount': amount, 'date': date.toIso8601String()};
  factory SubscriptionInvoice.fromJson(Map<String, dynamic> j) => SubscriptionInvoice(
    service: j['service'] as String? ?? '',
    amount: (j['amount'] as num?)?.toDouble() ?? 0,
    date: DateTime.tryParse(j['date'] as String? ?? '') ?? DateTime.now(),
  );
}

class PurchaseReceipt {
  final String merchant;
  final String itemName;
  final double price;
  final DateTime orderDate;
  final DateTime returnByDate;
  const PurchaseReceipt({required this.merchant, required this.itemName,
    required this.price, required this.orderDate, required this.returnByDate});

  Map<String, dynamic> toJson() => {
    'merchant': merchant, 'itemName': itemName, 'price': price,
    'orderDate': orderDate.toIso8601String(), 'returnByDate': returnByDate.toIso8601String(),
  };
  factory PurchaseReceipt.fromJson(Map<String, dynamic> j) => PurchaseReceipt(
    merchant: j['merchant'] as String? ?? '',
    itemName: j['itemName'] as String? ?? '',
    price: (j['price'] as num?)?.toDouble() ?? 0,
    orderDate: DateTime.tryParse(j['orderDate'] as String? ?? '') ?? DateTime.now(),
    returnByDate: DateTime.tryParse(j['returnByDate'] as String? ?? '') ?? DateTime.now().add(const Duration(days: 7)),
  );
}

class DetectedCard {
  final CardBenefit benefit;
  final String emailSubject;
  final String detectedFrom;
  bool selected;

  DetectedCard({
    required this.benefit,
    required this.emailSubject,
    required this.detectedFrom,
    this.selected = true,
  });
}

class DetectedBank {
  final String bankName;
  final List<CardBenefit> availableCards;
  final String fromSender;

  DetectedBank({
    required this.bankName,
    required this.availableCards,
    required this.fromSender,
  });
}

class ScanResult {
  final List<DetectedCard> cards;
  final List<DetectedBank> banks;
  ScanResult({required this.cards, required this.banks});
  bool get hasResults => cards.isNotEmpty || banks.isNotEmpty;
}

class StatementInfo {
  final String bankName;
  final String? cardName;
  final String? lastFour;
  final int? billingMonth;
  final int? billingYear;
  final double? creditLimit;
  final double? totalDue;
  final double? minimumDue;
  final DateTime? dueDate;
  final DateTime? statementDate;
  final String? cardNetwork;
  final String? emailSubject;
  final String? scannedFrom;
  final int? rewardPoints;
  final List<Map<String, dynamic>>? transactions;
  /// When the email was sent — used as the authoritative recency signal.
  final DateTime? emailDate;
  /// How confidently the due date was extracted.
  final StatementDateQuality dateQuality;
  final String? gmailMessageId;
  final String? pdfLocalPath;
  final DateTime? statementPeriodFrom;
  final DateTime? statementPeriodTo;

  StatementInfo({
    required this.bankName,
    this.cardName,
    this.lastFour,
    this.billingMonth,
    this.billingYear,
    this.creditLimit,
    this.totalDue,
    this.minimumDue,
    this.dueDate,
    this.statementDate,
    this.cardNetwork,
    this.emailSubject,
    this.scannedFrom,
    this.rewardPoints,
    this.transactions,
    this.emailDate,
    this.dateQuality = StatementDateQuality.missing,
    this.gmailMessageId,
    this.pdfLocalPath,
    this.statementPeriodFrom,
    this.statementPeriodTo,
  });
}

class ParsedTransaction {
  final double amount;
  final String merchant;
  final DateTime date;
  final String bankName;
  final String? cardLastFour;
  final String rawSubject;
  bool selected;
  String? cardId;
  String category;
  String? holderName;   // extracted from "Dear [Name]" in email snippet
  bool otherAccount;    // true if holderName doesn't match the primary account holder

  ParsedTransaction({
    required this.amount,
    required this.merchant,
    required this.date,
    required this.bankName,
    this.cardLastFour,
    required this.rawSubject,
    this.selected = true,
    this.cardId,
    this.category = 'Other',
    this.holderName,
    this.otherAccount = false,
  });
}

// -- CASA & Bank scan models ---------------------------------------------------

class CasaStatement {
  final String bankName;
  final String? accountLastFour;
  final String? accountType; // 'Savings' | 'Current'
  final double? closingBalance;
  final String? holderName;
  final DateTime? statementDate;

  const CasaStatement({
    required this.bankName,
    this.accountLastFour,
    this.accountType,
    this.closingBalance,
    this.holderName,
    this.statementDate,
  });
}

class BankScanResult {
  final List<CasaStatement> casaStatements;
  final List<StatementInfo> cardStatements;
  final List<ParsedTransaction> upiTransactions;
  final int emailsScanned;

  const BankScanResult({
    required this.casaStatements,
    required this.cardStatements,
    required this.upiTransactions,
    required this.emailsScanned,
  });

  bool get hasData =>
      casaStatements.isNotEmpty ||
      cardStatements.isNotEmpty ||
      upiTransactions.isNotEmpty;

  int get otherAccountCount =>
      upiTransactions.where((t) => t.otherAccount).length;
}

// Internal result wrapper to carry usedGemini flag alongside ParsedTransaction
class _ParsedTxResult {
  final ParsedTransaction tx;
  final bool usedGemini;
  const _ParsedTxResult({required this.tx, this.usedGemini = false});
}

class GmailService {
  static final _googleSignIn = GoogleSignIn(
    scopes: [
      'email',
      'profile',
      'https://www.googleapis.com/auth/gmail.readonly',
    ],
  );

  static GoogleSignInAccount? _currentUser;
  static final List<GoogleSignInAccount> _connectedAccounts = [];
  static List<String> _persistedEmails = [];
  static bool _stopRequested = false;

  // Per-account token + scope cache (TTL=55 min — tokens expire after 60 min)� avoids repeated requestScopes() calls
  static final Map<String, ({String token, int expiresAt})> _tokenCache = {};
  static const _tokenTtlMs = 55 * 60 * 1000; // 55 min — tokens last 60 min
  static final Set<String> _scopeGranted = {};

  static bool _isTokenValid(String email) {
    final e = _tokenCache[email];
    return e != null && DateTime.now().millisecondsSinceEpoch < e.expiresAt;
  }

  static bool get isSignedIn => _currentUser != null;
  static void stopScan() => _stopRequested = true;
  static String? get userEmail => _currentUser?.email;

  static List<String> get connectedEmails {
    final active = _connectedAccounts.map((a) => a.email).toSet();
    return {..._persistedEmails, ...active}.toList();
  }

  /// Emails that are persisted but have lost their GoogleSignInAccount (app restart
  /// or token revocation) — these need manual reconnection via the mail icon.
  static List<String> get expiredAccountEmails {
    final active = _connectedAccounts.map((a) => a.email.toLowerCase()).toSet();
    return _persistedEmails
        .where((e) => !active.contains(e.toLowerCase()))
        .toList();
  }

  static Future<void> init() async {
    _persistedEmails = await StorageService.loadLinkedEmails();
    // Restore the last signed-in account via silent sign-in.
    try {
      final account = await _googleSignIn.signInSilently();
      if (account != null) {
        _currentUser = account;
        if (!_connectedAccounts.any((a) => a.email == account.email)) {
          _connectedAccounts.add(account);
        }
        await getAccessTokenForEmail(account.email);
      }
    } catch (_) {}
    // For secondary accounts not restored by signInSilently (Android only returns
    // one active account), preload their disk-cached tokens directly.
    // signInSilently() always returns the same active account, so looping it per
    // email is useless — rely on disk tokens instead for secondary accounts.
    for (final email in _persistedEmails) {
      if (_connectedAccounts.any((a) => a.email.toLowerCase() == email.toLowerCase())) continue;
      if (_isTokenValid(email)) continue; // already in memory cache
      final token = await StorageService.loadGmailAccessToken(email);
      if (token != null && token.isNotEmpty) {
        _tokenCache[email] = (
          token: token,
          expiresAt: DateTime.now().millisecondsSinceEpoch + _tokenTtlMs,
        );
      }
    }
  }


  static const _domainBankMap = {
    // HDFC Bank
    'hdfcbank.com': 'HDFC Bank',
    'hdfcbank.net': 'HDFC Bank',
    'hdfcbank.co.in': 'HDFC Bank',
    // ICICI Bank
    'icicibank.com': 'ICICI Bank',
    'icici-bank.com': 'ICICI Bank',
    // Axis Bank
    'axisbank.com': 'Axis Bank',
    'axisbank.in': 'Axis Bank',
    'cc.statements@axisbank.com': 'Axis Bank',
    'statements@axisbank.com': 'Axis Bank',
    // SBI / SBI Card
    'sbi.co.in': 'SBI',
    'onlinesbi.com': 'SBI',
    'sbicard.com': 'SBI',
    'sbicards.com': 'SBI',
    // Kotak
    'kotak.com': 'Kotak Mahindra',
    'kotakbank.com': 'Kotak Mahindra',
    // Yes Bank
    'yesbank.in': 'Yes Bank',
    'noreply@yesbank.in': 'Yes Bank',
    // IndusInd
    'indusind.com': 'IndusInd Bank',
    'indusindbank.com': 'IndusInd Bank',
    // Standard Chartered
    'sc.com': 'Standard Chartered',
    'standardchartered.com': 'Standard Chartered',
    // IDFC First
    'idfcfirstbank.com': 'IDFC First Bank',
    'idfcbank.com': 'IDFC First Bank',
    // RBL
    'rblbank.com': 'RBL Bank',
    'rbl.co.in': 'RBL Bank',
    // Federal Bank
    'federalbank.co.in': 'Federal Bank',
    // HSBC
    'hsbc.co.in': 'HSBC',
    'hsbc.com': 'HSBC',
    'hsbcnet.com': 'HSBC',
    'communications.hsbc.co.in': 'HSBC',
    'mail.hsbc.co.in': 'HSBC',
    'creditcardstatement.hsbc.co.in': 'HSBC',
    'statements@hsbc.co.in': 'HSBC',
    'emailstatements.hsbc.co.in': 'HSBC',
    'no-reply@mail.hsbc.co.in': 'HSBC',
    'alerts@hsbc.co.in': 'HSBC',
    // IDBI Bank
    'idbi.com': 'IDBI Bank',
    'idbi.co.in': 'IDBI Bank',
    'idbibank.com': 'IDBI Bank',
    'idbibank.in': 'IDBI Bank',
    // Central Bank of India
    'centralbankofindia.co.in': 'Central Bank of India',
    // Bank of Baroda
    'bankofbaroda.in': 'Bank of Baroda',
    'bankofbaroda.co.in': 'Bank of Baroda',
    // Bank of India
    'bankofindia.co.in': 'Bank of India',
    'bankofindia.com': 'Bank of India',
    // Punjab National Bank
    'pnb.co.in': 'Punjab National Bank',
    'pnbindia.in': 'Punjab National Bank',
    // Canara Bank
    'canarabank.com': 'Canara Bank',
    'canarabank.in': 'Canara Bank',
    // Union Bank of India
    'unionbankofindia.co.in': 'Union Bank of India',
    'unionbank.co.in': 'Union Bank of India',
    // Indian Bank
    'indianbank.in': 'Indian Bank',
    'indianbank.co.in': 'Indian Bank',
    // AU Small Finance Bank
    'aubank.in': 'AU Small Finance',
    'au-bank.in': 'AU Small Finance',
    'info.aubank.in': 'AU Small Finance',
    // Bandhan Bank
    'bandhanbank.com': 'Bandhan Bank',
    // DBS / Lakshmi Vilas
    'dbs.com': 'DBS Bank',
    'dbsbank.com': 'DBS Bank',
    // Karnataka Bank
    'karnatakabank.com': 'Karnataka Bank',
    // South Indian Bank
    'southindianbank.com': 'South Indian Bank',
    // City Union Bank
    'cityunionbank.com': 'City Union Bank',
    // DCB Bank
    'dcbbank.com': 'DCB Bank',
    // Saraswat Bank
    'saraswatbank.com': 'Saraswat Bank',
    // J&K Bank
    'jkbank.com': 'J&K Bank',
    // Bank of Maharashtra
    'bankofmaharashtra.in': 'Bank of Maharashtra',
    // American Express
    'amex.com': 'American Express',
    'americanexpress.com': 'American Express',
    // Citibank (now Axis after acquisition)
    'citi.com': 'Citibank',
    'citibank.co.in': 'Citibank',
    'citibank.com': 'Citibank',
    'online.citibankindia.com': 'Citibank',
    'ebills.citibank.co.in': 'Citibank',
    // Paytm Bank / Payments Bank
    'paytmbank.com': 'Paytm',
    'alerts.paytmbank.com': 'Paytm',
    'paytm.com': 'Paytm',
    'noreply.paytm.com': 'Paytm',
    // OneCard
    'getonecard.app': 'OneCard',
    // Slice / IDFC credit
    'sliceit.com': 'Slice',
    // Jupiter
    'jupiter.money': 'Jupiter',
    // Fi Money (Federal Bank)
    'fi.money': 'Fi Money',
    // Niyo / DCB
    'niyo.co': 'Niyo',
  };

  static bool _isTransactional(String subject) {
    final lower = subject.toLowerCase();
    const transactional = [
      'statement', 'transaction', 'alert', 'debit', 'credit', 'spent',
      'payment', 'due', 'outstanding', 'balance', 'limit', 'reward',
      'otp', 'emi', 'bill', 'invoice', 'account', 'card usage', 'your card',
      'amount', 'inr', 'rs.', '?', 'net banking', 'registered',
    ];
    const marketing = [
      'offer', 'apply now', 'upgrade', 'congratulations', 'invite',
      'pre-approved', 'pre approved', 'limited time', 'avail', 'exclusive',
      'cashback offer', 'welcome offer', 'new card', 'apply for',
      'get the', 'earn more', 'unlock', 'special', 'deal',
    ];
    for (final m in marketing) {
      if (lower.contains(m)) return false;
    }
    for (final t in transactional) {
      if (lower.contains(t)) return true;
    }
    return false;
  }

  static const _upiSenderMap = {
    'pay.google.com': 'Google Pay',
    'google.com': 'Google Pay',
    'googleindia.com': 'Google Pay', // Google India Digital Services
    'googlepay.com': 'Google Pay',
    'phonepe.com': 'PhonePe',
    'alerts.phonepe.com': 'PhonePe',
    'paytm.com': 'Paytm',
    'bhimupi.org.in': 'BHIM UPI',
    'npci.org.in': 'BHIM UPI',
    'amazonpay.in': 'Amazon Pay',
    'amazon.in': 'Amazon',
    'amazon.co.in': 'Amazon',
    'zomato.com': 'Zomato',
    'swiggy.com': 'Swiggy',
    'uber.com': 'Uber',
    'olacabs.com': 'Ola',
    'myntra.com': 'Myntra',
    'flipkart.com': 'Flipkart',
  };

  static bool _skipBankForGmailSync(String bankName) =>
      _gmailSyncExcludedBanks.contains(BankNameUtils.canonical(bankName));

  // Marketing / campaign senders that should never be treated as statement emails.
  static const _blockedSenderSubstrings = [
    'campaign@', 'noreply-promo@', 'offers@', 'promotions@',
    'marketing@', 'newsletter@',
  ];

  static String? _bankFromSender(String from) {
    final lower = from.toLowerCase();
    // Reject known marketing/campaign senders immediately.
    if (_blockedSenderSubstrings.any((s) => lower.contains(s))) return null;
    for (final entry in _domainBankMap.entries) {
      if (lower.contains(entry.key)) {
        final bank = BankNameUtils.canonical(entry.value);
        if (_skipBankForGmailSync(bank)) return null;
        return bank;
      }
    }
    for (final entry in _upiSenderMap.entries) {
      if (lower.contains(entry.key)) return entry.value;
    }
    // Generic bank name extraction from sender display name
    const bankKeywords = [
      'hdfc', 'icici', 'axis', 'sbi', 'kotak', 'yes bank', 'indusind',
      'standard chartered', 'idfc', 'rbl', 'federal bank', 'hsbc',
      'amex', 'american express', 'citibank', 'citi', 'pnb', 'baroda',
      'union bank', 'canara', 'au bank', 'idbi',
    ];
    const bankNames = [
      'HDFC Bank', 'ICICI Bank', 'Axis Bank', 'SBI', 'Kotak Mahindra',
      'Yes Bank', 'IndusInd Bank', 'Standard Chartered', 'IDFC First Bank',
      'RBL Bank', 'Federal Bank', 'HSBC', 'American Express', 'American Express',
      'Citibank', 'Citibank', 'Punjab National Bank', 'Bank of Baroda',
      'Union Bank of India', 'Canara Bank', 'AU Small Finance', 'IDBI Bank',
    ];
    for (int i = 0; i < bankKeywords.length; i++) {
      if (lower.contains(bankKeywords[i])) {
        final bank = BankNameUtils.canonical(bankNames[i]);
        if (_skipBankForGmailSync(bank)) return null;
        return bank;
      }
    }
    return null;
  }

  static Future<({GoogleSignInAccount? account, String? error})> signIn() async {
    try {
      // Snapshot accounts before signOut so we can restore them afterwards.
      // SignOut first so the Google picker shows all accounts without pre-selection.
      final previousAccounts = List<GoogleSignInAccount>.from(_connectedAccounts);
      await _googleSignIn.signOut();

      final account = await _googleSignIn.signIn();
      if (account == null) {
        // User cancelled — restore previous state silently
        _connectedAccounts
          ..clear()
          ..addAll(previousAccounts);
        _currentUser = previousAccounts.isNotEmpty ? previousAccounts.last : null;
        return (account: null, error: 'Sign-in cancelled');
      }

      _currentUser = account;
      // Restore previous accounts + add the newly picked one
      _connectedAccounts.clear();
      for (final prev in previousAccounts) {
        if (prev.email != account.email) _connectedAccounts.add(prev);
      }
      _connectedAccounts.add(account);
      _tokenCache.remove(account.email);
      _scopeGranted.remove(account.email);
      if (!_persistedEmails.contains(account.email)) {
        _persistedEmails.add(account.email);
        await StorageService.saveLinkedEmails(_persistedEmails);
      }
      await getAccessTokenForEmail(account.email);
      return (account: account, error: null);
    } catch (e) {
      return (account: null, error: 'Sign-in error: ${e.runtimeType}: $e');
    }
  }

  static Future<void> removeAccount(String email) async {
    _connectedAccounts.removeWhere((a) => a.email == email);
    _persistedEmails.remove(email);
    _tokenCache.remove(email);
    _scopeGranted.remove(email);
    await StorageService.removeGmailAccessToken(email);
    await StorageService.saveLinkedEmails(_persistedEmails);
    if (_currentUser?.email == email) {
      await _googleSignIn.signOut();
      _currentUser = _connectedAccounts.isNotEmpty ? _connectedAccounts.last : null;
    }
  }

  static Future<void> signOut() async {
    await _googleSignIn.signOut();
    _currentUser = null;
    _connectedAccounts.clear();
    _persistedEmails.clear();
    _tokenCache.clear();
    _scopeGranted.clear();
    await StorageService.saveLinkedEmails([]);
  }

  static Future<String?> _getAccessToken() async {
    if (_currentUser == null) return null;
    final email = _currentUser!.email;
    if (_isTokenValid(email)) return _tokenCache[email]!.token;

    // Ensure gmail.readonly scope is granted. requestScopes is a no-op if already granted.
    if (!_scopeGranted.contains(email)) {
      try {
        final granted = await _googleSignIn.requestScopes([
          'https://www.googleapis.com/auth/gmail.readonly',
          // cloud-platform scope lets the same OAuth token call Document AI
          // for credit card statement parsing (DocumentAiService).
          'https://www.googleapis.com/auth/cloud-platform',
        ]);
        if (granted) _scopeGranted.add(email);
        // Even if requestScopes returns false, still attempt the token �
        // the scope may have been granted in a previous session.
      } catch (_) {}
    }

    try {
      final auth = await _currentUser!.authentication;
      final token = auth.accessToken;
      if (token != null) {
        _tokenCache[email] = (token: token, expiresAt: DateTime.now().millisecondsSinceEpoch + _tokenTtlMs);
        await StorageService.saveGmailAccessToken(email, token);
        return token;
      }
    } catch (_) {}
    return null;
  }

  // Invalidate cached token (e.g. on 401 response) so next call fetches fresh one
  static void _invalidateToken(String email) => _tokenCache.remove(email);

  /// Exposed for external services (e.g. CasService) that need a Gmail token.
  /// Pass [email] to use a specific connected account; omit for the current account.
  static Future<String?> getAccessTokenForScan({String? email}) async {
    if (email != null && email.isNotEmpty) {
      return getAccessTokenForEmail(email);
    }
    return _getAccessToken();
  }

  /// Gmail token for a linked address (cached OAuth token or live session).
  static Future<String?> getAccessTokenForEmail(String email) async {
    final key = email.toLowerCase();
    if (_isTokenValid(email)) return _tokenCache[email]!.token;

    // Try disk — token may be from a prior session. StorageService.loadGmailAccessToken
    // already enforces the 58-min OAuth expiry; use the full in-memory TTL here.
    // A 401 from Gmail will call _invalidateToken() and force re-auth.
    final cached = await StorageService.loadGmailAccessToken(email);
    if (cached != null && cached.isNotEmpty) {
      _tokenCache[email] = (token: cached, expiresAt: DateTime.now().millisecondsSinceEpoch + _tokenTtlMs);
      return cached;
    }

    final account = _connectedAccounts.cast<GoogleSignInAccount?>().firstWhere(
      (a) => a!.email.toLowerCase() == key,
      orElse: () => null,
    );
    if (account != null) {
      _currentUser = account;
      return _getAccessToken();
    }
    if (_currentUser?.email.toLowerCase() == key) {
      return _getAccessToken();
    }
    return null;
  }

  /// Every linked Gmail that has a usable access token.
  static Future<List<({String email, String token})>> tokensForLinkedAccounts() async {
    final emails = <String>{
      ..._persistedEmails,
      ..._connectedAccounts.map((a) => a.email),
      if (_currentUser != null) _currentUser!.email,
    };
    final out = <({String email, String token})>[];
    int emailPriority(String e) => 0; // all linked accounts equal priority

    final sorted = emails.toList()..sort((a, b) => emailPriority(a).compareTo(emailPriority(b)));
    for (final email in sorted) {
      final token = await getAccessTokenForEmail(email);
      if (token != null) out.add((email: email, token: token));
    }
    return out;
  }

  /// Force-clears the cached token and fetches a fresh one. Call after a 401/403.
  static Future<String?> refreshAccessToken({String? email}) async {
    if (email != null && email.isNotEmpty) {
      _tokenCache.remove(email);
    } else if (_currentUser != null) {
      _tokenCache.remove(_currentUser!.email);
    }
    return _getAccessToken();
  }

  /// Whether [email] is currently connected (has an OAuth token we can use).
  static bool isEmailConnected(String email) =>
      _connectedAccounts.any((a) => a.email.toLowerCase() == email.toLowerCase()) ||
      _persistedEmails.any((e) => e.toLowerCase() == email.toLowerCase());

  // Fetch message metadata in parallel batches of [batchSize] concurrent requests
  static Future<List<Map<String, dynamic>>> _fetchMetadataBatch({
    required List<dynamic> messageIds,
    required String token,
    required List<String> headers,
    int batchSize = 20,
    bool fullFormat = false,
  }) async {
    final results = <Map<String, dynamic>>[];
    for (int i = 0; i < messageIds.length; i += batchSize) {
      if (_stopRequested) break;
      final batch = messageIds.sublist(i, min(i + batchSize, messageIds.length));
      final String urlSuffix;
      if (fullFormat) {
        urlSuffix = '?format=full';
      } else {
        final headerParam = headers.map((h) => 'metadataHeaders=$h').join('&');
        urlSuffix = '?format=metadata&$headerParam';
      }
      final responses = await Future.wait(
        batch.map((msg) => http.get(
          Uri.parse(
            'https://gmail.googleapis.com/gmail/v1/users/me/messages/${msg["id"]}$urlSuffix',
          ),
          headers: {'Authorization': 'Bearer $token'},
        ).timeout(const Duration(seconds: 8), onTimeout: () => http.Response('{}', 408))),
      );
      for (final res in responses) {
        if (res.statusCode == 401 || res.statusCode == 403) {
          if (_currentUser != null) _invalidateToken(_currentUser!.email);
          return results;
        }
        if (res.statusCode != 200) continue;
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        results.add(data);
      }
    }
    return results;
  }

  // Decode base64url Gmail body data to plain text (recursive)
  static String _decodeBody(Map<String, dynamic> payload) {
    // 1. Try to find text parts directly in this payload
    final mime = (payload['mimeType'] as String? ?? '').toLowerCase();
    final body = payload['body'] as Map<String, dynamic>? ?? {};
    final data = body['data'] as String?;

    if ((mime == 'text/plain' || mime == 'text/html') && data != null && data.isNotEmpty) {
      try {
        return utf8.decode(base64Url.decode(base64Url.normalize(data)));
      } catch (_) {}
    }

    // 2. Recurse into parts
    final parts = payload['parts'] as List?;
    if (parts != null) {
      // Priority: text/plain > text/html
      String? htmlBody;
      for (final part in parts) {
        final decoded = _decodeBody(part as Map<String, dynamic>);
        if (decoded.isNotEmpty) {
          final pMime = (part['mimeType'] as String? ?? '').toLowerCase();
          if (pMime == 'text/plain') return decoded;
          if (pMime == 'text/html') htmlBody = decoded;
        }
      }
      if (htmlBody != null) return htmlBody;
    }
    return '';
  }

  // Strip HTML — removes scripts, styles, base64 blobs (which destroy LLM context), entities
  static String _stripHtml(String html) {
    return html
        .replaceAll(RegExp(r'<style[^>]*>[\s\S]*?</style>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<script[^>]*>[\s\S]*?</script>', caseSensitive: false), '')
        // Remove base64 inline images — these are 10-50KB of garbage that waste context
        .replaceAll(RegExp(r'data:[a-z]+/[a-z+\-]+;base64,[A-Za-z0-9+/=\s]+',
            caseSensitive: false), '')
        // Remove HTML comments
        .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '')
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        // Collapse all whitespace runs to single space
        .replaceAll(RegExp(r'[ \t]{2,}'), ' ')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  // Strips email footer boilerplate before sending to Gemini — keeps only the financial signal
  static String _cleanForAI(String body) {
    var text = body;
    // Remove common unsubscribe / footer noise
    final footerRe = RegExp(
      r'(?:to unsubscribe|click here to unsubscribe|privacy policy|'
      r'terms (and|&) conditions|if you did not (make|initiate|authorise)|'
      r'©|copyright \d{4}|all rights reserved|'
      r'this (is an?|email is an?) auto.?generated|do not reply to this|'
      r'for (queries|assistance|help)|helpdesk|customer care number|'
      r'toll free|1800|grievance|disclaimer)',
      caseSensitive: false,
    );
    final lines = text.split('\n');
    // Drop lines that are pure footer noise
    final cleaned = lines.where((l) => !footerRe.hasMatch(l.trim())).join('\n');
    // Normalise whitespace
    text = cleaned.replaceAll(RegExp(r'\s{3,}'), ' ').trim();
    // Primary window: first 4000 chars (covers amount due, dates, card details)
    final primary = text.substring(0, text.length.clamp(0, 4000));

    // Rewards appendix: search beyond 4000 chars for rewards/points section
    // (HDFC/HSBC put reward points near bottom of statement HTML)
    String rewards = '';
    if (text.length > 4000) {
      final tail = text.substring(4000).toLowerCase();
      const rewardKw = ['reward point', 'cashpoint', 'edge reward', 'cashback', 'points balance', 'loyalty point'];
      for (final kw in rewardKw) {
        final idx = tail.indexOf(kw);
        if (idx >= 0) {
          // Include 400 chars around the match
          final start = (idx - 20).clamp(0, tail.length);
          final end = (idx + 400).clamp(0, tail.length);
          rewards = '\n[Rewards section]: ${text.substring(4000 + start, 4000 + end)}';
          break;
        }
      }
    }
    return primary + rewards;
  }

  static final _creditLimitRe = RegExp(
    r'(?:credit\s+limit|total\s+(?:credit\s+)?limit|sanctioned\s+limit|card\s+limit|'
    r'available\s+credit|your\s+(?:credit\s+)?limit)'
    r'[^0-9₹]{0,30}(?:rs\.?|inr|₹)?\s*([\d,]+(?:\.\d{1,2})?)',
    caseSensitive: false,
  );

  // Matches HDFC/ICICI/Axis patterns:
  // "card ending 1234", "XXXX XXXX XXXX 1234", "card no. XX1234",
  // "ending with 1234", "xxxx 1234", "card number ****1234"
  static final _lastFourBodyRe = RegExp(
    r'(?:'
    r'(?:card|account)\s+(?:number|no\.?|ending|ending\s+with|num)[^0-9]{0,20}|'
    r'ending\s+(?:with\s+)?|'
    r'(?:x{3,}|[*]{3,})\s*'
    r')(\d{4})\b',
    caseSensitive: false,
  );

  static final _billingMonthRe = RegExp(
    r'(?:statement\s+(?:for|period|date)|billing\s+(?:period|cycle|month)|'
    r'for\s+the\s+(?:month|period)\s+of|'
    r'statement\s+generated\s+for)[:\s]*'
    r'(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|'
    r'jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)',
    caseSensitive: false,
  );

  /// Returns a short status string describing token/API readiness.
  /// Starts with "ERROR" if scanning will definitely fail.
  static Future<String> diagnoseScanReadiness() async {
    final targets = await tokensForLinkedAccounts();
    if (targets.isEmpty) {
      return 'ERROR: No Gmail account connected. Tap "Add Email" to sign in.';
    }
    // Test the first token with a minimal Gmail API call
    final t = targets.first;
    try {
      final res = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/profile'),
        headers: {'Authorization': 'Bearer ${t.token}'},
      ).timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final email = (jsonDecode(res.body) as Map)['emailAddress'] ?? t.email;
        return 'OK: Connected as $email (${targets.length} account${targets.length == 1 ? "" : "s"}). Scanning...';
      }
      if (res.statusCode == 401) {
        _invalidateToken(t.email);
        return 'ERROR: Session expired for ${t.email}. Remove and re-add the account.';
      }
      if (res.statusCode == 403) {
        return 'ERROR: Gmail access denied for ${t.email}. Remove account, re-add and grant Gmail permission when prompted.';
      }
      return 'ERROR: Gmail API returned ${res.statusCode} for ${t.email}.';
    } catch (e) {
      return 'ERROR: Could not reach Gmail API — check internet connection. ($e)';
    }
  }

  static Future<ScanResult> detectCardsAllAccounts({
    void Function(String status)? onProgress,
    int maxResults = 200,
  }) async {
    // detectCards() loops all linked accounts via tokensForLinkedAccounts()
    final result = await detectCards(onProgress: onProgress, maxResults: maxResults);
    final allCards = result.cards.toList();
    final allBanks = result.banks.toList();

    // Targeted per-bank top-up: ensures banks not found in the broad 150-email
    // search are still detected via a focused from: query.
    final targetToken = await _getAccessToken()
        .timeout(const Duration(seconds: 8), onTimeout: () => null);
    if (targetToken != null) {
      const targeted = [
        ('from:axisbank.com OR from:axisbank.in', 'Axis Bank'),
        ('from:hdfcbank.com OR from:hdfcbank.net OR from:hdfcbank.co.in', 'HDFC Bank'),
        ('from:icicibank.com OR from:icici-bank.com', 'ICICI Bank'),
        ('from:yesbank.in', 'Yes Bank'),
        ('from:hsbc.co.in OR from:mail.hsbc.co.in OR from:communications.hsbc.co.in', 'HSBC'),
        ('from:kotak.com OR from:kotakbank.com', 'Kotak Mahindra'),
        ('from:sbicard.com OR from:sbicards.com', 'SBI'),
        ('from:idfcfirstbank.com', 'IDFC First Bank'),
      ];
      final seenCardsSet = allCards.map((d) => '${d.benefit.bankName}_${d.benefit.cardName}').toSet();
      final seenBanksSet = allBanks.map((b) => b.bankName).toSet();
      for (final (query, bank) in targeted) {
        if (seenBanksSet.contains(bank)) continue; // already found — skip
        onProgress?.call('Checking $bank...');
        await _targetedBankSearch(
          token: targetToken,
          senderQuery: query,
          bankName: bank,
          allCards: allCards,
          allBanks: allBanks,
          seenCardKeys: seenCardsSet,
          seenBankNames: seenBanksSet,
          onProgress: onProgress,
        );
      }
    }

    return ScanResult(cards: allCards, banks: allBanks);
  }

  /// Targeted search: look for emails from specific bank domains and add results
  /// Scan a persisted-token account for bank/card statements and save to vault.
  static Future<void> _scanTokenAccount({
    required String token,
    required String email,
    required List<DetectedCard> allCards,
    required List<DetectedBank> allBanks,
    required Set<String> seenCardKeys,
    required Set<String> seenBankNames,
    void Function(String)? onProgress,
    int maxResults = 150,
  }) async {
    try {
      const query = 'subject:("credit card statement" OR "card statement" OR "statement" OR "account statement" OR "loan statement" OR "bill" OR "invoice" OR "lic" OR "policy" OR "fixed deposit" OR "fd maturity") newer_than:24m';
      final res = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent(query)}&maxResults=$maxResults'),
        headers: {'Authorization': 'Bearer $token'},
      ).timeout(const Duration(seconds: 15), onTimeout: () => http.Response('{}', 408));
      if (res.statusCode != 200) return;
      final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
      if (msgs.isEmpty) { onProgress?.call('  No bank emails in $email'); return; }
      onProgress?.call('  Found ${msgs.length} bank email(s) in $email');

      final meta = await _fetchMetadataBatch(
        messageIds: msgs.take(50).toList(),
        token: token,
        headers: ['subject', 'from', 'date'],
      );

      for (final m in meta) {
        final hdrs = (m['payload']?['headers'] as List?) ?? [];
        String subject = '', from = '';
        for (final h in hdrs) {
          if (h['name'] == 'Subject') subject = h['value'] ?? '';
          if (h['name'] == 'From')    from    = h['value'] ?? '';
        }
        final bankName = _bankFromSender(from.toLowerCase());
        if (bankName == null) continue;
        final canonical = BankNameUtils.canonical(bankName);
        final msgId = m['id'] as String? ?? '';
        final subjectLc = subject.toLowerCase();
        final full = await http.get(
          Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId?format=full'),
          headers: {'Authorization': 'Bearer $token'},
        );
        if (full.statusCode != 200) continue;
        final msgData = jsonDecode(full.body) as Map<String,dynamic>;
        final epochMs = int.tryParse(msgData['internalDate']?.toString() ?? '') ?? 0;
        final emailDate = epochMs > 0 ? DateTime.fromMillisecondsSinceEpoch(epochMs) : null;
        // Save bank account statements and credit card statements to vault
        _saveAccountStatementToVault(token, msgData, canonical, emailDate);
        if (seenBankNames.add(canonical)) {
          onProgress?.call('  Found $canonical statement in $email');
        }
      }
    } catch (e) {
      onProgress?.call('  Error scanning $email: $e');
    }
  }

  /// to the existing [allCards] / [allBanks] lists. Called after the broad scan
  /// so banks missed by the 150-email limit are still detected.
  static Future<void> _targetedBankSearch({
    required String token,
    required String senderQuery,   // e.g. 'from:axisbank.com OR from:axisbank.in'
    required String bankName,
    required List<DetectedCard> allCards,
    required List<DetectedBank> allBanks,
    required Set<String> seenCardKeys,
    required Set<String> seenBankNames,
    void Function(String)? onProgress,
  }) async {
    try {
      final q = Uri.encodeComponent('($senderQuery) newer_than:24m');
      final res = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages?q=$q&maxResults=50'),
        headers: {'Authorization': 'Bearer $token'},
      ).timeout(const Duration(seconds: 10), onTimeout: () => http.Response('{}', 408));
      if (res.statusCode != 200) return;
      final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
      if (msgs.isEmpty) return;

      onProgress?.call('Found $bankName emails. Checking cards...');

      final meta = await _fetchMetadataBatch(
        messageIds: msgs.take(10).toList(),
        token: token,
        headers: ['subject', 'from'],
      );
      for (final msg in meta) {
        final headers = (msg['payload']?['headers'] as List?) ?? [];
        String subject = '', from = '';
        for (final h in headers) {
          if (h['name'] == 'Subject') subject = h['value'] ?? '';
          if (h['name'] == 'From')    from    = h['value'] ?? '';
        }
        if (seenBankNames.add(bankName)) {
          final bankCards = kCardBenefitsDB.where((c) => c.bankName == bankName).toList();
          allBanks.add(DetectedBank(bankName: bankName, availableCards: bankCards, fromSender: from));
        }
        for (final benefit in kCardBenefitsDB.where((c) => c.bankName == bankName)) {
          final key = '${benefit.bankName}_${benefit.cardName}';
          if (seenCardKeys.contains(key)) continue;
          final combined = '$subject $from'.toLowerCase();
          if (benefit.emailKeywords.any((k) => combined.contains(k.toLowerCase()))) {
            seenCardKeys.add(key);
            allCards.add(DetectedCard(benefit: benefit, emailSubject: subject, detectedFrom: from));
          }
        }
      }
    } catch (_) {}
  }

  static Future<ScanResult> detectCards({
    void Function(String status)? onProgress,
    int maxResults = 200,
  }) async {
    final targets = await tokensForLinkedAccounts();
    if (targets.isEmpty) {
      onProgress?.call('No Gmail account connected. Please tap "Connect Gmail" first.');
      return ScanResult(cards: [], banks: []);
    }

    final detectedCards = <DetectedCard>[];
    final seenCardKeys = <String>{};
    final detectedBanks = <DetectedBank>[];
    final seenBankNames = <String>{};

    // Simple broad query � catches virtually all bank emails regardless of sender domain.
    // We filter by bank name in code after fetching.
    const query = '"credit card" OR "debit card" OR statement OR bill OR invoice OR '
        '"transaction alert" OR "amount debited" OR "amount credited" OR '
        '"payment due" OR "card alert" OR "lic premium" OR "loan emi" OR '
        '"fixed deposit" OR "fd maturity" OR "recurring deposit" newer_than:24m';
    _stopRequested = false;

    for (final target in targets) {
      if (_stopRequested) break;
      final token = target.token;
      onProgress?.call('Searching bank emails in ${target.email}...');

      try {
        final listRes = await http.get(
          Uri.parse(
            'https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent(query)}&maxResults=$maxResults',
          ),
          headers: {'Authorization': 'Bearer $token'},
        ).timeout(const Duration(seconds: 20), onTimeout: () => http.Response('{}', 408));

        if (listRes.statusCode == 401) {
          _invalidateToken(target.email);
          onProgress?.call('Session expired for ${target.email}. Tap Add Email to reconnect.');
          continue;
        }
        if (listRes.statusCode == 403) {
          onProgress?.call('Gmail access denied for ${target.email}. Please remove and re-add this account.');
          continue;
        }
        if (listRes.statusCode == 408) {
          onProgress?.call('Timeout fetching emails for ${target.email}. Check your internet connection.');
          continue;
        }
        if (listRes.statusCode != 200) {
          onProgress?.call('Error ${listRes.statusCode} for ${target.email}. Tap Add Email to reconnect.');
          continue;
        }

        final messages = (jsonDecode(listRes.body)['messages'] as List?) ?? [];
        onProgress?.call('Found ${messages.length} bank emails in ${target.email}. Detecting cards...');

        final allMeta = await _fetchMetadataBatch(
          messageIds: messages,
          token: token,
          headers: ['subject', 'from'],
        );

        for (final msg in allMeta) {
          if (_stopRequested) break;
          final headers = (msg['payload']?['headers'] as List?) ?? [];
          String subject = '', from = '';
          for (final h in headers) {
            if (h['name'] == 'Subject') subject = h['value'] ?? '';
            if (h['name'] == 'From') from = h['value'] ?? '';
          }

          final bankName = _bankFromSender(from) ?? _bankFromSubject(subject);
          if (bankName != null && seenBankNames.add(bankName)) {
            final bankCards = kCardBenefitsDB.where((c) => c.bankName == bankName).toList();
            detectedBanks.add(DetectedBank(
                bankName: bankName, availableCards: bankCards, fromSender: from));
          }

          for (final benefit in kCardBenefitsDB) {
            final key = '${benefit.bankName}_${benefit.cardName}';
            if (seenCardKeys.contains(key)) continue;
            final combined = '$subject $from'.toLowerCase();
            bool matched = benefit.emailKeywords.any((k) => combined.contains(k.toLowerCase()));
            if (!matched && bankName == benefit.bankName) {
              final extracted = extractCardNameFromSubject(subject, bankName ?? '');
              if (extracted != null && extracted.length > 2) {
                final exLo = extracted.toLowerCase();
                matched = benefit.cardName.toLowerCase().contains(exLo) ||
                          exLo.contains(benefit.cardName.toLowerCase().split(' ').first);
              }
            }
            if (matched) {
              seenCardKeys.add(key);
              detectedCards.add(DetectedCard(
                  benefit: benefit, emailSubject: subject, detectedFrom: from));
            }
          }
        }
      } catch (e) {
        onProgress?.call('Scan error for ${target.email}: $e');
      }
    }

    onProgress?.call('Detected ${detectedCards.length} card(s), ${detectedBanks.length} bank(s).');
    return ScanResult(cards: detectedCards, banks: detectedBanks);
  }

  static String _txnKey(ParsedTransaction t) =>
      '${t.date.toIso8601String()}_${t.amount}_${t.bankName}';

  // -- Bank & card full scan (CASA + Credit + UPI) ---------------------------

  static Future<BankScanResult> scanBankAndCards({
    void Function(String)? onProgress,
    String primaryHolder = 'User',
  }) async {
    final scanTargets = await tokensForLinkedAccounts();
    if (scanTargets.isEmpty) return BankScanResult(casaStatements: [], cardStatements: [], upiTransactions: [], emailsScanned: 0);

    onProgress?.call('Detecting cards...');
    await detectCardsAllAccounts(onProgress: onProgress, maxResults: 200);

    // Load known cards for ensure-bank + PDF password hints (mirrors syncData).
    final knownCards      = await StorageService.loadCards();
    final knownStatements = await StorageService.loadStatements();
    final banksToEnsure   = knownCards
        .map((c) => BankNameUtils.canonical(c.bankName))
        .where((b) => b.isNotEmpty && b != 'American Express')
        .toSet()
        .toList();
    final cardLastFourHints = knownCards
        .where((c) => c.lastFour != null && c.lastFour!.isNotEmpty)
        .map<CardLastFourHint>((c) => (bankName: c.bankName, lastFour: c.lastFour!))
        .toList();
    final allLinkedTokens = scanTargets.map((t) => t.token).toList();
    // Only skip emails from statements that are recent (< 3 months old).
    // Old stored statements (e.g. Oct 2025) must always be re-challenged by newer emails.
    final _smThreeMonthsAgo = DateTime.now().subtract(const Duration(days: 90));
    final seenMessageIds  = knownStatements
        .where((s) => s.rewardPoints != null)
        .where((s) {
          if (s.billingYear != null) {
            final stmtEnd = DateTime(s.billingYear!, (s.billingMonth ?? 12) + 1, 0);
            return stmtEnd.isAfter(_smThreeMonthsAgo);
          }
          if (s.dueDate != null) return s.dueDate!.isAfter(_smThreeMonthsAgo);
          return false;
        })
        .map((s) => s.gmailMessageId)
        .whereType<String>()
        .where((id) => id.isNotEmpty)
        .toSet();

    final allStmts = <StatementInfo>[];
    final seenKey  = <String, int>{}; // bank|last4 → index in allStmts

    for (final target in scanTargets) {
      final account = _connectedAccounts.cast<GoogleSignInAccount?>().firstWhere(
        (a) => a!.email.toLowerCase() == target.email.toLowerCase(),
        orElse: () => null,
      );
      if (account != null) _currentUser = account;

      final fetched = await _fetchStatementsWithToken(
        token: target.token,
        onProgress: onProgress,
        maxResults: 80,
        ensureBanks: banksToEnsure,
        cardLastFourHints: cardLastFourHints,
        extraTokens: allLinkedTokens,
        seenMessageIds: seenMessageIds,
        scannedFrom: target.email,
      );
      for (final s in fetched.statements) {
        final key = BankNameUtils.statementKey(s.bankName, s.lastFour);
        if (seenKey.containsKey(key)) {
          // Keep the one with more data
          final existing = allStmts[seenKey[key]!];
          if ((s.totalDue != null && existing.totalDue == null) ||
              (s.rewardPoints != null && existing.rewardPoints == null)) {
            allStmts[seenKey[key]!] = s;
          }
        } else {
          seenKey[key] = allStmts.length;
          allStmts.add(s);
        }
      }
    }

    onProgress?.call('Done — ${allStmts.length} statement${allStmts.length == 1 ? "" : "s"} found.');

    return BankScanResult(
      casaStatements: [],
      cardStatements: allStmts,
      upiTransactions: [],
      emailsScanned: 200,
    );
  }

  // -- Sync: statements + transactions ----------------------------------------

  static Future<({
    List<StatementInfo> statements,
    List<StatementInfo> gmailTabHits,
    List<ParsedTransaction> transactions,
  })> syncData({
    void Function(String)? onProgress,
    int statementMax = 80,
    int transactionMax = 300,
    String cardHolderName = '',
    List<String> banksToEnsure = const [],
    List<CardLastFourHint> cardLastFourHints = const [],
    bool fastSync = true,
  }) async {
    _stopRequested = false;
    final allStatements = <StatementInfo>[];
    final allGmailHits = <StatementInfo>[];
    final allTransactions = <ParsedTransaction>[];
    final seenStmt = <String, int>{}; // bank|last4 → index in allStatements
    final seenGmail = <String, int>{}; // bank|last4|email → index
    final seenTxn = <String>{};

    // Load message IDs of already-parsed statements to skip re-processing them (dedup across syncs).
    // Only skip emails from RECENT statements (< 3 months old) that already have rewardPoints.
    // Old stored statements (e.g. Oct 2025) must be re-challengeable by newer emails.
    final existingStmts = await StorageService.loadStatements();
    final _syncThreeMonthsAgo = DateTime.now().subtract(const Duration(days: 90));
    final seenMessageIds = existingStmts
        .where((s) => s.rewardPoints != null)
        .where((s) {
          if (s.billingYear != null) {
            final stmtEnd = DateTime(s.billingYear!, (s.billingMonth ?? 12) + 1, 0);
            return stmtEnd.isAfter(_syncThreeMonthsAgo);
          }
          if (s.dueDate != null) return s.dueDate!.isAfter(_syncThreeMonthsAgo);
          return false;
        })
        .map((s) => s.gmailMessageId)
        .whereType<String>()
        .where((id) => id.isNotEmpty)
        .toSet();
    // ignore: avoid_print
    print('[SyncData] existingStmts=${existingStmts.length} seenMsgIds=${seenMessageIds.length}'
        ' banks=${existingStmts.map((s) => "${s.bankName}(rp=${s.rewardPoints})").join(",")}');

    final scanTargets = await tokensForLinkedAccounts();
    final total = scanTargets.length;
    // Pre-fetch all tokens once — passed as extraTokens so ensure-bank queries
    // can cross into secondary inboxes (e.g. HSBC in souravgupta2602) without
    // re-calling tokensForLinkedAccounts() inside the hot loop.
    final allLinkedTokens = scanTargets.map((t) => t.token).toList();
    if (total == 0) {
      onProgress?.call('No Gmail token — reconnect your accounts (mail icon).');
    } else {
      final linked = {..._persistedEmails, ..._connectedAccounts.map((a) => a.email)}.length;
      if (linked > total) {
        onProgress?.call(
            '$total of $linked Gmail account(s) scanned — tap mail icon to reconnect missing inboxes.');
      }
    }

    for (int idx = 0; idx < scanTargets.length; idx++) {
      final target = scanTargets[idx];
      final accountEmail = target.email;
      final token = target.token;
      final label = total > 1 ? ' (${idx + 1}/$total)' : '';

      final account = _connectedAccounts.cast<GoogleSignInAccount?>().firstWhere(
        (a) => a!.email.toLowerCase() == accountEmail.toLowerCase(),
        orElse: () => null,
      );
      if (account != null) _currentUser = account;

      onProgress?.call('$accountEmail$label: scanning statements...');
      final fetched = await _fetchStatementsWithToken(
        token: token,
        onProgress: onProgress,
        maxResults: statementMax,
        ensureBanks: banksToEnsure,
        cardLastFourHints: cardLastFourHints,
        scannedFrom: accountEmail,
        fastSync: fastSync,
        extraTokens: allLinkedTokens,
        seenMessageIds: seenMessageIds,
      );

      void mergeGmailHit(StatementInfo s) {
        final k = '${BankNameUtils.statementKey(s.bankName, s.lastFour)}|$accountEmail';
        final hit = StatementInfo(
          bankName: s.bankName,
          cardName: s.cardName,
          lastFour: s.lastFour,
          billingMonth: s.billingMonth,
          billingYear: s.billingYear,
          creditLimit: s.creditLimit,
          totalDue: s.totalDue,
          minimumDue: s.minimumDue,
          dueDate: s.dueDate,
          statementDate: s.statementDate,
          cardNetwork: s.cardNetwork,
          emailSubject: s.emailSubject,
          scannedFrom: accountEmail,
          rewardPoints: s.rewardPoints,
          transactions: s.transactions,
          emailDate: s.emailDate,
          gmailMessageId: s.gmailMessageId,
          pdfLocalPath: s.pdfLocalPath,
        );
        final subLc = (hit.emailSubject ?? '').toLowerCase();
        final rank = _statementEmailRank(
          subjectLc: subLc,
          totalDue: hit.totalDue,
          lastFour: hit.lastFour,
          dueDate: hit.dueDate,
          minimumDue: hit.minimumDue,
          emailDate: hit.emailDate,
        );
        if (!seenGmail.containsKey(k)) {
          seenGmail[k] = allGmailHits.length;
          allGmailHits.add(hit);
        } else {
          final i = seenGmail[k]!;
          final old = allGmailHits[i];
          // Newer emailDate always wins
          if (old.emailDate != null && hit.emailDate != null) {
            if (hit.emailDate!.isAfter(old.emailDate!)) allGmailHits[i] = hit;
          } else {
            final oldRank = _statementEmailRank(
              subjectLc: (old.emailSubject ?? '').toLowerCase(),
              totalDue: old.totalDue, lastFour: old.lastFour,
              dueDate: old.dueDate, minimumDue: old.minimumDue,
            );
            if (rank > oldRank) allGmailHits[i] = hit;
          }
        }
      }

      void mergeStatement(StatementInfo s) {
        final k = BankNameUtils.statementKey(s.bankName, s.lastFour);
        final stmt = StatementInfo(
          bankName: s.bankName,
          cardName: s.cardName,
          lastFour: s.lastFour,
          billingMonth: s.billingMonth,
          billingYear: s.billingYear,
          creditLimit: s.creditLimit,
          totalDue: s.totalDue,
          minimumDue: s.minimumDue,
          dueDate: s.dueDate,
          statementDate: s.statementDate,
          cardNetwork: s.cardNetwork,
          emailSubject: s.emailSubject,
          scannedFrom: accountEmail,
          rewardPoints: s.rewardPoints,
          transactions: s.transactions,
          emailDate: s.emailDate,
          gmailMessageId: s.gmailMessageId,
          pdfLocalPath: s.pdfLocalPath,
        );
        final subLc = (stmt.emailSubject ?? '').toLowerCase();
        final rank = _statementEmailRank(
          subjectLc: subLc,
          totalDue: stmt.totalDue,
          lastFour: stmt.lastFour,
          dueDate: stmt.dueDate,
          minimumDue: stmt.minimumDue,
          emailDate: stmt.emailDate,
        );
        if (!seenStmt.containsKey(k)) {
          seenStmt[k] = allStatements.length;
          allStatements.add(stmt);
        } else {
          final i = seenStmt[k]!;
          final old = allStatements[i];
          // Newer email always wins; fall back to score only when dates unavailable
          if (old.emailDate != null && stmt.emailDate != null) {
            if (stmt.emailDate!.isAfter(old.emailDate!)) allStatements[i] = stmt;
          } else {
            final oldRank = _statementEmailRank(
              subjectLc: (old.emailSubject ?? '').toLowerCase(),
              totalDue: old.totalDue,
              lastFour: old.lastFour,
              dueDate: old.dueDate,
              minimumDue: old.minimumDue,
            );
            if (rank > oldRank) allStatements[i] = stmt;
          }
        }
      }

      for (final s in fetched.gmailTabHits) {
        mergeGmailHit(s);
      }
      for (final s in fetched.statements) {
        mergeStatement(s);
      }

      onProgress?.call('$accountEmail$label: scanning transactions...');
      final txns = await _importTransactionsForAccount(
          token: token, onProgress: onProgress, maxResults: transactionMax,
          primaryHolder: cardHolderName);
      for (final t in txns) {
        if (seenTxn.add(_txnKey(t))) allTransactions.add(t);
      }
    }

    allTransactions.sort((a, b) => b.date.compareTo(a.date));

    onProgress?.call(
        'Sync complete: ${allStatements.length} statement(s), ${allGmailHits.length} Gmail hit(s), ${allTransactions.length} transaction(s).');
    return (statements: allStatements, gmailTabHits: allGmailHits, transactions: allTransactions);
  }

  static void _upsertStatementList(
    List<StatementInfo> list,
    Map<String, int> idx,
    StatementInfo info,
    String subjectLc,
  ) {
    final key = BankNameUtils.statementKey(info.bankName, info.lastFour);
    final newScore = _statementEmailRank(
      subjectLc: subjectLc,
      totalDue: info.totalDue,
      lastFour: info.lastFour,
      dueDate: info.dueDate,
      minimumDue: info.minimumDue,
      emailDate: info.emailDate,
    );
    if (!idx.containsKey(key)) {
      idx[key] = list.length;
      list.add(info);
    } else {
      final existing = list[idx[key]!];
      final oldScore = _statementEmailRank(
        subjectLc: (existing.emailSubject ?? '').toLowerCase(),
        totalDue: existing.totalDue,
        lastFour: existing.lastFour,
        dueDate: existing.dueDate,
        minimumDue: existing.minimumDue,
        emailDate: existing.emailDate,
      );
      final newHasFour = info.lastFour != null && info.lastFour!.length == 4;
      final oldHasFour = existing.lastFour != null && existing.lastFour!.length == 4;

      // Prefer emailDate.year (authoritative Gmail timestamp) over billingYear —
      // billingYear can be corrupted when body regex picks up a "Previous
      // Statement" date, which would falsely mark an older email as "newer".
      final newYear = info.emailDate?.year ?? info.billingYear ?? info.dueDate?.year ?? info.statementDate?.year ?? 0;
      final oldYear = existing.emailDate?.year ?? existing.billingYear ?? existing.dueDate?.year ?? existing.statementDate?.year ?? 0;

      // ── Recency guard: prefer the record from the more recent year. Uses a
      // rolling window (current year - 1) instead of a hardcoded 2026 so it
      // keeps working every subsequent year without a code change.
      final _recentYearCutoff = DateTime.now().year - 1;
      if (newYear > oldYear && newYear >= _recentYearCutoff) {
        list[idx[key]!] = info;
        return;
      }
      if (oldYear > newYear && oldYear >= _recentYearCutoff) {
        return; // existing is newer year → keep it
      }

      // ── emailDate is the Gmail internalDate — the authoritative timestamp.
      if (existing.emailDate != null && info.emailDate != null) {
        if (existing.emailDate!.isAfter(info.emailDate!.add(const Duration(minutes: 5)))) {
          return; // existing is significantly newer → keep it
        }
        if (info.emailDate!.isAfter(existing.emailDate!.add(const Duration(minutes: 5)))) {
          // New email is significantly newer (e.g. May 2026 vs Oct 2025)
          // Always replace, unless the old one is a real statement and the new one is trash
          if (newScore >= 5 || oldScore < 10) {
            list[idx[key]!] = info;
            return;
          }
        }
      } else {
        // Fall back to billing year/month when emailDate unavailable
        final eYear  = existing.billingYear ?? existing.dueDate?.year ?? existing.statementDate?.year ?? 0;
        final nYear  = info.billingYear     ?? info.dueDate?.year     ?? info.statementDate?.year     ?? 0;
        final eMonth = existing.billingMonth ?? existing.dueDate?.month ?? 0;
        final nMonth = info.billingMonth     ?? info.dueDate?.month     ?? 0;
        if (eYear > 0 && nYear > 0) {
          if (eYear > nYear) return;  // existing is from a later year
          if (nYear > eYear) {
            list[idx[key]!] = info; // new year always wins
            return;
          }
          if (eYear == nYear && eMonth > 0 && nMonth > 0 && eMonth > nMonth) return;
        }
      }

      // Never replace a confirmed last-four with an unknown one — different cards
      // from the same bank could share the null-lastFour key and overwrite each other.
      if (!newHasFour && oldHasFour) return;

      if (newScore > oldScore || (newHasFour && !oldHasFour)) {
        list[idx[key]!] = info;
      }
    }
  }

  static bool _shouldShowOnGmailTab({
    required String subjectLc,
    required bool hasBilling,
    required bool looksLikeStatement,
    required bool isNotificationOnly,
  }) =>
      looksLikeStatement ||
      isNotificationOnly ||
      hasBilling;

  // -- Public: import transactions for all connected accounts -----------------

  static Future<List<ParsedTransaction>> importTransactions({
    void Function(String status)? onProgress,
    int maxResults = 300,
  }) async {
    final results = <ParsedTransaction>[];
    final seen = <String>{};

    for (final account in _connectedAccounts) {
      _currentUser = account;
      final token = await _getAccessToken();
      if (token == null) continue;
      onProgress?.call('Scanning ${account.email} for transactions...');
      final txns = await _importTransactionsForAccount(
          token: token, onProgress: onProgress, maxResults: maxResults);
      for (final t in txns) {
        if (seen.add(_txnKey(t))) results.add(t);
      }
    }
    results.sort((a, b) => b.date.compareTo(a.date));
    return results;
  }

  static Future<List<ParsedTransaction>> _importTransactionsForAccount({
    required String token,
    void Function(String status)? onProgress,
    int maxResults = 300,
    String primaryHolder = '',
  }) async {
    const query =
        '("amount debited" OR "amount credited" OR "transaction alert" OR '
        '"debit alert" OR "card used" OR "spent on" OR "payment successful" OR '
        '"UPI payment" OR "purchase of" OR "paid via UPI" OR "money transferred" OR '
        '"debited from your account" OR "credited to your account" OR '
        '"lic premium" OR "policy premium" OR "loan emi" OR "emi paid" OR '
        '"fixed deposit" OR "fd maturity" OR "fd renewal") '
        'OR (from:phonepe.com OR from:alerts.phonepe.com OR from:paytm.com '
        'OR from:googlepay.com OR from:googleindia.com) newer_than:12m';

    onProgress?.call('Searching transaction emails...');
    final listRes = await http.get(
      Uri.parse(
        'https://gmail.googleapis.com/gmail/v1/users/me/messages'
        '?q=${Uri.encodeComponent(query)}&maxResults=$maxResults',
      ),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (listRes.statusCode != 200) return [];

    final messages = (jsonDecode(listRes.body)['messages'] as List?) ?? [];
    onProgress?.call('Found ${messages.length} transaction emails. Reading bodies...');

    // fullFormat=true fetches email bodies so merchant names and card last-4
    // can be extracted from body text, not just the subject line.
    final allFull = await _fetchMetadataBatch(
      messageIds: messages,
      token: token,
      headers: ['subject', 'from', 'date'],
      fullFormat: true,
      batchSize: 10,
    );

    onProgress?.call('Parsing ${allFull.length} transaction emails...');

    final parsed = <ParsedTransaction>[];
    _stopRequested = false;
    int geminiCallCount = 0;

    for (final msg in allFull) {
      if (_stopRequested) { onProgress?.call('Import stopped.'); break; }

      final headers = (msg['payload']?['headers'] as List?) ?? [];
      String subject = '', from = '';
      for (final h in headers) {
        if (h['name'] == 'Subject') subject = h['value'] ?? '';
        if (h['name'] == 'From') from = h['value'] ?? '';
      }

      final epochMs = int.tryParse(msg['internalDate']?.toString() ?? '') ?? 0;
      final date = epochMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(epochMs)
          : DateTime.now();

      final snippet = msg['snippet'] as String? ?? '';

      // Decode body — merchant names and card last-4 live here, not just in the subject
      final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
      final bodyText = rawBody.isNotEmpty ? _stripHtml(rawBody) : snippet;

      final result = await _parseTransactionAsync(
        subject, from, date,
        bodyText: bodyText,
        snippet: snippet,
        primaryHolder: primaryHolder,
        callGemini: geminiCallCount < 10,
      );
      if (result != null) {
        if (result.usedGemini) geminiCallCount++;
        parsed.add(result.tx);
      }
    }

    onProgress?.call('Done. ${parsed.length} transactions ($geminiCallCount AI-parsed).');
    return parsed;
  }

  // -- Statement scanning regex constants ------------------------------------


  static final _totalDueRe = RegExp(
    r'(?:total\s+(?:amount\s+|payment\s+)?due|net\s+outstanding\s+balance|'
    r'outstanding\s+(?:amount|balance)|current\s+outstanding|'
    r'amount\s+due|total\s+outstanding|your\s+(?:current\s+)?dues?|'
    r'new\s+balance|statement\s+balance)'
    // NOTE: "closing balance" intentionally removed — it matches savings/salary account
    // statements from HDFC and other banks, causing bank account data to appear as CC statements.
    r'[^0-9₹]{0,30}(?:rs\.?|inr|₹)?\s*([\d,]+(?:\.\d{1,2})?)',
    caseSensitive: false,
  );

  static final _minDueRe = RegExp(
    r'(?:minimum\s+(?:amount\s+)?due|min(?:imum)?\s+(?:amount\s+)?due|'
    r'min(?:\.|imum)?\s+payment)'
    r'[^0-9₹]{0,25}(?:rs\.?|inr|₹)?\s*([\d,]+(?:\.\d{1,2})?)',
    caseSensitive: false,
  );

  // Forward pattern: keyword then number (HDFC, Axis)
  static final _rewardPointsRe = RegExp(
    r'(?:e[Dd][Gg][Ee]\s+reward\s+points?|eDGE\s+REWARD|'
    r'reward\s+points?|cash\s*points?|'
    r'points?\s+(?:balance|value)|available\s+points?|'
    r'total\s+(?:reward\s+)?points?|loyalty\s+points?)'
    r'[^0-9]{0,100}([\d,]{1,8})',
    caseSensitive: false,
  );
  // Reverse pattern: number then keyword (HSBC "1,989 Cashbacks")
  static final _rewardPointsRevRe = RegExp(
    r'([\d,]{1,8})\s*(?:cashbacks?|cash\s*back\s*points?|bonus\s+points?)',
    caseSensitive: false,
  );

  static final _monthRe = RegExp(
    r'\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|'
    r'jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|'
    r'dec(?:ember)?)\b',
    caseSensitive: false,
  );

  // Last-4 patterns in priority order — handles pure digits AND mixed XX53 formats
  static final _last4Patterns = [
    // HSBC "48XX XXXX XXXX 6650" — 2 digits + 2 masked + groups of masked + last4
    RegExp(r'\d{2}[xX*•]{2}[\s\-]*(?:[xX*•]{4}[\s\-]*){1,2}(\d{4})\b'),
    RegExp(r'(?:card|credit\s+card)\s+no\.?\s*XX(\d{4})\b', caseSensitive: false), // Axis/HDFC XX8353
    RegExp(r'\bXX(\d{4})\b'), // masked last-4 in alerts (fallback; txn alerts filtered earlier)
    RegExp(r'ending\s+(?:in|with)\s+(\d{4})\b',  caseSensitive: false), // "ending in/with 1234"
    RegExp(r'card\s+ending\s+(?:with\s+)?(\d{4})\b', caseSensitive: false), // "card ending 1234"
    // "Card Number: XXXX XXXX XXXX 1234" / "Card No. XXXX-XXXX-XXXX-1234" (Axis / ICICI format)
    RegExp(r'card\s+(?:number|no\.?|num\.?)\s*[:\s\-]*[xX\*\s\-]{4,}(\d{4})\b', caseSensitive: false),
    // "Account No. XXXX XXXX XXXX 1234" (HDFC credit card statement format — 16-digit grouped, not bank a/c)
    RegExp(r'(?:account|credit\s+card)\s+(?:number|no\.?)\s*[:\s\-]*(?:[xX\*]{4}[\s\-]){2,3}(\d{4})\b', caseSensitive: false),
    // Full masked card: "XXXX XXXX XXXX 1234" or "**** **** **** 1234" or "XXXX-XXXX-XXXX-1234"
    RegExp(r'(?:[xX*]{4}[\s\-]){2,3}(\d{4})\b'),
    // Partially visible: "4611 XXXX XXXX 1234" or "4611XXXXXXXX1234"
    RegExp(r'\d{4}[\s\-]?(?:[xX*]{4}[\s\-]?){1,2}(\d{4})\b'),
    // HDFC format: "0036 1135 XXXX 7952" — must be preceded by "card" context to avoid matching amounts
    RegExp(r'(?:card|credit)\b[^0-9]{0,40}\d{4}[\s\-]?\d{4}[\s\-]?[xX*]{4,}[\s\-]?(\d{4})\b', caseSensitive: false),
    RegExp(r'xxxx[\s\-]*(\d{4})\b',               caseSensitive: false), // "xxxx 1234"
    RegExp(r'\*{4,}[\s]*(\d{4})\b'),                                      // "**** 1234"
    RegExp(r'ending\s+XX(\d{2,4})\b',            caseSensitive: false), // Axis "ending XX63"
    RegExp(r'ending\s+[xX\*]{1,3}(\d{2,4})\b',  caseSensitive: false), // "ending XX1234"
    RegExp(r'ending\s+[xX\*]{0,3}(\d{4})\b',     caseSensitive: false), // "ending 1234"
    RegExp(r'card\s+no\.?\s*[:\-]?\s*(?:[xX\*\s\-]{0,16})(\d{4})\b', caseSensitive: false),
    RegExp(r'\bX{2}(\d{4})\b'),                   // "XX8353" (Axis / HDFC alerts)
    RegExp(
      r'credit\s+card\s+(?:number|no\.?)[\s\S]{0,80}?(?:[xX*]{4}[\s\-]*){1,3}(\d{4})\b',
      caseSensitive: false,
    ),
    RegExp(
      r'(?:primary|supplementary)\s+card[\s\S]{0,120}?(?:[xX*]{4}[\s\-]*){1,3}(\d{4})\b',
      caseSensitive: false,
    ),
  ];

  /// Public entry for PDF text extraction and tests.
  static String? extractLastFourFromText(String text) => _extractLastFour(text);

  /// Exactly 4 digits for card last-4; rejects savings a/c fragments and 2-digit partial masks.
  static String? _normalizeLastFour(dynamic raw) {
    if (raw == null) return null;
    final digits = raw.toString().replaceAll(RegExp(r'\D'), '');
    if (digits.length == 4) return digits;
    if (digits.length > 4) return digits.substring(digits.length - 4);
    return null;
  }

  static final _hdfcCcProductRe = RegExp(
    r'millennia|regalia|infinia|diners|pixel|times\s+black|credit\s+card',
    caseSensitive: false,
  );

  static bool _isHdfcCreditCardContext(String from, String subject, String text) {
    final f = from.toLowerCase();
    final s = subject.toLowerCase();
    final t = text.toLowerCase();
    if (f.contains('emailstatements.cards') || f.contains('cards@hdfcbank')) {
      return true;
    }
    if (_hdfcCcProductRe.hasMatch('$s $t')) return true;
    if (f.contains('hdfcbank') && s.contains('statement')) return true;
    return false;
  }

  static final _hsbcLast4Patterns = [
    // HSBC: "48XX XXXX XXXX 6650"
    RegExp(r'\b\d{2}[xX]{2}[\s\-]*(?:[xX]{4}[\s\-]*){1,2}(\d{4})\b'),
    // "A/c 48XX XXXX XXXX 6650"
    RegExp(r'[Aa]/[Cc]\s+\d{2}[xX]{2}[\s\-]*(?:[xX]{4}[\s\-]*){1,2}(\d{4})\b'),
    // "ending with XX6650" or "ending XX6650"
    RegExp(r'ending\s+(?:with\s+)?XX(\d{4})\b', caseSensitive: false),
    RegExp(r'card\s+ending[\s:]*XX(\d{4})\b', caseSensitive: false),
    RegExp(r'card\s+ending[\s:]*(\d{4})\b', caseSensitive: false),
    RegExp(r'ending\s+(?:with\s+)?(\d{4})\b', caseSensitive: false),
    // "XX6650" in body
    RegExp(r'\bXX(\d{4})\b'),
    // "Primary card number 48XX XXXX XXXX 6650"
    RegExp(r'primary\s+card\s+number\s+[:\-]?\s*\d{2}[xX*]{2}[\s\-]*(?:[xX*]{4}[\s\-]*){1,2}(\d{4})\b', caseSensitive: false),
  ];

  static bool _isPlausibleCardLastFour(String four, String text, int start) {
    final lo = max(0, start - 45);
    final hi = min(text.length, start + four.length + 45);
    final ctx = text.substring(lo, hi).toLowerCase();
    if (four == '0000') return false;
    // Reject if the digit sequence is immediately followed by X/*/masked groups —
    // that means it's the FIRST 4 digits of a card (e.g. "5120 XXXX XXXX 6650"), not the last 4.
    final after = text.substring(
      min(text.length, start + four.length),
      min(text.length, start + four.length + 12),
    );
    if (RegExp(r'^[\s\-]*[xX*]{2,}').hasMatch(after)) return false;
    // Reject if followed by 4 zeros — classic example card pattern "5120 0000 0000 4200"
    // found in T&C / welcome-letter PDFs. The first-4 digits of a card number should
    // never be treated as the last-4.
    if (RegExp(r'^[\s\-]*0{4}').hasMatch(after)) return false;
    // Reject if followed by more plain digits in card-number grouping (first-4 position)
    if (RegExp(r'^[\s\-]*\d{4}[\s\-]\d{4}[\s\-]\d{4}').hasMatch(after)) return false;
    if (RegExp(r'(?:inr|rs\.?|₹)\s*[\d,]*$').hasMatch(ctx)) return false;
    if (ctx.contains('2,000') || ctx.contains('1,000') || ctx.contains('5,000')) {
      if (four == '2000' || four == '1000' || four == '5000') return false;
    }
    if (RegExp(r'(?:amount|spent|payment|minimum|total)\s+(?:due|of)?[\s:]*[\d,]*$',
            caseSensitive: false)
        .hasMatch(ctx)) {
      return false;
    }
    if (RegExp(r'(?:reward|cashback|points?|balance)\b', caseSensitive: false)
        .hasMatch(ctx)) {
      if (four == '2000' || four == '1989' || four == '1000') return false;
    }
    final n = int.tryParse(four);
    if (n != null && n >= 1900 && n <= 2099) {
      final masked = ctx.contains('xx') || ctx.contains('xxxx') || ctx.contains('ending');
      if (!masked) return false;
    }
    return true;
  }

  static void _scoreLastFourMatches(
    String text,
    List<({String four, int score})> out, {
    required int baseScore,
    String? bankName,
  }) {
    void add(String? raw, int score, int start) {
      final n = _normalizeLastFour(raw);
      if (n == null || !_isPlausibleCardLastFour(n, text, start)) return;
      out.add((four: n, score: score));
    }

    final patterns = bankName == 'HSBC'
        ? [..._hsbcLast4Patterns, ..._last4Patterns]
        : _last4Patterns;

    for (final p in patterns) {
      for (final m in p.allMatches(text)) {
        var score = baseScore;
        final pat = p.pattern.toLowerCase();
        if (pat.contains('xx')) score += 40;
        if (pat.contains('ending')) score += 35;
        if (pat.contains('card')) score += 20;
        if (bankName == 'HSBC' && pat.contains('xx')) score += 30;
        final candidate = _normalizeLastFour(m.group(1));
        if (candidate != null && bankName == 'HSBC') {
          // ignore: avoid_print
          print('[Last4Debug] HSBC candidate=$candidate score=$score pattern=${p.pattern.substring(0, p.pattern.length.clamp(0, 60))} ctx="${text.substring(max(0, m.start-20), min(text.length, m.end+20)).replaceAll('\n', ' ')}\"');
        }
        add(m.group(1), score, m.start);
      }
    }
    for (final m in _lastFourRe.allMatches(text)) {
      add(m.group(1), baseScore + 25, m.start);
    }
    for (final m in _lastFourBodyRe.allMatches(text)) {
      add(m.group(1), baseScore + 15, m.start);
    }
  }

  static String? _extractLastFour(String subjectAndBody, {String? bankName}) {
    final scored = <({String four, int score})>[];
    _scoreLastFourMatches(subjectAndBody, scored, baseScore: 50, bankName: bankName);
    if (scored.isEmpty) return null;
    scored.sort((a, b) => b.score.compareTo(a.score));
    return scored.first.four;
  }

  static String? _extractLastFourForBank(
    String subjectAndBody,
    String bankName,
    String from,
    String subject,
  ) {
    final canon = BankNameUtils.canonical(bankName);
    if (canon == 'HDFC Bank' &&
        !_isHdfcCreditCardContext(from, subject, subjectAndBody)) {
      return null;
    }
    return _extractLastFour(subjectAndBody, bankName: canon);
  }

  static List<String> _pdfPasswordLast4Tries(
    String bankName,
    String? current,
    List<CardLastFourHint> hints,
  ) {
    final tries = <String>{};
    if (current != null && current.length == 4) tries.add(current);
    for (final h in hints) {
      if (BankNameUtils.matches(h.bankName, bankName) && h.lastFour.length == 4) {
        tries.add(h.lastFour);
      }
    }
    return tries.toList();
  }

  /// Build all plausible PDF password candidates for [bankName].
  /// For HDFC/Axis: SOUR + last4. For HSBC: DOB + last6 (stored or bruteforced).
  /// For YES Bank: SOUR + DDMM.
  static Future<List<String?>> _buildPdfPasswordCandidates(
    String bankName,
    String? last4,
    List<CardLastFourHint> hints,
  ) async {
    final candidates = <String?>[];
    final b = bankName.toLowerCase();

    if (b.contains('hsbc')) {
      final dob = await StorageService.loadUserDob(); // DDMMYY e.g. "280292"
      // ignore: avoid_print
      print('[PDF-Pwd] HSBC dob="$dob" last4=$last4 hintsCount=${hints.length}');
      if (dob.isEmpty) {
        // ignore: avoid_print
        print('[PDF-Pwd] WARNING: DOB not set — go to Settings and enter your date of birth');
      }
      // Highest priority: user-provided last6 from Settings (no brute-force needed)
      final directLast6 = await StorageService.loadHsbcDirectLast6();
      if (directLast6 != null && directLast6.length == 6 && dob.isNotEmpty) {
        candidates.add('$dob$directLast6');
        // ignore: avoid_print
        print('[PDF-Pwd] HSBC using direct last6=$directLast6 from Settings');
      }
      // Second: try stored last6 for this card
      if (last4 != null) {
        final stored = await StorageService.loadCardLastSix(last4);
        // ignore: avoid_print
        print('[PDF-Pwd] HSBC stored last6=$stored for last4=$last4');
        if (stored != null && stored.length == 6) candidates.add('$dob$stored');
      }
      // Try all hint cards' stored last6
      for (final h in hints) {
        if (!h.bankName.toLowerCase().contains('hsbc')) continue;
        final l6 = await StorageService.loadCardLastSix(h.lastFour);
        if (l6 != null && l6.length == 6) candidates.add('$dob$l6');
      }
      // Bank-level cache: saved after any previous successful HSBC decryption (no last4 needed)
      final bankL6 = await StorageService.loadCardLastSix('HSBC');
      if (bankL6 != null && bankL6.length == 6 && dob.isNotEmpty) {
        final cand = '$dob$bankL6';
        if (!candidates.contains(cand)) {
          candidates.insert(0, cand);
          // ignore: avoid_print
          print('[PDF-Pwd] HSBC bank-level cached last6=$bankL6 → top candidate');
        }
      }
      // Brute-force the 2-digit prefix before last4 (common HSBC BIN prefixes)
      final l4s = <String>{
        if (last4 != null) last4,
        for (final h in hints)
          if (h.bankName.toLowerCase().contains('hsbc')) h.lastFour,
      };
      for (final l in l4s) {
        for (final prefix in ['95', '96', '90', '94', '91', '92', '93', '97', '98', '99',
                              '56', '55', '50', '51', '52', '53', '54', '57', '58', '59']) {
          candidates.add('$dob$prefix$l');
        }
      }
      // Last resort: scan all stored card_last6 keys (catches any prior successful decryption
      // even if the card was later removed or its last4 was forgotten)
      if (candidates.isEmpty && dob.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        for (final key in prefs.getKeys()) {
          if (!key.startsWith('card_last6_')) continue;
          final l6 = prefs.getString(key);
          if (l6 == null || l6.length != 6) continue;
          final cand = '$dob$l6';
          if (!candidates.contains(cand)) candidates.add(cand);
        }
        if (candidates.isNotEmpty) {
          // ignore: avoid_print
          print('[PDF-Pwd] HSBC last-resort: ${candidates.length} stored last6 candidate(s)');
        }
      }
    } else {
      final name   = await StorageService.loadUserFirstName();
      final prefix = name.length >= 4 ? name.substring(0, 4) : name;
      // SOUR + last4 from subject
      if (last4 != null) candidates.add('$prefix$last4');
      // SOUR + last4 from each same-bank hint
      for (final h in hints) {
        if (BankNameUtils.matches(h.bankName, bankName)) {
          candidates.add('$prefix${h.lastFour}');
        }
      }
      // HDFC: use cached last4 from a previous successful brute-force decryption
      if (b.contains('hdfc')) {
        final prefs = await SharedPreferences.getInstance();
        final cached = prefs.getString('hdfc_last4_cached');
        if (cached != null && cached.length == 4) {
          final cand = '$prefix$cached';
          if (!candidates.contains(cand)) candidates.insert(0, cand);
        }
      }
      // YES Bank: SOUR + DDMM
      if (b.contains('yes')) {
        final dob = await StorageService.loadUserDob();
        if (dob.length >= 4) candidates.add('$prefix${dob.substring(0, 4)}');
      }
    }

    return candidates;
  }

  /// After successfully decrypting an HDFC PDF via brute-force, cache the last4
  /// so future scans use it directly instead of trying 100 passwords.
  static Future<void> _cacheHdfcLast4IfNew(String bankName, String? usedPassword) async {
    if (!bankName.toLowerCase().contains('hdfc')) return;
    if (usedPassword == null || usedPassword.length < 5) return;
    final name = await StorageService.loadUserFirstName();
    final pfx  = name.length >= 4 ? name.substring(0, 4) : name;
    if (!usedPassword.startsWith(pfx)) return;
    final last4 = usedPassword.substring(pfx.length);
    if (!RegExp(r'^\d{4}$').hasMatch(last4)) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('hdfc_last4_cached', last4);
    // ignore: avoid_print
    print('[PDF-Pwd] HDFC cached last4=$last4');
  }

  /// After successfully decrypting an HSBC PDF, save the last6 so future syncs
  /// don't need to brute-force again.
  static Future<void> _cacheHsbcLast6IfNew(
      String bankName, String? last4, String? usedPassword) async {
    if (!bankName.toLowerCase().contains('hsbc')) return;
    if (usedPassword == null) return;
    final dob = await StorageService.loadUserDob();
    if (dob.isEmpty || !usedPassword.startsWith(dob)) return;
    final suffix = usedPassword.substring(dob.length);
    if (suffix.length != 6) return;
    // Bank-level key: retrievable even when last4 is unknown (avoids CANDIDATES:0 on next scan)
    await StorageService.saveCardLastSix('HSBC', suffix);
    if (last4 != null) await StorageService.saveCardLastSix(last4, suffix);
  }

  static Future<String?> _extractLastFourFromStatementPdf({
    required Map<String, dynamic> msg,
    required String bankName,
    required String token,
    required String? currentLastFour,
    required List<CardLastFourHint> cardLastFourHints,
    required String? Function(String text) parseLastFour,
  }) async {
    final msgPayload = msg['payload'] as Map<String, dynamic>? ?? {};
    for (final part in StatementPdfService.findParts(msgPayload)) {
      (part as Map<String, dynamic>)['messageId'] = msg['id'];
    }
    final tries = _pdfPasswordLast4Tries(bankName, currentLastFour, cardLastFourHints);
    final passwords = tries.isEmpty ? <String?>[null] : <String?>[...tries, null];
    for (final l4 in passwords) {
      try {
        final found = await StatementPdfService.extractLastFour(
          messagePayload: msgPayload,
          bankName: bankName,
          cardLast4: l4,
          accessToken: token,
          userId: 'me',
          parseLastFour: parseLastFour,
        ).timeout(const Duration(seconds: 14));
        final n = _normalizeLastFour(found);
        if (n != null) return n;
      } catch (_) {}
    }
    return null;
  }

  static final _lastFourRe = RegExp(
    r'(?:ending|xxxx|card\s+no|credit\s+card\s+no)[\s:\-]*(?:xx+)?(\d{4})',
    caseSensitive: false,
  );

  static const _monthNames = [
    '', 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  /// Builds a human-readable statement filename/label.
  /// e.g. "HDFC_Bank_Statement_Dec_2025.pdf" / "HSBC_Statement_Feb_2026.pdf"
  static String _stmtFilename(String safeBank, int? month, int? year, String ext) {
    final mo  = (month != null && month >= 1 && month <= 12) ? _monthNames[month] : '';
    final yr  = year?.toString() ?? '';
    final mid = [if (mo.isNotEmpty) mo, if (yr.isNotEmpty) yr].join('_');
    return mid.isEmpty
        ? '${safeBank}_Statement.$ext'
        : '${safeBank}_Statement_$mid.$ext';
  }

  static String _stmtDisplayName(String bankName, int? month, int? year) {
    final mo = (month != null && month >= 1 && month <= 12) ? _monthNames[month] : '';
    final yr = year?.toString() ?? '';
    return [bankName, 'Statement', if (mo.isNotEmpty) mo, if (yr.isNotEmpty) yr].join(' ');
  }

  static const _monthMap = {
    'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
    'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
    'january': 1, 'february': 2, 'march': 3, 'april': 4, 'june': 6,
    'july': 7, 'august': 8, 'september': 9, 'october': 10,
    'november': 11, 'december': 12,
  };

  // -- Credit-card email classifier (3-stage: hard-reject → score → Gemini) ----

  static const _debitSignals = [
    r'\bdebit\s+card\b',
    r'\bsavings\s+account\b',
    r'\bcurrent\s+account\b',
    r'\baccount\s+statement\b',   // IndusInd / bank sends savings account statements
    r'\bupi\s*(transaction|ref|id|:)\b',
    r'\bimps\b',
    r'\bneft\b',
    r'\brtgs\b',
    r'\baccount\s+balance\b',
    r'\bfund\s+transfer\b',
    r'\bsalary\s+credit\b',
  ];

  static const _creditSignals = [
    r'\bcredit\s+card\b',
    r'\bminimum\s+(payment\s+)?due\b',
    r'\b(total\s+)?(amount\s+)?due\b',
    r'\bcredit\s+limit\b',
    r'\bstatement\s+period\b',
    r'\bprevious\s+balance\b',
    r'\bclosing\s+balance\b',
    r'\bfinance\s+charg',
    r'\bbilling\s+cycle\b',
    r'\bending\s+(in\s+|xx)?\d{4}\b',
    r'\bpayment\s+due\s+date\b',
    r'\bnew\s+charges\b',
  ];

  static const _issuerNames = [
    'hdfc', 'axis', 'citi', 'hsbc', 'icici', 'kotak',
    'amex', 'indusind', 'idfc', 'rbl', 'yes bank',
    'standard chartered', 'paytm', 'sbi card',
  ];

  /// Spend / OTP / txn alerts — not monthly statements (often matched via subject:ending ⊂ "spending").
  static final _txnAlertPatterns = [
    RegExp(r'\bspent\s+on\b', caseSensitive: false),
    RegExp(r'\bhas\s+been\s+used\b', caseSensitive: false),
    RegExp(r'\bdebit\s+alert\b', caseSensitive: false),
    RegExp(r'\btransaction\s+alert\b', caseSensitive: false),
    RegExp(r'\bcard\s+used\b', caseSensitive: false),
    RegExp(r'\bpurchase\s+(?:at|on)\b', caseSensitive: false),
    RegExp(r'\bauthentication\s+otp\b', caseSensitive: false),
    RegExp(r'\bone\s*time\s+password\b', caseSensitive: false),
    RegExp(r'\bdeclined\s+transaction\b', caseSensitive: false),
  ];

  /// Returns true when the sender is a known, dedicated credit-card-statement address.
  /// These senders are authoritative — their emails are always CC statements and should
  /// bypass the body-level debit-signal classifier (HDFC footers trigger false rejects).
  static bool _isConfirmedCCSender(String from) {
    final f = from.toLowerCase();
    return f.contains('emailstatements.cards@hdfcbank') ||
        f.contains('cards@hdfcbank') ||
        f.contains('hsbc.co.in') ||        // covers statements@, communications@, mail@, creditcardstatement@
        f.contains('hsbc.com') ||
        f.contains('statements@hsbc') ||
        f.contains('creditcardstatement.hsbc') ||
        f.contains('statements@axisbank') ||
        f.contains('cc.statements@axisbank') ||
        f.contains('noreply@yesbank.in');
  }

  static bool _isHdfcNonCreditCardEmail(String from, String subject) {
    final f = from.toLowerCase();
    final s = subject.toLowerCase();
    if (!f.contains('hdfc')) return false;
    // Confirmed CC statement senders — never reject
    if (f.contains('emailstatements.cards') || f.contains('cards@hdfcbank')) {
      return false;
    }
    // Subject says "credit card" — keep it regardless of sender
    if (s.contains('credit card') || s.contains('cc statement') || s.contains('e-statement') ||
        s.contains('bill') || s.contains('invoice')) return false;
    // Definitely savings/account emails
    if (s.contains('account statement') ||
        s.contains('savings account') ||
        s.contains('current account') ||
        s.contains('saving account')) {
      return true;
    }
    // alerts@hdfcbank sends both CC payment reminders AND savings alerts.
    // Only reject if it's clearly NOT a CC context (no billing keywords).
    if (f.contains('alerts@hdfcbank')) {
      final hasCcBillingHint = s.contains('payment') || s.contains('due') ||
          s.contains('statement') || s.contains('outstanding') ||
          s.contains('bill') || s.contains('reward');
      if (!hasCcBillingHint) return true; // OTP, promo, net-banking — not CC
    }
    return false;
  }

  // Detects HSBC password-instruction emails that contain a template example
  // card number in the body (e.g. "5120 0000 0000 4200"). These are NOT
  // statement emails and must be skipped to avoid false card-number extraction.
  static bool _isHsbcPasswordGuideEmail(String text) {
    final lo = text.toLowerCase();
    if (lo.contains('primary credit card number is')) return true;
    if (lo.contains('for example') && lo.contains('birth date') && lo.contains('password')) return true;
    if (lo.contains('password is ') && lo.contains('0000')) return true;
    return false;
  }

  static bool _isCardMarketingEmail(String subjectLc) {
    // Never a statement
    if (subjectLc.contains('activate your new')) return true;
    if (subjectLc.contains('pre-approved') || subjectLc.contains('pre approved')) return true;
    if (subjectLc.contains('activate') && subjectLc.contains('credit card') &&
        !subjectLc.contains('statement')) return true;
    if (subjectLc.contains('lifetime free') && subjectLc.contains('credit card')) return true;
    if (subjectLc.contains('free biz grow')) return true;

    // Offer / promo subjects — never billing statements
    final _promoTerms = [
      'offer extended', 'exclusive offer', 'special offer', 'limited offer',
      'processing fee', 'emi booking', 'emi offer', 'no-cost emi', 'zero processing',
      'cashback offer', 'earn cashback', 'extra cashback',
      'reward points waiting', 'redeem your', 'bonus points',
      'lounge access', 'airport lounge',
      'upgrade your card', 'card upgrade',
      'apply now', 'card is ready', 'card delivered',
      'offer has arrived', 'zero fees', 'voucher',
      'discount on', 'flat off', 'flat discount',
      'spend and win', 'save more', 'enjoy benefits',
      'exclusive deal', 'sale is live', 'festive offer',
      'welcome benefit', 'welcome bonus',
    ];
    if (_promoTerms.any((t) => subjectLc.contains(t)) &&
        !subjectLc.contains('statement') &&
        !subjectLc.contains('payment due') &&
        !subjectLc.contains('amount due')) return true;

    // Generic "credit card" + promo verbs without billing keywords
    if (subjectLc.contains('credit card') &&
        (subjectLc.contains(' offer') || subjectLc.contains('emi') ||
         subjectLc.contains('reward') || subjectLc.contains('benefit') ||
         subjectLc.contains('milestone') || subjectLc.contains('gift')) &&
        !subjectLc.contains('statement') &&
        !subjectLc.contains('payment due') &&
        !subjectLc.contains('amount due')) return true;

    return false;
  }

  static bool _isSpendOrTxnAlert(String subject, String combinedLower) {
    final sub = subject.toLowerCase();
    if (_txnAlertPatterns.any((p) => p.hasMatch(sub))) return true;
    return _txnAlertPatterns.any((p) => p.hasMatch(combinedLower));
  }

  static bool _subjectLooksLikeStatement(String subjectLc) {
    if (RegExp(r'\b(?:e-?)?statement\b').hasMatch(subjectLc)) return true;
    if (subjectLc.contains('statement online')) return true;
    if (subjectLc.contains('payment due') || subjectLc.contains('amount due')) return true;
    if (subjectLc.contains('credit card statement')) return true;
    return false;
  }

  static bool _isStatementReadyNotificationOnly(String subjectLc) {
    return (subjectLc.contains('statement ready') ||
            subjectLc.contains('ready notification') ||
            subjectLc.contains('view your e-statement') ||
            subjectLc.contains('download your statement')) &&
        !RegExp(r'\b(?:e-?)?statement\s+for\b').hasMatch(subjectLc);
  }

  static bool _hasBillingData({
    double? totalDue,
    double? minimumDue,
    DateTime? dueDate,
  }) =>
      totalDue != null || minimumDue != null || dueDate != null;

  static int _statementEmailRank({
    required String subjectLc,
    double? totalDue,
    String? lastFour,
    DateTime? dueDate,
    double? minimumDue,
    DateTime? emailDate,
  }) {
    var rank = BankNameUtils.statementScore(
      totalDue: totalDue,
      lastFour: lastFour,
      dueDate: dueDate,
      minimumDue: minimumDue,
    );
    if (_subjectLooksLikeStatement(subjectLc)) rank += 25;
    if (_isSpendOrTxnAlert(subjectLc, subjectLc)) rank -= 100;
    if (_isStatementReadyNotificationOnly(subjectLc)) rank -= 15;

    // Recency bonus: boost emails from the current year so they win over prior-year
    // duplicates. Uses DateTime.now().year so it stays correct every year without edits.
    if (emailDate != null) {
      final currentYear = DateTime.now().year;
      if (emailDate.year >= currentYear) {
        rank += 50;
        // Extra bonus for very-recent emails within the last ~90 days
        if (DateTime.now().difference(emailDate).inDays <= 90) rank += 20;
      }
    }
    return rank;
  }

  /// Returns true only when the combined subject+body text looks like a genuine
  /// credit card statement (not a savings/salary/UPI/debit email).
  static bool _isCreditCardStatement(String combinedLower) {
    // Stage 1: Hard reject — 2+ debit/account signals → definitely not a CC statement.
    int debitHits = 0;
    for (final pattern in _debitSignals) {
      if (RegExp(pattern).hasMatch(combinedLower)) {
        debitHits++;
        if (debitHits >= 2) return false;
      }
    }

    // Stage 2: Score credit signals (+2 each).
    double score = 0;
    for (final pattern in _creditSignals) {
      if (RegExp(pattern).hasMatch(combinedLower)) score += 2;
    }
    // +1 bonus for issuer name presence.
    if (_issuerNames.any((n) => combinedLower.contains(n))) score += 1;

    // Stage 3: Threshold — statement/ending subjects (Gmail query) use a lighter bar.
    if (combinedLower.contains('statement') || combinedLower.contains('ending')) {
      return score >= 2;
    }
    return score >= 3;
  }

  // -- Statement fetching -------------------------------------------------------

  static const _bankEnsureQueries = <String, String>{
    'HDFC Bank':
        'from:(emailstatements.cards@hdfcbank.net OR hdfcbank.net OR hdfcbank.com OR hdfcbank.co.in) '
        '(subject:statement OR subject:millennia OR subject:regalia OR subject:"credit card" OR subject:bill OR subject:invoice) '
        'newer_than:6m',
    'HSBC':
        'from:(hsbc.co.in OR hsbc.com OR mail.hsbc.co.in OR creditcardstatement.hsbc.co.in OR communications.hsbc.co.in) '
        '(subject:"credit card" OR subject:statement OR subject:bill OR subject:invoice OR subject:HSBC) newer_than:6m',
    'Axis Bank':
        'from:(axisbank.com OR cc.statements@axisbank.com OR statements@axisbank.com) '
        '(subject:statement OR subject:"statement online" OR subject:"credit card" OR subject:bill) newer_than:6m',
    'ICICI Bank': 'from:icicibank.com (subject:statement OR subject:bill) newer_than:6m',
    'Yes Bank': 'from:yesbank.in (subject:statement OR subject:bill) newer_than:6m',
    'SBI': 'from:sbicard.com (subject:statement OR subject:bill) newer_than:6m',
    'Kotak Mahindra': 'from:kotak.com (subject:statement OR subject:bill) newer_than:6m',
    'IDFC First': 'from:idfcfirstbank.com (subject:statement OR subject:bill) newer_than:6m',
  };

  static Future<({
    List<StatementInfo> statements,
    List<StatementInfo> gmailTabHits,
  })> _fetchStatementsWithToken({
    required String token,
    void Function(String)? onProgress,
    int maxResults = 40,
    List<String> ensureBanks = const [],
    List<CardLastFourHint> cardLastFourHints = const [],
    String scannedFrom = '',
    bool fastSync = true,
    List<String> extraTokens = const [], // other linked account tokens for cross-inbox ensure
    Set<String> seenMessageIds = const {}, // skip already-parsed emails (dedup across syncs)
  }) async {
    final results = <StatementInfo>[];
    final gmailHits = <StatementInfo>[];
    final bankIdx = <String, int>{};
    final gmailHitIdx = <String, int>{};
    var geminiBillingCalls = 0;
    var lastFourGeminiCalls = 0;
    var txnExtractionCount = 0;
    var pdfLast4Attempts = 0;
    var _hsbcRefetchDone = false; // limit individual re-fetch to one HSBC email per scan
    // Was previously bank-only, which caused all cards from the same bank
    // (e.g. HDFC Millennia + HDFC Regalia + HDFC Infinia) to be swallowed after
    // the first successful PDF decrypt. Now keyed by "bank|lastFour" so each
    // distinct card is resolved independently. Cards with unknown lastFour use
    // "bank|" and only lock out other unknown-lastFour emails from the same bank.
    final _bankFullyResolved = <String>{}; // "bank|last4" combos with complete PDF data
    const maxBillingGeminiCalls = 20; // bumped from 8 — user may have 15+ cards
    const maxLastFourGeminiCalls = 12;
    final maxPdfLast4Attempts = cardLastFourHints.isEmpty ? 3 : 6;
    // Shared validation cutoff — any dueDate older than this is a historical reference
    final _validationCutoff = DateTime.now().subtract(const Duration(days: 180));

    // FROM known credit-card sender domains + subject must mention statement/card/billing.
    // Broad subject filter so banks like Axis ("ending XX53" subject) and HDFC
    // ("Statement Ready" / "Account Summary") are not missed.
    const query =
        '(from:hdfcbank.net OR from:hdfcbank.com OR from:hdfcbank.co.in OR '
        'from:axisbank.com OR from:axisbank.in OR from:cc.statements@axisbank.com OR '
        'from:icicibank.com OR from:sbicard.com OR from:kotak.com OR '
        'from:indusind.com OR from:idfcfirstbank.com OR from:info.aubank.in OR '
        'from:hsbc.co.in OR from:hsbc.com OR from:mail.hsbc.co.in OR '
        'from:creditcardstatement.hsbc.co.in OR '
        'from:communications.hsbc.co.in OR from:hsbcnet.com OR '
        'from:sc.com OR from:yesbank.in OR from:noreply@yesbank.in OR '
        'from:getonecard.app OR from:rbl.co.in OR from:federalbank.co.in OR '
        'from:amexemail.com OR from:americanexpress.com OR '
        'from:citibank.com OR from:citi.com OR from:online.citibankindia.com OR '
        'from:alerts.paytmbank.com OR from:paytmbank.com OR from:noreply@paytm.com OR '
        'from:emailstatements.cards@hdfcbank.net OR from:statements@hsbc.co.in OR '
        'from:statements@axisbank.com) '
        '(subject:statement OR subject:"statement online" OR subject:"card ending" '
        'OR subject:"ending in" OR subject:"ending with" '
        'OR subject:"e-statement" OR subject:e-statement '
        'OR subject:"payment due" OR subject:"amount due" OR subject:bill OR subject:invoice '
        'OR subject:"account summary" OR subject:"credit card") '
        '-subject:spent -subject:debited -subject:"has been used" -subject:"have used" -subject:"card used" '
        'newer_than:6m';

    var listRes = await http.get(
      Uri.parse(
        'https://gmail.googleapis.com/gmail/v1/users/me/messages'
        '?q=${Uri.encodeComponent(query)}&maxResults=$maxResults',
      ),
      headers: {'Authorization': 'Bearer $token'},
    );
    // ignore: avoid_print
    print('[Gmail] scanning=$scannedFrom status=${listRes.statusCode}');

    // 401 → token expired. Try to refresh for the SPECIFIC scanned account.
    // Do NOT fall back to _currentUser (primary) — that would scan the wrong inbox.
    if (listRes.statusCode == 401 || listRes.statusCode == 403) {
      _invalidateToken(scannedFrom.isNotEmpty ? scannedFrom : (_currentUser?.email ?? ''));
      // ignore: avoid_print
      print('[Gmail] Token expired for $scannedFrom — trying refresh...');
      final freshToken = scannedFrom.isNotEmpty
          ? await getAccessTokenForEmail(scannedFrom)
          : await _getAccessToken();
      if (freshToken != null && freshToken != token) {
        token = freshToken;
        listRes = await http.get(
          Uri.parse(
            'https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent(query)}&maxResults=$maxResults',
          ),
          headers: {'Authorization': 'Bearer $freshToken'},
        );
        // ignore: avoid_print
        print('[Gmail] Retry scanning=$scannedFrom status=${listRes.statusCode}');
      }
      if (listRes.statusCode == 401 || listRes.statusCode == 403) {
        // ignore: avoid_print
        print('[Gmail] Token expired for $scannedFrom — reconnect needed, skipping this inbox');
        onProgress?.call('$scannedFrom: session expired — tap the mail icon to reconnect');
        return (statements: results, gmailTabHits: gmailHits);
      }
    }
    if (listRes.statusCode != 200) {
      // ignore: avoid_print
      print('[Gmail] Error scanning=$scannedFrom status=${listRes.statusCode}: ${listRes.body.substring(0, listRes.body.length.clamp(0, 200))}');
      return (statements: results, gmailTabHits: gmailHits);
    }

    final messages = (jsonDecode(listRes.body)['messages'] as List?) ?? [];
    // ignore: avoid_print
    print('[Gmail] scanning=$scannedFrom found ${messages.length} emails matching query');
    onProgress?.call('Found ${messages.length} statement email(s). Reading bodies...');

    final allFull = await _fetchMetadataBatch(
      messageIds: messages,
      token: token,
      headers: ['subject', 'from'],
      fullFormat: true,
      batchSize: 10,
    );

    for (final msg in allFull) {
      if (_stopRequested) break;
      final msgId = msg['id'] as String? ?? '';
      if (seenMessageIds.contains(msgId)) {
        // ignore: avoid_print
        print('[StmtScan] SKIP_SEEN msgId=$msgId (already has rewardPoints)');
        continue; // already parsed in a previous sync
      }
      final headers = (msg['payload']?['headers'] as List?) ?? [];
      String subject = '', from = '';
      for (final h in headers) {
        if (h['name'] == 'Subject') subject = h['value'] ?? '';
        if (h['name'] == 'From') from = h['value'] ?? '';
      }
      // Quick bank identification so we can skip older emails for fully-resolved cards.
      // Uses bank+lastFour composite key (falls back to bank-only when last4
      // unknown) so multiple cards from the same bank (e.g. HDFC Millennia +
      // HDFC Regalia + HDFC Infinia) are captured independently.
      final _earlyBank = BankNameUtils.canonical(_bankFromSender(from) ?? '');
      final _earlyLast4 = _earlyBank.isEmpty ? null : _extractLastFourForBank(subject, _earlyBank, from, subject);
      final _earlyKey = '$_earlyBank|${_earlyLast4 ?? ""}';
      if (_earlyBank.isNotEmpty && _earlyLast4 != null && _bankFullyResolved.contains(_earlyKey)) {
        // ignore: avoid_print
        print('[StmtScan] SKIP_RESOLVED key=$_earlyKey (PDF already decrypted this scan)');
        continue;
      }
      final epochMs = int.tryParse(msg['internalDate']?.toString() ?? '') ?? 0;
      final emailDate = epochMs > 0 ? DateTime.fromMillisecondsSinceEpoch(epochMs) : null;
      final _twelveMonthsAgo = DateTime.now().subtract(const Duration(days: 365));

      // Hard cutoff: reject emails older than 12 months — prevents stale old statements
      if (emailDate != null && emailDate.isBefore(_twelveMonthsAgo)) {
        // ignore: avoid_print
        print('[StmtScan] REJECTED older_than_12m date=${emailDate.toIso8601String().substring(0,10)} subject="$subject"');
        continue;
      }

      // Strict: only accept emails from a verified bank sender domain.
      String? bankName = _bankFromSender(from);
      if (bankName == null) {
        // ignore: avoid_print
        print('[StmtScan] SKIPPED no_bank_sender from="$from" subject="$subject"');
        continue;
      }
      bankName = BankNameUtils.canonical(bankName);
      if (_skipBankForGmailSync(bankName)) continue;
      if (bankName == 'SBI' && subject.toLowerCase().contains('paytm')) bankName = 'Paytm';

      // ignore: avoid_print
      print('[StmtScan] PROCESSING date=${emailDate?.toIso8601String().substring(0,10) ?? 'unknown'} bank=$bankName subject="$subject"');

      final subjectLc = subject.toLowerCase();
      // Bank account statements (CASA) — save PDF to vault but don't process as credit card
      if (subjectLc.contains('account statement') && !subjectLc.contains('credit card')) {
        // ignore: avoid_print
        print('[StmtScan] BANK_STMT saving to vault bank=$bankName');
        await _saveAccountStatementToVault(token, msg, bankName, emailDate);
        continue;
      }
      if (subjectLc.contains('your account') && subjectLc.contains('for the month') && !subjectLc.contains('card')) {
        await _saveAccountStatementToVault(token, msg, bankName, emailDate);
        continue;
      }
      if (_isSpendOrTxnAlert(subject, subjectLc)) {
        // ignore: avoid_print
        print('[StmtScan] SKIPPED txn_alert bank=$bankName subject="$subject"');
        continue;
      }
      if (_isCardMarketingEmail(subjectLc)) continue;
      if (_isHdfcNonCreditCardEmail(from, subject)) continue;

      // Body-level check: confirm it's a credit card statement before any further processing.
      // Runs after body is read, before the expensive Gemini call.
      // Catches emails where "credit card" is only in the body (e.g. Vistara, HSBC), not subject.

      final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
      final bodyText = _stripHtml(rawBody);
      final combined = '$subject\n$bodyText';

      // DEBUG: snippet saved later (only for non-notification emails that enter results)

      // 3-stage classifier: hard-reject debit → score credit signals → threshold gate.
      // Only emails that pass reach the expensive Gemini call below.
      // Bypass for authoritative CC-statement senders: domain already vetted, no need to
      // classify body (HDFC/HSBC emails contain "savings account" + "neft" in footers → false reject).
      // Also bypass when the subject itself unambiguously names a CC statement.
      final subjectIsCC = subjectLc.contains('credit card') && subjectLc.contains('statement');
      if (!_isConfirmedCCSender(from) && !subjectIsCC && !_isCreditCardStatement(combined.toLowerCase())) continue;

      // ── Stage 1: Subject last-4 (authoritative for card identity) ────────────
      String? lastFour = _extractLastFourForBank(subject, bankName, from, subject);

      // For PDF password: use last4 from subject; for HSBC also check email body
      // (HSBC statement emails include masked card number in body HTML e.g. "48XX XXXX XXXX 6650").
      String? last4ForPdf = lastFour;
      if (last4ForPdf == null && bankName.toLowerCase().contains('hsbc')) {
        final bodyLast4 = _extractLastFour(combined, bankName: bankName);
        if (bodyLast4 != null) {
          last4ForPdf = bodyLast4;
          // ignore: avoid_print
          print('[PDF-Pwd] HSBC found last4=$last4ForPdf from email body');
        }
      }
      if (last4ForPdf == null && bankName.toLowerCase().contains('hsbc')) {
        // Fall back to stored HSBC cards
        final storedCards = await StorageService.loadCards();
        if (storedCards.isNotEmpty) {
          final hsbcCard = storedCards.firstWhere(
            (c) => c.bankName.toLowerCase().contains('hsbc') &&
                   c.lastFour != null && c.lastFour!.length == 4,
            orElse: () => storedCards.firstWhere(
              (c) => c.bankName.toLowerCase().contains('hsbc'),
              orElse: () => storedCards.first,
            ),
          );
          if (hsbcCard.bankName.toLowerCase().contains('hsbc') &&
              hsbcCard.lastFour != null && hsbcCard.lastFour!.length == 4) {
            last4ForPdf = hsbcCard.lastFour;
          }
        }
      }

      // ── Stage 1.5: Gemini fast-pass on body (runs BEFORE PDF — ~2s vs 10-30s) ──
      // Gemini reads the email HTML directly — same approach as Google Gemini app.
      // We skip the expensive PDF download when Gemini already provides complete data.
      Map<String, dynamic>? ai;
      double? totalDue;
      double? minimumDue;
      DateTime? dueDate;
      DateTime? statementDate;
      DateTime? statementPeriodFrom;
      DateTime? statementPeriodTo;
      double? creditLimit;
      int? billingMonth;
      int? billingYear;
      int? rewardPoints;
      String? pdfLocalPath;

      if (geminiBillingCalls < maxBillingGeminiCalls) {
        geminiBillingCalls++;
        try {
          ai = await _geminiParseStatement(combined).timeout(const Duration(seconds: 8));
          if (ai?['is_legitimate_statement'] == false) continue;
          // Save Gemini raw response for debugging (overwrite per bank per sync)
          await StorageService.saveDebugEmailSnippet('${bankName}_Gemini',
            '==Gemini $bankName==\n${ai.toString().substring(0, ai.toString().length.clamp(0, 600))}');
        } catch (_) { ai = null; }
      }
      totalDue     = (ai?['new_balance']   as num?)?.toDouble();
      minimumDue   = (ai?['minimum_due']   as num?)?.toDouble();
      rewardPoints = (ai?['reward_points'] as num?)?.toInt();
      if (ai?['payment_due_date'] is String) {
        dueDate = _parseFlexDate(ai!['payment_due_date'] as String);
      }
      if (ai?['statement_date'] is String) {
        statementDate = _parseFlexDate(ai!['statement_date'] as String);
      }
      if (ai?['credit_limit'] != null) creditLimit = (ai!['credit_limit'] as num).toDouble();
      // card_last_four from Gemini body: used for card identity and PDF password brute-force
      if (lastFour == null && ai?['card_last_four'] is String) {
        final raw = (ai!['card_last_four'] as String).replaceAll(RegExp(r'\D'), '');
        if (raw.length == 4) {
          lastFour = raw;
          last4ForPdf ??= raw; // feed into HSBC brute-force candidates (built at line 2590)
        }
      }

      // ── Stage 2: PDF enrichment — skipped when Gemini already has billing data ──
      final msgPayload2 = msg['payload'] as Map<String, dynamic>? ?? {};
      for (final part in StatementPdfService.findParts(msgPayload2)) {
        (part as Map<String, dynamic>)['messageId'] = msg['id'];
      }
      final pdfCandidates = await _buildPdfPasswordCandidates(bankName, last4ForPdf, cardLastFourHints);

      // HDFC filename brute-force: "0036XXXXXXXXXX52_04-12-2025_1.pdf" exposes last 2
      // card digits. Subject never contains last4, so we brute-force the preceding 2
      // digits (100 attempts: SOUR0052 → SOUR9952) to recover the full password.
      if (bankName.toLowerCase().contains('hdfc')) {
        final pdfFnames = StatementPdfService.findParts(msgPayload2)
            .map((p) => (p['filename'] as String?) ?? '')
            .where((f) => f.toLowerCase().endsWith('.pdf'));
        for (final fname in pdfFnames) {
          final m = RegExp(r'[xX]{4,}(\d{2,4})[_\.]', caseSensitive: false).firstMatch(fname);
          if (m == null) continue;
          final suffix = m.group(1)!;
          final name = await StorageService.loadUserFirstName();
          final pfx  = name.length >= 4 ? name.substring(0, 4) : name;
          if (suffix.length == 4) {
            final cand = '$pfx$suffix';
            if (!pdfCandidates.contains(cand)) pdfCandidates.insert(0, cand);
          } else if (suffix.length == 2) {
            for (int i = 0; i <= 99; i++) {
              final cand = '$pfx${i.toString().padLeft(2, '0')}$suffix';
              if (!pdfCandidates.contains(cand)) pdfCandidates.add(cand);
            }
          }
          break;
        }
      }

      // Download ALL PDFs — HSBC attaches T&C first, then actual statement.
      // Skip download only when Gemini found ALL fields including reward points.
      // If reward points are missing (e.g. HSBC cashback only in PDF), still download.
      // Notification-only emails ("Statement Ready Notification") never have attachments —
      // skip entirely so they can't overwrite the real statement's PDF snippet.
      final _notifOnly = _isStatementReadyNotificationOnly(subjectLc);
      List<List<int>> allPdfBytes;
      final geminiComplete = totalDue != null && dueDate != null && lastFour != null && rewardPoints != null;
      if (geminiComplete || _notifOnly) {
        allPdfBytes = [];
      } else {
        try {
          allPdfBytes = await StatementPdfService.downloadAllPdfBytes(
            messagePayload: msgPayload2, accessToken: token, userId: 'me',
          ).timeout(const Duration(seconds: 30), onTimeout: () => []);
        } catch (_) { allPdfBytes = []; }

        // Batch fetch can return a truncated payload (text parts only) for large emails.
        // Re-fetch individually ONLY for the most recent HSBC email (one attempt per scan).
        if (allPdfBytes.isEmpty && !_notifOnly &&
            bankName.toLowerCase().contains('hsbc') &&
            !_hsbcRefetchDone) {
          _hsbcRefetchDone = true;
          try {
            final msgId = msg['id'] as String? ?? '';
            if (msgId.isNotEmpty) {
              // ignore: avoid_print
              print('[PDF] HSBC: batch payload truncated — re-fetching $msgId individually');
              final fullRes = await http.get(
                Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId?format=full'),
                headers: {'Authorization': 'Bearer $token'},
              ).timeout(const Duration(seconds: 20), onTimeout: () => http.Response('{}', 408));
              if (fullRes.statusCode == 200) {
                final fullMsg = jsonDecode(fullRes.body) as Map<String, dynamic>;
                final fullPayload = fullMsg['payload'] as Map<String, dynamic>? ?? {};
                for (final part in StatementPdfService.findParts(fullPayload)) {
                  (part as Map<String, dynamic>)['messageId'] = msgId;
                }
                allPdfBytes = await StatementPdfService.downloadAllPdfBytes(
                  messagePayload: fullPayload, accessToken: token, userId: 'me',
                ).timeout(const Duration(seconds: 25), onTimeout: () => []);
                // ignore: avoid_print
                print('[PDF] HSBC: re-fetch found ${allPdfBytes.length} PDF(s)');
              }
            }
          } catch (e) {
            // ignore: avoid_print
            print('[PDF] HSBC: re-fetch failed: $e');
          }
        }
      }

      Map<String, dynamic>? pdfData;
      String? _lastDecryptedText;
      String? _lastUsedPassword;
      final _failedPdfIndices   = <int>[];     // PDFs that failed to decrypt
      final _pdfDiscoveredLast4s = <String>{}; // card last4s found in any decrypted PDF (even T&C)
      for (int _pi = 0; _pi < allPdfBytes.length; _pi++) {
        // Use tryDecryptFull to get both text and decrypted bytes in one pass.
        // Decrypted bytes are forwarded to Document AI when configured.
        final pdfResult = await StatementPdfService.tryDecryptFull(allPdfBytes[_pi], pdfCandidates);
        if (pdfResult == null) { _failedPdfIndices.add(_pi); continue; }

        // Gate: skip T&C / welcome PDFs — they have no billing keywords.
        // Banks like HSBC attach T&C as pdf#1 and the actual statement as pdf#2.
        if (!StatementPdfService.looksLikeStatementPdf(pdfResult.text)) {
          // ignore: avoid_print
          print('[PDF] $bankName: pdf#${_pi+1} SKIPPED — not a statement (T&C or cover letter)');
          // Even though not a billing statement, extract any card number — used to build
          // password candidates in the multi-pass retry below (HSBC T&C PDFs are personalised
          // and contain the masked card number even though they have no billing data).
          final tcLast4 = _extractLastFour(pdfResult.text, bankName: bankName);
          if (tcLast4 != null) {
            _pdfDiscoveredLast4s.add(tcLast4);
            // ignore: avoid_print
            print('[PDF] $bankName: found last4=$tcLast4 in T&C pdf#${_pi+1} — queued for retry');
          }
          _lastDecryptedText ??= pdfResult.text; // keep as last resort only
          continue;
        }

        // Save decrypted PDF text — key matches '$bank PDF' pattern the Gmail tab UI expects
        await StorageService.saveDebugEmailSnippet(
          '$bankName PDF',
          '==PDF $bankName pw=${pdfResult.usedPassword ?? "none"}==\n${pdfResult.text.substring(0, pdfResult.text.length.clamp(0, 4000))}',
        );
        _lastDecryptedText = pdfResult.text;
        _lastUsedPassword  = pdfResult.usedPassword;

        // Document AI: attempt cloud structured extraction using the decrypted PDF.
        // Runs only for credit card statements (this loop is CC-only). Only the
        // FIRST statement PDF per email is processed — once we break below we stop.
        Map<String, dynamic>? docAiResult;
        if (DocumentAiService.isConfigured) {
          try {
            docAiResult = await DocumentAiService.processStatement(
              pdfBytes: pdfResult.decryptedBytes,
              accessToken: token,
            ).timeout(const Duration(seconds: 20));
          } catch (e) {
            // ignore: avoid_print
            print('[DocAI] $bankName: failed, falling back to regex: $e');
          }
        }

        // Regex extraction — always runs; fills any gaps Document AI misses.
        final extracted = StatementPdfService.extractAllStatementData(pdfResult.text, bankName);

        // Merge: Document AI wins on core billing fields where it has normalised
        // values; regex covers anything Document AI didn't return.
        if (docAiResult != null) {
          if (docAiResult['totalDue']    != null) extracted['totalDue']    = docAiResult['totalDue'];
          if (docAiResult['minimumDue']  != null) extracted['minimumDue']  = docAiResult['minimumDue'];
          if (docAiResult['dueDate']     != null) extracted['dueDate']     = docAiResult['dueDate'];
          if (docAiResult['statementDate'] != null) extracted['statementDate'] = docAiResult['statementDate'];
          if (docAiResult['creditLimit'] != null) extracted['creditLimit'] = docAiResult['creditLimit'];
          // Only overwrite lastFour from DocAI if regex couldn't find one
          if (docAiResult['lastFour']    != null && extracted['lastFour'] == null) {
            extracted['lastFour'] = docAiResult['lastFour'];
          }
          if (docAiResult['billingMonth'] != null) extracted.putIfAbsent('billingMonth', () => docAiResult!['billingMonth']);
          if (docAiResult['billingYear']  != null) extracted.putIfAbsent('billingYear',  () => docAiResult!['billingYear']);
        }
        final hasBillingData = extracted['totalDue'] != null ||
            extracted['minimumDue'] != null ||
            extracted['dueDate'] != null ||
            extracted['lastFour'] != null;
        if (hasBillingData) {
          // Score this PDF — prefer one with more specific fields.
          // If score is weak and more PDFs remain, keep checking (HSBC general-info
          // PDFs pass looksLikeStatementPdf but yield only a single generic field).
          int _pdfScore = 0;
          if (extracted['totalDue']    != null) _pdfScore += 3;
          if (extracted['dueDate']     != null) _pdfScore += 3;
          if (extracted['lastFour']    != null) _pdfScore += 2;
          if (extracted['minimumDue']  != null) _pdfScore += 1;
          if (extracted['billingMonth']!= null) _pdfScore += 1;
          final _moreRemain = _pi < allPdfBytes.length - 1;
          // Always keep the highest-score PDF seen so far as the candidate
          if (pdfData == null || _pdfScore > ((pdfData!['_score'] as int?) ?? -1)) {
            pdfData = {...extracted, '_score': _pdfScore};
            _lastDecryptedText = pdfResult.text;
            _lastUsedPassword  = pdfResult.usedPassword;
          }
          // Stop early only if score is high enough OR this is the last PDF
          if (_pdfScore >= 5 || !_moreRemain) {
            pdfData!.remove('_score');
            // Composite key so other cards from the same bank still get scanned.
            final _resolvedLast4 = (pdfData['lastFour'] as String?) ?? lastFour;
            _bankFullyResolved.add('$bankName|${_resolvedLast4 ?? ""}');
          // Prefer last4 from PDF text (extracted['lastFour']) over outer variable (from subject/body)
          await _cacheHsbcLast6IfNew(bankName, (extracted['lastFour'] as String?) ?? lastFour, pdfResult.usedPassword);
          // Cache HDFC last4 discovered via brute-force so future scans skip the 100-attempt loop
          await _cacheHdfcLast4IfNew(bankName, pdfResult.usedPassword);
          // Derive last4 from the decryption password when PDF text doesn't contain the card number
          // (HDFC renders the card number as a graphic — Syncfusion can't extract it as text).
          if (pdfData['lastFour'] == null && pdfResult.usedPassword != null) {
            final name = await StorageService.loadUserFirstName();
            final pfx  = name.length >= 4 ? name.substring(0, 4) : name;
            final pw   = pdfResult.usedPassword!;
            if (pw.startsWith(pfx) && pw.length == pfx.length + 4) {
              final derived4 = pw.substring(pfx.length);
              if (RegExp(r'^\d{4}$').hasMatch(derived4)) {
                pdfData['lastFour'] = derived4;
              }
            }
          }
          // Save PDF to vault (Financial_Assets/Credit_Card_Statements) for in-app viewing.
          String? savedPdfPath;
          try {
            final safeBank = bankName.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
            final docsDir = await getApplicationDocumentsDirectory();
            final vaultDir = Directory('${docsDir.path}/virel_vault/Financial_Assets/Credit_Card_Statements');
            await vaultDir.create(recursive: true);
            final month = pdfData['billingMonth'] as int?;
            final year  = pdfData['billingYear']  as int? ?? DateTime.now().year;
            final fname = _stmtFilename(safeBank, month, year, 'pdf');
            final dest  = File('${vaultDir.path}/$fname');
            await dest.writeAsBytes(allPdfBytes[_pi]);
            savedPdfPath = dest.path;
            // Register in vault index so it appears in the Vault screen
            final stat = await dest.stat();
            final d    = DateTime.now();
            final vaultDoc = <String, dynamic>{
              'id': fname, 'name': _stmtDisplayName(bankName, month, year), 'originalName': fname,
              'tab': 'Financial_Assets', 'subFolder': 'Credit_Card_Statements',
              'path': savedPdfPath, 'ext': 'pdf', 'size': stat.size,
              'addedAt': d.toIso8601String(),
              'driveFileId': null, 'driveWebViewLink': null,
            };
            final existingDocs = await StorageService.loadVaultDocs();
            if (!existingDocs.any((e) => e['originalName'] == fname)) {
              await StorageService.saveVaultDocs([vaultDoc, ...existingDocs]);
            }
            // ignore: avoid_print
            print('[PDF-vault] SAVED $bankName => $savedPdfPath');
          } catch (e) {
            // ignore: avoid_print
            print('[PDF-vault] SAVE ERROR $bankName: $e');
          }
          // Save full PDF text to internal docs dir so Recovery code can read it
          // (scoped storage on Android 13+ blocks /sdcard/Download/ reads).
          try {
            final docsDir = await getApplicationDocumentsDirectory();
            await File('${docsDir.path}/pdf_text_$bankName.txt').writeAsString(pdfResult.text);
          } catch (_) {}
          // ignore: avoid_print
          print('[PDF] $bankName: OK pdf#${_pi+1}/${allPdfBytes.length} fields=${pdfData.keys.join(',')} totalDue=${pdfData['totalDue']}');
          if (savedPdfPath != null) pdfData['pdfLocalPath'] = savedPdfPath;
          break;
          } // closes if (_pdfScore >= 5 || !_moreRemain)
          // Low score, more PDFs to check — skip Gemini and try next attachment
          continue;
        } // closes if (hasBillingData)
        // Regex found nothing — try Gemini directly on the decrypted PDF text
        // (handles any format without needing rigid patterns)
        try {
          final aiPdf = await _geminiParseStatement(pdfResult.text).timeout(const Duration(seconds: 10));
          if (aiPdf != null && aiPdf['is_legitimate_statement'] == true) {
            final gd = <String, dynamic>{...extracted};
            if (aiPdf['new_balance']    != null) gd['totalDue']    = (aiPdf['new_balance']    as num).toDouble();
            if (aiPdf['minimum_due']    != null) gd['minimumDue']  = (aiPdf['minimum_due']    as num).toDouble();
            if (aiPdf['reward_points']  != null) gd['rewardPoints']= (aiPdf['reward_points']  as num).toInt();
            if (aiPdf['card_last_four'] is String) gd['lastFour']  = aiPdf['card_last_four'];
            if (aiPdf['payment_due_date'] is String) {
              try { gd['dueDate'] = DateTime.parse(aiPdf['payment_due_date'] as String); } catch (_) {}
            }
            if (gd['totalDue'] != null || gd['dueDate'] != null || gd['lastFour'] != null) {
              pdfData = gd;
              await _cacheHsbcLast6IfNew(bankName, lastFour, pdfResult.usedPassword);
              // ignore: avoid_print
              print('[PDF-Gemini] $bankName: OK pdf#${_pi+1} totalDue=${gd['totalDue']} dueDate=${gd['dueDate']}');
              break;
            }
          }
        } catch (_) {}
      }
      // Multi-pass retry: if any decrypted PDF (even T&C) contained a card number,
      // build new password candidates and retry the PDFs that failed to decrypt.
      // This handles the HSBC pattern where an unencrypted Key Fact Statement is
      // attached alongside the password-protected actual statement.
      if (pdfData == null && _failedPdfIndices.isNotEmpty && _pdfDiscoveredLast4s.isNotEmpty) {
        final dob  = await StorageService.loadUserDob();
        final name = await StorageService.loadUserFirstName();
        final pfx  = name.length >= 4 ? name.substring(0, 4) : name;
        final retryCandidates = <String?>[];
        for (final l4 in _pdfDiscoveredLast4s) {
          if (bankName.toLowerCase().contains('hsbc') && dob.isNotEmpty) {
            for (int p = 0; p <= 99; p++) {
              retryCandidates.add('$dob${p.toString().padLeft(2, '0')}$l4');
            }
          } else {
            retryCandidates.add('$pfx$l4');
          }
        }
        // ignore: avoid_print
        print('[PDF-Retry] $bankName: retrying ${_failedPdfIndices.length} PDF(s) '
            'with ${retryCandidates.length} candidates from discovered last4s=$_pdfDiscoveredLast4s');
        for (final idx in _failedPdfIndices) {
          if (pdfData != null) break;
          final retryResult = await StatementPdfService.tryDecryptFull(allPdfBytes[idx], retryCandidates);
          if (retryResult == null) continue;
          if (!StatementPdfService.looksLikeStatementPdf(retryResult.text)) continue;
          final extracted = StatementPdfService.extractAllStatementData(retryResult.text, bankName);
          final hasBilling = extracted['totalDue'] != null || extracted['minimumDue'] != null ||
              extracted['dueDate'] != null || extracted['lastFour'] != null;
          if (hasBilling) {
            pdfData = extracted;
            _lastDecryptedText = retryResult.text;
            _lastUsedPassword  = retryResult.usedPassword;
            await _cacheHsbcLast6IfNew(bankName, extracted['lastFour'] as String?, retryResult.usedPassword);
            await _cacheHdfcLast4IfNew(bankName, retryResult.usedPassword);
            // ignore: avoid_print
            print('[PDF-Retry] $bankName: SUCCESS pdf#${idx+1} '
                'last4=${extracted['lastFour']} totalDue=${extracted['totalDue']}');
          }
        }
      }

      // Last resort: if one PDF decrypted but neither regex nor Gemini found billing
      // data, still set pdfData so we have the card identity (lastFour from PDF text).
      if (pdfData == null && _lastDecryptedText != null) {
        pdfData = StatementPdfService.extractAllStatementData(_lastDecryptedText!, bankName);
        await _cacheHsbcLast6IfNew(bankName, lastFour, _lastUsedPassword);
        // ignore: avoid_print
        print('[PDF] $bankName: last-resort extraction, fields=${pdfData.keys.join(",")}');
      }
      // If a low-score PDF was stored as candidate but never committed (all remaining
      // PDFs failed), clean up the _score sentinel so downstream code works normally.
      if (pdfData != null && pdfData!.containsKey('_score')) {
        pdfData!.remove('_score');
        final _fallbackLast4 = pdfData!['lastFour'] as String? ?? lastFour;
        _bankFullyResolved.add('$bankName|${_fallbackLast4 ?? ""}');
        await _cacheHsbcLast6IfNew(bankName, pdfData!['lastFour'] as String? ?? lastFour, _lastUsedPassword);
        await _cacheHdfcLast4IfNew(bankName, _lastUsedPassword);
        // ignore: avoid_print
        print('[PDF] $bankName: committed low-score fallback pdfData fields=${pdfData!.keys.join(",")}');
      }

      if (_lastDecryptedText == null && !_notifOnly) {
        if (allPdfBytes.isEmpty) {
          // List all MIME parts for diagnosis — helps identify why PDF wasn't found
          final _allParts = StatementPdfService.findParts(msgPayload2);
          final _partsSummary = _allParts.map((p) => '${p['mimeType']}:${p['filename'] ?? ''}').join(' | ');
          await StorageService.saveDebugEmailSnippet('${bankName}_PDF',
            '==PDF $bankName NO_ATTACHMENT== CANDIDATES:${pdfCandidates.length} FIRST:${pdfCandidates.isNotEmpty ? pdfCandidates.first : "NONE"}\nPARTS(${_allParts.length}): $_partsSummary');
          // No PDF attached — for confirmed CC senders (e.g. HDFC which embeds
          // statement in HTML body), save the email HTML to vault instead.
          if (_isConfirmedCCSender(from)) {
            // ignore: avoid_print
            print('[StmtScan] NO_PDF_HTML_VAULT bank=$bankName');
            await _saveAccountStatementToVault(
              token, msg, bankName, emailDate,
              subFolder: 'Credit_Card_Statements',
            );
          }
        } else {
          await StorageService.saveDebugEmailSnippet('${bankName}_PDF',
            '==PDF $bankName ALL_FAILED== PDFs:${allPdfBytes.length} CANDIDATES:${pdfCandidates.length} FIRST:${pdfCandidates.isNotEmpty ? pdfCandidates.first : "NONE"}');
        }
      }

      // PDF data takes priority over Gemini body parse — PDF is the authoritative document
      lastFour          = (pdfData?['lastFour']           as String?)   ?? lastFour;
      totalDue          = (pdfData?['totalDue']           as double?)   ?? totalDue;
      minimumDue        = (pdfData?['minimumDue']         as double?)   ?? minimumDue;
      dueDate           = (pdfData?['dueDate']            as DateTime?) ?? dueDate;
      statementDate     = (pdfData?['statementDate']      as DateTime?) ?? statementDate;
      creditLimit       = (pdfData?['creditLimit']        as double?)   ?? creditLimit;
      billingMonth      = (pdfData?['billingMonth']       as int?)      ?? billingMonth;
      billingYear       = (pdfData?['billingYear']        as int?)      ?? billingYear;
      rewardPoints      = (pdfData?['rewardPoints']       as int?)      ?? rewardPoints;
      statementPeriodFrom = (pdfData?['statementPeriodFrom'] as DateTime?) ?? statementPeriodFrom;
      statementPeriodTo   = (pdfData?['statementPeriodTo']   as DateTime?) ?? statementPeriodTo;

      // Sanity-check: if extracted billing period is 60+ days before the email date,
      // the regex likely picked a historical date (e.g. "Previous Statement: Oct 2025").
      // Fall back to email date — the email date is always authoritative for billing period.
      if (emailDate != null) {
        if (billingYear == null) {
          billingYear = emailDate.year;
          // When billingYear was unknown, billingMonth from body regex is unreliable too
          // (it may come from a "Previous Statement" section). Always use email month.
          billingMonth = emailDate.month;
        } else {
          final extractedEnd = DateTime(billingYear!, billingMonth ?? emailDate.month, 28);
          if (extractedEnd.isBefore(emailDate.subtract(const Duration(days: 60)))) {
            // ignore: avoid_print
            print('[BillingFix] $bankName: billingYear=$billingYear billingMonth=$billingMonth is 60+ days before emailDate=${emailDate.toIso8601String().substring(0,10)} — overriding with email date');
            billingYear = emailDate.year;
            billingMonth = emailDate.month;
          }
        }
      }
      if (pdfData?['pdfLocalPath'] != null) pdfLocalPath = pdfData!['pdfLocalPath'] as String;

      // ── Stage 3: Body regex fallback (only for fields PDF didn't provide) ────
      // HSBC emails contain historical balance/date references that corrupt body extraction.
      // For HSBC, trust only PDF. Other banks (HDFC, Axis) have reliable body text.
      final _bodyReliable = !bankName.toLowerCase().contains('hsbc');
      if (pdfData == null && totalDue == null && _bodyReliable) {
        // Body regex as last resort when neither Gemini nor PDF found billing data
        String? monthStr = _billingMonthRe.firstMatch(combined)?.group(1)?.toLowerCase().substring(0, 3);
        monthStr ??= _monthRe.firstMatch(subject)?.group(1)?.toLowerCase().substring(0, 3);
        final bodyBillingMonth = monthStr != null ? _monthMap[monthStr] : null;
        // Use max year found — email footers like "© 2021" poison firstMatch
        final _allYears = RegExp(r'\b(202\d)\b').allMatches(combined)
            .map((m) => int.tryParse(m.group(1)!)).whereType<int>().toList();
        final bodyBillingYear = _allYears.isEmpty ? null : _allYears.reduce((a, b) => a > b ? a : b);
        final bodyCreditLimit  = double.tryParse(_creditLimitRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
        final bodyTotalDue     = double.tryParse(_totalDueRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
        final bodyMinDue       = double.tryParse(_minDueRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
        final bodyDueDate      = _parseDueDate(combined);
        int? bodyRewards       = int.tryParse(_rewardPointsRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
        bodyRewards ??= int.tryParse(_rewardPointsRevRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
        billingMonth  ??= bodyBillingMonth;
        billingYear   ??= bodyBillingYear;
        creditLimit   ??= bodyCreditLimit;
        totalDue      ??= bodyTotalDue;
        minimumDue    ??= bodyMinDue;
        dueDate       ??= bodyDueDate;
        rewardPoints  ??= bodyRewards;
      }

      // ── Independent rewardPoints fallback ────────────────────────────────
      // The block above only runs when PDF+Gemini fully failed. Rewards often
      // sit at the bottom of statement HTML (HDFC/HSBC) where PDF regex misses
      // them, so retry the body regex whenever rewardPoints is still null —
      // works for HSBC too because we only look at rewards keywords here.
      if (rewardPoints == null) {
        int? r = int.tryParse(_rewardPointsRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
        r ??= int.tryParse(_rewardPointsRevRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
        if (r != null && r > 0 && r < 10000000) rewardPoints = r;
      }

      // ── Independent dueDate fallback ─────────────────────────────────────
      // Same reasoning as rewardPoints — try one more body-regex pass when PDF/AI
      // both failed to extract a due date but the email body might still have it.
      if (dueDate == null && _bodyReliable) {
        final bodyDueDate = _parseDueDate(combined);
        if (bodyDueDate != null && bodyDueDate.isAfter(_validationCutoff)) {
          dueDate = bodyDueDate;
        }
      }
      // ignore: avoid_print
      print('[Parse] $bankName: totalDue=$totalDue minDue=$minimumDue last4=$lastFour rewardPts=$rewardPoints dueDate=$dueDate pdf=${pdfData != null} ai=${ai != null}');

      final looksLikeStmt = _subjectLooksLikeStatement(subjectLc);

      // ── VALIDATION: reject stale dueDate from historical body references ────
      // Only null out the offending dueDate itself — do NOT wipe totalDue /
      // minimumDue / statementDate. Previously this over-zealous cleanup
      // discarded valid statement amounts whenever the dueDate regex
      // accidentally matched a "Previous Statement" date in the body.
      if (dueDate != null && dueDate.isBefore(_validationCutoff)) {
        // ignore: avoid_print
        print('[Validate] $bankName: nulling stale dueDate=$dueDate (kept totalDue=$totalDue, minDue=$minimumDue)');
        dueDate = null;
      }

      final hasBilling = _hasBillingData(
          totalDue: totalDue, minimumDue: minimumDue, dueDate: dueDate);
      final looksLikeStatement = _subjectLooksLikeStatement(subjectLc);
      final isNotificationOnly = _notifOnly; // pre-computed before PDF section

      // Card product name: subject-extracted first (reliable), Gemini as fallback
      var cardName = extractCardNameFromSubject(subject, bankName)
          ?? ai?['card_product_name'] as String?;
      if (cardName != null && _isGarbageCardName(cardName)) cardName = null;

      // PDF network is more reliable than email body (no false matches from ads/footers)
      final cardNetwork = (pdfData?['cardNetwork'] as String?)
          ?? StatementPdfService.extractCardNetwork(_lastDecryptedText ?? '')
          ?? _parseNetwork(combined);

      // Extract transaction line items — for first statement per bank/card only (cap 3 banks).
      List<Map<String, dynamic>>? stmtTxns;
      final isFirstForThisCard = !bankIdx.containsKey(BankNameUtils.statementKey(bankName, lastFour));
      if (hasBilling && isFirstForThisCard && txnExtractionCount < 3) {
        txnExtractionCount++;
        try {
          stmtTxns = await _geminiExtractTransactions(combined)
              .timeout(const Duration(seconds: 10));
        } catch (_) {
          stmtTxns = null;
        }
      }

      // last4 for card identity: PDF wins → subject → null (never use body for HSBC)
      // Body last4 extraction is disabled above; PDF data takes priority
      final last4Final = (pdfData?['lastFour'] as String?) ?? lastFour;

      // ignore: avoid_print
      print('[StmtScan] ACCEPTED bank=$bankName last4=$last4Final totalDue=$totalDue dueDate=${dueDate?.toIso8601String().substring(0,10)} pdf=${pdfData != null}');

      final dateQuality = pdfData?['dueDate'] != null
          ? StatementDateQuality.exact
          : (dueDate != null ? StatementDateQuality.inferred : StatementDateQuality.missing);

      final newInfo = StatementInfo(
        bankName: bankName, cardName: cardName, lastFour: last4Final,
        billingMonth: billingMonth, billingYear: billingYear,
        creditLimit: creditLimit, totalDue: totalDue, minimumDue: minimumDue,
        dueDate: dueDate, statementDate: statementDate,
        statementPeriodFrom: statementPeriodFrom, statementPeriodTo: statementPeriodTo,
        cardNetwork: cardNetwork,
        emailSubject: subject,
        scannedFrom: scannedFrom.isNotEmpty ? scannedFrom : _currentUser?.email,
        rewardPoints: rewardPoints,
        transactions: stmtTxns,
        emailDate: emailDate,
        dateQuality: dateQuality,
        gmailMessageId: msg['id'] as String?,
        pdfLocalPath: pdfLocalPath,
      );

      if (_shouldShowOnGmailTab(
        subjectLc: subjectLc,
        hasBilling: hasBilling,
        looksLikeStatement: looksLikeStatement,
        isNotificationOnly: isNotificationOnly,
      )) {
        _upsertStatementList(gmailHits, gmailHitIdx, newInfo, subjectLc);
      }

      // Statements tab: skip alerts and notification-only emails without amounts.
      if (!hasBilling && !looksLikeStatement) continue;
      if (isNotificationOnly && !hasBilling) continue;

      // Save debug snippet only for emails that reach results (not notification-only).
      // This prevents the notification email from overwriting the real statement's snippet.
      await StorageService.saveDebugEmailSnippet(bankName,
          '==$bankName==\nSUBJECT: $subject\nLEN: ${combined.length}\n${combined.substring(0, combined.length.clamp(0, 5000))}');

      _upsertStatementList(results, bankIdx, newInfo, subjectLc);
    }

    // ── Secondary pass: subject-keyword search for banks not found in primary ──
    // Catches banks (Axis, YES, etc.) that send from non-standard/third-party domains.
    const _subjectFallbacks = [
      ('(subject:"statement online" axis) OR (subject:"axis bank" "credit card" statement)', 'Axis Bank'),
      // HDFC: broad subject search — catches "Statement Ready", "Payment Due", "Account Summary"
      ('(from:hdfcbank.net OR from:hdfcbank.com OR from:hdfcbank.co.in) (subject:statement OR subject:"payment due" OR subject:"credit card" OR subject:e-statement OR subject:"statement ready")', 'HDFC Bank'),
      ('(from:hsbc.co.in OR from:hsbc.com OR from:communications.hsbc.co.in OR from:mail.hsbc.co.in) (subject:"credit card" OR subject:statement)', 'HSBC'),
      ('(subject:"yes bank" statement) OR (subject:"yes rewards" statement)', 'Yes Bank'),
      ('(subject:"idfc" statement) OR (subject:"first wealth" statement)', 'IDFC First'),
      ('(subject:"kotak" statement)', 'Kotak Mahindra'),
      ('(subject:"sbi card" statement) OR (subject:"simplysave" statement) OR (subject:"simplyclick" statement)', 'SBI'),
    ];

    /// Skip fallback only when we already have a statement with bill data or strong subject.
    bool bankHasQualityStatement(String bank) {
      final canon = BankNameUtils.canonical(bank);
      for (final entry in bankIdx.entries) {
        if (!entry.key.startsWith('$canon|')) continue;
        final idx = entry.value;
        if (idx >= results.length) continue;
        final s = results[idx];
        final rank = _statementEmailRank(
          subjectLc: (s.emailSubject ?? '').toLowerCase(),
          totalDue: s.totalDue,
          lastFour: s.lastFour,
          dueDate: s.dueDate,
          minimumDue: s.minimumDue,
        );
        if (rank >= 8) return true;
      }
      return false;
    }

    for (final (fbQuery, fbBankRaw) in _subjectFallbacks) {
      final fbBank = BankNameUtils.canonical(fbBankRaw);
      if (bankHasQualityStatement(fbBank)) continue;
      final fbRes = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent('$fbQuery newer_than:6m')}&maxResults=5'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (fbRes.statusCode != 200) continue;
      final fbMsgs = (jsonDecode(fbRes.body)['messages'] as List?) ?? [];
      if (fbMsgs.isEmpty) continue;

      final fbFull = await _fetchMetadataBatch(
        messageIds: fbMsgs, token: token,
        headers: ['subject', 'from'], fullFormat: true, batchSize: 3,
      );
      for (final msg in fbFull) {
        final headers = (msg['payload']?['headers'] as List?) ?? [];
        String subject = '', from = '';
        for (final h in headers) {
          if (h['name'] == 'Subject') subject = h['value'] ?? '';
          if (h['name'] == 'From') from = h['value'] ?? '';
        }
        final subjectLc = subject.toLowerCase();
        if (subjectLc.contains('account statement') && !subjectLc.contains('credit card')) continue;
        if (_isSpendOrTxnAlert(subject, subjectLc)) continue;
        if (_isCardMarketingEmail(subjectLc)) continue;
        if (_isHdfcNonCreditCardEmail(from, subject)) continue;
        final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
        final bodyText = _stripHtml(rawBody);
        final combined = '$subject\n$bodyText';
        final fbSubjectIsCC = subjectLc.contains('credit card') && subjectLc.contains('statement');
        if (!_isConfirmedCCSender(from) && !fbSubjectIsCC && !_isCreditCardStatement(combined.toLowerCase())) continue;

        await StorageService.saveDebugEmailSnippet(fbBank,
            '==$fbBank==\nSUBJECT: $subject\nLEN: ${combined.length}\n${combined.substring(0, combined.length.clamp(0, 800))}');

        String? lastFour = _extractLastFourForBank(subject, fbBank, from, subject);

        // PDF-first for secondary pass too
        final fbMsgPayload = msg['payload'] as Map<String, dynamic>? ?? {};
        for (final part in StatementPdfService.findParts(fbMsgPayload)) {
          (part as Map<String, dynamic>)['messageId'] = msg['id'];
        }
        final fbPdfCandidates = await _buildPdfPasswordCandidates(fbBank, lastFour, cardLastFourHints);
        List<List<int>> fbAllPdf;
        try {
          fbAllPdf = await StatementPdfService.downloadAllPdfBytes(
            messagePayload: fbMsgPayload, accessToken: token, userId: 'me',
          ).timeout(const Duration(seconds: 30), onTimeout: () => []);
        } catch (_) { fbAllPdf = []; }
        Map<String, dynamic>? fbPdfData;
        for (final fb in fbAllPdf) {
          final r = StatementPdfService.tryDecryptWithResult(fb, fbPdfCandidates);
          if (r == null) continue;
          // Skip T&C / cover PDFs — same gate as primary loop
          if (!StatementPdfService.looksLikeStatementPdf(r.text)) {
            // ignore: avoid_print
            print('[PDF-fb] $fbBank: pdf SKIPPED — not a statement (T&C or cover letter)');
            continue;
          }
          final ex = StatementPdfService.extractAllStatementData(r.text, fbBank);
          if (ex['totalDue'] == null && ex['minimumDue'] == null && ex['dueDate'] == null && ex['lastFour'] == null) continue;
          fbPdfData = ex;
          await _cacheHsbcLast6IfNew(fbBank, lastFour, r.usedPassword);
          // ignore: avoid_print
          print('[PDF-fb] $fbBank: OK pdf#${fbAllPdf.indexOf(fb)+1} of ${fbAllPdf.length} fields=${fbPdfData.keys.join(',')}');
          break;
        }

        lastFour     = (fbPdfData?['lastFour'] as String?) ?? lastFour;
        double? totalDue   = fbPdfData?['totalDue']    as double?;
        double? minimumDue = fbPdfData?['minimumDue']  as double?;
        DateTime? dueDate  = fbPdfData?['dueDate']     as DateTime?;
        double? creditLimit = fbPdfData?['creditLimit'] as double?;
        int? billingMonth  = fbPdfData?['billingMonth'] as int?;
        int? rewardPoints  = fbPdfData?['rewardPoints'] as int?;

        if (fbPdfData == null) {
          totalDue   = double.tryParse(_totalDueRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
          minimumDue = double.tryParse(_minDueRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
          dueDate    = _parseDueDate(combined);
          billingMonth = _monthMap[_billingMonthRe.firstMatch(combined)?.group(1)?.toLowerCase().substring(0, 3) ?? ''];
        }

        Map<String, dynamic>? ai;
        if (totalDue == null && fbPdfData == null && geminiBillingCalls < maxBillingGeminiCalls) {
          geminiBillingCalls++;
          try { ai = await _geminiParseStatement(combined).timeout(const Duration(seconds: 8)); } catch (_) {}
        }
        if (totalDue == null && fbPdfData == null && ai != null && ai['is_legitimate_statement'] == false) continue;

        totalDue   ??= (ai?['new_balance']   as num?)?.toDouble();
        minimumDue ??= (ai?['minimum_due']   as num?)?.toDouble();
        if (dueDate == null && ai?['payment_due_date'] is String) {
          try { dueDate = DateTime.parse(ai!['payment_due_date'] as String); } catch (_) {}
        }

        if (dueDate != null && dueDate.isBefore(_validationCutoff)) {
          dueDate = null; totalDue = null; minimumDue = null;
        }
        final hasBilling = _hasBillingData(
            totalDue: totalDue, minimumDue: minimumDue, dueDate: dueDate);
        final looksLikeStatement = _subjectLooksLikeStatement(subjectLc);
        final isNotificationOnly = _isStatementReadyNotificationOnly(subjectLc);

        var cardName = extractCardNameFromSubject(subject, fbBank) ?? ai?['card_product_name'] as String?;
        if (cardName != null && _isGarbageCardName(cardName)) cardName = null;
        final cardNetwork = _parseNetwork(combined);

        final fbEpochMs = int.tryParse(msg['internalDate']?.toString() ?? '') ?? 0;
        final fbInfo = StatementInfo(
          bankName: fbBank, cardName: cardName, lastFour: lastFour,
          billingMonth: billingMonth, creditLimit: creditLimit,
          totalDue: totalDue, minimumDue: minimumDue, dueDate: dueDate,
          cardNetwork: cardNetwork,
          emailSubject: subject,
          scannedFrom: scannedFrom.isNotEmpty ? scannedFrom : _currentUser?.email,
          emailDate: fbEpochMs > 0 ? DateTime.fromMillisecondsSinceEpoch(fbEpochMs) : null,
        );
        if (_shouldShowOnGmailTab(
          subjectLc: subjectLc,
          hasBilling: hasBilling,
          looksLikeStatement: looksLikeStatement,
          isNotificationOnly: isNotificationOnly,
        )) {
          _upsertStatementList(gmailHits, gmailHitIdx, fbInfo, subjectLc);
        }
        if (hasBilling || looksLikeStatement) {
          if (!isNotificationOnly || hasBilling) {
            _upsertStatementList(results, bankIdx, fbInfo, subjectLc);
          }
        }
        break; // one message per fallback query
      }
    }

    // Per-bank search for cards the user added but primary scan missed.
    for (final bankRaw in ensureBanks) {
      final bank = BankNameUtils.canonical(bankRaw);
      final canon = bank;
      // Skip ensure only when HSBC already has billing data in results — not just
      // a notification-only hit in gmailHitIdx (which has no totalDue/dueDate).
      if (bankIdx.keys.any((k) => k.startsWith('$canon|'))) continue;
      final q = _bankEnsureQueries[bank];
      if (q == null) continue;
      onProgress?.call('Searching $bank statements…');

      // Try current token first, then fallback tokens (pre-fetched, no extra async work)
      List<dynamic> msgs = [];
      String activeToken = token;
      for (final tryToken in [token, ...extraTokens.where((t) => t != token)]) {
        final res = await http.get(
          Uri.parse(
            'https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent(q)}&maxResults=8',
          ),
          headers: {'Authorization': 'Bearer $tryToken'},
        ).timeout(const Duration(seconds: 8), onTimeout: () => http.Response('{}', 408));
        if (res.statusCode != 200) continue;
        final found = (jsonDecode(res.body)['messages'] as List?) ?? [];
        if (found.isNotEmpty) { msgs = found; activeToken = tryToken; break; }
      }
      if (msgs.isEmpty) continue;
      final full = await _fetchMetadataBatch(
        messageIds: msgs,
        token: activeToken,
        headers: ['subject', 'from'],
        fullFormat: true,
        batchSize: 5,
      );
      for (final msg in full) {
        final parsed = await _parseStatementFromMessage(
          msg,
          activeToken,
          scannedFrom: scannedFrom,
          fastSync: fastSync,
          cardLastFourHints: cardLastFourHints,
        );
        if (parsed == null) continue;
        final subjectLc = (parsed.emailSubject ?? '').toLowerCase();
        final hasBilling = _hasBillingData(
          totalDue: parsed.totalDue, minimumDue: parsed.minimumDue, dueDate: parsed.dueDate);
        final looksLikeStatement = _subjectLooksLikeStatement(subjectLc);
        final isNotificationOnly = _isStatementReadyNotificationOnly(subjectLc);
        if (_shouldShowOnGmailTab(
          subjectLc: subjectLc,
          hasBilling: hasBilling,
          looksLikeStatement: looksLikeStatement,
          isNotificationOnly: isNotificationOnly,
        )) {
          _upsertStatementList(gmailHits, gmailHitIdx, parsed, subjectLc);
        }
        if (hasBilling || looksLikeStatement) {
          if (!isNotificationOnly || hasBilling) {
            _upsertStatementList(results, bankIdx, parsed, subjectLc);
          }
        }
        break;
      }
    }

    return (statements: results, gmailTabHits: gmailHits);
  }

  /// Parse one Gmail message into [StatementInfo], or null if not a statement email.
  static Future<StatementInfo?> _parseStatementFromMessage(
    Map<String, dynamic> msg,
    String token, {
    String scannedFrom = '',
    bool fastSync = true,
    List<CardLastFourHint> cardLastFourHints = const [],
  }) async {
    final headers = (msg['payload']?['headers'] as List?) ?? [];
    String subject = '', from = '';
    for (final h in headers) {
      if (h['name'] == 'Subject') subject = h['value'] ?? '';
      if (h['name'] == 'From') from = h['value'] ?? '';
    }
    String? bankName = _bankFromSender(from);
    if (bankName == null) return null;
    bankName = BankNameUtils.canonical(bankName);
    if (_skipBankForGmailSync(bankName)) return null;
    if (bankName == 'SBI' && subject.toLowerCase().contains('paytm')) bankName = 'Paytm';

    final subjectLc = subject.toLowerCase();
    if (subjectLc.contains('account statement') && !subjectLc.contains('credit card')) {
      return null;
    }
    if (_isSpendOrTxnAlert(subject, subjectLc)) return null;
    if (_isCardMarketingEmail(subjectLc)) return null;
    if (_isHdfcNonCreditCardEmail(from, subject)) return null;

    final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
    final bodyText = _stripHtml(rawBody);
    final combined = '$subject\n$bodyText';
    // Confirmed CC senders (HSBC, Axis) bypass body classifier — their footers
    // often contain "neft"/"savings account" which triggers false debit-signal rejects.
    final confirmedSender = _isConfirmedCCSender(from);
    final subjectIsCC = subjectLc.contains('credit card') && subjectLc.contains('statement');
    if (!confirmedSender && !subjectIsCC &&
        !_isCreditCardStatement(combined.toLowerCase()) &&
        !_subjectLooksLikeStatement(subjectLc) &&
        !_isStatementReadyNotificationOnly(subjectLc)) {
      return null;
    }

    String? lastFour = _extractLastFourForBank(subject, bankName, from, subject);

    // PDF-FIRST: download, decrypt with all candidates, extract every field
    final msgPayload3 = msg['payload'] as Map<String, dynamic>? ?? {};
    for (final part in StatementPdfService.findParts(msgPayload3)) {
      (part as Map<String, dynamic>)['messageId'] = msg['id'];
    }
    final pdfCandidates3 = await _buildPdfPasswordCandidates(bankName, lastFour, cardLastFourHints);
    List<List<int>> allPdf3;
    try {
      allPdf3 = await StatementPdfService.downloadAllPdfBytes(
        messagePayload: msgPayload3, accessToken: token, userId: 'me',
      ).timeout(const Duration(seconds: 30), onTimeout: () => []);
    } catch (_) { allPdf3 = []; }

    // Batch payloads are often truncated for large HSBC emails — re-fetch individually.
    if (allPdf3.isEmpty && bankName.toLowerCase().contains('hsbc')) {
      final msgId = msg['id'] as String? ?? '';
      if (msgId.isNotEmpty) {
        try {
          // ignore: avoid_print
          print('[PDF-ensure] HSBC: payload truncated — re-fetching $msgId individually');
          final fullRes = await http.get(
            Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId?format=full'),
            headers: {'Authorization': 'Bearer $token'},
          ).timeout(const Duration(seconds: 20), onTimeout: () => http.Response('{}', 408));
          if (fullRes.statusCode == 200) {
            final fullMsg = jsonDecode(fullRes.body) as Map<String, dynamic>;
            final fullPayload = fullMsg['payload'] as Map<String, dynamic>? ?? {};
            for (final part in StatementPdfService.findParts(fullPayload)) {
              (part as Map<String, dynamic>)['messageId'] = msgId;
            }
            allPdf3 = await StatementPdfService.downloadAllPdfBytes(
              messagePayload: fullPayload, accessToken: token, userId: 'me',
            ).timeout(const Duration(seconds: 25), onTimeout: () => []);
            if (allPdf3.isNotEmpty) {
              // Replace msgPayload3 reference by updating from the re-fetched payload
              // ignore: avoid_print
              print('[PDF-ensure] HSBC: re-fetch found ${allPdf3.length} PDF(s)');
            }
          }
        } catch (e) {
          // ignore: avoid_print
          print('[PDF-ensure] HSBC: re-fetch failed: $e');
        }
      }
    }

    Map<String, dynamic>? pdfData3;
    String? pdfLocalPath;
    for (final pb3 in allPdf3) {
      final r = StatementPdfService.tryDecryptWithResult(pb3, pdfCandidates3);
      if (r == null) continue;
      final ex = StatementPdfService.extractAllStatementData(r.text, bankName);
      if (ex['totalDue'] == null && ex['minimumDue'] == null && ex['dueDate'] == null && ex['lastFour'] == null) continue;
      pdfData3 = ex;
      await _cacheHsbcLast6IfNew(bankName, lastFour, r.usedPassword);
      try {
        final safeBank = bankName.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
        final docsDir = await getApplicationDocumentsDirectory();
        final vaultDir = Directory('${docsDir.path}/virel_vault/Financial_Assets/Credit_Card_Statements');
        await vaultDir.create(recursive: true);
        final month = ex['billingMonth'] as int?;
        final year  = ex['billingYear']  as int? ?? DateTime.now().year;
        final fname = _stmtFilename(safeBank, month, year, 'pdf');
        final dest  = File('${vaultDir.path}/$fname');
        await dest.writeAsBytes(allPdf3[allPdf3.indexOf(pb3)]);
        pdfLocalPath = dest.path;
      } catch (_) {}
      // ignore: avoid_print
      print('[PDF-ensure] $bankName: OK pdf#${allPdf3.indexOf(pb3)+1} of ${allPdf3.length} fields=${pdfData3.keys.join(',')}');
      break;
    }

    lastFour   = (pdfData3?['lastFour']   as String?)   ?? lastFour;
    var totalDue    = pdfData3?['totalDue']    as double?;
    var minimumDue  = pdfData3?['minimumDue']  as double?;
    var dueDate     = pdfData3?['dueDate']     as DateTime?;
    var statementDate = pdfData3?['statementDate'] as DateTime?;
    var statementPeriodFrom3 = pdfData3?['statementPeriodFrom'] as DateTime?;
    var statementPeriodTo3   = pdfData3?['statementPeriodTo']   as DateTime?;
    var creditLimit = pdfData3?['creditLimit'] as double?;
    var billingMonth = pdfData3?['billingMonth'] as int?;

    if (pdfData3 == null) {
      // Body regex fallback when PDF unavailable
      String? monthStr = _billingMonthRe.firstMatch(combined)?.group(1)?.toLowerCase().substring(0, 3);
      monthStr ??= _monthRe.firstMatch(subject)?.group(1)?.toLowerCase().substring(0, 3);
      billingMonth = monthStr != null ? _monthMap[monthStr] : null;
      creditLimit  = double.tryParse(_creditLimitRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
      totalDue     = double.tryParse(_totalDueRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
      minimumDue   = double.tryParse(_minDueRe.firstMatch(combined)?.group(1)?.replaceAll(',', '') ?? '');
      dueDate      = _parseDueDate(combined);
    }

    Map<String, dynamic>? ai;
    if (totalDue == null && pdfData3 == null) {
      try { ai = await _geminiParseStatement(combined).timeout(const Duration(seconds: 8)); } catch (_) {}
    }
    if (totalDue == null && pdfData3 == null && ai != null && ai['is_legitimate_statement'] == false) {
      return null;
    }
    totalDue   ??= (ai?['new_balance']    as num?)?.toDouble();
    minimumDue ??= (ai?['minimum_due']    as num?)?.toDouble();
    if (dueDate == null && ai?['payment_due_date'] is String) {
      try { dueDate = DateTime.parse(ai!['payment_due_date'] as String); } catch (_) {}
    }
    if (statementDate == null && ai?['statement_date'] is String) {
      try { statementDate = DateTime.parse(ai!['statement_date'] as String); } catch (_) {}
    }

    var cardName = extractCardNameFromSubject(subject, bankName) ??
        ai?['card_product_name'] as String?;
    if (cardName != null && _isGarbageCardName(cardName)) cardName = null;

    // Validation: reject stale dates (historical body references)
    final _vc = DateTime.now().subtract(const Duration(days: 180));
    if (dueDate != null && dueDate.isBefore(_vc)) {
      dueDate = null; totalDue = null; minimumDue = null; statementDate = null;
    }

    return StatementInfo(
      bankName: bankName,
      cardName: cardName,
      lastFour: lastFour,
      billingMonth: billingMonth,
      creditLimit: creditLimit,
      totalDue: totalDue,
      minimumDue: minimumDue,
      dueDate: dueDate,
      statementDate: statementDate,
      statementPeriodFrom: statementPeriodFrom3,
      statementPeriodTo: statementPeriodTo3,
      cardNetwork: _parseNetwork(combined),
      emailSubject: subject,
      scannedFrom: scannedFrom.isNotEmpty ? scannedFrom : _currentUser?.email,
      gmailMessageId: msg['id'] as String?,
      pdfLocalPath: pdfLocalPath,
    );
  }

  static DateTime? _parseDueDate(String text) {
    final patterns = [
      // Numeric date: "DD/MM/YYYY" or "DD-MM-YYYY"
      RegExp(r'(?:payment\s+due\s+(?:date|by)|due\s+(?:date|by|on))[:\s]*(\d{1,2}[\/\-\.]\d{1,2}[\/\-\.]\d{2,4})', caseSensitive: false),
      // Text month: "DD MON YYYY" with pay-by style prefix
      RegExp(r'(?:pay\s+by|due\s+(?:date|on))[:\s]*(\d{1,2}\s+\w+\s+\d{4})', caseSensitive: false),
      // HSBC: "payment due date 08 JUN 2026"
      RegExp(
        r'(?:payment\s+due\s+(?:date|by))[:\s]*'
        r'(\d{1,2}\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\w*\s+\d{4})',
        caseSensitive: false,
      ),
    ];
    for (final p in patterns) {
      final m = p.firstMatch(text);
      if (m != null) {
        final ds = m.group(1)!.trim();
        // Try numeric separator format: DD/MM/YYYY or DD-MM-YYYY
        final parts = ds.split(RegExp(r'[\/\-\.]'));
        if (parts.length == 3) {
          final d = int.tryParse(parts[0]);
          final mo = int.tryParse(parts[1]);
          final yr = int.tryParse(parts[2]);
          if (d != null && mo != null && yr != null) {
            return DateTime(yr < 100 ? 2000 + yr : yr, mo, d);
          }
        }
        // Try "DD MON YYYY" text-month format (e.g. "08 JUN 2026")
        final words = ds.split(RegExp(r'\s+'));
        if (words.length >= 3) {
          final d = int.tryParse(words[0]);
          final moStr = words[1].toLowerCase().substring(0, min(3, words[1].length));
          final yr = int.tryParse(words[words.length - 1]);
          final mo = _monthMap[moStr];
          if (d != null && mo != null && yr != null) {
            return DateTime(yr, mo, d);
          }
        }
      }
    }
    return null;
  }

  /// Parse a date string flexibly — handles ISO 8601, DD-MM-YYYY, DD/MM/YYYY,
  /// "DD Mon YYYY" (e.g. "10 Jun 2026"). Used for Gemini-returned dates which
  /// may not always follow the ISO format the prompt requests.
  static DateTime? _parseFlexDate(String s) {
    final t = s.trim();
    try { return DateTime.parse(t); } catch (_) {}
    // DD-MM-YYYY or DD/MM/YYYY or DD.MM.YYYY
    final mNum = RegExp(r'^(\d{1,2})[-/\.](\d{1,2})[-/\.](\d{4})$').firstMatch(t);
    if (mNum != null) return DateTime.tryParse('${mNum.group(3)}-${mNum.group(2)!.padLeft(2,'0')}-${mNum.group(1)!.padLeft(2,'0')}');
    // "10 Jun 2026" or "10 June 2026"
    final mTxt = RegExp(r'^(\d{1,2})\s+([A-Za-z]+)\s+(\d{4})$').firstMatch(t);
    if (mTxt != null) {
      final mon = _monthMap[mTxt.group(2)!.toLowerCase().substring(0, min(3, mTxt.group(2)!.length))];
      if (mon != null) return DateTime.tryParse('${mTxt.group(3)}-${mon.toString().padLeft(2,'0')}-${mTxt.group(1)!.padLeft(2,'0')}');
    }
    return null;
  }

  static String? _parseNetwork(String text) {
    final lower = text.toLowerCase();
    if (lower.contains('visa')) return 'Visa';
    if (lower.contains('mastercard')) return 'Mastercard';
    if (lower.contains('amex') || lower.contains('american express')) return 'Amex';
    if (lower.contains('rupay')) return 'RuPay';
    if (lower.contains('diners')) return 'Diners';
    return null;
  }

  static String? _bankFromSubject(String subject) {
    final lower = subject.toLowerCase();
    if (lower.contains('hdfc')) return 'HDFC Bank';
    if (lower.contains('icici')) return 'ICICI Bank';
    if (lower.contains('axis')) return 'Axis Bank';
    if (lower.contains('yes bank') || lower.contains('yesbank')) return 'Yes Bank';
    if (lower.contains('sbi card') || lower.contains('state bank')) return 'SBI';
    if (lower.contains('kotak')) return 'Kotak Mahindra';
    if (lower.contains('indusind')) return 'IndusInd Bank';
    if (lower.contains('idfc')) return 'IDFC First Bank';
    if (lower.contains('amex') || lower.contains('american express')) return 'American Express';
    if (lower.contains('hsbc')) return 'HSBC';
    if (lower.contains('standard chartered') || lower.contains(' sc ')) return 'Standard Chartered';
    if (lower.contains('rbl')) return 'RBL Bank';
    if (lower.contains('federal bank')) return 'Federal Bank';
    if (lower.contains('citibank') || lower.contains('citi ') || lower.contains('citi rewards') || lower.contains('citi platinum')) return 'Citibank';
    if (lower.contains('paytm')) return 'Paytm';
    if (lower.contains('au bank') || lower.contains('au small')) return 'AU Small Finance';
    return null;
  }


  static final _amountRe = RegExp(
    r'(?:INR|Rs\.?\s*|₹\s*)([\d,]+(?:\.\d{1,2})?)',
    caseSensitive: false,
  );
  static final _merchantRe = RegExp(
    r"\bat\s+([A-Za-z0-9][A-Za-z0-9 &\-\./']+?)(?:\s+on\s+|\s+dated|\.|,|$)",
    caseSensitive: false,
  );
  static final _cardRe = RegExp(
    r'(?:ending|no\.?|xxxx|card\s+no)[\s:]*(?:XX)?(\d{4})',
    caseSensitive: false,
  );

  /// Extracts the card product name directly from an email subject line.
  /// Examples:
  ///   "Your HDFC Bank - Millennia Credit Card Statement" → "Millennia"
  ///   "Your Axis Rewards Credit Card ending XX53"        → "Axis Rewards"
  ///   "Your HSBC Credit Card statement (HSBC PLATINUM)"  → "Platinum"
  ///   "Statement Online - CITI REWARDS PLATINUM"         → "Citi Rewards Platinum"
  ///   "Statement Online - PAYTM CREDIT CARD"             → "Paytm"
  static bool _isGarbageCardName(String name) {
    final n = name.toLowerCase().trim();
    if (n.isEmpty || n.length < 3) return true;
    if (RegExp(r'^(inr|rs)\s*\d').hasMatch(n)) return true;
    if (n.contains('spent on') || n.contains('debited') || n.contains('transaction')) return true;
    if (RegExp(r'^\d+[\d,\s]*$').hasMatch(n)) return true;
    return false;
  }

  static String? extractCardNameFromSubject(String subject, String bankName) {
    if (_isSpendOrTxnAlert(subject, subject.toLowerCase())) return null;
    var s = subject.trim();

    // Pattern A: content inside parentheses — "Your HSBC ... (HSBC PLATINUM)"
    final parenMatch = RegExp(r'\(([^)]{3,})\)').firstMatch(s);
    if (parenMatch != null) {
      final inner = _cleanNameToken(parenMatch.group(1)!, bankName);
      if (inner.length > 2) return _toTitleCase(inner);
    }

    // Pattern B: "Statement Online - CARD NAME" or "Bill Statement - CARD NAME"
    final onlineMatch = RegExp(
      r'(?:statement\s+online|bill\s+statement)\s*[-–]\s*(.+)',
      caseSensitive: false,
    ).firstMatch(s);
    if (onlineMatch != null) {
      final inner = _cleanNameToken(onlineMatch.group(1)!, bankName);
      if (inner.length > 2) return _toTitleCase(inner);
    }

    // Pattern C: "Your BANK - Card Name Credit Card Statement..."
    if (s.toLowerCase().startsWith('your ')) s = s.substring(5).trim();

    // Strip exact bank name (and common variants) from start
    for (final variant in [bankName, '${bankName} Bank', bankName.split(' ').first]) {
      final re = RegExp('^${RegExp.escape(variant)}\\b', caseSensitive: false);
      if (re.hasMatch(s)) { s = s.replaceFirst(re, '').trim(); break; }
    }
    // Strip leading dash/separator
    s = s.replaceFirst(RegExp(r'^[\s\-–]+'), '').trim();

    // Remove " Credit Card...", " Debit Card...", " Statement..." and everything after
    s = s.replaceFirst(RegExp(r'\s*(credit|debit)\s+card\b.*', caseSensitive: false), '').trim();
    s = s.replaceFirst(RegExp(r'\s*-?\s*statement\b.*', caseSensitive: false), '').trim();
    // Remove "ending XX53 - Jan 2026" tails
    s = s.replaceFirst(RegExp(r'\s+ending\s+.*', caseSensitive: false), '').trim();
    s = s.replaceFirst(RegExp(r'\s*-\s*\w+ \d{4}$'), '').trim();

    final result = _cleanNameToken(s, bankName);
    if (result.length <= 2 || _isGarbageCardName(result)) return null;
    return _toTitleCase(result);
  }

  static String _cleanNameToken(String s, String bankName) {
    var t = s.trim();
    // Strip credit/debit card suffix
    t = t.replaceFirst(RegExp(r'\s*(credit|debit)\s+card\b.*', caseSensitive: false), '').trim();
    // Strip bank name prefix
    for (final v in [bankName, bankName.split(' ').first]) {
      t = t.replaceFirst(RegExp('^${RegExp.escape(v)}\\b\\s*', caseSensitive: false), '').trim();
    }
    return t;
  }

  static String _toTitleCase(String s) => s
      .split(RegExp(r'\s+'))
      .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1).toLowerCase()}')
      .join(' ');

  static final _holderNameRe = RegExp(
    r'dear\s+(?:mr\.?\s*|ms\.?\s*|mrs\.?\s*)?([a-zA-Z][a-zA-Z\s]{1,30}?)[\s,\n]',
    caseSensitive: false,
  );

  // Gemini 1.5 Pro + responseMimeType=application/json — schema-enforced, zero regex parsing.
  // Only called when regex stages fail to find merchant or card last-4.
  static Future<Map<String, dynamic>?> _geminiExtractFinancial(String text) async {
    if (!GeminiService.isConfigured || text.isEmpty) return null;
    final cleaned = _cleanForAI(text);
    if (cleaned.isEmpty) return null;
    try {
      return await GeminiService.askJson(
        maxOutputTokens: 300,
        prompt: """
You are a bank email parser. Extract the transaction from this email.
Return ONLY a JSON object. Use null for fields you cannot find. Never guess.
{
  "type": "Transaction|Statement|Bill|Unknown",
  "amount": <number>,
  "merchant": "<real business name, not Bank Transaction>",
  "date": "<YYYY-MM-DD>",
  "bankName": "<bank name>",
  "cardLastFour": "<exactly 4 digits or null>",
  "isDebit": <true|false>
}
Rules:
- amount is a plain number e.g. 500.0 not "Rs 500"
- cardLastFour: extract from XX1234, ****1234, ending 1234, XXXX XXXX XXXX 1234
- merchant: real business name. For UPI use payee name before @ symbol.
- isDebit: true if debited/spent/paid, false if credited/refunded

Email:
$cleaned
""",
      );
    } catch (_) {
      return null;
    }
  }


  /// Lightweight Gemini call — credit card last-4 only (works in fast sync).
  static Future<String?> _geminiExtractLastFour(
    String emailText, {
    String? bankName,
  }) async {
    if (!GeminiService.isConfigured || emailText.isEmpty) return null;
    final cleaned = _cleanForAI(emailText);
    if (cleaned.isEmpty) return null;
    final snippet = cleaned.length > 2500 ? cleaned.substring(0, 2500) : cleaned;
    final bankHint = bankName != null ? 'Bank: $bankName. ' : '';
    try {
      final json = await GeminiService.askJson(
        maxOutputTokens: 64,
        model: 'gemini-2.0-flash-lite',
        prompt: """
${bankHint}Extract ONLY the credit CARD last 4 digits from this bank email snippet.
Ignore savings/current account numbers, bill amounts (e.g. 2000 INR), reward points, and years (2025/2026).
From "XX6650" return "6650". From "card ending 6650" return "6650".
Return JSON only: {"card_last_four":"1234"} or {"card_last_four":null}

Email:
$snippet
""",
      );
      final raw = _normalizeLastFour(json?['card_last_four']);
      if (raw != null && _isPlausibleCardLastFour(raw, emailText, 0)) return raw;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Gemini structured parser for credit card statement emails.
  /// Returns null if Gemini is not configured or the call fails.
  /// Returns a map with is_legitimate_statement = false for marketing emails.
  static Future<Map<String, dynamic>?> _geminiParseStatement(String emailText) async {
    if (!GeminiService.isConfigured || emailText.isEmpty) return null;
    final cleaned = _cleanForAI(emailText);
    if (cleaned.isEmpty) return null;
    final snippet = cleaned.length > 5500 ? cleaned.substring(0, 5500) : cleaned;
    final _now = DateTime.now();
    final _curYear = _now.year;
    try {
      final result = await GeminiService.askJson(
        maxOutputTokens: 300,
        model: 'gemini-2.0-flash-lite',
        prompt: """
You are a strict bank statement parser for a single account holder. Analyse this email and return ONLY a JSON object.
Current year is $_curYear. Prioritise information from the year $_curYear (or the most recent year present in the email — never a year that is older than ${_curYear - 1}).

RULES:
1. If this email is a promotional offer, marketing, credit limit increase offer, reward redemption ad, or any non-billing content — set is_legitimate_statement to false and all other fields to null.
2. is_legitimate_statement is true ONLY for actual billing statements, e-statements, or payment due notices.
3. is_my_statement: always set to true. The sender domain has already been verified as belonging to this user's bank, so ownership is confirmed regardless of whether the holder name appears in the email body. Extract all financial fields normally.
4. card_product_name: extract from the main account summary header ONLY. Do NOT pull from footer ads or co-branded promotions.
5. statement_date: the CURRENT billing cycle's closing/generation date — "Statement Closing Date", "Statement Period end", "As of Date". Use ONLY the CURRENT period, NOT "Previous Statement" or "Last Statement" dates. Convert any format to YYYY-MM-DD.
6. payment_due_date: the PAYMENT DEADLINE — "Due by", "Please pay by", "Payment Due Date", "Due Date", "Pay by". DIFFERENT from statement_date. Convert any format (DD/MM/YYYY, DD Mon YYYY, DD-MM-YYYY) to YYYY-MM-DD. Prefer the year $_curYear when the year is ambiguous.
7. If a date is truly missing from the email, return null. But if you can see a date value, always convert and return it. NEVER use "Previous Statement", "Last Statement", or "Opening Balance" dates as statement_date or payment_due_date — those are historical references.
8. card_last_four: exactly 4 digits from the masked card/account number. Look for patterns like "XX6650", "48XX XXXX XXXX 6650", "ending with 6650", "card no. ...6650", "Primary card number", "Credit Card No". Extract ONLY the final 4 digits. null if no card number at all.

9. reward_points: the current reward/cashback/loyalty points balance shown anywhere in the statement — "Reward Points", "CashPoints", "EDGE Points", "Cashbacks", "Points Balance", "Opening Balance" (in the rewards section), or "Cashback Summary". Return as an integer. For HSBC, it might be labeled as "Cashback" and have a decimal (e.g. 1989.00), round it to integer. null if not found.

Return this exact JSON (no markdown, no explanation):
{
  "is_legitimate_statement": <true|false>,
  "is_my_statement": <true|false>,
  "card_issuer_name": "<bank name or null>",
  "card_product_name": "<card product name or null>",
  "card_last_four": "<4 digits or null>",
  "statement_date": "<YYYY-MM-DD or null>",
  "payment_due_date": "<YYYY-MM-DD or null>",
  "new_balance": <number or null>,
  "minimum_due": <number or null>,
  "reward_points": <integer or null>
}

Email:
$snippet
""",
      );
      // ignore: avoid_print
      print('[Gemini] response: ${result?.toString().substring(0, result.toString().length.clamp(0, 300))}');
      return result;
    } catch (_) {
      return null;
    }
  }

  /// Extracts individual transaction line items from a credit card statement email body.
  /// Returns a list of {date, description, amount, type} maps, or null on failure.
  static Future<List<Map<String, dynamic>>?> _geminiExtractTransactions(String emailBody) async {
    final cleaned = emailBody.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty) return null;
    final snippet = cleaned.length > 4000 ? cleaned.substring(0, 4000) : cleaned;
    try {
      final result = await GeminiService.askJson(
        maxOutputTokens: 800,
        model: 'gemini-2.0-flash-lite',
        prompt: """Extract ALL credit card transactions from this statement email.
Return ONLY JSON (no markdown):
{"transactions":[{"date":"YYYY-MM-DD","description":"Merchant Name","amount":1299.0,"type":"debit"}]}
Rules:
- type: "debit" for purchases/charges, "credit" for payments/refunds/cashback
- amount: plain number, never negative
- date: YYYY-MM-DD format
- description: real business/merchant name; for UPI use payee before @
- Skip fee rows, interest charges, opening/closing balance lines
- Return {"transactions":[]} if no itemised transactions found

Statement email:
$snippet""",
      );
      final list = result?['transactions'] as List?;
      if (list == null) return null;
      return list.cast<Map<String, dynamic>>();
    } catch (_) {
      return null;
    }
  }

  // Three-stage parser: 1) regex on subject (fast), 2) regex on body, 3) Gemini fallback
  static Future<_ParsedTxResult?> _parseTransactionAsync(
      String subject, String from, DateTime date, {
      String bodyText = '',
      String snippet = '',
      String primaryHolder = '',
      bool callGemini = true,
  }) async {
    // Hard reject: bank account debit/credit alerts — NOT credit card spends
    final subjectLower = subject.toLowerCase();
    final bodyLower = bodyText.toLowerCase();
    const _bankAcctSignals = [
      'neft', 'rtgs', 'imps', 'ach debit', 'ach credit',
      'emi debit', 'ach d-', 'emi mandate',
      'salary credit', 'salary has been credited',
      'account debited', 'account credited',
      'saving account', 'savings account', 'current account',
      'fd matured', 'fixed deposit', 'recurring deposit',
      'cheque', 'chq ', 'tds deducted',
      'tatacap', 'tata capital', 'home loan', 'auto loan',
      'refund credited', 'cashback credited to account',
    ];
    for (final signal in _bankAcctSignals) {
      if (subjectLower.contains(signal) || bodyLower.contains(signal)) return null;
    }
    // Also reject if no credit card indicator at all
    const _cardIndicators = ['card', 'credit', 'spent', 'purchase', 'pos', 'merchant', 'swipe'];
    final hasCardIndicator = _cardIndicators.any((s) => subjectLower.contains(s) || bodyLower.contains(s));
    if (!hasCardIndicator) return null;

    double? amount;
    String merchant = '';
    String? lastFour;

    // Stage 1 — regex on subject
    final subAmt = _amountRe.firstMatch(subject);
    if (subAmt != null) amount = double.tryParse(subAmt.group(1)!.replaceAll(',', ''));

    // Stage 2 — regex on combined subject + body
    final fullText = '$subject\n$bodyText';

    if ((amount == null || amount <= 0) && bodyText.isNotEmpty) {
      final bodyAmt = _amountRe.firstMatch(bodyText);
      if (bodyAmt != null) amount = double.tryParse(bodyAmt.group(1)!.replaceAll(',', ''));
    }
    if (amount == null || amount <= 0) return null;

    for (final pat in _merchantPatterns) {
      final m = pat.firstMatch(fullText);
      if (m != null) {
        final raw = m.group(1)!.trim();
        if (raw.length >= 2 && !RegExp(r'^\d+$').hasMatch(raw)) {
          merchant = _titleCase(raw);
          break;
        }
      }
    }

    for (final pat in _cardPatterns) {
      final m = pat.firstMatch(fullText);
      if (m != null) {
        for (int g = 1; g <= m.groupCount; g++) {
          final v = m.group(g);
          if (v != null && v.length == 4 && RegExp(r'^\d{4}$').hasMatch(v)) {
            lastFour = v; break;
          }
        }
        if (lastFour != null) break;
      }
    }

    bool usedGemini = false;

    // Stage 3 — Gemini 1.5 Pro when regex missed merchant or last-4
    if (callGemini && (merchant.isEmpty || lastFour == null) && bodyText.length > 50) {
      final ai = await _geminiExtractFinancial(fullText);
      if (ai != null) {
        usedGemini = true;
        if (merchant.isEmpty) {
          final m = ai['merchant'] as String?;
          if (m != null && m.isNotEmpty && m != 'null') merchant = m;
        }
        if (lastFour == null) {
          final lf = ai['cardLastFour']?.toString();
          if (lf != null && RegExp(r'^\d{4}$').hasMatch(lf)) lastFour = lf;
        }
      }
    }

    if (merchant.isEmpty) merchant = 'Bank Transaction';
    final bankName = _bankFromSender(from) ?? 'Bank';

    String? holderName;
    bool otherAccount = false;
    final nameSource = snippet.isNotEmpty ? snippet : bodyText.substring(0, bodyText.length.clamp(0, 300));
    final nameMatch = _holderNameRe.firstMatch(nameSource);
    if (nameMatch != null) {
      holderName = nameMatch.group(1)?.trim();
      if (holderName != null && primaryHolder.isNotEmpty) {
        final primaryWords = primaryHolder.toLowerCase().split(RegExp(r'\s+')).where((w) => w.length > 2);
        if (!primaryWords.any((w) => holderName!.toLowerCase().contains(w))) otherAccount = true;
      }
    }

    return _ParsedTxResult(
      tx: ParsedTransaction(
        amount: amount,
        merchant: merchant,
        date: date,
        bankName: bankName,
        cardLastFour: lastFour,
        rawSubject: subject,
        holderName: holderName,
        otherAccount: otherAccount,
      ),
      usedGemini: usedGemini,
    );
  }

  // Merchant extraction patterns covering all Indian bank email formats
  static final _merchantPatterns = [
    RegExp(r'at\s+([A-Za-z0-9][A-Za-z0-9 &\-\.]{1,50}?)(?=\s+on\s+|\s+dated|\s+for|[,.]|\s{2}|$)', caseSensitive: false),
    RegExp(r'[Mm]erchant[:\s]+([A-Za-z0-9][A-Za-z0-9 &\-\.]{1,50}?)(?=[,.]|\s{2,}|$)', caseSensitive: false),
    RegExp(r'info[:\s]+([A-Za-z0-9][A-Za-z0-9 &\-\.]{1,50}?)(?=[,.]|\s{2,}|$)', caseSensitive: false),
    RegExp(r'paid\s+to\s+([A-Za-z0-9][A-Za-z0-9 &\-\.]{1,50}?)(?=\s+(?:on|via|ref)|[,.]|$)', caseSensitive: false),
    RegExp(r'to\s+([A-Za-z0-9][A-Za-z0-9 &\-\.]{1,50}?)(?=\s+(?:via|on|ref|upi)|[,.]|$)', caseSensitive: false),
    RegExp(r'towards\s+([A-Za-z0-9][A-Za-z0-9 &\-\.]{1,50}?)(?=\s+on\s+|[,.]|$)', caseSensitive: false),
    RegExp(r'for\s+([A-Za-z0-9][A-Za-z0-9 &\-\.]{1,50}?)(?=\s+(?:on|at|via)|[,.]|$)', caseSensitive: false),
    RegExp(r'POS\s+([A-Za-z0-9][A-Za-z0-9 &\-\.]{1,50}?)(?=\s+(?:on|at)|\s{2,}|[,.]|$)', caseSensitive: false),
    RegExp(r'VPA\s+([A-Za-z0-9][A-Za-z0-9._\-]{1,40})@\w+', caseSensitive: false),
    RegExp(r'UPI[:\-]([A-Za-z0-9][A-Za-z0-9\-]{1,40})[\/@]', caseSensitive: false),
  ];
  // Card last-4 patterns — handles all Indian bank SMS/email masking formats
  static final _cardPatterns = [
    RegExp(r'\bending\s+(?:with\s+)?(?:[xX*.\s]{0,10})?(\d{4})\b', caseSensitive: false),
    RegExp(r'\bno\.?\s+(?:[xX*.\-]{2,10}\s*)?(\d{4})\b', caseSensitive: false),
    RegExp(r'(?:[xX*]{4}[\s\-]){2,3}(\d{4})\b', caseSensitive: false),
    RegExp(r'[xX*.]{2,}(\d{4})\b', caseSensitive: false),
    RegExp(r'(?:a/?c|acct?|account)\s*[:\-]?\s*[xX*]{2,}\s*(\d{4})\b', caseSensitive: false),
    RegExp(r'\bcard\s+(\d{4})\b', caseSensitive: false),
  ];

  static String _titleCase(String s) {
    if (s.length <= 4) return s.toUpperCase();
    return s.split(' ').map((w) => w.isEmpty ? w : w[0].toUpperCase() + w.substring(1).toLowerCase()).join(' ');
  }


  // -- New feature: scan pharmacy receipts ------------------------------------

  static Future<List<MedRefill>> scanPharmacyReceipts({
    void Function(String)? onProgress,
  }) async {
    final token = await getAccessTokenForScan();
    if (token == null) return [];

    const query =
        'from:(1mg.com OR apollopharmacy.in OR netmeds.com OR pharmeasy.in OR '
        'medplusmart.com OR healthkart.com) '
        '(subject:order OR subject:invoice OR subject:receipt OR subject:shipped) '
        'newer_than:180d';

    onProgress?.call('Searching pharmacy emails...');
    final listRes = await http.get(
      Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
          '?q=${Uri.encodeComponent(query)}&maxResults=30'),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (listRes.statusCode != 200) return [];
    final messages = (jsonDecode(listRes.body)['messages'] as List?) ?? [];
    if (messages.isEmpty) return [];

    onProgress?.call('Reading ${messages.length} pharmacy receipt(s)...');
    final full = await _fetchMetadataBatch(
        messageIds: messages, token: token, headers: ['subject', 'from'], fullFormat: true, batchSize: 5);

    final results = <MedRefill>[];
    for (final msg in full) {
      final headers = (msg['payload']?['headers'] as List?) ?? [];
      String subject = '', from = '';
      for (final h in headers) {
        if (h['name'] == 'Subject') subject = h['value'] ?? '';
        if (h['name'] == 'From') from = h['value'] ?? '';
      }
      final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
      final bodyText = _stripHtml(rawBody);
      final snippet = '${subject.substring(0, subject.length.clamp(0, 200))}\n'
          '${bodyText.substring(0, bodyText.length.clamp(0, 1000))}';

      try {
        final geminiResp = await GeminiService.chat(
          history: [{'role': 'user', 'text': 'Email:\n$snippet\n\n'
              'Extract medicine purchases from this pharmacy order email. '
              'Output ONLY a JSON array (no markdown, no explanation):\n'
              '[{"name":"MedicineName DoseStrength","qty":30,"date":"YYYY-MM-DD","pharmacy":"PharmacyName"}]\n'
              'If no medicines found output [].'}],
          maxOutputTokens: 300,
        );
        final cleaned = geminiResp.trim()
            .replaceAll(RegExp(r'^```[a-z]*\n?'), '')
            .replaceAll(RegExp(r'\n?```$'), '')
            .trim();
        final List<dynamic> parsed = jsonDecode(cleaned);
        for (final item in parsed) {
          final m = item as Map<String, dynamic>;
          final name = m['name'] as String? ?? '';
          if (name.isEmpty) continue;
          final qty = (m['qty'] as num?)?.toInt() ?? 30;
          final dateStr = m['date'] as String? ?? '';
          final date = DateTime.tryParse(dateStr) ?? DateTime.now().subtract(const Duration(days: 7));
          final pharmacy = m['pharmacy'] as String? ?? _pharmacyFromSender(from);
          results.add(MedRefill(name: name, qty: qty, purchaseDate: date, pharmacy: pharmacy));
        }
      } catch (_) {}
    }

    // Persist
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('med_refill_history', jsonEncode(results.map((r) => r.toJson()).toList()));
    await prefs.setInt('med_refill_last_scan', DateTime.now().millisecondsSinceEpoch);

    return results;
  }

  static String _pharmacyFromSender(String from) {
    final f = from.toLowerCase();
    if (f.contains('1mg')) return '1mg';
    if (f.contains('apollo')) return 'Apollo';
    if (f.contains('netmeds')) return 'Netmeds';
    if (f.contains('pharmeasy')) return 'PharmEasy';
    if (f.contains('medplus')) return 'MedPlus';
    return 'Pharmacy';
  }

  static Future<List<MedRefill>> loadSavedRefills() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('med_refill_history');
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list.map((j) => MedRefill.fromJson(j as Map<String, dynamic>)).toList();
    } catch (_) { return []; }
  }

  // -- New feature: scan flight bookings -------------------------------------

  static Future<List<FlightBooking>> scanFlightBookings({
    void Function(String)? onProgress,
  }) async {
    final token = await getAccessTokenForScan();
    if (token == null) return [];

    const query =
        '(from:indigo OR from:airindia OR from:spicejet OR from:vistara OR from:akasaair '
        'OR from:makemytrip OR from:goibibo OR from:ixigo OR from:yatra OR from:cleartrip '
        'OR from:easemytrip) '
        '(subject:"booking confirmation" OR subject:"e-ticket" OR subject:"itinerary" '
        'OR subject:"flight ticket") newer_than:90d';

    onProgress?.call('Searching flight booking emails...');
    final listRes = await http.get(
      Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
          '?q=${Uri.encodeComponent(query)}&maxResults=20'),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (listRes.statusCode != 200) return [];
    final messages = (jsonDecode(listRes.body)['messages'] as List?) ?? [];
    if (messages.isEmpty) return [];

    final full = await _fetchMetadataBatch(
        messageIds: messages, token: token, headers: ['subject', 'from'], fullFormat: true, batchSize: 5);

    final results = <FlightBooking>[];
    final seen = <String>{};
    for (final msg in full) {
      final headers = (msg['payload']?['headers'] as List?) ?? [];
      String subject = '', from = '';
      for (final h in headers) {
        if (h['name'] == 'Subject') subject = h['value'] ?? '';
        if (h['name'] == 'From') from = h['value'] ?? '';
      }
      final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
      final bodyText = _stripHtml(rawBody);
      final snippet = '${subject.substring(0, subject.length.clamp(0, 200))}\n'
          '${bodyText.substring(0, bodyText.length.clamp(0, 1500))}';

      try {
        final geminiResp = await GeminiService.chat(
          history: [{'role': 'user', 'text': 'Email:\n$snippet\n\n'
              'Extract flight booking details. Output ONLY JSON (no markdown):\n'
              '{"pnr":"ABC123","airline":"IndiGo","flightNo":"6E-202","date":"YYYY-MM-DD",'
              '"from":"DEL","to":"BOM"}\n'
              'If not a flight booking output {}.'}],
          maxOutputTokens: 200,
        );
        final cleaned = geminiResp.trim()
            .replaceAll(RegExp(r'^```[a-z]*\n?'), '')
            .replaceAll(RegExp(r'\n?```$'), '')
            .trim();
        final Map<String, dynamic> parsed = jsonDecode(cleaned);
        final pnr = parsed['pnr'] as String? ?? '';
        if (pnr.isEmpty || seen.contains(pnr)) continue;
        seen.add(pnr);
        final date = DateTime.tryParse(parsed['date'] as String? ?? '') ?? DateTime.now();
        results.add(FlightBooking(
          pnr: pnr,
          airline: parsed['airline'] as String? ?? '',
          flightNo: parsed['flightNo'] as String? ?? '',
          date: date,
          from: parsed['from'] as String? ?? '',
          to: parsed['to'] as String? ?? '',
        ));
      } catch (_) {}
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('flight_bookings', jsonEncode(results.map((r) => r.toJson()).toList()));
    return results;
  }

  static Future<List<FlightBooking>> loadSavedFlights() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('flight_bookings');
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list.map((j) => FlightBooking.fromJson(j as Map<String, dynamic>)).toList();
    } catch (_) { return []; }
  }

  // -- New feature: scan insurance policies ----------------------------------

  static Future<List<InsurancePolicy>> scanInsurancePolicies({
    void Function(String)? onProgress,
  }) async {
    final accounts = await tokensForLinkedAccounts();
    if (accounts.isEmpty) return [];

    // LIC: info@licindia.in, licindia.in domain, billdesk.com/billdesk.in (payment receipts)
    // Billdesk is used by LIC, SBI Life, HDFC Life, star health for premium payment receipts
    const query =
        '(from:licindia.in OR from:licindia.com OR from:info@licindia.in OR '
        'from:billdesk.com OR from:billdesk.in OR from:noreply@billdesk.com OR '
        'from:starhealth.in OR from:nivabupa.com OR from:hdfcergo.com OR '
        'from:bajajallianz.com OR from:icicilombard.com OR from:reliancegeneral.co.in OR '
        'from:sbilife.co.in OR from:hdfclife.com OR from:maxlifeinsurance.com OR '
        'from:tataaia.com OR from:care.hdfcergo.com OR from:cholainsurance.com OR '
        'from:newIndiaAssurance.co.in OR from:uiic.co.in) '
        'OR ("Life Insurance Corporation" has:attachment) '
        'OR (subject:"LIC premium" OR subject:"LIC policy" OR subject:"life insurance premium" '
        'OR subject:"policy" OR subject:"premium receipt" OR subject:"insurance renewal" '
        'OR subject:"premium paid" OR subject:"policy document" OR subject:"insurance card" '
        'OR subject:"premium due" OR subject:"claim settled") newer_than:24m';

    final results = <InsurancePolicy>[];
    final seen = <String>{};

    for (final (:email, :token) in accounts) {
      onProgress?.call('Scanning $email for insurance...');
      final listRes = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent(query)}&maxResults=30'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (listRes.statusCode != 200) continue;
      final messages = (jsonDecode(listRes.body)['messages'] as List?) ?? [];
      if (messages.isEmpty) { onProgress?.call('  No insurance emails in $email'); continue; }
      onProgress?.call('  Found ${messages.length} insurance email(s) in $email');

      final full = await _fetchMetadataBatch(
          messageIds: messages, token: token,
          headers: ['subject', 'from'], fullFormat: true, batchSize: 5);

      for (final msg in full) {
        final hdrs = (msg['payload']?['headers'] as List?) ?? [];
        String subject = '', from = '';
        for (final h in hdrs) {
          if (h['name'] == 'Subject') subject = h['value'] ?? '';
          if (h['name'] == 'From')    from    = h['value'] ?? '';
        }
        // Save PDF or email body to Vault → Medical_Records/Insurance_Policies
        final pdfs = _pdfPartsFrom(msg['payload'] as Map<String, dynamic>? ?? {});
        if (pdfs.isNotEmpty) {
          for (final pdf in pdfs) {
            final bytes = await _downloadAttachmentBytes(token, msg['id'] as String, pdf['attachmentId'] as String);
            if (bytes.isEmpty) continue;
            await _saveToVault(bytes, pdf['filename'] as String, 'Medical_Records', 'Insurance_Policies');
            onProgress?.call('Insurance PDF saved to Vault from $email');
            break;
          }
        }
        // Parse policy details with Gemini
        final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
        final bodyText = _stripHtml(rawBody);
        final snippet = '${subject.substring(0, subject.length.clamp(0, 200))}\n'
            '${bodyText.substring(0, bodyText.length.clamp(0, 2000))}';
        try {
          final geminiResp = await GeminiService.chat(
            history: [{'role': 'user', 'text': 'Email:\n$snippet\n\n'
                'Extract insurance policy details. Output ONLY JSON (no markdown):\n'
                '{"insurer":"LIC","policyNumber":"P123456","coverage":"Life Insurance",'
                '"premium":12000,"renewalDate":"YYYY-MM-DD","tpaName":""}\n'
                'If not an insurance/premium email output {}.'}],
            maxOutputTokens: 250,
          );
          final cleaned = geminiResp.trim()
              .replaceAll(RegExp(r'^```[a-z]*\n?'), '')
              .replaceAll(RegExp(r'\n?```$'), '').trim();
          final Map<String, dynamic> parsed = jsonDecode(cleaned);
          final policyNo = parsed['policyNumber'] as String? ?? '';
          if (policyNo.isEmpty || seen.contains(policyNo)) continue;
          seen.add(policyNo);
          final renewal = DateTime.tryParse(parsed['renewalDate'] as String? ?? '')
              ?? DateTime.now().add(const Duration(days: 365));
          results.add(InsurancePolicy(
            insurer: parsed['insurer'] as String? ?? from,
            policyNumber: policyNo,
            coverage: parsed['coverage'] as String? ?? '',
            premium: (parsed['premium'] as num?)?.toDouble() ?? 0,
            renewalDate: renewal,
            tpaName: parsed['tpaName'] as String? ?? '',
          ));
        } catch (_) {}
      }
    } // end for each account

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('parsed_insurance_policies', jsonEncode(results.map((r) => r.toJson()).toList()));
    return results;
  }

  static Future<List<InsurancePolicy>> loadSavedInsurancePolicies() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('parsed_insurance_policies');
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list.map((j) => InsurancePolicy.fromJson(j as Map<String, dynamic>)).toList();
    } catch (_) { return []; }
  }

  // -- Lightweight count-only scan helpers (no body parsing) ----------------
  // Used by the visual Scan Dashboard to quickly count email categories.

  static Future<({int count, String summary})> scanRechargeAndBills() async {
    final token = await getAccessTokenForScan();
    if (token == null) return (count: 0, summary: '');
    // Real sender domains from user's inbox + standard Indian telecom/utility senders
    const query =
        '(from:airtel.com OR from:airtel.in OR from:ebill.airtel.com OR '
        'from:jio.com OR from:bsnl.co.in OR from:vodafone.in OR '
        'from:tatapower.com OR from:adanielectricity.com OR from:mahadiscom.in OR '
        'from:torrentpower.com OR from:bescom.co.in OR '
        'from:paperless.dukeenergy.com OR from:spectrumemails.com OR from:sunpass.com) '
        'OR (subject:"recharge successful" OR subject:"bill payment" OR '
        'subject:"broadband bill" OR subject:"electricity bill" OR '
        'subject:"prepaid recharge" OR subject:"postpaid bill" OR subject:"dth recharge" '
        'OR subject:"wifi bill" OR subject:"internet bill" OR subject:"toll payment" '
        'OR subject:"sunpass" OR subject:"airtel bill") newer_than:180d';
    try {
      final res = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent(query)}&maxResults=50'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (res.statusCode != 200) return (count: 0, summary: '');
      final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
      return (count: msgs.length, summary: '${msgs.length} bill/recharge email${msgs.length == 1 ? '' : 's'}');
    } catch (_) { return (count: 0, summary: ''); }
  }

  static Future<({int count, String summary})> scanFasTag() async {
    final token = await getAccessTokenForScan();
    if (token == null) return (count: 0, summary: '');
    const query =
        '(from:netc.org.in OR from:fastag.npci.org.in OR from:nhai.gov.in) '
        'OR (subject:"fastag" OR subject:"fast tag" OR subject:"NETC" '
        'OR subject:"FASTag recharge" OR subject:"NHAI" OR subject:"toll payment" '
        'OR subject:"toll deduction") newer_than:180d';
    try {
      final res = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent(query)}&maxResults=30'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (res.statusCode != 200) return (count: 0, summary: '');
      final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
      return (count: msgs.length, summary: '${msgs.length} FASTag email${msgs.length == 1 ? '' : 's'}');
    } catch (_) { return (count: 0, summary: ''); }
  }

  static Future<({int count, String summary})> scanEpfStatements() async {
    final token = await getAccessTokenForScan();
    if (token == null) return (count: 0, summary: '');
    const query =
        '(from:epfindia.gov.in OR from:epfo.gov.in OR from:unifiedportal.epfindia.gov.in) '
        'OR (subject:"EPF" OR subject:"provident fund" OR subject:"PF passbook" '
        'OR subject:"UAN" OR subject:"EPFO" OR subject:"employee provident") '
        'newer_than:6m';
    try {
      final res = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
            '?q=${Uri.encodeComponent(query)}&maxResults=20'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (res.statusCode != 200) return (count: 0, summary: '');
      final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
      return (count: msgs.length, summary: msgs.isEmpty ? '' : 'EPFO / UAN statement${msgs.length > 1 ? "s" : ""} found');
    } catch (_) { return (count: 0, summary: ''); }
  }

  static Future<({int count, String summary})> scanFdRdAlerts({
    void Function(String)? onProgress,
  }) async {
    const query =
        '(subject:"fixed deposit" OR subject:"FD maturity" OR subject:"recurring deposit" '
        'OR subject:"RD maturity" OR subject:"interest credited" OR subject:"maturity amount" '
        'OR subject:"deposit matured" OR subject:"deposit renewal" OR subject:"FD receipt") '
        'newer_than:12m';

    final accounts = await tokensForLinkedAccounts();
    if (accounts.isEmpty) return (count: 0, summary: '');

    int total = 0; int saved = 0;
    for (final (:email, :token) in accounts) {
      try {
        final res = await http.get(
          Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
              '?q=${Uri.encodeComponent(query)}&maxResults=30'),
          headers: {'Authorization': 'Bearer $token'},
        );
        if (res.statusCode != 200) continue;
        final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
        total += msgs.length;
        for (final m in msgs.take(5)) {
          final full = await http.get(
            Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/${m["id"]}?format=full'),
            headers: {'Authorization': 'Bearer $token'},
          );
          if (full.statusCode != 200) continue;
          final msg  = jsonDecode(full.body) as Map<String, dynamic>;
          final pdfs = _pdfPartsFrom(msg['payload'] as Map<String, dynamic>? ?? {});
          if (pdfs.isNotEmpty) {
            for (final pdf in pdfs) {
              final bytes = await _downloadAttachmentBytes(token, m['id'] as String, pdf['attachmentId'] as String);
              if (bytes.isEmpty) continue;
              await _saveToVault(bytes, pdf['filename'] as String, 'Financial_Assets', 'FD_RD_Statements');
              saved++; onProgress?.call('FD/RD PDF saved to Vault from $email'); break;
            }
          }
        }
      } catch (_) {}
    }
    return (count: total, summary: total == 0 ? '' : '$total FD/RD email${total > 1 ? "s" : ""}${saved > 0 ? " · $saved saved to Vault" : ""}');
  }

  // ── Dedicated bank account statement scanner ─────────────────────────────────

  /// Returns bank email domains relevant to [country] code (e.g. 'IN', 'US', 'GB').
  static List<String> _bankDomainsForCountry(String country) {
    switch (country.toUpperCase()) {
      case 'IN':
        return [
          // Private banks
          'hdfcbank.com', 'hdfcbank.net', 'hdfcbank.co.in',
          'icicibank.com', 'icici-bank.com',
          'axisbank.com', 'axisbank.in',
          'kotak.com', 'kotakbank.com',
          'yesbank.in', 'idfcfirstbank.com', 'idfcbank.com',
          'indusind.com', 'indusindbank.com',
          'federalbank.co.in', 'rblbank.com', 'rbl.co.in',
          'bandhanbank.com', 'aubank.in', 'au-bank.in',
          'karnatakabank.com', 'southindianbank.com',
          'cityunionbank.com', 'dcbbank.com', 'saraswatbank.com',
          'jkbank.com', 'bankofmaharashtra.in',
          // Public banks
          'sbi.co.in', 'onlinesbi.com',
          'pnb.co.in', 'pnbindia.in',
          'bankofbaroda.in', 'bankofbaroda.co.in',
          'bankofindia.co.in',
          'canarabank.com', 'canarabank.in',
          'unionbankofindia.co.in', 'unionbank.co.in',
          'indianbank.in',
          'idbi.com', 'idbi.co.in', 'idbibank.com', 'idbibank.in',
          'centralbankofindia.co.in',
          // Foreign banks operating in India
          'hsbc.co.in', 'communications.hsbc.co.in', 'mail.hsbc.co.in',
          'sc.com', 'standardchartered.com',
          'dbs.com', 'dbsbank.com',
          // New-age / fintech
          'paytmbank.com', 'getonecard.app', 'sliceit.com',
          'jupiter.money', 'fi.money', 'niyo.co',
        ];
      case 'US':
        return [
          'chase.com', 'bankofamerica.com', 'wellsfargo.com',
          'citibank.com', 'citi.com', 'usbank.com',
          'tdbank.com', 'pnc.com', 'capitalone.com',
          'discover.com', 'americanexpress.com', 'amex.com',
          'ally.com', 'schwab.com', 'fidelity.com',
        ];
      case 'GB':
        return [
          'hsbc.co.uk', 'barclays.co.uk', 'natwest.com',
          'lloydsbank.com', 'santander.co.uk', 'halifax.co.uk',
          'monzo.com', 'starlingbank.com', 'revolut.com',
        ];
      case 'SG':
        return [
          'dbs.com', 'uob.com.sg', 'ocbc.com',
          'sc.com', 'hsbc.com.sg', 'maybank.com.sg',
        ];
      case 'AE':
        return [
          'emiratesnbd.com', 'adcb.com', 'fabs.ae',
          'rakbank.ae', 'hsbc.ae', 'sc.com',
        ];
      default:
        // Fallback: Indian banks (most common for this app's users)
        return _bankDomainsForCountry('IN');
    }
  }

  /// Scans ALL linked accounts for bank e-statements (HDFC, ICICI, Axis, etc.),
  /// downloads the PDF attachment, and saves to Vault → Financial/Bank_Statements.
  /// [holderName] filters results to only statements for that account holder.
  static Future<({int count, String summary})> scanAndSaveBankStatements({
    void Function(String)? onProgress,
    String holderName = '',
  }) async {
    final accounts = await tokensForLinkedAccounts();
    if (accounts.isEmpty) return (count: 0, summary: '');

    // Name filter: only pick up statements addressed to this person
    // Uses first name to handle "Sourav Kumar Gupta" / "SOURAV" / "Mr. Sourav" variations
    final firstName = holderName.trim().split(' ').first.toLowerCase();
    final nameFilter = firstName.length >= 3
        ? ' ("${firstName[0].toUpperCase()}${firstName.substring(1)}" OR "${firstName.toUpperCase()}")'
        : '';

    // Build sender list based on country
    final country = await StorageService.loadCountry();
    final senderDomains = _bankDomainsForCountry(country);
    final fromClause = senderDomains.map((d) => 'from:$d').join(' OR ');

    final query =
        '($fromClause) '
        'subject:("account statement" OR "e-statement" OR "eStatement" OR '
        '"bank statement" OR "account summary" OR "monthly statement" OR '
        '"account e-statement" OR "your statement" OR '
        '"credit card statement" OR "credit card e-statement" OR '
        '"card statement" OR "CC e-statement" OR "card account statement") '
        '${nameFilter.isNotEmpty ? nameFilter : ""}'
        'newer_than:12m';

    int total = 0; int saved = 0;
    final foundBanks = <String>{};

    for (final (:email, :token) in accounts) {
      onProgress?.call('Scanning $email for bank statements...');
      try {
        final res = await http.get(
          Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
              '?q=${Uri.encodeComponent(query)}&maxResults=20'),
          headers: {'Authorization': 'Bearer $token'},
        ).timeout(const Duration(seconds: 15), onTimeout: () => http.Response('{}', 408));
        if (res.statusCode != 200) continue;
        final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
        if (msgs.isEmpty) { onProgress?.call('  No bank statements in $email'); continue; }
        total += msgs.length;
        onProgress?.call('  Found ${msgs.length} bank statement(s) in $email');

        // Download latest statement per bank
        for (final m in msgs.take(15)) {
          final full = await http.get(
            Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/${m["id"]}?format=full'),
            headers: {'Authorization': 'Bearer $token'},
          ).timeout(const Duration(seconds: 12), onTimeout: () => http.Response('{}', 408));
          if (full.statusCode != 200) continue;
          final msg  = jsonDecode(full.body) as Map<String, dynamic>;
          final hdrs = (msg['payload']?['headers'] as List?) ?? [];
          String subject = '', from = '';
          for (final h in hdrs) {
            if (h['name'] == 'Subject') subject = h['value'] ?? '';
            if (h['name'] == 'From')    from    = h['value'] ?? '';
          }
          final bankName = _bankFromSender(from.toLowerCase()) ?? 'Bank';
          final canonical = BankNameUtils.canonical(bankName);
          // Only one statement per bank per scan
          if (foundBanks.contains(canonical)) continue;

          final pdfs = _pdfPartsFrom(msg['payload'] as Map<String, dynamic>? ?? {});
          if (pdfs.isNotEmpty) {
            for (final pdf in pdfs) {
              final bytes = await _downloadAttachmentBytes(token, m['id'] as String, pdf['attachmentId'] as String);
              if (bytes.isEmpty) continue;
              final fname = pdf['filename'] as String;
              final filename = fname.isNotEmpty ? fname
                  : 'stmt_${canonical.replaceAll(' ', '_')}_${DateTime.now().millisecondsSinceEpoch}.pdf';
              await _saveToVault(bytes, filename, 'Financial_Assets', 'Bank_Statements');
              foundBanks.add(canonical);
              saved++;
              onProgress?.call('  ✓ $canonical statement saved to Vault ($email)');
              break;
            }
          }
        }
      } catch (e) {
        onProgress?.call('  Error scanning $email: $e');
      }
    }

    final banks = foundBanks.take(3).join(', ');
    return (
      count: total,
      summary: total == 0
          ? ''
          : '$total statement${total > 1 ? "s" : ""} found${saved > 0 ? " · $saved saved to Vault${banks.isNotEmpty ? " ($banks)" : ""}" : ""}',
    );
  }

  // ── Vault save helper (shared by NPS / loan / NSDL download methods) ────────

  static Future<void> _saveToVault(List<int> bytes, String filename,
      String tabId, String subFolder) async {
    try {
      final dir      = await getApplicationDocumentsDirectory();
      final vaultDir = Directory('${dir.path}/virel_vault/$tabId/$subFolder');
      await vaultDir.create(recursive: true);
      const uuid     = Uuid();
      final id       = uuid.v4();
      // Sanitise filename — strip characters that are invalid on Android/iOS paths
      final safeFilename = filename.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');
      final destPath = '${vaultDir.path}/${id}_$safeFilename';
      await File(destPath).writeAsBytes(bytes);
      final stat = await File(destPath).stat();
      final d    = DateTime.now();
      final datePrefix =
          '${d.year}-${d.month.toString().padLeft(2,'0')}-${d.day.toString().padLeft(2,'0')}';
      final doc = <String, dynamic>{
        'id': id, 'name': safeFilename, 'originalName': safeFilename,
        'tab': tabId, 'subFolder': subFolder,
        'path': destPath, 'ext': safeFilename.contains('.') ? safeFilename.split('.').last : 'pdf',
        'size': stat.size,
        'addedAt': d.toIso8601String(),
        'driveFileId': null, 'driveWebViewLink': null,
      };
      final existing = await StorageService.loadVaultDocs();
      final today = datePrefix;
      if (!existing.any((e) =>
          e['originalName'] == safeFilename &&
          (e['addedAt'] as String).startsWith(today))) {
        await StorageService.saveVaultDocs([doc, ...existing]);
        // ignore: avoid_print
        print('[Vault] SAVED $tabId/$subFolder/$safeFilename (${bytes.length} bytes)');
      } else {
        // ignore: avoid_print
        print('[Vault] SKIP duplicate $safeFilename');
      }
    } catch (e) {
      // ignore: avoid_print
      print('[Vault] ERROR saving $filename: $e');
    }
  }

  // ── Bank account statement → vault (fire-and-forget, called from scan loop) ──

  /// Extracts the HTML body from a raw RFC 2822 MIME email string.
  /// Handles base64 and quoted-printable encoded HTML parts.
  static String _extractHtmlFromMime(String rawMime) {
    try {
      // Find text/html section in MIME
      final htmlIdx = rawMime.toLowerCase().indexOf('content-type: text/html');
      if (htmlIdx < 0) return '';
      // Find the blank line separator after headers (marks start of body)
      final afterHeaders = rawMime.indexOf('\r\n\r\n', htmlIdx);
      final afterHeaders2 = rawMime.indexOf('\n\n', htmlIdx);
      final bodyStart = (afterHeaders >= 0 && afterHeaders < afterHeaders2)
          ? afterHeaders + 4
          : (afterHeaders2 >= 0 ? afterHeaders2 + 2 : -1);
      if (bodyStart < 0) return '';
      // Find boundary end (next MIME part delimiter starting with --)
      var bodyEnd = rawMime.indexOf('\r\n--', bodyStart);
      if (bodyEnd < 0) bodyEnd = rawMime.indexOf('\n--', bodyStart);
      final encodedBody = bodyEnd > 0
          ? rawMime.substring(bodyStart, bodyEnd).trim()
          : rawMime.substring(bodyStart).trim();
      // Check encoding
      final headerSection = rawMime.substring(htmlIdx, bodyStart);
      if (headerSection.toLowerCase().contains('base64')) {
        final cleaned = encodedBody.replaceAll('\r\n', '').replaceAll('\n', '');
        try {
          return utf8.decode(base64.decode(cleaned), allowMalformed: true);
        } catch (_) { return encodedBody; }
      }
      if (headerSection.toLowerCase().contains('quoted-printable')) {
        return encodedBody
            .replaceAll('=\r\n', '').replaceAll('=\n', '')
            .replaceAllMapped(RegExp(r'=([0-9A-Fa-f]{2})'),
                (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)));
      }
      return encodedBody; // 7bit / 8bit
    } catch (_) { return ''; }
  }

  /// Finds the attachmentId of the HTML body part when Gmail truncates large emails.
  /// Returns null if the HTML body data is inline (not an attachment).
  static String? _findHtmlAttachmentId(Map<String, dynamic> payload) {
    final mime = (payload['mimeType'] as String? ?? '').toLowerCase();
    final body = payload['body'] as Map<String, dynamic>? ?? {};
    final attId = body['attachmentId'] as String?;
    if ((mime == 'text/html' || mime == 'text/plain') && attId != null) return attId;
    for (final part in (payload['parts'] as List? ?? [])) {
      final found = _findHtmlAttachmentId(part as Map<String, dynamic>);
      if (found != null) return found;
    }
    return null;
  }

  /// Remove all existing vault entries (+ local files) for [safeBank] in [subFolder].
  /// Called before saving a new statement so only the latest is kept.
  static Future<void> _purgeOldBankStatements(String safeBank, String subFolder) async {
    try {
      final allDocs = await StorageService.loadVaultDocs();
      final toRemove = allDocs.where((d) =>
          d['subFolder'] == subFolder &&
          (d['originalName'] as String? ?? '').startsWith(safeBank)).toList();
      if (toRemove.isEmpty) return;
      for (final old in toRemove) {
        final path = old['path'] as String? ?? '';
        if (path.isNotEmpty) {
          try { await File(path).delete(); } catch (_) {}
        }
      }
      final pruned = allDocs.where((d) =>
          !(d['subFolder'] == subFolder &&
            (d['originalName'] as String? ?? '').startsWith(safeBank))).toList();
      await StorageService.saveVaultDocs(pruned);
      // ignore: avoid_print
      print('[Vault] PURGED ${toRemove.length} old $safeBank entries from $subFolder');
    } catch (_) {}
  }

  static Future<void> _saveAccountStatementToVault(
      String token, Map<String, dynamic> msg, String bankName, DateTime? emailDate,
      {String subFolder = 'Bank_Statements'}) async {
    try {
      final msgId = msg['id'] as String? ?? '';
      if (msgId.isEmpty) {
        // ignore: avoid_print
        print('[StmtScan] VAULT_SKIP no msgId bank=$bankName');
        return;
      }

      // Fetch full message (metadata-only msg won't have attachment parts)
      // ignore: avoid_print
      print('[StmtScan] VAULT_FETCH bank=$bankName msgId=$msgId');
      final fullRes = await http.get(
        Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId?format=full'),
        headers: {'Authorization': 'Bearer $token'},
      );
      // ignore: avoid_print
      print('[StmtScan] VAULT_FETCH_STATUS bank=$bankName status=${fullRes.statusCode}');
      if (fullRes.statusCode != 200) return;
      final fullMsg = jsonDecode(fullRes.body) as Map<String, dynamic>;

      final safeBank = bankName.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');

      // Purge old entries for this bank in the same subFolder so only the
      // latest statement is kept (removes duplicates and older months).
      await _purgeOldBankStatements(safeBank, subFolder);

      final pdfs = _pdfPartsFrom(fullMsg['payload'] as Map<String, dynamic>? ?? {});
      // ignore: avoid_print
      print('[StmtScan] VAULT_PDFS bank=$bankName count=${pdfs.length}');

      if (pdfs.isNotEmpty) {
        for (final pdf in pdfs) {
          final bytes = await _downloadAttachmentBytes(token, msgId, pdf['attachmentId'] as String);
          // ignore: avoid_print
          print('[StmtScan] VAULT_DL bank=$bankName bytes=${bytes.length}');
          if (bytes.isEmpty) continue;
          // Always use bank-named filename (ignore original bank filename)
          final fname = _stmtFilename(safeBank, emailDate?.month, emailDate?.year, 'pdf');
          await _saveToVault(bytes, fname, 'Financial_Assets', subFolder);
          // ignore: avoid_print
          print('[StmtScan] VAULT_SAVED bank=$bankName file=$fname size=${bytes.length}');
          break;
        }
      } else {
        // Try inline body decoding first
        var body = _decodeBody(fullMsg['payload'] as Map<String, dynamic>? ?? {});

        // Gmail API truncates large HTML emails (HDFC statements etc.) —
        // body.size > 0 but body.data is empty and NO attachmentId is provided.
        // Fall back to format=raw which always has the full content.
        if (body.isEmpty) {
          // ignore: avoid_print
          print('[StmtScan] VAULT_RAW_FALLBACK bank=$bankName');
          try {
            final rawRes = await http.get(
              Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId?format=raw'),
              headers: {'Authorization': 'Bearer $token'},
            );
            if (rawRes.statusCode == 200) {
              final rawData = (jsonDecode(rawRes.body) as Map<String,dynamic>)['raw'] as String? ?? '';
              if (rawData.isNotEmpty) {
                final rawBytes = base64Url.decode(rawData.replaceAll('-', '+').replaceAll('_', '/'));
                final rawText = utf8.decode(rawBytes, allowMalformed: true);
                // Extract HTML body from raw MIME so it opens in a browser
                body = _extractHtmlFromMime(rawText);
                if (body.isEmpty) body = rawText; // fallback: save full raw text
              }
            }
          } catch (e) {
            // ignore: avoid_print
            print('[StmtScan] VAULT_RAW_ERR bank=$bankName err=$e');
          }
        }

        // ignore: avoid_print
        print('[StmtScan] VAULT_BODY bank=$bankName bodyLen=${body.length}');
        if (body.isNotEmpty) {
          final fname = _stmtFilename(safeBank, emailDate?.month, emailDate?.year, 'html');
          await _saveToVault(utf8.encode(body), fname, 'Financial_Assets', subFolder);
          // ignore: avoid_print
          print('[StmtScan] VAULT_SAVED_HTML bank=$bankName file=$fname');
        }
      }
    } catch (e) {
      // ignore: avoid_print
      print('[StmtScan] VAULT_ERROR bank=$bankName err=$e');
    }
  }

  // ── Download PDF attachments from an email and save to vault ─────────────────

  static Future<List<int>> _downloadAttachmentBytes(
      String token, String msgId, String attachId) async {
    final url = Uri.parse(
      'https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId/attachments/$attachId',
    );
    final resp = await http.get(url, headers: {'Authorization': 'Bearer $token'});
    if (resp.statusCode != 200) return [];
    final data = (jsonDecode(resp.body) as Map<String, dynamic>)['data'] as String?;
    if (data == null || data.isEmpty) return [];
    return base64Url.decode(data.replaceAll('-', '+').replaceAll('_', '/'));
  }

  static List<Map<String,dynamic>> _pdfPartsFrom(Map<String,dynamic> payload) {
    final out = <Map<String,dynamic>>[];
    final mime     = (payload['mimeType'] as String? ?? '').toLowerCase();
    final filename = (payload['filename'] as String? ?? '');
    final body     = payload['body'] as Map<String,dynamic>? ?? {};
    final attId    = body['attachmentId'] as String?;
    if ((mime == 'application/pdf' || filename.toLowerCase().endsWith('.pdf')) && attId != null) {
      out.add({'attachmentId': attId, 'filename': filename.isEmpty ? 'document.pdf' : filename});
    }
    for (final p in (payload['parts'] as List? ?? [])) {
      out.addAll(_pdfPartsFrom(p as Map<String,dynamic>));
    }
    return out;
  }

  /// Fetch the PDF for a known statement (any bank) using the stored Gmail message ID.
  /// Downloads, decrypts, saves to vault, and updates the stored statement record.
  /// Returns the local file path on success, null on failure.
  static Future<String?> fetchStatementPdfByMsgId({
    required String msgId,
    required String bankName,
    String? lastFour,
    String scannedFrom = '',
    List<CardLastFourHint> cardLastFourHints = const [],
    void Function(String)? onProgress,
  }) async {
    final accounts = await tokensForLinkedAccounts();
    if (accounts.isEmpty) return null;
    // Prefer the account that originally scanned this statement
    String token = accounts.first.token;
    for (final a in accounts) {
      if (a.email.toLowerCase() == scannedFrom.toLowerCase()) { token = a.token; break; }
    }

    onProgress?.call('Fetching $bankName statement from Gmail...');
    final res = await http.get(
      Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId?format=full'),
      headers: {'Authorization': 'Bearer $token'},
    ).timeout(const Duration(seconds: 20), onTimeout: () => http.Response('{}', 408));
    if (res.statusCode != 200) {
      onProgress?.call('Failed to fetch email (status ${res.statusCode})');
      return null;
    }

    final msg = jsonDecode(res.body) as Map<String, dynamic>;
    final payload = msg['payload'] as Map<String, dynamic>? ?? {};
    final pdfs = _pdfPartsFrom(payload);
    if (pdfs.isEmpty) {
      onProgress?.call('No PDF attachment found in $bankName email');
      return null;
    }

    final candidates = await _buildPdfPasswordCandidates(bankName, lastFour, cardLastFourHints);
    final safeBank = bankName.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
    final epochMs = int.tryParse(msg['internalDate']?.toString() ?? '') ?? 0;
    final emailDate = epochMs > 0 ? DateTime.fromMillisecondsSinceEpoch(epochMs) : DateTime.now();

    // Score each PDF attachment — HSBC emails have a general-info PDF first and the
    // actual statement second. We pick the one with the most billing fields present.
    int bestScore = -1;
    List<int>? bestBytes;
    Map<String, dynamic> bestEx = {};
    String? usedPassword;

    for (int pi = 0; pi < pdfs.length; pi++) {
      final pdf = pdfs[pi];
      final attachId = pdf['attachmentId'] as String? ?? '';
      if (attachId.isEmpty) continue;

      onProgress?.call('Checking attachment ${pi + 1} of ${pdfs.length}...');
      final bytes = await _downloadAttachmentBytes(token, msgId, attachId);
      if (bytes.isEmpty) continue;

      final result = StatementPdfService.tryDecryptWithResult(bytes, candidates);
      if (result == null) {
        // Encrypted but can't decrypt — keep as last-resort fallback (score 0)
        if (bestBytes == null) { bestBytes = bytes; bestScore = 0; }
        continue;
      }

      // Skip T&C / general-info PDFs
      if (!StatementPdfService.looksLikeStatementPdf(result.text)) {
        // ignore: avoid_print
        print('[FetchPDF] $bankName: attachment ${pi+1} skipped — not a statement');
        continue;
      }

      final ex = StatementPdfService.extractAllStatementData(result.text, bankName);
      // Score by number of meaningful billing fields present
      int score = 0;
      if (ex['totalDue']    != null) score += 3;
      if (ex['dueDate']     != null) score += 3;
      if (ex['lastFour']    != null) score += 2;
      if (ex['minimumDue']  != null) score += 1;
      if (ex['billingMonth']!= null) score += 1;

      // ignore: avoid_print
      print('[FetchPDF] $bankName: attachment ${pi+1} score=$score fields=${ex.keys.where((k) => ex[k] != null).join(",")}');

      if (score > bestScore) {
        bestScore = score;
        bestBytes = bytes;
        bestEx = ex;
        usedPassword = result.usedPassword;
      }
    }

    if (bestBytes == null) {
      onProgress?.call('Could not extract PDF from $bankName email');
      return null;
    }

    final month = bestEx['billingMonth'] as int? ?? emailDate.month;
    final year  = bestEx['billingYear']  as int? ?? emailDate.year;

    // Save winning PDF to vault
    final docsDir = await getApplicationDocumentsDirectory();
    final vaultDir = Directory('${docsDir.path}/virel_vault/Financial_Assets/Credit_Card_Statements');
    await vaultDir.create(recursive: true);
    final fname = _stmtFilename(safeBank, month, year, 'pdf');
    final dest  = File('${vaultDir.path}/$fname');
    await dest.writeAsBytes(bestBytes!);
    onProgress?.call('Saved $fname to Vault (score=$bestScore)');

    // Register in vault index
    final stat = await dest.stat();
    final vaultDoc = <String, dynamic>{
      'id': fname, 'name': _stmtDisplayName(bankName, month, year),
      'originalName': fname, 'tab': 'Financial_Assets',
      'subFolder': 'Credit_Card_Statements',
      'path': dest.path, 'ext': 'pdf', 'size': stat.size,
      'addedAt': DateTime.now().toIso8601String(),
      'driveFileId': null, 'driveWebViewLink': null,
    };
    final existingDocs = await StorageService.loadVaultDocs();
    if (!existingDocs.any((e) => e['originalName'] == fname)) {
      await StorageService.saveVaultDocs([vaultDoc, ...existingDocs]);
    }

    // Cache passwords + update stored statement record
    if (usedPassword != null) {
      await _cacheHsbcLast6IfNew(bankName, lastFour, usedPassword);
      await _cacheHdfcLast4IfNew(bankName, usedPassword);
    }
    final canon = BankNameUtils.canonical(bankName);
    final stmts = await StorageService.loadStatements();
    final updated = stmts.map((s) {
      if (BankNameUtils.canonical(s.bankName) == canon && s.gmailMessageId == msgId) {
        return s.copyWith(pdfLocalPath: dest.path);
      }
      return s;
    }).toList();
    await StorageService.saveStatements(updated);

    return dest.path;
  }

  /// Pull HSBC credit card statement PDF from ALL linked Gmail accounts,
  /// save to Vault (Financial_Assets/Credit_Card_Statements), and update stored statement.
  static Future<({bool found, String summary})> pullHsbcStatementToVault({
    void Function(String)? onProgress,
    List<CardLastFourHint> cardLastFourHints = const [],
  }) async {
    final accounts = await tokensForLinkedAccounts();
    if (accounts.isEmpty) return (found: false, summary: 'No Gmail accounts connected');

    const query =
        'from:(hsbc.co.in OR mail.hsbc.co.in OR creditcardstatement.hsbc.co.in '
        'OR hsbcnet.com OR statements@hsbc.co.in) '
        'subject:"credit card statement" newer_than:12m';

    for (final (:email, :token) in accounts) {
      onProgress?.call('Searching $email for HSBC statement...');
      try {
        final res = await http.get(
          Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
              '?q=${Uri.encodeComponent(query)}&maxResults=10'),
          headers: {'Authorization': 'Bearer $token'},
        ).timeout(const Duration(seconds: 10), onTimeout: () => http.Response('{}', 408));
        if (res.statusCode != 200) { onProgress?.call('  $email: auth error ${res.statusCode}'); continue; }
        final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
        if (msgs.isEmpty) { onProgress?.call('  $email: no HSBC emails'); continue; }
        onProgress?.call('  $email: found ${msgs.length} HSBC email(s)');

        // Sort newest first using internalDate
        final metaBatch = await _fetchMetadataBatch(
          messageIds: msgs.take(5).toList(), token: token,
          headers: ['subject', 'from'], fullFormat: false,
        );
        // Fetch full messages sorted by date (Gmail returns newest first already)
        for (final meta in metaBatch) {
          final msgId = meta['id'] as String? ?? '';
          if (msgId.isEmpty) continue;
          final full = await http.get(
            Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/$msgId?format=full'),
            headers: {'Authorization': 'Bearer $token'},
          ).timeout(const Duration(seconds: 15), onTimeout: () => http.Response('{}', 408));
          if (full.statusCode != 200) continue;
          final msg = jsonDecode(full.body) as Map<String, dynamic>;
          final epochMs = int.tryParse(msg['internalDate']?.toString() ?? '') ?? 0;
          final emailDate = epochMs > 0 ? DateTime.fromMillisecondsSinceEpoch(epochMs) : null;
          final subject = ((msg['payload']?['headers'] as List?) ?? [])
              .cast<Map>().firstWhere((h) => h['name'] == 'Subject', orElse: () => {})['value'] as String? ?? '';
          onProgress?.call('  Trying: $subject (${emailDate?.month}/${emailDate?.year})');

          final pdfs = _pdfPartsFrom(msg['payload'] as Map<String, dynamic>? ?? {});
          if (pdfs.isEmpty) { onProgress?.call('  No PDF in this email'); continue; }

          for (final pdf in pdfs) {
            final filename = pdf['filename'] as String;
            final attachId = pdf['attachmentId'] as String;
            onProgress?.call('  Downloading ${filename.isNotEmpty ? filename : "HSBC_statement.pdf"}...');
            final bytes = await _downloadAttachmentBytes(token, msgId, attachId);
            if (bytes.isEmpty) { onProgress?.call('  Download empty'); continue; }

            // Try to decrypt with known passwords
            final hints = cardLastFourHints.where((h) => h.bankName.toLowerCase().contains('hsbc')).toList();
            final passwords = await _buildPdfPasswordCandidates('HSBC', null, hints);
            final result = StatementPdfService.tryDecryptWithResult(bytes, passwords);

            // Save to vault regardless of decrypt success
            final docsDir = await getApplicationDocumentsDirectory();
            final vaultDir = Directory('${docsDir.path}/virel_vault/Financial_Assets/Credit_Card_Statements');
            await vaultDir.create(recursive: true);
            final month = result != null ? (StatementPdfService.extractAllStatementData(result.text, 'HSBC')['billingMonth'] as int?) : emailDate?.month;
            final year  = result != null ? (StatementPdfService.extractAllStatementData(result.text, 'HSBC')['billingYear']  as int?) : emailDate?.year;
            final fname = _stmtFilename('HSBC', month, year ?? DateTime.now().year, 'pdf');
            final dest  = File('${vaultDir.path}/$fname');
            await dest.writeAsBytes(bytes);
            final stat = await dest.stat();
            final d    = DateTime.now();
            final vaultDoc = <String, dynamic>{
              'id': fname, 'name': _stmtDisplayName('HSBC', month, year ?? d.year), 'originalName': fname,
              'tab': 'Financial_Assets', 'subFolder': 'Credit_Card_Statements',
              'path': dest.path, 'ext': 'pdf', 'size': stat.size,
              'addedAt': d.toIso8601String(), 'driveFileId': null, 'driveWebViewLink': null,
            };
            final existingDocs = await StorageService.loadVaultDocs();
            if (!existingDocs.any((e) => e['originalName'] == fname)) {
              await StorageService.saveVaultDocs([vaultDoc, ...existingDocs]);
            }
            onProgress?.call('  ✓ Saved $fname to Vault');

            // Update stored statement record so the card screen shows the correct month
            if (result != null) {
              final ex = StatementPdfService.extractAllStatementData(result.text, 'HSBC');
              await _cacheHsbcLast6IfNew('HSBC', ex['lastFour'] as String?, result.usedPassword);
              final info = StatementInfo(
                bankName: 'HSBC', lastFour: ex['lastFour'] as String?,
                billingMonth: ex['billingMonth'] as int?, billingYear: ex['billingYear'] as int?,
                totalDue: ex['totalDue'] as double?, minimumDue: ex['minimumDue'] as double?,
                dueDate: ex['dueDate'] as DateTime?, creditLimit: ex['creditLimit'] as double?,
                rewardPoints: ex['rewardPoints'] as int?,
                statementPeriodFrom: ex['statementPeriodFrom'] as DateTime?,
                statementPeriodTo: ex['statementPeriodTo'] as DateTime?,
                emailSubject: subject, emailDate: emailDate,
                pdfLocalPath: dest.path,
              );
              // Save as the authoritative HSBC statement
              final existing = await StorageService.loadStatements();
              final filtered = existing.where((s) => BankNameUtils.canonical(s.bankName) != 'HSBC').toList();
              final record = StatementRecord(
                id: const Uuid().v4(),
                bankName: 'HSBC', cardName: '', lastFour: info.lastFour, totalDue: info.totalDue,
                minimumDue: info.minimumDue, dueDate: info.dueDate, creditLimit: info.creditLimit,
                billingMonth: info.billingMonth, billingYear: info.billingYear,
                rewardPoints: info.rewardPoints, emailSubject: subject,
                statementPeriodFrom: info.statementPeriodFrom, statementPeriodTo: info.statementPeriodTo,
                pdfLocalPath: dest.path, fetchedAt: d,
              );
              await StorageService.saveStatements([...filtered, record]);
              onProgress?.call('  ✓ Statement record updated (${info.billingMonth}/${info.billingYear})');
            } else {
              onProgress?.call('  PDF saved but could not decrypt — check HSBC password in Settings');
            }
            return (found: true, summary: '✓ HSBC statement saved: $fname');
          }
        }
      } catch (e) {
        onProgress?.call('  Error in $email: $e');
      }
    }
    return (found: false, summary: 'No HSBC PDF found in any linked Gmail account');
  }

  /// Scans ALL linked accounts for NPS statement emails, downloads PDFs,
  /// saves to Vault (Tax_Documents / NPS_Contributions).
  static Future<({int count, String summary})> scanNpsStatements({
    void Function(String)? onProgress,
  }) async {
    const query =
        '(subject:"PRAN" OR subject:"NPS" OR subject:"national pension" '
        'OR subject:"pension account statement" OR subject:"NPS account statement" '
        'OR subject:"NPS contribution") '
        'OR (from:npscra.nsdl.co.in OR from:cra-nsdl.com OR from:karvyfintech.com) '
        'newer_than:6m';

    final accounts = await tokensForLinkedAccounts();
    if (accounts.isEmpty) return (count: 0, summary: '');

    int total = 0;
    int saved = 0;
    for (final (:email, :token) in accounts) {
      try {
        final res = await http.get(
          Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
              '?q=${Uri.encodeComponent(query)}&maxResults=20'),
          headers: {'Authorization': 'Bearer $token'},
        );
        if (res.statusCode != 200) continue;
        final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
        total += msgs.length;
        // Download latest NPS PDF — or save email body if no PDF attachment
        for (final m in msgs.take(3)) {
          final full = await http.get(
            Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/${m["id"]}?format=full'),
            headers: {'Authorization': 'Bearer $token'},
          );
          if (full.statusCode != 200) continue;
          final msg  = jsonDecode(full.body) as Map<String,dynamic>;
          final pdfs = _pdfPartsFrom(msg['payload'] as Map<String,dynamic>? ?? {});
          if (pdfs.isNotEmpty) {
            for (final pdf in pdfs) {
              final bytes = await _downloadAttachmentBytes(token, m['id'] as String, pdf['attachmentId'] as String);
              if (bytes.isEmpty) continue;
              await _saveToVault(bytes, pdf['filename'] as String, 'Tax_Documents', 'NPS_Contributions');
              saved++;
              onProgress?.call('NPS PDF saved to Vault from $email');
              break;
            }
          }
          if (saved > 0) break;
        }
      } catch (_) {}
    }
    return (
      count: total,
      summary: total == 0 ? '' : '${total} NPS email${total > 1 ? "s" : ""}${saved > 0 ? " · $saved PDF${saved > 1 ? "s" : ""} saved to Vault" : ""}',
    );
  }

  /// Scans ALL linked accounts for loan/EMI statement emails, downloads PDFs,
  /// saves to Vault (Tax_Documents / Home_Loan_24b).
  static Future<({int count, String summary})> scanLoansEmi({
    void Function(String)? onProgress,
  }) async {
    const query =
        '(from:tatacapital.com OR from:tcfsl.com OR from:bajajfinserv.in OR '
        'from:lichousing.com OR from:indiabulls.com OR from:pnbhousingfinance.com) '
        'OR (subject:"EMI" OR subject:"loan statement" OR subject:"home loan" '
        'OR subject:"car loan" OR subject:"personal loan" OR subject:"loan account" '
        'OR subject:"monthly installment" OR subject:"outstanding loan" '
        'OR subject:"loan repayment" OR subject:"housing loan" '
        'OR subject:"Tata Capital") newer_than:6m';

    final accounts = await tokensForLinkedAccounts();
    if (accounts.isEmpty) return (count: 0, summary: '');

    int total = 0;
    int saved = 0;
    for (final (:email, :token) in accounts) {
      try {
        final res = await http.get(
          Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
              '?q=${Uri.encodeComponent(query)}&maxResults=50'),
          headers: {'Authorization': 'Bearer $token'},
        );
        if (res.statusCode != 200) continue;
        final msgs = (jsonDecode(res.body)['messages'] as List?) ?? [];
        total += msgs.length;
        // Download latest 3 loan PDFs — or save email body if no PDF attachment
        int acctSaved = 0;
        for (final m in msgs.take(5)) {
          if (acctSaved >= 3) break;
          final full = await http.get(
            Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages/${m["id"]}?format=full'),
            headers: {'Authorization': 'Bearer $token'},
          );
          if (full.statusCode != 200) continue;
          final msg  = jsonDecode(full.body) as Map<String,dynamic>;
          final pdfs = _pdfPartsFrom(msg['payload'] as Map<String,dynamic>? ?? {});
          if (pdfs.isNotEmpty) {
            for (final pdf in pdfs) {
              final bytes = await _downloadAttachmentBytes(token, m['id'] as String, pdf['attachmentId'] as String);
              if (bytes.isEmpty) continue;
              await _saveToVault(bytes, pdf['filename'] as String, 'Tax_Documents', 'Home_Loan_24b');
              saved++; acctSaved++;
              onProgress?.call('Loan PDF saved to Vault from $email');
              break;
            }
          } else {
            // No PDF — save email body as HTML
            final body = _decodeBody(msg['payload'] as Map<String,dynamic>? ?? {});
            if (body.isNotEmpty) {
              final headers = (msg['payload']?['headers'] as List?) ?? [];
              String subject = 'Loan_EMI';
              for (final h in headers) {
                if ((h['name'] as String).toLowerCase() == 'subject') {
                  subject = (h['value'] as String).replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');
                  break;
                }
              }
              final fname = '${subject}_${DateTime.now().millisecondsSinceEpoch}.html';
              await _saveToVault(utf8.encode(body), fname, 'Tax_Documents', 'Home_Loan_24b');
              saved++; acctSaved++;
              onProgress?.call('Loan email saved to Vault from $email');
            }
          }
        }
      } catch (_) {}
    }
    return (
      count: total,
      summary: total == 0 ? '' : '${total} loan/EMI email${total > 1 ? "s" : ""}${saved > 0 ? " · $saved PDF${saved > 1 ? "s" : ""} saved to Vault" : ""}',
    );
  }

  // -- New feature: scan subscription invoices -------------------------------

  static Future<List<SubscriptionInvoice>> scanSubscriptionInvoices({
    void Function(String)? onProgress,
  }) async {
    final token = await getAccessTokenForScan();
    if (token == null) return [];

    // OTT platforms + general subscriptions using real sender domains
    const query =
        '(from:netflix.com OR from:amazon.com OR from:amazon.in OR '
        'from:hotstar.com OR from:disneyplus.com OR from:spotify.com OR '
        'from:primevideo.com OR from:apple.com OR from:youtube.com OR '
        'from:jiosaavn.com OR from:zee5.com OR from:sonyliv.com) '
        'OR (subject:invoice OR subject:receipt OR subject:"subscription renewed" '
        'OR subject:"auto-renewal" OR subject:"charged" OR subject:"membership renewed" '
        'OR subject:"your plan" OR subject:"billing" OR subject:"payment for") '
        'newer_than:90d';

    onProgress?.call('Searching subscription invoices...');
    final listRes = await http.get(
      Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
          '?q=${Uri.encodeComponent(query)}&maxResults=30'),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (listRes.statusCode != 200) return [];
    final messages = (jsonDecode(listRes.body)['messages'] as List?) ?? [];
    if (messages.isEmpty) return [];

    final full = await _fetchMetadataBatch(
        messageIds: messages, token: token, headers: ['subject', 'from'], fullFormat: true, batchSize: 10);

    final results = <SubscriptionInvoice>[];
    for (final msg in full) {
      final headers = (msg['payload']?['headers'] as List?) ?? [];
      String subject = '', from = '';
      for (final h in headers) {
        if (h['name'] == 'Subject') subject = h['value'] ?? '';
        if (h['name'] == 'From') from = h['value'] ?? '';
      }
      final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
      final bodyText = _stripHtml(rawBody);
      final snippet = '$subject\n${bodyText.substring(0, bodyText.length.clamp(0, 800))}';

      try {
        final geminiResp = await GeminiService.chat(
          history: [{'role': 'user', 'text': 'Email from: $from\nEmail:\n$snippet\n\n'
              'Is this a subscription invoice/renewal for a digital service (streaming, software, gym, etc.)? '
              'Output ONLY JSON (no markdown):\n'
              '{"service":"Netflix","amount":649,"date":"YYYY-MM-DD"}\n'
              'If not a subscription invoice output {}.'}],
          maxOutputTokens: 150,
        );
        final cleaned = geminiResp.trim()
            .replaceAll(RegExp(r'^```[a-z]*\n?'), '')
            .replaceAll(RegExp(r'\n?```$'), '')
            .trim();
        final Map<String, dynamic> parsed = jsonDecode(cleaned);
        final service = parsed['service'] as String? ?? '';
        if (service.isEmpty) continue;
        final date = DateTime.tryParse(parsed['date'] as String? ?? '') ?? DateTime.now();
        results.add(SubscriptionInvoice(
          service: service,
          amount: (parsed['amount'] as num?)?.toDouble() ?? 0,
          date: date,
        ));
      } catch (_) {}
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('scanned_subscriptions', jsonEncode(results.map((r) => r.toJson()).toList()));
    return results;
  }

  // -- New feature: scan e-commerce purchase receipts ------------------------

  static Future<List<PurchaseReceipt>> scanPurchaseReceipts({
    void Function(String)? onProgress,
  }) async {
    final token = await getAccessTokenForScan();
    if (token == null) return [];

    const query =
        '(from:flipkart.com OR from:amazon.in OR from:myntra.com OR from:ajio.com '
        'OR from:meesho.com OR from:nykaa.com) '
        '(subject:"order confirmed" OR subject:"order placed" OR subject:"shipped" '
        'OR subject:"invoice") newer_than:30d';

    onProgress?.call('Searching purchase receipts...');
    final listRes = await http.get(
      Uri.parse('https://gmail.googleapis.com/gmail/v1/users/me/messages'
          '?q=${Uri.encodeComponent(query)}&maxResults=20'),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (listRes.statusCode != 200) return [];
    final messages = (jsonDecode(listRes.body)['messages'] as List?) ?? [];
    if (messages.isEmpty) return [];

    final full = await _fetchMetadataBatch(
        messageIds: messages, token: token, headers: ['subject', 'from'], fullFormat: true, batchSize: 5);

    final results = <PurchaseReceipt>[];
    for (final msg in full) {
      final headers = (msg['payload']?['headers'] as List?) ?? [];
      String subject = '', from = '';
      for (final h in headers) {
        if (h['name'] == 'Subject') subject = h['value'] ?? '';
        if (h['name'] == 'From') from = h['value'] ?? '';
      }
      final rawBody = _decodeBody(msg['payload'] as Map<String, dynamic>? ?? {});
      final bodyText = _stripHtml(rawBody);
      final snippet = '$subject\n${bodyText.substring(0, bodyText.length.clamp(0, 1500))}';

      try {
        final geminiResp = await GeminiService.chat(
          history: [{'role': 'user', 'text': 'Email from: $from\nEmail:\n$snippet\n\n'
              'Extract purchase details. Output ONLY JSON (no markdown):\n'
              '{"merchant":"Flipkart","itemName":"Samsung Galaxy Buds","price":3999,'
              '"orderDate":"YYYY-MM-DD","returnByDate":"YYYY-MM-DD"}\n'
              'Estimate returnByDate as orderDate + 10 days if not mentioned. '
              'If not a purchase receipt output {}.'}],
          maxOutputTokens: 200,
        );
        final cleaned = geminiResp.trim()
            .replaceAll(RegExp(r'^```[a-z]*\n?'), '')
            .replaceAll(RegExp(r'\n?```$'), '')
            .trim();
        final Map<String, dynamic> parsed = jsonDecode(cleaned);
        final itemName = parsed['itemName'] as String? ?? '';
        if (itemName.isEmpty) continue;
        final orderDate = DateTime.tryParse(parsed['orderDate'] as String? ?? '') ?? DateTime.now();
        final returnByDate = DateTime.tryParse(parsed['returnByDate'] as String? ?? '')
            ?? orderDate.add(const Duration(days: 10));
        results.add(PurchaseReceipt(
          merchant: parsed['merchant'] as String? ?? '',
          itemName: itemName,
          price: (parsed['price'] as num?)?.toDouble() ?? 0,
          orderDate: orderDate,
          returnByDate: returnByDate,
        ));
      } catch (_) {}
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('tracked_purchases', jsonEncode(results.map((r) => r.toJson()).toList()));
    return results;
  }

  static Future<List<PurchaseReceipt>> loadSavedPurchases() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('tracked_purchases');
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list.map((j) => PurchaseReceipt.fromJson(j as Map<String, dynamic>)).toList();
    } catch (_) { return []; }
  }
}
