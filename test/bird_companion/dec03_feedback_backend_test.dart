import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../integration_test/dec03_feedback_backend_test.dart' as fixture;

void main() {
  final target = Platform.environment['BIRDBOX_FEEDBACK_TEST_BASE'];
  test('December feedback on the local BirdBox backend fixture', () async {
    await fixture.runFeedbackBackendContract(target!);
  }, skip: target == null || target.isEmpty);
}
