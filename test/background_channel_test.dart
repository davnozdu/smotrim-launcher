import 'dart:async';
import 'dart:typed_data';

import 'package:flauncher/flauncher_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The Android main thread also delivers the remote's key presses, so work that
/// ends up there freezes the launcher.
void main() {
  late List<String> onMainThread;

  void handle(WidgetTester tester, String name, Future<Object?>? Function(MethodCall) handler) =>
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel('cz.smotrim.launcher/$name'), handler);

  void countMainThreadCalls(WidgetTester tester) {
    onMainThread = [];
    handle(tester, 'method', (call) async {
      onMainThread.add(call.method);
      return call.method == 'getApplicationIcon' ? Uint8List(1) : null;
    });
  }

  testWidgets('many slow icons stay in the background', (tester) async {
    countMainThreadCalls(tester);
    // One at a time, two seconds each: the last is ready after 20 seconds.
    var queue = Future<void>.value();
    handle(tester, 'method_bg', (call) {
      queue = queue.then((_) => Future<void>.delayed(const Duration(seconds: 2)));
      return queue.then((_) => Uint8List(1));
    });

    var ready = 0;
    for (var i = 0; i < 10; i++) {
      unawaited(FLauncherChannel().getApplicationIcon('app$i').then((_) => ready++));
    }
    for (var i = 0; i < 21; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(ready, 10);
    expect(onMainThread, isEmpty);
  });

  testWidgets('the app list never blocks a home screen in use', (tester) async {
    countMainThreadCalls(tester);
    handle(tester, 'method_apps', (_) => Completer<Object?>().future);

    Object? error;
    unawaited(FLauncherChannel()
        .getApplications(background: true)
        .then<void>((_) {}, onError: (Object e) => error = e));
    await tester.pump(const Duration(seconds: 30));
    expect(error, isNull);
    await tester.pump(const Duration(seconds: 31));
    expect(error, isA<TimeoutException>());
    expect(onMainThread, isEmpty);
  });

  // Last: the channel is remembered as broken for a while.
  testWidgets('a background channel that stays silent is given up', (tester) async {
    countMainThreadCalls(tester);
    handle(tester, 'method_bg', (_) => Completer<Object?>().future);

    Uint8List? icon;
    unawaited(FLauncherChannel().getApplicationIcon('app').then((bytes) => icon = bytes));
    await tester.pump(const Duration(seconds: 7));
    await tester.pump();
    expect(icon, isNotNull);
    expect(onMainThread, ['getApplicationIcon']);
  });
}
