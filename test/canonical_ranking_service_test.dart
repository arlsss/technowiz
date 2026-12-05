import 'package:flutter_test/flutter_test.dart';
import 'package:technowiz/services/canonical_ranking_service.dart';

void main() {
  group('CanonicalRankingService', () {
    test('3-way tie resolves 1st, then 2nd/3rd without ever colliding with 1st', () {
      // Initial 3-way tie at 10 pts
      final round0 = CanonicalRankingService.computeRankings([
        const CanonicalRankInput(uid: 'a', name: 'Alice', regularScore: 10),
        const CanonicalRankInput(uid: 'b', name: 'Bob', regularScore: 10),
        const CanonicalRankInput(uid: 'c', name: '4TAB BOYS', regularScore: 10),
      ]);
      expect(round0.map((r) => r.rank).toList(), [1, 1, 1]);
      expect(round0.every((r) => r.isTied), isTrue);

      // Round 1: Alice wins (history [1]), Bob & 4TAB BOYS get [0]
      final round1 = CanonicalRankingService.computeRankings([
        const CanonicalRankInput(
          uid: 'a',
          name: 'Alice',
          regularScore: 10,
          tieBreakerScore: 1,
          tieBreakerHistory: [1],
        ),
        const CanonicalRankInput(
          uid: 'b',
          name: 'Bob',
          regularScore: 10,
          tieBreakerScore: 0,
          tieBreakerHistory: [0],
        ),
        const CanonicalRankInput(
          uid: 'c',
          name: '4TAB BOYS',
          regularScore: 10,
          tieBreakerScore: 0,
          tieBreakerHistory: [0],
        ),
      ]);
      expect(round1.firstWhere((r) => r.uid == 'a').rank, 1);
      expect(round1.firstWhere((r) => r.uid == 'a').isTied, isFalse);
      expect(round1.firstWhere((r) => r.uid == 'b').rank, 2);
      expect(round1.firstWhere((r) => r.uid == 'b').isTied, isTrue);
      expect(round1.firstWhere((r) => r.uid == 'c').rank, 2);
      expect(round1.firstWhere((r) => r.uid == 'c').isTied, isTrue);

      // Round 2 (question or manual tie-break): Bob wins [0, 1], 4TAB BOYS gets [0, 0]
      // Even though both Alice and Bob have tieBreakerScore == 1, Alice stays Rank 1!
      final round2 = CanonicalRankingService.computeRankings([
        const CanonicalRankInput(
          uid: 'a',
          name: 'Alice',
          regularScore: 10,
          tieBreakerScore: 1,
          tieBreakerHistory: [1],
        ),
        const CanonicalRankInput(
          uid: 'b',
          name: 'Bob',
          regularScore: 10,
          tieBreakerScore: 1,
          tieBreakerHistory: [0, 1],
        ),
        const CanonicalRankInput(
          uid: 'c',
          name: '4TAB BOYS',
          regularScore: 10,
          tieBreakerScore: 0,
          tieBreakerHistory: [0, 0],
        ),
      ]);
      expect(round2.map((r) => '${r.uid}:${r.rank}').toList(), [
        'a:1',
        'b:2',
        'c:3',
      ]);
      expect(round2.any((r) => r.isTied), isFalse);
    });

    test('Adjacent-score simultaneous ties (20 pts & 19 pts) never collide across brackets', () {
      final ranked = CanonicalRankingService.computeRankings([
        const CanonicalRankInput(
          uid: 'a',
          name: 'A',
          regularScore: 20,
          tieBreakerScore: 0,
          tieBreakerHistory: [0],
        ),
        const CanonicalRankInput(
          uid: 'b',
          name: 'B',
          regularScore: 20,
          tieBreakerScore: 1,
          tieBreakerHistory: [1],
        ),
        const CanonicalRankInput(
          uid: 'c',
          name: 'C',
          regularScore: 19,
          tieBreakerScore: 3,
          tieBreakerHistory: [1, 1, 1],
        ),
        const CanonicalRankInput(
          uid: 'd',
          name: 'D',
          regularScore: 19,
          tieBreakerScore: 0,
          tieBreakerHistory: [0, 0, 0],
        ),
      ]);
      expect(ranked.map((r) => '${r.uid}:${r.rank}').toList(), [
        'b:1',
        'a:2',
        'c:3',
        'd:4',
      ]);
    });

    test('4-way cascading sub-ties split cleanly into 1st/2nd and 3rd/4th', () {
      // Round 1 splits 4-way into {A,B}=[1] and {C,D}=[0]
      final afterSplit = CanonicalRankingService.computeRankings([
        const CanonicalRankInput(uid: 'a', name: 'A', regularScore: 10, tieBreakerHistory: [1]),
        const CanonicalRankInput(uid: 'b', name: 'B', regularScore: 10, tieBreakerHistory: [1]),
        const CanonicalRankInput(uid: 'c', name: 'C', regularScore: 10, tieBreakerHistory: [0]),
        const CanonicalRankInput(uid: 'd', name: 'D', regularScore: 10, tieBreakerHistory: [0]),
      ]);
      expect(afterSplit.map((r) => '${r.uid}:${r.rank}').toList(), [
        'a:1',
        'b:1',
        'c:3',
        'd:3',
      ]);

      // Sub-round for {A,B} -> A=[1,1], B=[1,0]; sub-round for {C,D} -> C=[0,1], D=[0,0]
      final resolved = CanonicalRankingService.computeRankings([
        const CanonicalRankInput(uid: 'a', name: 'A', regularScore: 10, tieBreakerHistory: [1, 1]),
        const CanonicalRankInput(uid: 'b', name: 'B', regularScore: 10, tieBreakerHistory: [1, 0]),
        const CanonicalRankInput(uid: 'c', name: 'C', regularScore: 10, tieBreakerHistory: [0, 1]),
        const CanonicalRankInput(uid: 'd', name: 'D', regularScore: 10, tieBreakerHistory: [0, 0]),
      ]);
      expect(resolved.map((r) => '${r.uid}:${r.rank}').toList(), [
        'a:1',
        'b:2',
        'c:3',
        'd:4',
      ]);
    });

    test('resolveDisplayName resolves teamName and never leaks raw Firebase UIDs', () {
      const fakeUid = 'AbCdEfGhIjKlMnOpQrStUvWxYz12';
      expect(
        CanonicalRankingService.resolveDisplayName(
          uid: fakeUid,
          scoreData: {'name': fakeUid},
          joinData: {'teamName': '4TAB BOYS', 'isTeam': true},
        ),
        '4TAB BOYS',
      );
      expect(
        CanonicalRankingService.resolveDisplayName(
          uid: fakeUid,
          scoreData: {'name': fakeUid},
        ),
        'Contestant',
      );
    });
  });
}
