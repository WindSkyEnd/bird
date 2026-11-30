import 'package:aves/bird_companion/app/theme/app_theme.dart';
import 'package:aves/bird_companion/core/session/device_session.dart';
import 'package:aves/bird_companion/features/tasks/demo/demo_task_experience_data_source.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_experience.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/task_home_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/task_experience_controller.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_design_components.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('整台盒子断开时顶部已有重连横幅，卡片里不再放第二个', () {
    expect(taskNoticeShowsReconnect(hasCallback: true, phase: DeviceSessionPhase.disconnected), isFalse);
    expect(taskNoticeShowsReconnect(hasCallback: true, phase: DeviceSessionPhase.connected), isTrue);
    expect(taskNoticeShowsReconnect(hasCallback: true, phase: DeviceSessionPhase.reconnecting), isTrue);
    expect(taskNoticeShowsReconnect(hasCallback: true, phase: null), isTrue, reason: '拿不到会话状态时以卡片自带动作为准');
    expect(taskNoticeShowsReconnect(hasCallback: false, phase: DeviceSessionPhase.connected), isFalse);
  });
  testWidgets('断连时给一个「重新连接」出口，点了就回调', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final controller = TaskExperienceController(const DemoTaskExperienceDataSource())..setConnectionState(TaskConnectionState.disconnected);
    addTearDown(controller.dispose);
    var taps = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskHomePage(controller: controller, onReconnect: () => taps++),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('连接已断开'), findsOneWidget);
    final button = find.byKey(const Key('task-reconnect-button'));
    await tester.scrollUntilVisible(button, 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pump();

    expect(taps, 1);
  });

  testWidgets('没接重连回调时不显示按钮，只留提示', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final controller = TaskExperienceController(const DemoTaskExperienceDataSource())..setConnectionState(TaskConnectionState.disconnected);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskHomePage(controller: controller),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('连接已断开'), findsOneWidget);
    expect(find.byKey(const Key('task-reconnect-button')), findsNothing);
  });
}
