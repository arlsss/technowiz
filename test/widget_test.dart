import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:technowiz/services/canonical_ranking_service.dart';
import 'package:technowiz/services/tie_breaker_engine.dart';

void main() {
  test('Core ranking and tie-breaker services produce consistent results', () {
    final rankings = CanonicalRankingService.computeRankings(const [
      CanonicalRankInput(
        uid: 'u1',
        name: 'Alice',
        regularScore: 10,
        tieBreakerScore: 1,
        tieBreakerHistory: [1],
      ),
      CanonicalRankInput(
        uid: 'u2',
        name: 'Bob',
        regularScore: 10,
        tieBreakerScore: 0,
        tieBreakerHistory: [0],
      ),
      CanonicalRankInput(
        uid: 'u3',
        name: 'Cara',
        regularScore: 12,
        tieBreakerScore: 0,
      ),
    ]);

    expect(rankings.map((r) => r.uid).toList(), ['u3', 'u1', 'u2']);
    expect(rankings.map((r) => r.rank).toList(), [1, 2, 3]);

    final eval = TieBreakerEngine.evaluateQuestionStep(
      activeUids: const ['u1', 'u2', 'u3'],
      targetRank: 1,
      existingResolvedRanks: const {},
      correctByUid: const {'u1': true, 'u2': false, 'u3': false},
    );
    expect(eval.allResolvedRanks['u1'], 1);
    expect(eval.remainingActiveUids, ['u2', 'u3']);
    expect(eval.nextTargetRank, 2);
  });

  testWidgets('TechNoWiz widget harness renders cleanly',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('TechNoWiz Ready'))),
      ),
    );

    expect(find.text('TechNoWiz Ready'), findsOneWidget);
  });
}
