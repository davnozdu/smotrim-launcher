import 'package:flauncher/flauncher_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('losing the network is reported', () async {
    late MockStreamHandlerEventSink platform;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
        const EventChannel('cz.smotrim.launcher/event_network'),
        MockStreamHandler.inline(onListen: (_, sink) => platform = sink));

    final received = <Map<String, dynamic>>[];
    final subscription = FLauncherChannel().addNetworkChangedListener(received.add);
    await pumpEventQueue();

    platform.success({'name': 'NETWORK_AVAILABLE', 'arguments': {'networkAccess': true}});
    // As sent by NetworkEventStreamHandler and NetworkChangeReceiver.
    platform.success({'name': 'NETWORK_UNAVAILABLE'});
    await pumpEventQueue();

    expect(received.map((info) => info['networkAccess']), [true, false]);
    await subscription.cancel();
  });
}
