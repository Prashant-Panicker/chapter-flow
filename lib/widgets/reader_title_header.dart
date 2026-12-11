import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// Keep both title lines compact, but allow either to be swiped horizontally.
/// A tap reveals both full titles without needing to scroll.
class ReaderTitleHeader extends StatelessWidget {
  const ReaderTitleHeader({
    super.key,
    required this.chapterTitle,
    required this.bookTitle,
  });

  final String chapterTitle;
  final String bookTitle;

  void _showFullTitles(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Chapter details'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(
                chapterTitle,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 12),
              SelectableText(
                bookTitle,
                style: const TextStyle(color: AppTheme.textSecondary),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      hint: 'Swipe either title to read it, or tap to see both full titles',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _showFullTitles(context),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _ScrollableTitle(
              key: ValueKey('chapter:$chapterTitle'),
              title: chapterTitle,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            _ScrollableTitle(
              key: ValueKey('book:$bookTitle'),
              title: bookTitle,
              style: const TextStyle(
                fontSize: 12,
                color: AppTheme.textSecondary,
                fontWeight: FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ScrollableTitle extends StatelessWidget {
  const _ScrollableTitle({
    super.key,
    required this.title,
    required this.style,
  });

  final String title;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      primary: false,
      child: Text(
        title,
        maxLines: 1,
        softWrap: false,
        style: style,
      ),
    );
  }
}
