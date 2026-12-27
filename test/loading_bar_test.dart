import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spice_wallet/widgets/loading_bar.dart';

void main() {
  const style = TextStyle(fontSize: 34, height: 1.3);

  testWidgets('takes the room of the amount it stands in for', (tester) async {
    for (final scale in [1.0, 1.6]) {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('0.0000', style: style, key: Key('amount')),
                LoadingBar('0.0000', style: style, key: Key('bar')),
              ],
            ),
          ),
        ),
      );

      expect(
        tester.getSize(find.byKey(const Key('bar'))),
        tester.getSize(find.byKey(const Key('amount'))),
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('its sample digits are never read out as a balance', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(const MaterialApp(home: LoadingBar('0.0000', style: style)));

    expect(find.bySemanticsLabel('0.0000'), findsNothing);
    semantics.dispose();
  });
}
