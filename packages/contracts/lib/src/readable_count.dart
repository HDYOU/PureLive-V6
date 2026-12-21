part of '../astra_contracts.dart';

/// Heat, viewer and follower counters arrive as raw integers, and a live room
/// with 6649563 heat reads as an unbroken digit run on a phone. Anything below
/// ten thousand is short enough to keep exact; above that the value collapses
/// to 万 or 亿, at most one decimal, and a bare ".0" is dropped.
///
/// The unit is Chinese in every locale on purpose: these numbers come from
/// platforms that report in the same scale, and mixing "6.6M" with 万-format
/// text elsewhere in the card would read worse than one consistent unit.
String readableCount(num? value) {
  if (value == null) return '';
  final rounded = value.round();
  final magnitude = rounded.abs();
  if (magnitude < 10000) return rounded.toString();
  if (magnitude < 100000000) return _scaled(rounded / 10000, '万');
  return _scaled(rounded / 100000000, '亿');
}

String _scaled(double scaled, String unit) {
  final text = scaled.toStringAsFixed(scaled.abs() < 100 ? 1 : 0);
  final trimmed = text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
  return '$trimmed$unit';
}
