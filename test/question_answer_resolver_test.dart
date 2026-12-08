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
}
