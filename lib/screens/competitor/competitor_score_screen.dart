import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

class CompetitorScoreScreen extends StatefulWidget {
  const CompetitorScoreScreen({super.key});

  @override
  State<CompetitorScoreScreen> createState() => _CompetitorScoreScreenState();
}

class _CompetitorScoreScreenState extends State<CompetitorScoreScreen> {
  late final Stream<QuerySnapshot> _scoreStream;

  @override
  void initState() {
    super.initState();
    final String uid = FirebaseAuth.instance.currentUser?.uid ?? '';
    _scoreStream = FirebaseFirestore.instance
        .collectionGroup('scores')
        .where(FieldPath.documentId, isEqualTo: uid)
        .snapshots();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text("My Score"),
        centerTitle: true,
      ),
      body: StreamBuilder<QuerySnapshot>(
        stream: _scoreStream,
        builder: (context, snapshot) {
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }

          int totalScore = 0;
          int tiePts = 0;
          if (snapshot.data!.docs.isNotEmpty) {
            final data = snapshot.data!.docs.first.data() as Map<String, dynamic>;
            totalScore = int.tryParse(data['score']?.toString() ?? '') ??
                int.tryParse(data['totalScore']?.toString() ?? '') ?? 0;
            int lvlSum = 0;
            if (data['scoredQuestions'] is Map) {
              (data['scoredQuestions'] as Map).forEach((k, v) {
                if (k.toString().startsWith('lvl_')) {
                  lvlSum += int.tryParse(v.toString()) ?? 0;
                }
              });
            }
            if (lvlSum == 0) {
              for (int l = 1; l <= 20; l++) {
                final v = data['level${l}Score'] ?? data['level_$l'];
                if (v != null) lvlSum += int.tryParse(v.toString()) ?? 0;
              }
              if (data['levelScores'] is Map) {
                int mSum = 0;
                for (final v in (data['levelScores'] as Map).values) {
                  if (v != null) mSum += int.tryParse(v.toString()) ?? 0;
                }
                if (mSum > lvlSum) lvlSum = mSum;
              }
            }
            final explicitReg =
                int.tryParse(data['regularScore']?.toString() ?? '');
            tiePts = int.tryParse(
                  (data['tieBreakerScore'] ?? data['tie_breaker_score'])
                          ?.toString() ??
                      '',
                ) ??
                0;
            if (lvlSum > 0) {
              totalScore = lvlSum + tiePts;
            } else if (explicitReg != null) {
              totalScore = explicitReg + tiePts;
            }
          }

          return Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.emoji_events,
                    size: 100,
                    color: Colors.orange,
                  ),
                  const SizedBox(height: 30),
                  const Text(
                    "YOUR CURRENT SCORE",
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    "$totalScore",
                    style: const TextStyle(
                      fontSize: 80,
                      fontWeight: FontWeight.bold,
                      color: Colors.green,
                    ),
                  ),
                  if (tiePts > 0) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFFBEB),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFFCD34D)),
                      ),
                      child: Text(
                        "⚡ Includes +$tiePts Tie Breaker ${tiePts == 1 ? 'pt' : 'pts'}",
                        style: const TextStyle(
                          color: Color(0xFFB45309),
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 20),
                  const Text(
                    "Score updates automatically.",
                    style: TextStyle(
                      fontSize: 16,
                      color: Colors.grey,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
