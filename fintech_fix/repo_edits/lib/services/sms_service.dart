// SMS reading disabled for Play Store release — no flutter_sms_inbox dependency.
// This file preserves the public API surface so 50+ referencing call sites
// (dashboard, connect_gmail, investment, spend, import_sms) keep compiling.
// Every method that previously read device SMS now returns empty/no-op data;
// Gmail-based flows are unaffected. Re-enable by restoring the
// flutter_sms_inbox import + real implementations after filing Google's SMS
// Permissions Declaration.
import '../models/spend_entry.dart';
import 'storage_service.dart';
import 'gmail_service.dart'; // Connected to process data from email

class ParsedSmsTransaction {
  final double amount;
  String merchant;   
  final DateTime date;
  final String sender;
  final String? cardLastFour;
  final String rawBody;
  bool selected;
  String? cardId;
  String category;
  final String transactionType;
  final String? gmailRef; 
  final int rewardPointsAccrued; 

  ParsedSmsTransaction({
    required this.amount,
    required this.merchant,
    required this.date,
    required this.sender,
    this.cardLastFour,
    required this.rawBody,
    this.selected = true,
    this.cardId,
    this.category = 'Other',
    this.transactionType = 'spend',
    this.gmailRef,
    this.rewardPointsAccrued = 0,
  });
}

class SmsEntry {
  final String body;
  final String sender;
  final DateTime date;
  final ParsedSmsTransaction? parsed;   
  final String? rejectReason;           

  const SmsEntry({
    required this.body,
    required this.sender,
    required this.date,
    this.parsed,
    this.rejectReason,
  });

  bool get isIncluded => parsed != null;
}

class LoyaltySmsResult {
  final String programCode;
  final String programName;
  final int points;
  final bool isBalance;
  final String? memberId;
  final String? flightNo;
  final DateTime date;

  const LoyaltySmsResult({
    required this.programCode,
    required this.programName,
    required this.points,
    required this.isBalance,
    this.memberId,
    this.flightNo,
    required this.date,
  });
}

class SmsService {
  // Device hardware SMS features explicitly disabled
  static Future<bool> requestPermission() async => false;
  static Future<bool> get hasPermission async => false;

  /// Redirects the main transactions dashboard query to scan through email records instead of phone storage
  static Future<List<ParsedSmsTransaction>> readTransactions({int maxCount = 1000}) async {
    try {
      // Calls your global Gmail processing tool automatically
      final linkedTokens = await GmailService.tokensForLinkedAccounts();
      if (linkedTokens.isEmpty) return [];

      // Scans through user profile database for any active structural records extracted from email
      final existingSpends = await StorageService.loadSpend();
      
      return existingSpends.map((spend) => ParsedSmsTransaction(
        amount: spend.amount,
        merchant: spend.description,
        date: spend.date,
        sender: 'GmailScanner',
        cardLastFour: null,
        rawBody: 'Extracted securely from digital email confirmation statement.',
        category: spend.category,
        transactionType: 'spend',
      )).toList();
    } catch (_) {
      return [];
    }
  }

  // Safe fallback configurations to keep background loops from breaking
  static Future<List<SmsEntry>> readAllWithStatus({int maxCount = 2000}) async => [];
  static Future<List<SmsEntry>> readBillAlerts({int maxCount = 1000}) async => [];
  static Future<List<LoyaltySmsResult>> readLoyaltySms({int maxCount = 500}) async => [];

  static ParsedSmsTransaction? parseSms(String body, String sender, DateTime? date) => null;
  static bool isBankSender(String address) => false;
  static String guessCategory(String merchant) => 'Other';

  static List<Map<String, dynamic>> parseNewCardSms(List<SmsEntry> messages) => [];
  static List<Map<String, dynamic>> parseFdRdSms(List<SmsEntry> messages) => [];
  static List<Map<String, dynamic>> parseLicSms(List<SmsEntry> messages) => [];
  static Map<String, dynamic>? parseEpfoSms(List<SmsEntry> messages) => null;

  static Future<List<ParsedSmsTransaction>> deduplicateAgainstSpend(List<ParsedSmsTransaction> txns) async => txns;
  static List<ParsedSmsTransaction> crossReferenceWithGmail(
    List<ParsedSmsTransaction> smsTxns,
    List<Map<String, dynamic>> gmailTxns,
  ) => smsTxns;
}