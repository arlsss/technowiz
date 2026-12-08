import 'package:flutter_test/flutter_test.dart';
import 'package:technowiz/utils/question_answer_resolver.dart';

void main() {
  group('QuestionAnswerResolver Fill in the Blank', () {
    test('resolves legacy letter answer from options List (session copy)', () {
      final data = <String, dynamic>{
        'questionType': 'Fill in the Blank',
        'correctAnswer': 'D',
        'options': ['Software', 'Mouse', 'Keyboard', 'Hardware'],
      };
      expect(
        QuestionAnswerResolver.resolveFillInTheBlankAnswer(data),
        equals('Hardware'),
      );
    });

    test('resolves legacy letter answer from optionA..D fields', () {
      final data = <String, dynamic>{
        'questionType': 'Fill in the Blank',
        'correctAnswer': 'A',
        'optionA': 'CPU',
        'optionB': 'RAM',
      };
      expect(
        QuestionAnswerResolver.resolveFillInTheBlankAnswer(data),
        equals('CPU'),
      );
    });

    test('strips inline option prefix like "D. Hardware"', () {
      final data = <String, dynamic>{
        'questionType': 'Fill in the Blank',
        'correctAnswer': 'D',
        'options': ['A. RAM', 'B. ROM', 'C. SSD', 'D. Hardware'],
      };
      expect(
        QuestionAnswerResolver.resolveFillInTheBlankAnswer(data),
        equals('Hardware'),
      );
    });

    test('preserves direct text answer when already plain text', () {
      final data = <String, dynamic>{
        'questionType': 'Fill in the Blank',
        'correctAnswer': 'Motherboard',
        'options': const <String>[],
      };
      expect(
        QuestionAnswerResolver.resolveFillInTheBlankAnswer(data),
        equals('Motherboard'),
      );
    });
  });

  group('QuestionAnswerResolver Identification', () {
    test('accepts both parts of parenthetical answer "CPU (Central Processing Unit)"', () {
      final data = <String, dynamic>{
        'questionType': 'Identification',
        'correctAnswer': 'CPU (Central Processing Unit)',
        'correctAnswers': ['CPU (Central Processing Unit)'],
      };

      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(data, 'CPU'),
        isTrue,
      );
      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(
          data,
          'Central Processing Unit',
        ),
        isTrue,
      );
      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(
          data,
          'CPU (Central Processing Unit)',
        ),
        isTrue,
      );
      // Preserves exact case sensitivity
      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(data, 'cpu'),
        isFalse,
      );
    });

    test('accepts both separate entries in correctAnswers/acceptedAnswers', () {
      final data = <String, dynamic>{
        'questionType': 'Identification',
        'correctAnswer': 'CPU',
        'correctAnswers': ['CPU', 'Central Processing Unit'],
        'acceptedAnswers': ['CPU', 'Central Processing Unit'],
      };

      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(data, 'CPU'),
        isTrue,
      );
      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(
          data,
          'Central Processing Unit',
        ),
        isTrue,
      );
    });

    test('accepts space-delimited slash alternatives without splitting TCP/IP', () {
      final slashData = <String, dynamic>{
        'questionType': 'Identification',
        'correctAnswer': 'RAM / Random Access Memory',
      };
      final tightSlashData = <String, dynamic>{
        'questionType': 'Identification',
        'correctAnswer': 'TCP/IP',
      };

      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(slashData, 'RAM'),
        isTrue,
      );
      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(
          slashData,
          'Random Access Memory',
        ),
        isTrue,
      );
      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(
          tightSlashData,
          'TCP',
        ),
        isFalse,
      );
      expect(
        QuestionAnswerResolver.isIdentificationAnswerCorrect(
          tightSlashData,
          'TCP/IP',
        ),
        isTrue,
      );
    });
  });
}
