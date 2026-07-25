import 'dart:convert';

enum StatementDateQuality { exact, inferred, missing }

class StatementRecord {
  final String id;
  final String bankName;
  final String cardName;
  final String? lastFour;
  final String? cardNetwork; // Visa / Mastercard / RuPay / Amex
  final double? creditLimit;
  final double? totalDue;
  final double? minimumDue;
  final DateTime? dueDate;
  final DateTime? statementDate;
  final int? billingMonth;
  final int? billingYear;
  final String emailSubject;
  final DateTime fetchedAt;
  final int? rewardPoints;
  final StatementDateQuality dateQuality;
  final String? gmailMessageId;
  final String? pdfLocalPath;
  final String? scannedFrom;
  final DateTime? emailDate; // Gmail internalDate — the actual date the email was received
  final DateTime? statementPeriodFrom; // Start of billing period
  final DateTime? statementPeriodTo;   // End of billing period

  StatementRecord({
    required this.id,
    required this.bankName,
    required this.cardName,
    this.lastFour,
    this.cardNetwork,
    this.creditLimit,
    this.totalDue,
    this.minimumDue,
    this.dueDate,
    this.statementDate,
    this.billingMonth,
    this.billingYear,
    required this.emailSubject,
    required this.fetchedAt,
    this.rewardPoints,
    this.dateQuality = StatementDateQuality.missing,
    this.gmailMessageId,
    this.pdfLocalPath,
    this.scannedFrom,
    this.emailDate,
    this.statementPeriodFrom,
    this.statementPeriodTo,
  });

  StatementRecord copyWith({
    String? id,
    String? bankName,
    String? cardName,
    String? lastFour,
    String? cardNetwork,
    double? creditLimit,
    double? totalDue,
    double? minimumDue,
    DateTime? dueDate,
    DateTime? statementDate,
    int? billingMonth,
    int? billingYear,
    String? emailSubject,
    DateTime? fetchedAt,
    int? rewardPoints,
    StatementDateQuality? dateQuality,
    String? gmailMessageId,
    String? pdfLocalPath,
    String? scannedFrom,
    DateTime? emailDate,
    DateTime? statementPeriodFrom,
    DateTime? statementPeriodTo,
  }) => StatementRecord(
    id: id ?? this.id,
    bankName: bankName ?? this.bankName,
    cardName: cardName ?? this.cardName,
    lastFour: lastFour ?? this.lastFour,
    cardNetwork: cardNetwork ?? this.cardNetwork,
    creditLimit: creditLimit ?? this.creditLimit,
    totalDue: totalDue ?? this.totalDue,
    minimumDue: minimumDue ?? this.minimumDue,
    dueDate: dueDate ?? this.dueDate,
    statementDate: statementDate ?? this.statementDate,
    billingMonth: billingMonth ?? this.billingMonth,
    billingYear: billingYear ?? this.billingYear,
    emailSubject: emailSubject ?? this.emailSubject,
    fetchedAt: fetchedAt ?? this.fetchedAt,
    rewardPoints: rewardPoints ?? this.rewardPoints,
    dateQuality: dateQuality ?? this.dateQuality,
    gmailMessageId: gmailMessageId ?? this.gmailMessageId,
    pdfLocalPath: pdfLocalPath ?? this.pdfLocalPath,
    scannedFrom: scannedFrom ?? this.scannedFrom,
    emailDate: emailDate ?? this.emailDate,
    statementPeriodFrom: statementPeriodFrom ?? this.statementPeriodFrom,
    statementPeriodTo: statementPeriodTo ?? this.statementPeriodTo,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'bankName': bankName,
    'cardName': cardName,
    if (lastFour != null) 'lastFour': lastFour,
    if (cardNetwork != null) 'cardNetwork': cardNetwork,
    if (creditLimit != null) 'creditLimit': creditLimit,
    if (totalDue != null) 'totalDue': totalDue,
    if (minimumDue != null) 'minimumDue': minimumDue,
    if (dueDate != null) 'dueDate': dueDate!.toIso8601String(),
    if (statementDate != null) 'statementDate': statementDate!.toIso8601String(),
    if (billingMonth != null) 'billingMonth': billingMonth,
    if (billingYear != null) 'billingYear': billingYear,
    'emailSubject': emailSubject,
    'fetchedAt': fetchedAt.toIso8601String(),
    if (rewardPoints != null) 'rewardPoints': rewardPoints,
    'dateQuality': dateQuality.name,
    if (gmailMessageId != null) 'gmailMessageId': gmailMessageId,
    if (pdfLocalPath != null) 'pdfLocalPath': pdfLocalPath,
    if (scannedFrom != null) 'scannedFrom': scannedFrom,
    if (emailDate != null) 'emailDate': emailDate!.toIso8601String(),
    if (statementPeriodFrom != null) 'statementPeriodFrom': statementPeriodFrom!.toIso8601String(),
    if (statementPeriodTo != null) 'statementPeriodTo': statementPeriodTo!.toIso8601String(),
  };

  factory StatementRecord.fromJson(Map<String, dynamic> j) {
    StatementDateQuality quality;
    switch (j['dateQuality'] as String? ?? 'missing') {
      case 'exact':    quality = StatementDateQuality.exact; break;
      case 'inferred': quality = StatementDateQuality.inferred; break;
      default:         quality = StatementDateQuality.missing;
    }
    return StatementRecord(
      id: j['id'] as String,
      bankName: j['bankName'] as String,
      cardName: j['cardName'] as String? ?? '',
      lastFour: j['lastFour'] as String?,
      cardNetwork: j['cardNetwork'] as String?,
      creditLimit: (j['creditLimit'] as num?)?.toDouble(),
      totalDue: (j['totalDue'] as num?)?.toDouble(),
      minimumDue: (j['minimumDue'] as num?)?.toDouble(),
      dueDate: j['dueDate'] != null ? DateTime.parse(j['dueDate'] as String) : null,
      statementDate: j['statementDate'] != null ? DateTime.parse(j['statementDate'] as String) : null,
      billingMonth: j['billingMonth'] as int?,
      billingYear: j['billingYear'] as int?,
      emailSubject: j['emailSubject'] as String? ?? '',
      fetchedAt: DateTime.parse(j['fetchedAt'] as String),
      rewardPoints: j['rewardPoints'] as int?,
      dateQuality: quality,
      gmailMessageId: j['gmailMessageId'] as String?,
      pdfLocalPath: j['pdfLocalPath'] as String?,
      scannedFrom: j['scannedFrom'] as String?,
      emailDate: j['emailDate'] != null ? DateTime.tryParse(j['emailDate'] as String) : null,
      statementPeriodFrom: j['statementPeriodFrom'] != null ? DateTime.tryParse(j['statementPeriodFrom'] as String) : null,
      statementPeriodTo: j['statementPeriodTo'] != null ? DateTime.tryParse(j['statementPeriodTo'] as String) : null,
    );
  }

  static String listToJson(List<StatementRecord> list) =>
      jsonEncode(list.map((e) => e.toJson()).toList());

  static List<StatementRecord> listFromJson(String raw) {
    final list = jsonDecode(raw) as List;
    final results = <StatementRecord>[];
    for (final e in list) {
      try {
        results.add(StatementRecord.fromJson(e as Map<String, dynamic>));
      } catch (_) {
        // Skip malformed records (schema migration) rather than crashing the whole load
      }
    }
    return results;
  }
}
