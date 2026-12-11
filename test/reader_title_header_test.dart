import 'package:chapterflow/widgets/reader_title_header.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const chapter = 'Chapter 116: A very long chapter title that does not fit in the toolbar';
const book = 'The very long novel title that also does not fit in the toolbar';

Widget header({String title = chapter}) => MaterialApp(
      home: Scaffold(
        appBar: AppBar(
          title: ReaderTitleHeader(chapterTitle: title, bookTitle: book),
          actions: const [
            Icon(Icons.text_decrease),
            Icon(Icons.text_increase),
            Icon(Icons.visibility_outlined),
          ],
        ),
      ),
    );

void main() {
  testWidgets('both title lines can scroll independently and reset on change',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(header());

    Finder row(int index) => find.descendant(
          of: find.byType(ReaderTitleHeader),
          matching: find.byType(Scrollable),
        ).at(index);
    ScrollPosition position(int index) =>
        tester.state<ScrollableState>(row(index)).position;

    expect(position(0).maxScrollExtent, greaterThan(0));
    expect(position(1).maxScrollExtent, greaterThan(0));
    await tester.drag(row(0), const Offset(-120, 0));
    await tester.pumpAndSettle();
    expect(position(0).pixels, greaterThan(0));
    expect(position(1).pixels, 0);
    await tester.drag(row(1), const Offset(-100, 0));
    await tester.pumpAndSettle();
    expect(position(1).pixels, greaterThan(0));

    await tester.pumpWidget(header(
      title: 'Chapter 117: Another chapter with a long title to scroll',
    ));
    await tester.pumpAndSettle();
    expect(position(0).pixels, 0);
  });

  testWidgets('tapping title shows complete selectable titles', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(header());
    await tester.tap(find.byType(ReaderTitleHeader));
    await tester.pumpAndSettle();
    expect(find.text('Chapter details'), findsOneWidget);
    final selectable = tester.widgetList<SelectableText>(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(SelectableText),
      ),
    );
    expect(selectable.map((text) => text.data), containsAll([chapter, book]));
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });
}
