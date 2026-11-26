import 'package:aves/bird_companion/core/models/photo_models.dart';
import 'package:aves/bird_companion/core/models/review_models.dart';
import 'package:aves/bird_companion/features/review/presentation/review_edit_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('识别修改页支持候选鸟种和人工标签', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      const MaterialApp(
        home: ReviewEditPage(
          keepState: KeepState.keep,
          species: '普通翠鸟',
          score: '4.5',
          tags: '湿地, 翠鸟',
          initialCandidates: [
            SpeciesCandidate(
              speciesId: 'kingfisher',
              name: '普通翠鸟',
              confidence: .92,
            ),
            SpeciesCandidate(
              speciesId: 'egret',
              name: '白鹭',
              confidence: .73,
            ),
          ],
        ),
      ),
    );

    expect(find.text('普通翠鸟'), findsWidgets);
    expect(find.text('白鹭'), findsOneWidget);
    // 候选不再给百分比，只给把握档：第一名「很可能」，后面的「也可能」。
    expect(find.text('很可能'), findsOneWidget);
    expect(find.text('也可能'), findsOneWidget);
    expect(find.textContaining('%'), findsNothing);
    expect(find.text('很有把握'), findsNothing);
    expect(find.text('比较有把握'), findsNothing);
    expect(find.text('湿地'), findsOneWidget);
    expect(find.text('翠鸟'), findsOneWidget);

    await tester.tap(find.text('白鹭'));
    await tester.pump();
    expect(
      find.byIcon(Icons.radio_button_checked_rounded),
      findsOneWidget,
    );

    await tester.ensureVisible(find.text('添加标签'));
    await tester.tap(find.text('添加标签'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '飞行');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '添加'));
    await tester.pumpAndSettle();

    expect(find.text('飞行'), findsOneWidget);
    expect(find.text('保存修改'), findsOneWidget);
  });

  testWidgets('先放着以后再定：带着未标记状态返回，已经填的鸟种不丢', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    ReviewEditResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await Navigator.of(context).push<ReviewEditResult>(
                MaterialPageRoute(
                  builder: (_) => const ReviewEditPage(
                    keepState: KeepState.keep,
                    species: '白鹭',
                    score: '',
                    tags: '',
                    initialCandidates: [],
                  ),
                ),
              );
            },
            child: const Text('打开'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    final pending = find.byKey(const Key('review-edit-keep-pending'));
    await tester.ensureVisible(pending);
    await tester.tap(pending);
    await tester.pumpAndSettle();

    expect(result?.keepState, KeepState.pending);
    expect(result?.species, '白鹭');
  });
}
