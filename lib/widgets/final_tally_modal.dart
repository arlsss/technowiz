import 'package:flutter/material.dart';

/// Immutable row model for rendering each contestant inside the Contestant
/// Final Tally modal box.
class FinalTallyEntry {
  final String uid;
  final String name;
  final bool isTeam;
  final List<String> teamMembers;
  final Map<int, int> levelScores;
  final int tieBreakerScore;
  final int totalScore;
  final int rank;
  final bool isMe;

  const FinalTallyEntry({
    required this.uid,
    required this.name,
    required this.isTeam,
    required this.teamMembers,
    required this.levelScores,
    required this.tieBreakerScore,
    required this.totalScore,
    required this.rank,
    required this.isMe,
  });
}

/// Sleek side-mounted navigation handle ("FINAL TALLY") anchored to the right
/// edge of the Published Winners / Quiz Completed screen.
class FinalTallySideNavButton extends StatelessWidget {
  final VoidCallback onTap;

  const FinalTallySideNavButton({
    super.key,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(18),
          bottomLeft: Radius.circular(18),
        ),
        child: Container(
          padding: const EdgeInsets.fromLTRB(10, 12, 8, 12),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF16A34A), Color(0xFF15803D)],
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
            ),
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(18),
              bottomLeft: Radius.circular(18),
            ),
            border: const Border(
              top: BorderSide(color: Color(0xFFBBF7D0), width: 1.2),
              left: BorderSide(color: Color(0xFFBBF7D0), width: 1.2),
              bottom: BorderSide(color: Color(0xFFBBF7D0), width: 1.2),
            ),
            boxShadow: [
              BoxShadow(
                color: const Color(0xFF15803D).withValues(alpha: 0.30),
                blurRadius: 14,
                offset: const Offset(-2, 4),
              ),
            ],
          ),
          child: const Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.bar_chart_rounded,
                color: Colors.white,
                size: 20,
              ),
              SizedBox(height: 6),
              RotatedBox(
                quarterTurns: 3,
                child: Text(
                  'FINAL TALLY',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 1.1,
                  ),
                ),
              ),
              SizedBox(height: 4),
              Icon(
                Icons.chevron_left_rounded,
                color: Colors.white70,
                size: 16,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Opens a large, clean modal box showing every contestant's full score
/// breakdown underneath their name: Level 1, Level 2, ..., Tie Breaker,
/// and Overall Points.
Future<void> showFinalTallyModalBox(
  BuildContext context, {
  required List<FinalTallyEntry> entries,
  required List<int> sortedLevels,
}) {
  final levels = sortedLevels.isNotEmpty ? sortedLevels : const <int>[1];

  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) {
      final size = MediaQuery.sizeOf(dialogContext);
      final double maxWidth = size.width < 600 ? size.width - 24 : 560;
      final double maxHeight = size.height * 0.84;

      return Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: maxWidth,
            maxHeight: maxHeight,
          ),
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: const Color(0xFFBBF7D0), width: 1.5),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.22),
                  blurRadius: 28,
                  offset: const Offset(0, 12),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // HEADER
                Container(
                  padding: const EdgeInsets.fromLTRB(18, 16, 12, 16),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Color(0xFF16A34A), Color(0xFF15803D)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.only(
                      topLeft: Radius.circular(22),
                      topRight: Radius.circular(22),
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(
                          Icons.bar_chart_rounded,
                          color: Colors.white,
                          size: 22,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'FINAL TALLY',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.w900,
                                letterSpacing: 0.6,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${entries.length} ${entries.length == 1 ? 'Contestant' : 'Contestants'} • Level Breakdown & Overall Score',
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.88),
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close',
                        onPressed: () => Navigator.of(dialogContext).pop(),
                        icon: Container(
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.18),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.close_rounded,
                            color: Colors.white,
                            size: 18,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // CONTESTANT BREAKDOWN LIST
                Flexible(
                  child: entries.isEmpty
                      ? const Padding(
                          padding: EdgeInsets.all(28),
                          child: Text(
                            'No final tally records available yet.',
                            style: TextStyle(
                              color: Color(0xFF64748B),
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
                          itemCount: entries.length,
                          separatorBuilder: (_, _) =>
                              const SizedBox(height: 12),
                          itemBuilder: (_, index) {
                            return _ContestantTallyCard(
                              entry: entries[index],
                              levels: levels,
                            );
                          },
                        ),
                ),

                // FOOTER
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                  decoration: const BoxDecoration(
                    color: Color(0xFFF8FAFC),
                    border: Border(
                      top: BorderSide(color: Color(0xFFE2E8F0)),
                    ),
                    borderRadius: BorderRadius.only(
                      bottomLeft: Radius.circular(22),
                      bottomRight: Radius.circular(22),
                    ),
                  ),
                  child: SizedBox(
                    height: 44,
                    child: ElevatedButton(
                      onPressed: () => Navigator.of(dialogContext).pop(),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF16A34A),
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: const Text(
                        'CLOSE',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _ContestantTallyCard extends StatelessWidget {
  final FinalTallyEntry entry;
  final List<int> levels;

  const _ContestantTallyCard({
    required this.entry,
    required this.levels,
  });

  String _ptsText(int pts) => '$pts ${pts == 1 ? 'pt' : 'pts'}';

  @override
  Widget build(BuildContext context) {
    final Color rankBg = entry.rank == 1
        ? const Color(0xFFFEF3C7)
        : entry.rank == 2
        ? const Color(0xFFF1F5F9)
        : entry.rank == 3
        ? const Color(0xFFFFEDD5)
        : const Color(0xFFF0FDF4);

    final Color rankFg = entry.rank == 1
        ? const Color(0xFFB45309)
        : entry.rank == 2
        ? const Color(0xFF475569)
        : entry.rank == 3
        ? const Color(0xFFC2410C)
        : const Color(0xFF15803D);

    final Color rankBorder = entry.rank == 1
        ? const Color(0xFFF59E0B)
        : entry.rank == 2
        ? const Color(0xFF94A3B8)
        : entry.rank == 3
        ? const Color(0xFFFB923C)
        : const Color(0xFF86EFAC);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: entry.isMe ? const Color(0xFFF0FDF4) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: entry.isMe
              ? const Color(0xFF16A34A)
              : const Color(0xFFE2E8F0),
          width: entry.isMe ? 1.6 : 1.1,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // NAME / TEAM NAME HEADER
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: rankBg,
                  shape: BoxShape.circle,
                  border: Border.all(color: rankBorder, width: 1.4),
                ),
                alignment: Alignment.center,
                child: Text(
                  '#${entry.rank}',
                  style: TextStyle(
                    color: rankFg,
                    fontSize: 12,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          entry.name,
                          style: const TextStyle(
                            color: Color(0xFF0F172A),
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        if (entry.isMe)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF16A34A),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Text(
                              'YOU',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 9,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: entry.isTeam
                                ? const Color(0xFFEDE9FE)
                                : const Color(0xFFE0F2FE),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            entry.isTeam ? 'TEAM' : 'SOLO',
                            style: TextStyle(
                              color: entry.isTeam
                                  ? const Color(0xFF6D28D9)
                                  : const Color(0xFF0369A1),
                              fontSize: 9,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (entry.isTeam && entry.teamMembers.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        'Members: ${entry.teamMembers.join(', ')}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFF64748B),
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),

          const SizedBox(height: 10),

          // VERTICAL POINTS BREAKDOWN UNDERNEATH NAME:
          // Level 1 -> Level 2 -> ... -> Tie Breaker -> Overall Points
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: entry.isMe ? Colors.white : const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Column(
              children: [
                ...levels.map((lvl) {
                  final pts = entry.levelScores[lvl] ?? 0;
                  return _scoreRow(
                    label: 'Level $lvl Points',
                    value: _ptsText(pts),
                    valueColor: const Color(0xFF15803D),
                  );
                }),
                _scoreRow(
                  label: 'Tie Breaker',
                  value: entry.tieBreakerScore > 0
                      ? '+${_ptsText(entry.tieBreakerScore)}'
                      : '0 pts',
                  valueColor: entry.tieBreakerScore > 0
                      ? const Color(0xFFB45309)
                      : const Color(0xFF64748B),
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 6),
                  child: Divider(height: 1, color: Color(0xFFE2E8F0)),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Overall Points',
                      style: TextStyle(
                        color: Color(0xFF0F172A),
                        fontSize: 13,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFDCFCE7),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFF86EFAC)),
                      ),
                      child: Text(
                        _ptsText(entry.totalScore),
                        style: const TextStyle(
                          color: Color(0xFF15803D),
                          fontSize: 13,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _scoreRow({
    required String label,
    required String value,
    required Color valueColor,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: Color(0xFF475569),
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          Text(
            value,
            style: TextStyle(
              color: valueColor,
              fontSize: 12.5,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
    );
  }
}
