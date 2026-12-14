import 'dart:convert';
import 'package:flutter/material.dart';

class ForAiChartEntry {
  final String label;
  final double value;
  final double? maxValue;

  const ForAiChartEntry({
    required this.label,
    required this.value,
    this.maxValue,
  });
}

class ForAiChartSpec {
  final String type; // 'bar' | 'progress' | 'breakdown'
  final String title;
  final String subtitle;
  final String unit;
  final List<ForAiChartEntry> items;

  const ForAiChartSpec({
    required this.type,
    required this.title,
    this.subtitle = '',
    this.unit = '',
    required this.items,
  });

  double get effectiveMax {
    var peak = 1.0;
    for (final item in items) {
      final candidate = item.maxValue ?? item.value;
      if (candidate > peak) peak = candidate;
    }
    return peak;
  }

  double get totalValue => items.fold<double>(0, (sum, item) => sum + item.value);
}

/// Parses structured ` ```forai-chart ` JSON blocks embedded inside a For AI note.
List<ForAiChartSpec> extractForAiCharts(String body) {
  final regex = RegExp(
    r'```forai-chart\s*\r?\n([\s\S]*?)```',
    multiLine: true,
  );
  final specs = <ForAiChartSpec>[];
  for (final match in regex.allMatches(body)) {
    final raw = match.group(1)?.trim() ?? '';
    if (raw.isEmpty) continue;
    try {
      final map = jsonDecode(raw);
      if (map is! Map) continue;
      final rawItems = map['items'];
      if (rawItems is! List || rawItems.isEmpty) continue;
      final entries = <ForAiChartEntry>[];
      for (final rawEntry in rawItems) {
        if (rawEntry is! Map) continue;
        final label = rawEntry['label']?.toString().trim() ?? '';
        final numVal = rawEntry['value'];
        if (label.isEmpty || numVal is! num) continue;
        final maxRaw = rawEntry['maxValue'];
        entries.add(
          ForAiChartEntry(
            label: label,
            value: numVal.toDouble(),
            maxValue: maxRaw is num && maxRaw > 0 ? maxRaw.toDouble() : null,
          ),
        );
      }
      if (entries.isEmpty) continue;
      specs.add(
        ForAiChartSpec(
          type: map['type']?.toString() ?? 'bar',
          title: map['title']?.toString().trim().isNotEmpty == true
              ? map['title'].toString().trim()
              : 'AI 요약 차트',
          subtitle: map['subtitle']?.toString().trim() ?? '',
          unit: map['unit']?.toString().trim() ?? '',
          items: entries,
        ),
      );
    } catch (_) {}
  }
  return specs;
}

/// Renders an AI-generated summary chart card inside the For AI note view.
class ForAiChartCard extends StatelessWidget {
  final ForAiChartSpec spec;

  const ForAiChartCard({super.key, required this.spec});

  static const _palette = [
    Color(0xFFD4884E),
    Color(0xFF168A76),
    Color(0xFF3B82F6),
    Color(0xFF8B5CF6),
    Color(0xFFBFAEA0),
  ];

  String _fmt(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(1);

  @override
  Widget build(BuildContext context) {
    final maxVal = spec.effectiveMax;
    final unit = spec.unit.isNotEmpty ? ' ${spec.unit}' : '';
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF181512),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF3A3028)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.bar_chart_rounded, size: 17, color: Color(0xFFD4884E)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  spec.title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFF5EFE6),
                  ),
                ),
              ),
              Text(
                '합계 ${_fmt(spec.totalValue)}$unit',
                style: const TextStyle(
                  fontSize: 11,
                  color: Color(0xFFBFAEA0),
                ),
              ),
            ],
          ),
          if (spec.subtitle.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              spec.subtitle,
              style: const TextStyle(fontSize: 11.5, color: Color(0xFFBFAEA0)),
            ),
          ],
          const SizedBox(height: 12),
          for (var i = 0; i < spec.items.length; i++) ...[
            Builder(
              builder: (context) {
                final item = spec.items[i];
                final ratio = (item.value / (item.maxValue ?? maxVal)).clamp(0.0, 1.0);
                final color = _palette[i % _palette.length];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.label,
                              style: const TextStyle(
                                fontSize: 12,
                                color: Color(0xFFF5EFE6),
                              ),
                            ),
                          ),
                          Text(
                            '${_fmt(item.value)}$unit (${(ratio * 100).round()}%)',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFFBFAEA0),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: ratio,
                          minHeight: 7,
                          backgroundColor: const Color(0xFF2B241E),
                          valueColor: AlwaysStoppedAnimation<Color>(color),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}
