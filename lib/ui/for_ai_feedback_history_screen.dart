import 'package:flutter/material.dart';

import '../services/for_ai_feedback_history_service.dart';

class ForAiFeedbackHistoryScreen extends StatefulWidget {
  const ForAiFeedbackHistoryScreen({super.key});

  @override
  State<ForAiFeedbackHistoryScreen> createState() =>
      _ForAiFeedbackHistoryScreenState();
}

class _ForAiFeedbackHistoryScreenState
    extends State<ForAiFeedbackHistoryScreen> {
  final _service = ForAiFeedbackHistoryService();
  late Future<List<Map<String, dynamic>>> _history;

  @override
  void initState() {
    super.initState();
    _history = _service.loadMine();
  }

  void _reload() => setState(() => _history = _service.loadMine());

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('내 피드백'),
      actions: [
        IconButton(
          tooltip: '새로고침',
          onPressed: _reload,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: FutureBuilder<List<Map<String, dynamic>>>(
      future: _history,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return _MessageState(
            message: snapshot.error is ForAiFeedbackHistoryException
                ? (snapshot.error as ForAiFeedbackHistoryException).message
                : '피드백을 불러오지 못했어요.',
            onRetry: _reload,
          );
        }
        final items = snapshot.data ?? const [];
        if (items.isEmpty) {
          return const _MessageState(message: '아직 보낸 피드백이 없어요.');
        }
        return RefreshIndicator(
          onRefresh: () async => _reload(),
          child: ListView.separated(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(16),
            itemCount: items.length,
            separatorBuilder: (context, index) => const SizedBox(height: 10),
            itemBuilder: (context, index) {
              final item = items[index];
              final date = DateTime.tryParse(
                item['createdAt']?.toString() ?? '',
              )?.toLocal();
              final status = item['status']?.toString().trim();
              return Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              item['appName']?.toString() ?? 'For AI',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          if (status != null && status.isNotEmpty)
                            Chip(label: Text(status)),
                        ],
                      ),
                      if (date != null)
                        Text(
                          '${date.year}.${date.month.toString().padLeft(2, '0')}.${date.day.toString().padLeft(2, '0')}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      const SizedBox(height: 10),
                      SelectableText(item['message']?.toString() ?? ''),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    ),
  );
}

class _MessageState extends StatelessWidget {
  const _MessageState({required this.message, this.onRetry});

  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          if (onRetry != null) ...[
            const SizedBox(height: 12),
            OutlinedButton(onPressed: onRetry, child: const Text('다시 시도')),
          ],
        ],
      ),
    ),
  );
}
