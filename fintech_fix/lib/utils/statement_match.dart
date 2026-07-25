import '../models/credit_card.dart';
import '../models/statement_record.dart';
import '../services/gmail_service.dart';
import 'bank_name_utils.dart';

StatementInfo? pickStatementForCard(CreditCard card, Iterable<StatementInfo> statements) {
  final matches =
      statements.where((s) => BankNameUtils.matches(s.bankName, card.bankName)).toList();
  if (matches.isEmpty) return null;
  if (card.lastFour != null && card.lastFour!.isNotEmpty) {
    final exact = matches.where((s) => s.lastFour == card.lastFour).toList();
    if (exact.isNotEmpty) return _bestStatementInfo(exact);
  }
  if (matches.length == 1) return _bestStatementInfo(matches);
  final withFour = matches.where((s) => s.lastFour != null && s.lastFour!.isNotEmpty).toList();
  if (withFour.length == 1) return _bestStatementInfo(withFour);
  return _bestStatementInfo(matches);
}

StatementInfo _bestStatementInfo(List<StatementInfo> list) {
  // Sort descending by statement date so newest wins; fall back to score for same/missing date.
  final sorted = list.toList()
    ..sort((a, b) {
      final aDate = a.statementDate ?? (a.billingYear != null
          ? DateTime(a.billingYear!, a.billingMonth ?? 12)
          : null);
      final bDate = b.statementDate ?? (b.billingYear != null
          ? DateTime(b.billingYear!, b.billingMonth ?? 12)
          : null);
      if (aDate != null && bDate != null) return bDate.compareTo(aDate);
      if (aDate != null) return -1;
      if (bDate != null) return 1;
      // No dates — fall back to richness score
      final aScore = BankNameUtils.statementScore(totalDue: a.totalDue, lastFour: a.lastFour, dueDate: a.dueDate, minimumDue: a.minimumDue);
      final bScore = BankNameUtils.statementScore(totalDue: b.totalDue, lastFour: b.lastFour, dueDate: b.dueDate, minimumDue: b.minimumDue);
      return bScore.compareTo(aScore);
    });
  return sorted.first;
}

StatementRecord? pickStatementRecordForCard(CreditCard card, Iterable<StatementRecord> statements) {
  final matches =
      statements.where((s) => BankNameUtils.matches(s.bankName, card.bankName)).toList();
  if (matches.isEmpty) return null;
  if (card.lastFour != null && card.lastFour!.isNotEmpty) {
    final exact = matches.where((s) => s.lastFour == card.lastFour).toList();
    if (exact.isNotEmpty) return exact.first;
  }
  final withFour = matches.where((s) => s.lastFour != null && s.lastFour!.isNotEmpty).toList();
  if (withFour.length == 1) return withFour.first;
  return matches.first;
}
