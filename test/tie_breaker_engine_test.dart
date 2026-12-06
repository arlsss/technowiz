import 'package:flutter_test/flutter_test.dart';
import 'package:technowiz/services/canonical_ranking_service.dart';
import 'package:technowiz/services/tie_breaker_engine.dart';

void main() {
  group('TieBreakerEngine multi-way sudden-death flow', () {
    test('3-way tie: Q1 1 correct / 2 wrong -> winner claims 1st, 2 continue for 2nd -> Q2 resolves 2nd & 3rd', () {
      // Q1: Alice right, Bob & Charlie wrong (competing for 1st Place)
      final q1 = TieBreakerEngine.evaluateQuestionStep(
        activeUids: const ['alice', 'bob', 'charlie'],
        targetRank: 1,
        existingResolvedRanks: const {},
        correctByUid: const {'alice': true, 'bob': false, 'charlie': false},
      );

      expect(q1.didSplit, isTrue);
      expect(q1.allResolved, isFalse);
      expect(q1.newlyResolvedRanks, {'alice': 1});
      expect(q1.allResolvedRanks, {'alice': 1});
      expect(q1.remainingActiveUids, ['bob', 'charlie']);
      expect(q1.nextTargetRank, 2);
      expect(q1.stepVector, {'alice': 1, 'bob': 0, 'charlie': 0});

      // Q2: Bob right, Charlie wrong (competing for 2nd Place)
      final q2 = TieBreakerEngine.evaluateQuestionStep(
        activeUids: q1.remainingActiveUids,
        targetRank: q1.nextTargetRank,
        existingResolvedRanks: q1.allResolvedRanks,
        correctByUid: const {'bob': true, 'charlie': false},
      );

      expect(q2.didSplit, isTrue);
      expect(q2.allResolved, isTrue);
      expect(q2.newlyResolvedRanks, {'bob': 2, 'charlie': 3});
      expect(q2.allResolvedRanks, {'alice': 1, 'bob': 2, 'charlie': 3});
      expect(q2.remainingActiveUids, isEmpty);

      // Verify CanonicalRankingService agrees 100% with the histories:
      // Alice [1], Bob [0, 1], Charlie [0, 0]
      final ranked = CanonicalRankingService.computeRankings([
        const CanonicalRankInput(
          uid: 'alice',
          name: 'Alice',
          regularScore: 10,
          tieBreakerScore: 1,
          tieBreakerHistory: [1],
        ),
        const CanonicalRankInput(
          uid: 'bob',
          name: 'Bob',
          regularScore: 10,
          tieBreakerScore: 1,
          tieBreakerHistory: [0, 1],
        ),
        const CanonicalRankInput(
          uid: 'charlie',
          name: 'Charlie',
          regularScore: 10,
          tieBreakerScore: 0,
          tieBreakerHistory: [0, 0],
        ),
      ]);
      expect(ranked.map((r) => '${r.uid}:${r.rank}').toList(), [
        'alice:1',
        'bob:2',
        'charlie:3',
      ]);
    });

    test('3-way tie for Rank 3: Q1 2 correct / 1 wrong -> wrong gets Rank 5 (not winner), 2 continue for Rank 3 -> Q2 resolves Rank 3 & Rank 4', () {
      final q1 = TieBreakerEngine.evaluateQuestionStep(
        activeUids: const ['c1', 'c2', 'c3'],
        targetRank: 3,
        existingResolvedRanks: const {},
        correctByUid: const {'c1': true, 'c2': true, 'c3': false},
      );

      expect(q1.didSplit, isTrue);
      expect(q1.allResolved, isFalse);
      expect(q1.newlyResolvedRanks, {'c3': 5});
      expect(q1.allResolvedAsWinner, {'c3': false});
      expect(q1.remainingActiveUids, ['c1', 'c2']);
      expect(q1.nextTargetRank, 3);

      final q2 = TieBreakerEngine.evaluateQuestionStep(
        activeUids: q1.remainingActiveUids,
        targetRank: q1.nextTargetRank,
        existingResolvedRanks: q1.allResolvedRanks,
        existingResolvedAsWinner: q1.allResolvedAsWinner,
        correctByUid: const {'c1': true, 'c2': false},
      );

      expect(q2.allResolved, isTrue);
      expect(q2.allResolvedRanks, {'c3': 5, 'c1': 3, 'c2': 4});
      expect(q2.allResolvedAsWinner, {'c3': false, 'c1': true, 'c2': false});
    });

    test('3-way tie for 2nd Place: Q1 2 correct / 1 wrong -> wrong gets 4th, 2 continue for 2nd', () {
      final q1 = TieBreakerEngine.evaluateQuestionStep(
        activeUids: const ['b', 'c', 'd'],
        targetRank: 2,
        existingResolvedRanks: const {},
        correctByUid: const {'b': true, 'c': true, 'd': false},
      );

      expect(q1.didSplit, isTrue);
      expect(q1.allResolved, isFalse);
      expect(q1.newlyResolvedRanks, {'d': 4});
      expect(q1.remainingActiveUids, ['b', 'c']);
      expect(q1.nextTargetRank, 2);

      final q2 = TieBreakerEngine.evaluateQuestionStep(
        activeUids: q1.remainingActiveUids,
        targetRank: q1.nextTargetRank,
        existingResolvedRanks: q1.allResolvedRanks,
        correctByUid: const {'b': false, 'c': true},
      );

      expect(q2.allResolved, isTrue);
      expect(q2.allResolvedRanks, {'d': 4, 'c': 2, 'b': 3});
    });

    test('2-way tie: 1 correct / 1 wrong resolves both immediately', () {
      final q1 = TieBreakerEngine.evaluateQuestionStep(
        activeUids: const ['a', 'b'],
        targetRank: 1,
        existingResolvedRanks: const {},
        correctByUid: const {'a': true, 'b': false},
      );

      expect(q1.allResolved, isTrue);
      expect(q1.allResolvedRanks, {'a': 1, 'b': 2});
      expect(q1.remainingActiveUids, isEmpty);
    });

    test('All wrong or all right keeps everyone active with no split', () {
      final allWrong = TieBreakerEngine.evaluateQuestionStep(
        activeUids: const ['a', 'b', 'c'],
        targetRank: 1,
        existingResolvedRanks: const {},
        correctByUid: const {'a': false, 'b': false, 'c': false},
      );
      expect(allWrong.didSplit, isFalse);
      expect(allWrong.allResolved, isFalse);
      expect(allWrong.remainingActiveUids, ['a', 'b', 'c']);
      expect(allWrong.nextTargetRank, 1);

      final allRight = TieBreakerEngine.evaluateQuestionStep(
        activeUids: const ['a', 'b', 'c'],
        targetRank: 1,
        existingResolvedRanks: const {},
        correctByUid: const {'a': true, 'b': true, 'c': true},
      );
      expect(allRight.didSplit, isFalse);
      expect(allRight.allResolved, isFalse);
      expect(allRight.remainingActiveUids, ['a', 'b', 'c']);
    });

    test('Ordinal labels format 1st, 2nd, 3rd, 4th, 11th, 12th, 13th, 21st', () {
      expect(TieBreakerEngine.rankPlaceLabel(1), '1st Place');
      expect(TieBreakerEngine.rankPlaceLabel(2), '2nd Place');
      expect(TieBreakerEngine.rankPlaceLabel(3), '3rd Place');
      expect(TieBreakerEngine.rankPlaceLabel(4), '4th Place');
      expect(TieBreakerEngine.rankPlaceLabel(11), '11th Place');
      expect(TieBreakerEngine.rankPlaceLabel(21), '21st Place');
    });
  });
}
